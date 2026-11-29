//! Context caching explícito de Google (`cachedContents`) para las rutas
//! directas de Gemini: Vertex AI (`vertex/*`) y Gemini Developer API
//! (`gemini/*`).
//!
//! Motivación:
//! - El cache implícito de Google vive ~3–5 min en memoria por zona y en
//!   `locations/global` (obligatorio para Gemini 4 Neon/Carbon) no garantiza
//!   afinidad entre zonas. Un solo paso de razonamiento en `xhigh` tarda
//!   240–550 s más la lectura del usuario (≥ 6 min), desalojando contextos de
//!   100k–500k tokens en cada turno.
//! - Con `CachedContent` explícito:
//!   1. El prefijo estable (`systemInstruction` + `tools` + turnos cerrados
//!      hasta el último mensaje `user`) queda fijado en Google con TTL
//!      renovable (30 min por defecto; configurable con `THRIFTY_CACHE_TTL`,
//!      p. ej. `1h`), inmune al balanceo de `global` y a pausas de lectura.
//!   2. Sólo se crea a partir de `default_min_tokens` (32 768 tokens) y avanza
//!      por escalones de `default_step_tokens` (32 768 tokens). Mientras el
//!      delta nuevo sea menor, el sufijo viaja encima del `CachedContent`
//!      vigente (y aprovecha además el cache implícito).
//!   3. Al avanzar de escalón, compactar, `/clear`, cambiar de modelo o cerrar
//!      la sesión, el `CachedContent` anterior recibe `DELETE` inmediato:
//!      nunca queda más de un recurso vivo por sesión pagando almacenamiento.
//!   4. Si el endpoint rechaza `cachedContents` o `cached_content` (400/404),
//!      `LitellmModel` degrada en transparente al request completo normal.
const std = @import("std");
const Value = std.json.Value;
const ObjectMap = std.json.ObjectMap;
const EnvMap = std.process.Environ.Map;
const fsutil = @import("../fsutil.zig");
const template = @import("../template.zig");
const httpclient = @import("../httpclient.zig");
const cache_control = @import("cache_control.zig");

pub const Header = httpclient.Header;
pub const HttpResponse = httpclient.Response;

pub const HttpTransport = struct {
    ctx: *anyopaque,
    call: *const fn (
        ctx: *anyopaque,
        alloc: std.mem.Allocator,
        method: std.http.Method,
        url: []const u8,
        headers: []const Header,
        body: []const u8,
        cancel: ?*const std.atomic.Value(bool),
        timeout_s: u32,
    ) anyerror!HttpResponse,
    /// `true` cuando usa el transporte HTTP real del proceso: `DELETE` diferido
    /// llama a `httpclient.delete` directo sin depender del puntero `ctx` de
    /// una arena de llamada ya liberada.
    direct_http: bool = false,
};

/// Mínimo de tokens estimados del prefijo antes de crear un `CachedContent`.
pub const default_min_tokens: usize = 32_768;
/// Crecimiento mínimo (en tokens estimados) antes de reemplazar un
/// `CachedContent` activo por otro más adelantado.
pub const default_step_tokens: usize = 32_768;
/// TTL por defecto (30 min): sobrevive a razonamientos largos de Neon y a
/// pausas entre turnos, se renueva con `PATCH` en sesiones activas y acota el
/// almacenamiento huérfano si el proceso muere con `SIGKILL`.
pub const default_ttl_s: u32 = 1800;
/// Margen de seguridad (s) antes del vencimiento para no usar un recurso a
/// punto de expirar en pleno vuelo.
const expiry_safety_margin_s: i64 = 45;
/// Plazo corto para operaciones auxiliares (`POST`/`PATCH`/`DELETE` de cache):
/// si tardan o fallan, el turno sigue sin bloquearse.
const cache_op_timeout_s: u32 = 30;

const bypass_thought_signature = "skip_thought_signature_validator";

pub const EndpointKind = enum {
    vertex,
    gemini_api,
};

pub const Endpoint = struct {
    kind: EndpointKind,
    /// `.../cachedContents` (para `POST`).
    create_url: []const u8,
    /// Raíz de versión (`https://aiplatform.googleapis.com/v1` o
    /// `https://generativelanguage.googleapis.com/v1beta`) para armar
    /// `{resource_root}/{cache_name}` en `PATCH` y `DELETE`.
    resource_root: []const u8,
    /// Identificador completo del modelo que exige `CachedContent.model`.
    model_resource: []const u8,
};

pub const Lease = struct {
    cache_name: []const u8,
    /// Primer índice de `prepared` que NO está dentro del `CachedContent` y
    /// debe viajar en `body.messages`. Siempre empieza con `role == "user"`.
    split_idx: usize,
    ttl_s: u32,
    expires_at_s: i64,
};

const StoredEntry = struct {
    scope_key: []u8,
    create_url: []u8,
    resource_root: []u8,
    model_resource: []u8,
    cache_name: []u8,
    split_idx: usize,
    prefix_tokens: usize,
    prefix_hash: [32]u8,
    ttl_s: u32,
    expires_at_s: i64,
    auth_name: []u8,
    auth_value: []u8,
    transport: HttpTransport,

    fn deinit(self: *StoredEntry, gpa: std.mem.Allocator) void {
        gpa.free(self.scope_key);
        gpa.free(self.create_url);
        gpa.free(self.resource_root);
        gpa.free(self.model_resource);
        gpa.free(self.cache_name);
        gpa.free(self.auth_name);
        gpa.free(self.auth_value);
        self.* = undefined;
    }
};

const DeleteTask = struct {
    resource_root: []u8,
    cache_name: []u8,
    auth_name: []u8,
    auth_value: []u8,
    transport: HttpTransport,

    fn fromEntry(alloc: std.mem.Allocator, entry: StoredEntry) !DeleteTask {
        return .{
            .resource_root = try alloc.dupe(u8, entry.resource_root),
            .cache_name = try alloc.dupe(u8, entry.cache_name),
            .auth_name = try alloc.dupe(u8, entry.auth_name),
            .auth_value = try alloc.dupe(u8, entry.auth_value),
            .transport = entry.transport,
        };
    }

    fn execute(self: DeleteTask, alloc: std.mem.Allocator) void {
        const url = resourceUrl(alloc, self.resource_root, self.cache_name, null) catch return;
        const hdrs: []const Header = if (self.auth_name.len > 0 and self.auth_value.len > 0)
            &.{.{ .name = self.auth_name, .value = self.auth_value }}
        else
            &.{};
        if (self.transport.direct_http) {
            _ = httpclient.delete(alloc, url, .{
                .headers = hdrs,
                .idle_timeout_seconds = cache_op_timeout_s,
                .timeout_seconds = cache_op_timeout_s * 2,
            }) catch {};
            return;
        }
        _ = self.transport.call(self.transport.ctx, alloc, .DELETE, url, hdrs, "", null, cache_op_timeout_s) catch {};
    }
};

var registry_mutex: std.Io.Mutex = .init;
var entries: std.ArrayList(StoredEntry) = .empty;
var unsupported_keys: std.ArrayList([]u8) = .empty;

fn nowSeconds() i64 {
    return @intFromFloat(fsutil.nowF64());
}

fn envFlagOff(value: ?[]const u8) bool {
    const v = std.mem.trim(u8, value orelse return false, " \t\r\n");
    return std.mem.eql(u8, v, "0") or std.ascii.eqlIgnoreCase(v, "off") or std.ascii.eqlIgnoreCase(v, "false");
}

fn envFlagOn(value: ?[]const u8) bool {
    const v = std.mem.trim(u8, value orelse return false, " \t\r\n");
    return std.mem.eql(u8, v, "1") or std.ascii.eqlIgnoreCase(v, "on") or std.ascii.eqlIgnoreCase(v, "true");
}

pub fn explicitCacheEnabled(env: *const EnvMap) bool {
    return !envFlagOff(env.get("THRIFTY_GEMINI_EXPLICIT_CACHE"));
}

pub fn keepCacheOnExit(env: *const EnvMap) bool {
    return envFlagOn(env.get("THRIFTY_GEMINI_KEEP_CACHE_ON_EXIT"));
}

/// Parsea `THRIFTY_CACHE_TTL` (`"1h"`, `"30m"`, `"15m"`, `"900s"`, `"900"`).
/// Sin variable o con valor inválido devuelve `default_ttl_s` (1800 s).
pub fn resolveTtlSeconds(env: *const EnvMap) u32 {
    const raw_in = env.get("THRIFTY_CACHE_TTL") orelse return default_ttl_s;
    const raw = std.mem.trim(u8, raw_in, " \t\r\n");
    if (raw.len == 0) return default_ttl_s;
    var mult: u64 = 1;
    var digits = raw;
    const last = raw[raw.len - 1];
    if (last == 'h' or last == 'H') {
        mult = 3600;
        digits = raw[0 .. raw.len - 1];
    } else if (last == 'm' or last == 'M') {
        mult = 60;
        digits = raw[0 .. raw.len - 1];
    } else if (last == 's' or last == 'S') {
        mult = 1;
        digits = raw[0 .. raw.len - 1];
    }
    const n = std.fmt.parseInt(u64, digits, 10) catch return default_ttl_s;
    if (n == 0) return default_ttl_s;
    const secs = std.math.mul(u64, n, mult) catch 86_400;
    return @intCast(std.math.clamp(secs, 60, 86_400));
}

pub fn resolveMinTokens(env: *const EnvMap) usize {
    const raw = std.mem.trim(u8, env.get("THRIFTY_GEMINI_CACHE_MIN_TOKENS") orelse return default_min_tokens, " \t\r\n");
    const parsed = std.fmt.parseInt(usize, raw, 10) catch return default_min_tokens;
    return @max(parsed, 1_024);
}

pub fn resolveStepTokens(env: *const EnvMap) usize {
    const raw = std.mem.trim(u8, env.get("THRIFTY_GEMINI_CACHE_STEP_TOKENS") orelse return default_step_tokens, " \t\r\n");
    const parsed = std.fmt.parseInt(usize, raw, 10) catch return default_step_tokens;
    return @max(parsed, 1_024);
}

pub fn scopeKeyFor(prompt_cache_key: []const u8) []const u8 {
    return if (prompt_cache_key.len > 0) prompt_cache_key else "__default__";
}

/// Resuelve las URLs REST de `cachedContents` para una ruta directa de Google
/// (`vertex/*` o `gemini/*`). Devuelve `null` en cualquier otra ruta (p. ej.
/// `cliproxy`, `openrouter`, `zai`) o en bases personalizadas sin sufijo de
/// Google salvo que `THRIFTY_GEMINI_EXPLICIT_CACHE=1` lo pida explícitamente.
pub fn resolveEndpoint(
    alloc: std.mem.Allocator,
    is_vertex: bool,
    model_name: []const u8,
    wire_model: []const u8,
    chat_base: []const u8,
    env: *const EnvMap,
) !?Endpoint {
    if (!explicitCacheEnabled(env)) return null;
    const trimmed = std.mem.trimEnd(u8, chat_base, "/");
    if (trimmed.len == 0) return null;
    const force_custom = envFlagOn(env.get("THRIFTY_GEMINI_EXPLICIT_CACHE"));

    if (is_vertex) {
        const openapi_suffix = "/endpoints/openapi";
        if (std.mem.endsWith(u8, trimmed, openapi_suffix)) {
            const parent = trimmed[0 .. trimmed.len - openapi_suffix.len];
            const v1_marker = "/v1/";
            const v1_idx = std.mem.indexOf(u8, parent, v1_marker) orelse return null;
            const resource_root = parent[0 .. v1_idx + 3]; // ".../v1"
            const project_loc = parent[v1_idx + v1_marker.len ..]; // "projects/.../locations/..."
            const model_resource = if (std.mem.startsWith(u8, wire_model, "projects/"))
                try alloc.dupe(u8, wire_model)
            else if (std.mem.indexOfScalar(u8, wire_model, '/')) |slash|
                try std.fmt.allocPrint(alloc, "{s}/publishers/{s}/models/{s}", .{
                    project_loc,
                    wire_model[0..slash],
                    wire_model[slash + 1 ..],
                })
            else
                try std.fmt.allocPrint(alloc, "{s}/publishers/google/models/{s}", .{ project_loc, wire_model });
            return .{
                .kind = .vertex,
                .create_url = try std.fmt.allocPrint(alloc, "{s}/cachedContents", .{parent}),
                .resource_root = try alloc.dupe(u8, resource_root),
                .model_resource = model_resource,
            };
        }
        if (!force_custom) return null;
        const bare = if (std.mem.lastIndexOfScalar(u8, wire_model, '/')) |s| wire_model[s + 1 ..] else wire_model;
        return .{
            .kind = .vertex,
            .create_url = try std.fmt.allocPrint(alloc, "{s}/cachedContents", .{trimmed}),
            .resource_root = try alloc.dupe(u8, trimmed),
            .model_resource = try std.fmt.allocPrint(alloc, "models/{s}", .{bare}),
        };
    }

    if (std.mem.startsWith(u8, model_name, "gemini/")) {
        const openai_suffix = "/openai";
        if (std.mem.endsWith(u8, trimmed, openai_suffix)) {
            const v1beta = trimmed[0 .. trimmed.len - openai_suffix.len];
            return .{
                .kind = .gemini_api,
                .create_url = try std.fmt.allocPrint(alloc, "{s}/cachedContents", .{v1beta}),
                .resource_root = try alloc.dupe(u8, v1beta),
                .model_resource = if (std.mem.startsWith(u8, wire_model, "models/"))
                    try alloc.dupe(u8, wire_model)
                else
                    try std.fmt.allocPrint(alloc, "models/{s}", .{wire_model}),
            };
        }
        if (!force_custom) return null;
        return .{
            .kind = .gemini_api,
            .create_url = try std.fmt.allocPrint(alloc, "{s}/cachedContents", .{trimmed}),
            .resource_root = try alloc.dupe(u8, trimmed),
            .model_resource = if (std.mem.startsWith(u8, wire_model, "models/"))
                try alloc.dupe(u8, wire_model)
            else
                try std.fmt.allocPrint(alloc, "models/{s}", .{wire_model}),
        };
    }

    return null;
}

/// Cabecera de autenticación para `cachedContents`. Vertex usa el mismo Bearer
/// OAuth; Gemini Developer API usa `x-goog-api-key`.
pub fn buildCacheAuthHeaders(
    alloc: std.mem.Allocator,
    kind: EndpointKind,
    chat_auth: []const Header,
    fallback_api_key: []const u8,
) ![]const Header {
    switch (kind) {
        .vertex => return chat_auth,
        .gemini_api => {
            var key = fallback_api_key;
            if (key.len == 0) {
                for (chat_auth) |h| {
                    if (std.ascii.eqlIgnoreCase(h.name, "x-goog-api-key") and h.value.len > 0) {
                        key = h.value;
                        break;
                    }
                    if (std.ascii.eqlIgnoreCase(h.name, "authorization")) {
                        const v = std.mem.trim(u8, h.value, " \t");
                        if (v.len > 7 and std.ascii.eqlIgnoreCase(v[0..7], "Bearer ")) {
                            key = std.mem.trim(u8, v[7..], " \t");
                            break;
                        }
                    }
                }
            }
            if (key.len == 0) return &.{};
            const out = try alloc.alloc(Header, 1);
            out[0] = .{ .name = "x-goog-api-key", .value = key };
            return out;
        },
    }
}

fn resourceUrl(alloc: std.mem.Allocator, resource_root: []const u8, cache_name: []const u8, query_suffix: ?[]const u8) ![]const u8 {
    const clean_name = std.mem.trimStart(u8, cache_name, "/");
    if (query_suffix) |qs| {
        return std.fmt.allocPrint(alloc, "{s}/{s}?{s}", .{ resource_root, clean_name, qs });
    }
    return std.fmt.allocPrint(alloc, "{s}/{s}", .{ resource_root, clean_name });
}

fn roleOf(msg: Value) []const u8 {
    if (msg != .object) return "";
    const r = msg.object.get("role") orelse return "";
    return if (r == .string) r.string else "";
}

fn isSystemRole(role: []const u8) bool {
    return std.mem.eql(u8, role, "system") or std.mem.eql(u8, role, "developer");
}

pub fn leadingSystemCount(messages: []const Value) usize {
    var n: usize = 0;
    while (n < messages.len and isSystemRole(roleOf(messages[n]))) n += 1;
    return n;
}

fn hasToolCalls(msg: Value) bool {
    if (msg != .object) return false;
    const tc = msg.object.get("tool_calls") orelse return false;
    return tc == .array and tc.array.items.len > 0;
}

/// Verifica que todo `assistant` con `tool_calls` en `messages[from..to]`
/// tenga sus correspondientes `role == "tool"` cerrados dentro del mismo rango.
fn prefixHasClosedToolCalls(messages: []const Value, from: usize, to: usize) bool {
    var i = from;
    while (i < to) {
        const msg = messages[i];
        if (std.mem.eql(u8, roleOf(msg), "assistant") and hasToolCalls(msg)) {
            const calls = msg.object.get("tool_calls").?.array.items;
            var j = i + 1;
            while (j < to and std.mem.eql(u8, roleOf(messages[j]), "tool")) : (j += 1) {}
            for (calls) |tc| {
                if (tc != .object) continue;
                const id_v = tc.object.get("id") orelse continue;
                if (id_v != .string or id_v.string.len == 0) continue;
                var matched = false;
                for (messages[i + 1 .. j]) |tmsg| {
                    if (tmsg != .object) continue;
                    const tid = tmsg.object.get("tool_call_id") orelse continue;
                    if (tid == .string and std.mem.eql(u8, tid.string, id_v.string)) {
                        matched = true;
                        break;
                    }
                }
                if (!matched) return false;
            }
            i = j;
            continue;
        }
        if (std.mem.eql(u8, roleOf(msg), "tool")) return false;
        i += 1;
    }
    return true;
}

/// ¿Es `k` una frontera válida para partir `messages[0..k]` en `CachedContent`
/// y `messages[k..]` en `/chat/completions`?
/// - `messages[sys_end]` empieza con `user` (`CachedContent.contents` válido).
/// - `messages[k]` empieza con `user` (el sufijo OpenAI empieza con `user`).
/// - Todos los `tool_calls` anteriores a `k` están cerrados antes de `k`.
pub fn isValidSplitBoundary(messages: []const Value, sys_end: usize, k: usize) bool {
    if (k <= sys_end or k >= messages.len) return false;
    if (!std.mem.eql(u8, roleOf(messages[sys_end]), "user")) return false;
    if (!std.mem.eql(u8, roleOf(messages[k]), "user")) return false;
    return prefixHasClosedToolCalls(messages, sys_end, k);
}

/// Última frontera válida `k` (`sys_end < k < messages.len`).
pub fn findLatestValidSplit(messages: []const Value) ?usize {
    const sys_end = leadingSystemCount(messages);
    if (sys_end + 1 >= messages.len) return null;
    if (!std.mem.eql(u8, roleOf(messages[sys_end]), "user")) return null;
    var k = messages.len - 1;
    while (k > sys_end) : (k -= 1) {
        if (std.mem.eql(u8, roleOf(messages[k]), "user") and prefixHasClosedToolCalls(messages, sys_end, k)) {
            return k;
        }
    }
    return null;
}

/// Estimación rápida y conservadora de tokens (~bytes/4; imágenes base64 se
/// cuentan como ~800 tokens igual que `compaction/budget.zig`).
pub fn estimateValueTokens(v: Value) usize {
    return switch (v) {
        .string => |s| blk: {
            if (std.mem.startsWith(u8, s, "data:image/")) break :blk 800;
            break :blk (s.len + 3) / 4;
        },
        .array => |arr| blk: {
            var sum: usize = 0;
            for (arr.items) |item| sum +|= estimateValueTokens(item);
            break :blk sum;
        },
        .object => |obj| blk: {
            if (obj.get("type")) |t| {
                if (t == .string and std.mem.eql(u8, t.string, "image_url")) break :blk 800;
            }
            var sum: usize = 0;
            var it = obj.iterator();
            while (it.next()) |e| {
                if (std.mem.eql(u8, e.key_ptr.*, "extra")) continue;
                sum +|= (e.key_ptr.*.len + 3) / 4;
                sum +|= estimateValueTokens(e.value_ptr.*);
            }
            break :blk sum;
        },
        else => 1,
    };
}

pub fn estimateSliceTokens(messages: []const Value, tools: ?Value) usize {
    var total: usize = 0;
    if (tools) |t| total +|= estimateValueTokens(t);
    for (messages) |m| total +|= 4 +| estimateValueTokens(m);
    return total;
}

pub fn computePrefixHash(
    alloc: std.mem.Allocator,
    endpoint: Endpoint,
    tools: ?Value,
    prefix_messages: []const Value,
) ![32]u8 {
    var sha = std.crypto.hash.sha2.Sha256.init(.{});
    sha.update("thrifty-gemini-explicit-cache-v1\x00");
    sha.update(endpoint.create_url);
    sha.update("\x00");
    sha.update(endpoint.model_resource);
    sha.update("\x00");
    if (tools) |t| {
        const tj = try template.tojson(alloc, t);
        sha.update(tj);
    }
    sha.update("\x00");
    for (prefix_messages) |m| {
        const mj = try template.tojson(alloc, m);
        sha.update(mj);
        sha.update("\n");
    }
    return sha.finalResult();
}

fn geminiTextPart(alloc: std.mem.Allocator, text: []const u8) !Value {
    var obj: ObjectMap = .empty;
    try obj.put(alloc, "text", .{ .string = text });
    return .{ .object = obj };
}

fn geminiInlineDataPart(alloc: std.mem.Allocator, data_url: []const u8) !?Value {
    if (!std.mem.startsWith(u8, data_url, "data:")) return null;
    const rest = data_url["data:".len..];
    const semi = std.mem.indexOfScalar(u8, rest, ';') orelse return null;
    const mime = rest[0..semi];
    const after = rest[semi + 1 ..];
    if (!std.mem.startsWith(u8, after, "base64,")) return null;
    const b64 = after["base64,".len..];
    if (mime.len == 0 or b64.len == 0) return null;
    var inline_data: ObjectMap = .empty;
    try inline_data.put(alloc, "mimeType", .{ .string = mime });
    try inline_data.put(alloc, "data", .{ .string = b64 });
    var part: ObjectMap = .empty;
    try part.put(alloc, "inlineData", .{ .object = inline_data });
    return .{ .object = part };
}

fn appendContentParts(alloc: std.mem.Allocator, parts: *std.json.Array, content: ?Value) !void {
    const c = content orelse return;
    switch (c) {
        .string => |s| {
            if (s.len > 0) try parts.append(try geminiTextPart(alloc, s));
        },
        .array => |arr| {
            for (arr.items) |item| {
                if (item != .object) continue;
                const kind = if (item.object.get("type")) |t| (if (t == .string) t.string else "") else "";
                if (std.mem.eql(u8, kind, "text")) {
                    if (item.object.get("text")) |tv| {
                        if (tv == .string and tv.string.len > 0) {
                            try parts.append(try geminiTextPart(alloc, tv.string));
                        }
                    }
                } else if (std.mem.eql(u8, kind, "image_url")) {
                    if (item.object.get("image_url")) |iu| {
                        if (iu == .object) {
                            if (iu.object.get("url")) |uv| {
                                if (uv == .string) {
                                    if (try geminiInlineDataPart(alloc, uv.string)) |p| {
                                        try parts.append(p);
                                    }
                                }
                            }
                        }
                    }
                }
            }
        },
        else => {},
    }
}

fn extractThoughtSignature(obj_val: Value) ?[]const u8 {
    if (obj_val != .object) return null;
    if (obj_val.object.get("extra_content")) |ec| {
        if (ec == .object) {
            if (ec.object.get("google")) |g| {
                if (g == .object) {
                    if (g.object.get("thought_signature") orelse g.object.get("thoughtSignature")) |ts| {
                        if (ts == .string and ts.string.len > 0) return ts.string;
                    }
                }
            }
        }
    }
    if (obj_val.object.get("function")) |fn_v| {
        if (fn_v == .object) {
            if (extractThoughtSignature(fn_v)) |ts| return ts;
        }
    }
    if (obj_val.object.get("thought_signature") orelse obj_val.object.get("thoughtSignature")) |ts| {
        if (ts == .string and ts.string.len > 0) return ts.string;
    }
    return null;
}

fn parseArgsObject(alloc: std.mem.Allocator, raw_args: ?Value) !Value {
    if (raw_args) |v| {
        if (v == .object) return v;
        if (v == .string and v.string.len > 0) {
            if (std.json.parseFromSliceLeaky(Value, alloc, v.string, .{})) |parsed| {
                if (parsed == .object) return parsed;
            } else |_| {}
        }
    }
    return .{ .object = .empty };
}

fn toolMessageString(alloc: std.mem.Allocator, content: ?Value) ![]const u8 {
    const c = content orelse return "";
    switch (c) {
        .string => |s| return s,
        .array => |arr| {
            var buf: std.ArrayList(u8) = .empty;
            for (arr.items) |item| {
                if (item != .object) continue;
                if (item.object.get("text")) |tv| {
                    if (tv == .string) try buf.appendSlice(alloc, tv.string);
                }
            }
            return buf.items;
        },
        .null => return "",
        else => return template.tojson(alloc, c),
    }
}

fn cleanToolParameters(alloc: std.mem.Allocator, params: Value) !Value {
    if (params != .object) return params;
    var out: ObjectMap = .empty;
    var it = params.object.iterator();
    while (it.next()) |e| {
        if (std.mem.eql(u8, e.key_ptr.*, "strict")) continue;
        try out.put(alloc, e.key_ptr.*, e.value_ptr.*);
    }
    return .{ .object = out };
}

fn buildGeminiTools(alloc: std.mem.Allocator, openai_tools: ?Value) !?Value {
    const t_val = openai_tools orelse return null;
    if (t_val != .array or t_val.array.items.len == 0) return null;

    var decls = std.json.Array.init(alloc);
    var has_web_search = false;
    for (t_val.array.items) |item| {
        if (item != .object) continue;
        const kind = if (item.object.get("type")) |k| (if (k == .string) k.string else "") else "";
        if (std.mem.eql(u8, kind, "function")) {
            const fn_v = item.object.get("function") orelse continue;
            if (fn_v != .object) continue;
            const name_v = fn_v.object.get("name") orelse continue;
            if (name_v != .string or name_v.string.len == 0) continue;

            var decl: ObjectMap = .empty;
            try decl.put(alloc, "name", name_v);
            if (fn_v.object.get("description")) |desc| {
                if (desc == .string) try decl.put(alloc, "description", desc);
            }
            if (fn_v.object.get("parameters")) |params| {
                try decl.put(alloc, "parametersJsonSchema", try cleanToolParameters(alloc, params));
            }
            try decls.append(.{ .object = decl });
        } else if (std.mem.eql(u8, kind, "web_search") or item.object.get("google_search") != null) {
            has_web_search = true;
        }
    }

    var out = std.json.Array.init(alloc);
    if (decls.items.len > 0) {
        var fn_node: ObjectMap = .empty;
        try fn_node.put(alloc, "functionDeclarations", .{ .array = decls });
        try out.append(.{ .object = fn_node });
    }
    if (has_web_search) {
        var gs_node: ObjectMap = .empty;
        try gs_node.put(alloc, "googleSearch", .{ .object = .empty });
        try out.append(.{ .object = gs_node });
    }
    if (out.items.len == 0) return null;
    return .{ .array = out };
}

fn geminiContentNode(alloc: std.mem.Allocator, role: []const u8, parts: std.json.Array) !Value {
    var node: ObjectMap = .empty;
    try node.put(alloc, "role", .{ .string = role });
    try node.put(alloc, "parts", .{ .array = parts });
    return .{ .object = node };
}

/// Construye el JSON de `POST .../cachedContents` a partir del prefijo OpenAI
/// `prepared[0..split_idx]` + `tools`.
pub fn buildCachedContentBody(
    alloc: std.mem.Allocator,
    endpoint: Endpoint,
    openai_tools: ?Value,
    prefix_messages: []const Value,
    ttl_s: u32,
) ![]const u8 {
    const sys_end = leadingSystemCount(prefix_messages);
    var root: ObjectMap = .empty;
    try root.put(alloc, "model", .{ .string = endpoint.model_resource });

    if (sys_end > 0) {
        var sys_parts = std.json.Array.init(alloc);
        for (prefix_messages[0..sys_end]) |smsg| {
            if (smsg != .object) continue;
            try appendContentParts(alloc, &sys_parts, smsg.object.get("content"));
        }
        if (sys_parts.items.len > 0) {
            try root.put(alloc, "systemInstruction", try geminiContentNode(alloc, "user", sys_parts));
        }
    }

    var contents = std.json.Array.init(alloc);
    var i: usize = sys_end;
    while (i < prefix_messages.len) {
        const msg = prefix_messages[i];
        const role = roleOf(msg);
        if (std.mem.eql(u8, role, "user") or isSystemRole(role)) {
            var parts = std.json.Array.init(alloc);
            if (msg == .object) try appendContentParts(alloc, &parts, msg.object.get("content"));
            if (parts.items.len == 0) try parts.append(try geminiTextPart(alloc, ""));
            try contents.append(try geminiContentNode(alloc, "user", parts));
            i += 1;
            continue;
        }
        if (std.mem.eql(u8, role, "assistant")) {
            var model_parts = std.json.Array.init(alloc);
            if (msg == .object) {
                if (msg.object.get("reasoning_content") orelse msg.object.get("reasoning")) |rc| {
                    if (rc == .string and rc.string.len > 0) {
                        var tpart: ObjectMap = .empty;
                        try tpart.put(alloc, "text", .{ .string = rc.string });
                        try tpart.put(alloc, "thought", .{ .bool = true });
                        try model_parts.append(.{ .object = tpart });
                    }
                }
                try appendContentParts(alloc, &model_parts, msg.object.get("content"));
            }

            if (hasToolCalls(msg)) {
                const calls = msg.object.get("tool_calls").?.array.items;
                const msg_sig = extractThoughtSignature(msg);
                var valid_calls: usize = 0;
                for (calls) |tc| {
                    if (tc != .object) continue;
                    const fn_v = tc.object.get("function") orelse continue;
                    if (fn_v != .object) continue;
                    const name_v = fn_v.object.get("name") orelse continue;
                    if (name_v != .string or name_v.string.len == 0) continue;

                    var fc_obj: ObjectMap = .empty;
                    try fc_obj.put(alloc, "name", name_v);
                    try fc_obj.put(alloc, "args", try parseArgsObject(alloc, fn_v.object.get("arguments")));

                    const sig = extractThoughtSignature(tc) orelse
                        (if (valid_calls == 0) msg_sig else null) orelse
                        bypass_thought_signature;
                    var part: ObjectMap = .empty;
                    try part.put(alloc, "functionCall", .{ .object = fc_obj });
                    try part.put(alloc, "thoughtSignature", .{ .string = sig });
                    try model_parts.append(.{ .object = part });
                    valid_calls += 1;
                }
                if (model_parts.items.len > 0) {
                    try contents.append(try geminiContentNode(alloc, "model", model_parts));
                }

                var j = i + 1;
                while (j < prefix_messages.len and std.mem.eql(u8, roleOf(prefix_messages[j]), "tool")) : (j += 1) {}

                var resp_parts = std.json.Array.init(alloc);
                for (calls) |tc| {
                    if (tc != .object) continue;
                    const fn_v = tc.object.get("function") orelse continue;
                    if (fn_v != .object) continue;
                    const name_v = fn_v.object.get("name") orelse continue;
                    if (name_v != .string or name_v.string.len == 0) continue;
                    const call_id = if (tc.object.get("id")) |id_v| (if (id_v == .string) id_v.string else "") else "";

                    var result_text: []const u8 = "";
                    for (prefix_messages[i + 1 .. j]) |tmsg| {
                        if (tmsg != .object) continue;
                        const tid = tmsg.object.get("tool_call_id") orelse continue;
                        if (tid == .string and std.mem.eql(u8, tid.string, call_id)) {
                            result_text = try toolMessageString(alloc, tmsg.object.get("content"));
                            break;
                        }
                    }
                    var inner_resp: ObjectMap = .empty;
                    try inner_resp.put(alloc, "result", .{ .string = result_text });
                    var fn_resp: ObjectMap = .empty;
                    try fn_resp.put(alloc, "name", name_v);
                    try fn_resp.put(alloc, "response", .{ .object = inner_resp });
                    var rpart: ObjectMap = .empty;
                    try rpart.put(alloc, "functionResponse", .{ .object = fn_resp });
                    try resp_parts.append(.{ .object = rpart });
                }
                if (resp_parts.items.len > 0) {
                    try contents.append(try geminiContentNode(alloc, "user", resp_parts));
                }
                i = j;
                continue;
            }

            if (model_parts.items.len == 0) try model_parts.append(try geminiTextPart(alloc, ""));
            if (extractThoughtSignature(msg)) |sig| {
                const last_idx = model_parts.items.len - 1;
                if (model_parts.items[last_idx] == .object) {
                    try model_parts.items[last_idx].object.put(alloc, "thoughtSignature", .{ .string = sig });
                }
            }
            try contents.append(try geminiContentNode(alloc, "model", model_parts));
            i += 1;
            continue;
        }
        i += 1;
    }

    try root.put(alloc, "contents", .{ .array = contents });
    if (try buildGeminiTools(alloc, openai_tools)) |gtools| {
        try root.put(alloc, "tools", gtools);
    }
    const ttl_str = try std.fmt.allocPrint(alloc, "{d}s", .{ttl_s});
    try root.put(alloc, "ttl", .{ .string = ttl_str });

    return template.tojson(alloc, .{ .object = root });
}

fn unsupportedKey(alloc: std.mem.Allocator, endpoint: Endpoint) ![]u8 {
    return std.fmt.allocPrint(alloc, "{s}\x00{s}", .{ endpoint.create_url, endpoint.model_resource });
}

fn isMarkedUnsupported(key: []const u8) bool {
    var threaded: std.Io.Threaded = .init_single_threaded;
    const io = threaded.io();
    registry_mutex.lockUncancelable(io);
    defer registry_mutex.unlock(io);
    for (unsupported_keys.items) |k| {
        if (std.mem.eql(u8, k, key)) return true;
    }
    return false;
}

fn markUnsupported(key: []const u8) void {
    const gpa = std.heap.smp_allocator;
    var threaded: std.Io.Threaded = .init_single_threaded;
    const io = threaded.io();
    registry_mutex.lockUncancelable(io);
    defer registry_mutex.unlock(io);
    for (unsupported_keys.items) |k| {
        if (std.mem.eql(u8, k, key)) return;
    }
    const owned = gpa.dupe(u8, key) catch return;
    unsupported_keys.append(gpa, owned) catch gpa.free(owned);
}

const ExistingSnapshot = struct {
    create_url: []const u8,
    resource_root: []const u8,
    model_resource: []const u8,
    cache_name: []const u8,
    split_idx: usize,
    prefix_tokens: usize,
    prefix_hash: [32]u8,
    ttl_s: u32,
    expires_at_s: i64,
};

fn snapshotForScope(alloc: std.mem.Allocator, scope_key: []const u8) !?ExistingSnapshot {
    var threaded: std.Io.Threaded = .init_single_threaded;
    const io = threaded.io();
    registry_mutex.lockUncancelable(io);
    defer registry_mutex.unlock(io);
    for (entries.items) |e| {
        if (!std.mem.eql(u8, e.scope_key, scope_key)) continue;
        return .{
            .create_url = try alloc.dupe(u8, e.create_url),
            .resource_root = try alloc.dupe(u8, e.resource_root),
            .model_resource = try alloc.dupe(u8, e.model_resource),
            .cache_name = try alloc.dupe(u8, e.cache_name),
            .split_idx = e.split_idx,
            .prefix_tokens = e.prefix_tokens,
            .prefix_hash = e.prefix_hash,
            .ttl_s = e.ttl_s,
            .expires_at_s = e.expires_at_s,
        };
    }
    return null;
}

fn storeEntryAndTakeSuperseded(
    alloc: std.mem.Allocator,
    scope_key: []const u8,
    endpoint: Endpoint,
    cache_name: []const u8,
    split_idx: usize,
    prefix_tokens: usize,
    prefix_hash: [32]u8,
    ttl_s: u32,
    expires_at_s: i64,
    cache_auth: []const Header,
    transport: HttpTransport,
) !?DeleteTask {
    const gpa = std.heap.smp_allocator;
    const auth_name = if (cache_auth.len > 0) cache_auth[0].name else "";
    const auth_val = if (cache_auth.len > 0) cache_auth[0].value else "";

    var fresh: StoredEntry = .{
        .scope_key = try gpa.dupe(u8, scope_key),
        .create_url = try gpa.dupe(u8, endpoint.create_url),
        .resource_root = try gpa.dupe(u8, endpoint.resource_root),
        .model_resource = try gpa.dupe(u8, endpoint.model_resource),
        .cache_name = try gpa.dupe(u8, cache_name),
        .split_idx = split_idx,
        .prefix_tokens = prefix_tokens,
        .prefix_hash = prefix_hash,
        .ttl_s = ttl_s,
        .expires_at_s = expires_at_s,
        .auth_name = try gpa.dupe(u8, auth_name),
        .auth_value = try gpa.dupe(u8, auth_val),
        .transport = transport,
    };
    errdefer fresh.deinit(gpa);

    var threaded: std.Io.Threaded = .init_single_threaded;
    const io = threaded.io();
    registry_mutex.lockUncancelable(io);
    defer registry_mutex.unlock(io);

    for (entries.items) |*slot| {
        if (!std.mem.eql(u8, slot.scope_key, scope_key)) continue;
        var delete_old: ?DeleteTask = null;
        if (!std.mem.eql(u8, slot.cache_name, cache_name)) {
            delete_old = DeleteTask.fromEntry(alloc, slot.*) catch null;
        }
        slot.deinit(gpa);
        slot.* = fresh;
        return delete_old;
    }
    try entries.append(gpa, fresh);
    return null;
}

fn updateEntryExpiration(scope_key: []const u8, cache_name: []const u8, expires_at_s: i64, cache_auth: []const Header) void {
    const gpa = std.heap.smp_allocator;
    var threaded: std.Io.Threaded = .init_single_threaded;
    const io = threaded.io();
    registry_mutex.lockUncancelable(io);
    defer registry_mutex.unlock(io);
    for (entries.items) |*slot| {
        if (!std.mem.eql(u8, slot.scope_key, scope_key)) continue;
        if (!std.mem.eql(u8, slot.cache_name, cache_name)) return;
        slot.expires_at_s = expires_at_s;
        if (cache_auth.len > 0 and !std.mem.eql(u8, slot.auth_value, cache_auth[0].value)) {
            if (gpa.dupe(u8, cache_auth[0].value)) |duped| {
                gpa.free(slot.auth_value);
                slot.auth_value = duped;
            } else |_| {}
        }
        return;
    }
}

fn takeEntryIfMatching(alloc: std.mem.Allocator, scope_key: []const u8, maybe_cache_name: ?[]const u8) ?DeleteTask {
    const gpa = std.heap.smp_allocator;
    var threaded: std.Io.Threaded = .init_single_threaded;
    const io = threaded.io();
    registry_mutex.lockUncancelable(io);
    defer registry_mutex.unlock(io);
    for (entries.items, 0..) |*slot, idx| {
        if (!std.mem.eql(u8, slot.scope_key, scope_key)) continue;
        if (maybe_cache_name) |expected| {
            if (!std.mem.eql(u8, slot.cache_name, expected)) return null;
        }
        const task = DeleteTask.fromEntry(alloc, slot.*) catch null;
        slot.deinit(gpa);
        _ = entries.swapRemove(idx);
        return task;
    }
    return null;
}

/// Obtiene o crea un `CachedContent` explícito para el prefijo de `prepared`.
/// Devuelve `null` si el prefijo es chico, la petición es de un solo uso
/// (`cache_control.isMarkersOff`), no hay frontera válida o el servidor no lo
/// soporta: en todos esos casos el llamador manda el request completo normal.
pub fn acquireForQuery(
    alloc: std.mem.Allocator,
    prompt_cache_key: []const u8,
    endpoint: Endpoint,
    openai_tools: ?Value,
    prepared: []const Value,
    cache_auth: []const Header,
    transport: HttpTransport,
    cancel: ?*const std.atomic.Value(bool),
    env: *const EnvMap,
) !?Lease {
    if (cache_control.isMarkersOff()) return null;
    const reuse_only = cache_control.isSummaryReuseOnly();
    const unsup_key = try unsupportedKey(alloc, endpoint);
    if (isMarkedUnsupported(unsup_key)) return null;

    const scope_key = scopeKeyFor(prompt_cache_key);
    const now = nowSeconds();
    const ttl_s = resolveTtlSeconds(env);
    const min_tokens = resolveMinTokens(env);
    const step_tokens = resolveStepTokens(env);
    const sys_end = leadingSystemCount(prepared);
    const latest_split = findLatestValidSplit(prepared);

    if (try snapshotForScope(alloc, scope_key)) |existing| {
        const same_target = std.mem.eql(u8, existing.create_url, endpoint.create_url) and
            std.mem.eql(u8, existing.model_resource, endpoint.model_resource);
        const alive = now + expiry_safety_margin_s < existing.expires_at_s;

        if (same_target and alive and existing.split_idx < prepared.len and
            isValidSplitBoundary(prepared, sys_end, existing.split_idx))
        {
            const check_hash = try computePrefixHash(alloc, endpoint, openai_tools, prepared[0..existing.split_idx]);
            if (std.mem.eql(u8, &check_hash, &existing.prefix_hash)) {
                // El prefijo cacheado sigue intacto: decidimos si reusarlo tal
                // cual o adelantar el punto de corte un escalón completo. En
                // `reuse_only` (resumen de compactación) jamás se crea uno nuevo.
                const can_advance = if (reuse_only) false else if (latest_split) |k| blk: {
                    if (k <= existing.split_idx) break :blk false;
                    const delta = estimateSliceTokens(prepared[existing.split_idx..k], null);
                    break :blk delta >= step_tokens;
                } else false;

                if (!can_advance) {
                    var new_exp = existing.expires_at_s;
                    const remaining = existing.expires_at_s - now;
                    // Renovar el TTL cuando queda menos de 2/3 de su ventana:
                    // mantiene viva una sesión abierta sin un PATCH por paso.
                    if (remaining < @divTrunc(@as(i64, ttl_s) * 2, 3)) {
                        if (refreshCacheTtl(alloc, endpoint.resource_root, existing.cache_name, ttl_s, cache_auth, transport, cancel)) {
                            new_exp = nowSeconds() + @as(i64, ttl_s);
                            updateEntryExpiration(scope_key, existing.cache_name, new_exp, cache_auth);
                        }
                    }
                    return .{
                        .cache_name = existing.cache_name,
                        .split_idx = existing.split_idx,
                        .ttl_s = ttl_s,
                        .expires_at_s = new_exp,
                    };
                }
                // `can_advance == true`: intentamos crear el nuevo punto; si
                // falla por un error transitorio, seguimos usando `existing`.
                const k = latest_split.?;
                if (try createAndStore(alloc, scope_key, endpoint, unsup_key, openai_tools, prepared[0..k], k, ttl_s, cache_auth, transport, cancel)) |advanced| {
                    return advanced;
                }
                return .{
                    .cache_name = existing.cache_name,
                    .split_idx = existing.split_idx,
                    .ttl_s = existing.ttl_s,
                    .expires_at_s = existing.expires_at_s,
                };
            }
        }

        if (reuse_only) return null;

        // El prefijo cambió (compactación, cambio de modelo) o venció:
        // borrar el recurso viejo antes de crear otro.
        if (takeEntryIfMatching(alloc, scope_key, existing.cache_name)) |del_task| {
            if (alive) del_task.execute(alloc);
        }
    }

    if (reuse_only) return null;

    const k = latest_split orelse return null;
    const prefix_tokens = estimateSliceTokens(prepared[0..k], openai_tools);
    if (prefix_tokens < min_tokens) return null;

    return createAndStore(alloc, scope_key, endpoint, unsup_key, openai_tools, prepared[0..k], k, ttl_s, cache_auth, transport, cancel);
}

fn refreshCacheTtl(
    alloc: std.mem.Allocator,
    resource_root: []const u8,
    cache_name: []const u8,
    ttl_s: u32,
    cache_auth: []const Header,
    transport: HttpTransport,
    cancel: ?*const std.atomic.Value(bool),
) bool {
    const url = resourceUrl(alloc, resource_root, cache_name, "updateMask=ttl") catch return false;
    const body = std.fmt.allocPrint(alloc, "{{\"ttl\": \"{d}s\"}}", .{ttl_s}) catch return false;
    const resp = transport.call(transport.ctx, alloc, .PATCH, url, cache_auth, body, cancel, cache_op_timeout_s) catch return false;
    return resp.status == 200;
}

fn isPermanentUnsupportedResponse(status: u16, body: []const u8) bool {
    if (status == 404 or status == 405 or status == 501) return true;
    if (status != 400) return false;
    // Un 400 por tamaño insuficiente ("CachedContent is too small" /
    // "min_total_token_count") es temporal: al crecer la conversación sí entra.
    const transient_needles = [_][]const u8{
        "too small",
        "min_total_token_count",
        "minimum token",
        "fewer than",
    };
    for (transient_needles) |needle| {
        if (containsIgnoreCaseAscii(body, needle)) return false;
    }
    return true;
}

fn containsIgnoreCaseAscii(haystack: []const u8, needle: []const u8) bool {
    if (haystack.len < needle.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

fn createAndStore(
    alloc: std.mem.Allocator,
    scope_key: []const u8,
    endpoint: Endpoint,
    unsup_key: []const u8,
    openai_tools: ?Value,
    prefix_messages: []const Value,
    split_idx: usize,
    ttl_s: u32,
    cache_auth: []const Header,
    transport: HttpTransport,
    cancel: ?*const std.atomic.Value(bool),
) !?Lease {
    const payload = try buildCachedContentBody(alloc, endpoint, openai_tools, prefix_messages, ttl_s);
    const resp = transport.call(transport.ctx, alloc, .POST, endpoint.create_url, cache_auth, payload, cancel, cache_op_timeout_s) catch |err| {
        if (err == error.Aborted or err == error.OutOfMemory) return err;
        return null;
    };
    if (resp.status != 200) {
        if (isPermanentUnsupportedResponse(resp.status, resp.body)) {
            markUnsupported(unsup_key);
        }
        return null;
    }
    const parsed = std.json.parseFromSliceLeaky(Value, alloc, resp.body, .{}) catch return null;
    if (parsed != .object) return null;
    const name_v = parsed.object.get("name") orelse return null;
    if (name_v != .string or name_v.string.len == 0) return null;

    const prefix_hash = try computePrefixHash(alloc, endpoint, openai_tools, prefix_messages);
    const prefix_tokens = estimateSliceTokens(prefix_messages, openai_tools);
    const expires_at_s = nowSeconds() + @as(i64, ttl_s);
    const superseded = try storeEntryAndTakeSuperseded(
        alloc,
        scope_key,
        endpoint,
        name_v.string,
        split_idx,
        prefix_tokens,
        prefix_hash,
        ttl_s,
        expires_at_s,
        cache_auth,
        transport,
    );
    if (superseded) |del_task| del_task.execute(alloc);

    return .{
        .cache_name = try alloc.dupe(u8, name_v.string),
        .split_idx = split_idx,
        .ttl_s = ttl_s,
        .expires_at_s = expires_at_s,
    };
}

/// Invalida y borra en el servidor el `CachedContent` indicado (p. ej. tras un
/// 400/404 en `/chat/completions` o en `/clear` / salida de la TUI).
pub fn invalidateScope(
    alloc: std.mem.Allocator,
    prompt_cache_key: []const u8,
    maybe_cache_name: ?[]const u8,
    send_delete: bool,
    override_transport: ?HttpTransport,
) void {
    var scratch = std.heap.ArenaAllocator.init(alloc);
    defer scratch.deinit();
    const a = scratch.allocator();
    const scope_key = scopeKeyFor(prompt_cache_key);
    if (takeEntryIfMatching(a, scope_key, maybe_cache_name)) |del_task_in| {
        if (send_delete) {
            var del_task = del_task_in;
            if (override_transport) |ot| del_task.transport = ot;
            del_task.execute(a);
        }
    }
}

/// TTL vigente (en segundos restantes o configurados) si la sesión tiene un
/// `CachedContent` explícito vivo; `null` si sólo opera el cache implícito.
pub fn activeExpirySecondsForScope(prompt_cache_key: []const u8) ?f64 {
    const scope_key = scopeKeyFor(prompt_cache_key);
    const now = nowSeconds();
    var threaded: std.Io.Threaded = .init_single_threaded;
    const io = threaded.io();
    registry_mutex.lockUncancelable(io);
    defer registry_mutex.unlock(io);
    for (entries.items) |e| {
        if (!std.mem.eql(u8, e.scope_key, scope_key)) continue;
        if (now + expiry_safety_margin_s >= e.expires_at_s) return null;
        return @floatFromInt(e.ttl_s);
    }
    return null;
}

/// Índice `split_idx` del `CachedContent` activo de la sesión, si sigue vivo.
pub fn activeSplitIndexForScope(prompt_cache_key: []const u8) ?usize {
    const scope_key = scopeKeyFor(prompt_cache_key);
    const now = nowSeconds();
    var threaded: std.Io.Threaded = .init_single_threaded;
    const io = threaded.io();
    registry_mutex.lockUncancelable(io);
    defer registry_mutex.unlock(io);
    for (entries.items) |e| {
        if (!std.mem.eql(u8, e.scope_key, scope_key)) continue;
        if (now + expiry_safety_margin_s >= e.expires_at_s) return null;
        return e.split_idx;
    }
    return null;
}

/// Limpia toda la tabla en memoria sin red (aislamiento entre tests).
pub fn resetForTests() void {
    const gpa = std.heap.smp_allocator;
    var threaded: std.Io.Threaded = .init_single_threaded;
    const io = threaded.io();
    registry_mutex.lockUncancelable(io);
    defer registry_mutex.unlock(io);
    for (entries.items) |*e| e.deinit(gpa);
    entries.clearRetainingCapacity();
    for (unsupported_keys.items) |k| gpa.free(k);
    unsupported_keys.clearRetainingCapacity();
}

// ---------- tests ----------

test "resolveEndpoint traduce bases de Vertex y Gemini API a cachedContents" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = EnvMap.init(a);

    const vtx = (try resolveEndpoint(
        a,
        true,
        "vertex/gemini-4-neon",
        "google/gemini-4-neon",
        "https://aiplatform.googleapis.com/v1/projects/p1/locations/global/endpoints/openapi",
        &env,
    )).?;
    try std.testing.expectEqual(EndpointKind.vertex, vtx.kind);
    try std.testing.expectEqualStrings("https://aiplatform.googleapis.com/v1/projects/p1/locations/global/cachedContents", vtx.create_url);
    try std.testing.expectEqualStrings("https://aiplatform.googleapis.com/v1", vtx.resource_root);
    try std.testing.expectEqualStrings("projects/p1/locations/global/publishers/google/models/gemini-4-neon", vtx.model_resource);

    const gem = (try resolveEndpoint(
        a,
        false,
        "gemini/gemini-3-flash",
        "gemini-3-flash",
        "https://generativelanguage.googleapis.com/v1beta/openai",
        &env,
    )).?;
    try std.testing.expectEqual(EndpointKind.gemini_api, gem.kind);
    try std.testing.expectEqualStrings("https://generativelanguage.googleapis.com/v1beta/cachedContents", gem.create_url);
    try std.testing.expectEqualStrings("https://generativelanguage.googleapis.com/v1beta", gem.resource_root);
    try std.testing.expectEqualStrings("models/gemini-3-flash", gem.model_resource);

    // Otras rutas (cliproxy / zai) devuelven null.
    try std.testing.expect((try resolveEndpoint(a, false, "gemini-4-hydrogen", "gemini-4-hydrogen", "http://127.0.0.1:8317/v1", &env)) == null);
}

test "buildCachedContentBody conserva systemInstruction, tools, thoughtSignature y functionResponse" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const msgs = try std.json.parseFromSliceLeaky(Value, a,
        \\[
        \\  {"role":"system","content":"You are Thrifty."},
        \\  {"role":"user","content":"inspect repo"},
        \\  {"role":"assistant","content":null,"tool_calls":[{"id":"c1","type":"function","extra_content":{"google":{"thought_signature":"sig-abc"}},"function":{"name":"bash","arguments":"{\"command\":\"ls\"}"}}]},
        \\  {"role":"tool","tool_call_id":"c1","content":"src\nbuild.zig"},
        \\  {"role":"assistant","content":"Done.","thought_signature":"sig-final"}
        \\]
    , .{});
    const tools = try std.json.parseFromSliceLeaky(Value, a,
        \\[{"type":"function","function":{"name":"bash","description":"Run cmd","parameters":{"type":"object","additionalProperties":false,"properties":{"command":{"type":"string"}}}}}]
    , .{});
    const ep: Endpoint = .{
        .kind = .vertex,
        .create_url = "https://aiplatform.googleapis.com/v1/projects/p/locations/global/cachedContents",
        .resource_root = "https://aiplatform.googleapis.com/v1",
        .model_resource = "projects/p/locations/global/publishers/google/models/gemini-4-neon",
    };

    const raw = try buildCachedContentBody(a, ep, tools, msgs.array.items, 1800);
    const parsed = try std.json.parseFromSliceLeaky(Value, a, raw, .{});
    try std.testing.expectEqualStrings("1800s", parsed.object.get("ttl").?.string);
    try std.testing.expectEqualStrings("You are Thrifty.", parsed.object.get("systemInstruction").?.object.get("parts").?.array.items[0].object.get("text").?.string);

    const contents = parsed.object.get("contents").?.array.items;
    try std.testing.expectEqual(@as(usize, 4), contents.len);
    const fc_part = contents[1].object.get("parts").?.array.items[0].object;
    try std.testing.expectEqualStrings("sig-abc", fc_part.get("thoughtSignature").?.string);
    try std.testing.expectEqualStrings("ls", fc_part.get("functionCall").?.object.get("args").?.object.get("command").?.string);

    const fr_part = contents[2].object.get("parts").?.array.items[0].object;
    try std.testing.expectEqualStrings("src\nbuild.zig", fr_part.get("functionResponse").?.object.get("response").?.object.get("result").?.string);

    const final_part = contents[3].object.get("parts").?.array.items[0].object;
    try std.testing.expectEqualStrings("sig-final", final_part.get("thoughtSignature").?.string);

    const fn_decl = parsed.object.get("tools").?.array.items[0].object.get("functionDeclarations").?.array.items[0].object;
    try std.testing.expect(!fn_decl.get("parametersJsonSchema").?.object.get("additionalProperties").?.bool);
}
