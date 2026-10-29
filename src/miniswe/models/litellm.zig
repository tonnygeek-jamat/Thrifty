//! Motor tipo litellm: protocolo OpenAI chat-completions con Transport
//! inyectable, tabla de costos, reintentos y parseo de acciones.
const std = @import("std");
const Value = std.json.Value;
const EnvMap = std.process.Environ.Map;
const template = @import("../template.zig");
const fsutil = @import("../fsutil.zig");
const serialize_mod = @import("../serialize.zig");
const exceptions = @import("../exceptions.zig");
const actions_toolcall = @import("actions_toolcall.zig");
const actions_text = @import("actions_text.zig");
const anthropic_utils = @import("anthropic_utils.zig");
const cache_control = @import("cache_control.zig");
const model_registry = @import("model_registry.zig");
const usage_tokens = @import("usage_tokens.zig");
const retry_mod = @import("retry.zig");
const models_mod = @import("../models.zig");

pub const DEFAULT_FORMAT_ERROR_TEMPLATE = "{{ error }}";
pub const DEFAULT_OBSERVATION_TEMPLATE = "{% if output.exception_info %}<exception>{{output.exception_info}}</exception>\n{% endif %}<returncode>{{output.returncode}}</returncode>\n<output>\n{{output.output}}</output>";

// ---------- transporte ----------

pub const Header = struct { name: []const u8, value: []const u8 };

pub const Request = struct {
    url: []const u8,
    headers: []const Header = &.{},
    body: []const u8,
    /// Abort del usuario (InterruptBuffer.abort): el transporte real corta
    /// el request en vuelo y runTransport no reintenta.
    cancel: ?*const std.atomic.Value(bool) = null,
};

pub const Response = struct {
    status: u16,
    body: []const u8,
};

pub const Transport = struct {
    ctx: *anyopaque,
    call: *const fn (ctx: *anyopaque, alloc: std.mem.Allocator, req: Request) anyerror!Response,
};

var default_ctx: u8 = 0;

/// Transporte real: HTTP(S) via std.http.Client (TLS con CAs del sistema).
fn realCall(_: *anyopaque, alloc: std.mem.Allocator, req: Request) anyerror!Response {
    const httpclient = @import("../httpclient.zig");
    const extra = try alloc.alloc(httpclient.Header, req.headers.len);
    for (req.headers, 0..) |h, i| extra[i] = .{ .name = h.name, .value = h.value };
    const res = try httpclient.post(alloc, req.url, req.body, .{ .headers = extra, .cancel = req.cancel });
    return .{ .status = res.status, .body = res.body };
}

pub fn defaultTransport() Transport {
    return .{ .ctx = &default_ctx, .call = realCall };
}

pub const SleepFn = *const fn (ctx: ?*anyopaque, seconds: f64) void;

fn realSleep(ctx: ?*anyopaque, seconds: f64) void {
    _ = ctx;
    const alloc = std.heap.page_allocator;
    var threaded = std.Io.Threaded.init(alloc, .{});
    const io = threaded.io();
    const ns: u64 = @intFromFloat(seconds * @as(f64, std.time.ns_per_s));
    std.Io.sleep(io, std.Io.Duration.fromNanoseconds(@intCast(ns)), .awake) catch {};
}

pub const Runtime = struct {
    transport: Transport,
    sleep_fn: SleepFn = realSleep,
    sleep_ctx: ?*anyopaque = null,

    /// Espera de backoff que el abort interrumpe: con el sleep real se
    /// duerme en rebanadas de 100 ms mirando la bandera (un backoff de un
    /// minuto ya no retiene el Esc). Los sleeps inyectados (tests) se
    /// respetan tal cual.
    pub fn waitRetry(self: *const Runtime, seconds: f64, cancel: ?*const std.atomic.Value(bool)) void {
        const flag = cancel orelse return self.sleep_fn(self.sleep_ctx, seconds);
        if (self.sleep_fn != realSleep) return self.sleep_fn(self.sleep_ctx, seconds);
        var left = seconds;
        while (left > 0 and !flag.load(.acquire)) {
            const step = @min(left, 0.1);
            self.sleep_fn(self.sleep_ctx, step);
            left -= step;
        }
    }
};

pub fn defaultRuntime() Runtime {
    return .{ .transport = defaultTransport() };
}

// ---------- errores ----------

pub const ApiError = enum {
    unsupported_params_error,
    authentication_error,
    permission_denied_error,
    not_found_error,
    timeout_error,
    context_window_exceeded_error,
    rate_limit_error,
    internal_server_error,
    api_connection_error,
};

pub fn classifyHttpError(status: u16) ApiError {
    switch (status) {
        401 => return .authentication_error,
        402, 403, 426 => return .permission_denied_error,
        404, 410 => return .not_found_error,
        408 => return .timeout_error,
        413 => return .context_window_exceeded_error,
        429 => return .rate_limit_error,
        else => {},
    }
    if (status >= 300 and status < 500) return .unsupported_params_error;
    return .internal_server_error;
}

pub fn isZaiQuotaExhausted(body: []const u8) bool {
    if (std.mem.indexOf(u8, body, "insufficient_quota") != null) return true;
    const keys = [_][]const u8{ "\"code\"", "\"type\"" };
    for (keys) |key| {
        var at: usize = 0;
        while (std.mem.indexOfPos(u8, body, at, key)) |found| {
            var i = found + key.len;
            while (i < body.len and (body[i] == ' ' or body[i] == '\t' or body[i] == ':')) : (i += 1) {}
            if (i < body.len and (body[i] == '-' or std.ascii.isDigit(body[i]))) {
                const start = i;
                if (body[i] == '-') i += 1;
                while (i < body.len and std.ascii.isDigit(body[i])) : (i += 1) {}
                const code = body[start..i];
                if (std.mem.eql(u8, code, "1113") or std.mem.eql(u8, code, "1308") or
                    std.mem.eql(u8, code, "1309") or std.mem.eql(u8, code, "1310")) return true;
            } else if (i < body.len and body[i] == '"') {
                i += 1;
                const start = i;
                while (i < body.len and body[i] != '"') : (i += 1) {}
                const code = body[start..@min(i, body.len)];
                if (std.mem.eql(u8, code, "1113") or std.mem.eql(u8, code, "1308") or
                    std.mem.eql(u8, code, "1309") or std.mem.eql(u8, code, "1310")) return true;
            }
            at = found + key.len;
        }
    }
    return false;
}

pub fn isAbortError(e: ApiError) bool {
    return switch (e) {
        .unsupported_params_error, .not_found_error, .permission_denied_error, .context_window_exceeded_error, .authentication_error => true,
        else => false,
    };
}

fn indexOfIgnoreCase(haystack: []const u8, needle: []const u8) ?usize {
    if (needle.len == 0 or haystack.len < needle.len) return null;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        var matched = true;
        for (needle, 0..) |ch, j| {
            if (std.ascii.toLower(haystack[i + j]) != std.ascii.toLower(ch)) {
                matched = false;
                break;
            }
        }
        if (matched) return i;
    }
    return null;
}

/// ¿El cuerpo del error habla del TAMAÑO DEL CONTEXTO? Casi ningún proveedor
/// usa 413: OpenAI y los compatibles devuelven 400 con
/// `context_length_exceeded`, Anthropic `prompt is too long`, GLM
/// `maximum context length`. Reconocerlo permite compactar y reintentar en vez
/// de abortar el turno con un error opaco.
pub fn bodyMentionsContextOverflow(body: []const u8) bool {
    const needles = [_][]const u8{
        "context_length_exceeded",
        "maximum context length",
        "prompt is too long",
        "prompt too long",
        "input is too long",
        "context_window_exceeded",
        "max_model_len",
        "context_overflow",
        "1261",
    };
    for (needles) |needle| {
        if (indexOfIgnoreCase(body, needle) != null) return true;
    }
    return false;
}

test "overflow: reconoce el cuerpo de un 400 por tamaño de contexto" {
    try std.testing.expect(bodyMentionsContextOverflow("{\"error\":{\"code\":\"context_length_exceeded\"}}"));
    try std.testing.expect(bodyMentionsContextOverflow("This model's maximum context length is 131072 tokens"));
    try std.testing.expect(bodyMentionsContextOverflow("prompt is too long: 210000 tokens > 200000 maximum"));
    try std.testing.expect(bodyMentionsContextOverflow("Maximum Context Length Exceeded"));
    try std.testing.expect(bodyMentionsContextOverflow("{\"error\":{\"code\":1261,\"message\":\"Prompt is too long\"}}"));
    try std.testing.expect(!bodyMentionsContextOverflow("{\"error\":{\"message\":\"invalid api key\"}}"));
    try std.testing.expect(!bodyMentionsContextOverflow("{\"error\":{\"message\":\"max_tokens exceeds the maximum allowed completion tokens\"}}"));
    try std.testing.expect(!bodyMentionsContextOverflow(""));
}

pub fn apiErrorToZig(e: ApiError) anyerror {
    return switch (e) {
        .unsupported_params_error => error.UnsupportedParamsError,
        .authentication_error => error.AuthenticationError,
        .permission_denied_error => error.PermissionDeniedError,
        .not_found_error => error.NotFoundError,
        .timeout_error => error.TimeoutError,
        .context_window_exceeded_error => error.ContextWindowExceededError,
        .rate_limit_error => error.RateLimitError,
        .internal_server_error => error.InternalServerError,
        .api_connection_error => error.ApiConnectionError,
    };
}

// ---------- urls / headers ----------

/// Nombre de modelo sin el prefijo de provider CONOCIDO ("zai/glm-5.3" ->
/// "glm-5.3"); los nombres con slash que no son un provider reconocido se
/// devuelven tal cual (p.ej. "del/env/model").
/// Params que litellm consume a nivel de cliente (upstream no los reenvia a la API).
fn isLitellmInternalParam(name: []const u8) bool {
    const internal = [_][]const u8{ "drop_params", "api_base", "api_key", "base_url", "custom_llm_provider", "num_retries", "max_retries", "timeout" };
    for (internal) |p| {
        if (std.mem.eql(u8, name, p)) return true;
    }
    return false;
}

pub fn apiModelName(model_name: []const u8) []const u8 {
    const known = [_][]const u8{ "zai/", "anthropic/", "openrouter/", "openai/", "openai-", "azure/", "gemini/", "google/", "mistral/", "groq/", "deepseek/", "moonshotai/", "xai/", "portkey/", "requesty/" };
    for (known) |prefix| {
        if (std.mem.startsWith(u8, model_name, prefix)) {
            return model_name[prefix.len..];
        }
    }
    return model_name;
}

/// Persiste el split de tokens del turno en `msg.extra` (CONTRATO_CACHE_TOKENS):
/// `prompt_tokens` es la entrada TOTAL (incluye lo servido por cache),
/// `cached_tokens` lo que sirvió el cache y `cache_miss_tokens` el miss que el
/// proveedor declaró (piso del residual, regla de Maka). Sin estos campos el
/// badge del footer no puede separar las bandas y publica `cached 0 0%`.
fn putUsageTokens(alloc: std.mem.Allocator, extra: *std.json.ObjectMap, usage: ?Value) !void {
    const u = usage orelse return;
    if (u == .null) return;
    const t = usage_tokens.normalize(u);
    if (t.prompt == 0 and t.completion == 0 and t.cached == 0) return;
    try extra.put(alloc, "prompt_tokens", .{ .integer = std.math.cast(i64, t.prompt) orelse std.math.maxInt(i64) });
    try extra.put(alloc, "completion_tokens", .{ .integer = std.math.cast(i64, t.completion) orelse std.math.maxInt(i64) });
    try extra.put(alloc, "cached_tokens", .{ .integer = std.math.cast(i64, t.cached) orelse std.math.maxInt(i64) });
    try extra.put(alloc, "cache_miss_tokens", .{ .integer = std.math.cast(i64, t.cache_miss) orelse std.math.maxInt(i64) });
    try extra.put(alloc, "cache_write_tokens", .{ .integer = std.math.cast(i64, t.cache_write) orelse std.math.maxInt(i64) });
}

pub fn providerBaseUrl(model_name: []const u8, env: *EnvMap) []const u8 {
    // Catálogo portado de Maka: la ruta manda sobre la heurística de prefijos.
    if (model_registry.find(model_name)) |entry| {
        switch (entry.route) {
            .cliproxy => return env.get("CLIPROXY_API_BASE") orelse model_registry.cliproxy_default_base,
            .zai => return env.get("ZAI_API_BASE") orelse model_registry.zai_default_base,
            .kimi => return env.get("KIMI_API_BASE") orelse model_registry.kimi_default_base,
        }
    }
    if (std.mem.startsWith(u8, model_name, "zai/")) {
        if (env.get("ZAI_API_BASE")) |base| return base;
        return "https://open.bigmodel.cn/api/coding/paas/v4";
    }
    if (std.mem.startsWith(u8, model_name, "anthropic")) {
        return "https://api.anthropic.com/v1";
    }
    if (std.mem.startsWith(u8, model_name, "openrouter")) {
        if (env.get("OPENROUTER_API_BASE")) |base| return base;
        return "https://openrouter.ai/api/v1";
    }
    if (std.mem.startsWith(u8, model_name, "gemini/") or std.mem.startsWith(u8, model_name, "google/")) {
        if (env.get("GEMINI_API_BASE")) |base| return base;
        return "https://generativelanguage.googleapis.com/v1beta/openai";
    }
    if (std.mem.startsWith(u8, model_name, "deepseek/")) {
        if (env.get("DEEPSEEK_API_BASE")) |base| return base;
        return "https://api.deepseek.com/v1";
    }
    if (std.mem.startsWith(u8, model_name, "groq/")) {
        if (env.get("GROQ_API_BASE")) |base| return base;
        return "https://api.groq.com/openai/v1";
    }
    if (std.mem.startsWith(u8, model_name, "mistral/")) {
        if (env.get("MISTRAL_API_BASE")) |base| return base;
        return "https://api.mistral.ai/v1";
    }
    if (env.get("OPENAI_API_BASE")) |base| {
        return base;
    }
    return "https://api.openai.com/v1";
}

pub fn chatCompletionsUrl(alloc: std.mem.Allocator, base: []const u8) ![]const u8 {
    const trimmed = std.mem.trimEnd(u8, base, "/");
    if (std.mem.endsWith(u8, trimmed, "/chat/completions")) {
        return alloc.dupe(u8, trimmed);
    }
    return std.fmt.allocPrint(alloc, "{s}/chat/completions", .{trimmed});
}

pub fn authHeaders(alloc: std.mem.Allocator, model_name: []const u8, env: *EnvMap) ![]const Header {
    var out: std.ArrayList(Header) = .empty;
    // Rutas portadas de Maka: cliproxy es local y no pide api-key; zai y kimi
    // usan su clave propia.
    if (model_registry.find(model_name)) |entry| {
        switch (entry.route) {
            .cliproxy => return out.items,
            .zai => {
                if (env.get("GLM_API_KEY")) |key| {
                    const val = try std.fmt.allocPrint(alloc, "Bearer {s}", .{key});
                    try out.append(alloc, .{ .name = "authorization", .value = val });
                }
                return out.items;
            },
            .kimi => {
                const key = env.get("KIMI_API_KEY") orelse env.get("MOONSHOT_API_KEY");
                if (key) |k| {
                    const val = try std.fmt.allocPrint(alloc, "Bearer {s}", .{k});
                    try out.append(alloc, .{ .name = "authorization", .value = val });
                }
                return out.items;
            },
        }
    }
    if (std.mem.startsWith(u8, model_name, "zai/")) {
        if (env.get("GLM_API_KEY")) |key| {
            const val = try std.fmt.allocPrint(alloc, "Bearer {s}", .{key});
            try out.append(alloc, .{ .name = "authorization", .value = val });
        }
        return out.items;
    }
    if (std.mem.startsWith(u8, model_name, "anthropic")) {
        if (env.get("ANTHROPIC_API_KEY")) |key| {
            try out.append(alloc, .{ .name = "x-api-key", .value = key });
        }
        try out.append(alloc, .{ .name = "anthropic-version", .value = "2023-06-01" });
        return out.items;
    }
    if (std.mem.startsWith(u8, model_name, "openrouter")) {
        if (env.get("OPENROUTER_API_KEY")) |key| {
            const val = try std.fmt.allocPrint(alloc, "Bearer {s}", .{key});
            try out.append(alloc, .{ .name = "authorization", .value = val });
        }
        return out.items;
    }
    if (std.mem.startsWith(u8, model_name, "gemini/") or std.mem.startsWith(u8, model_name, "google/")) {
        if (env.get("GEMINI_API_KEY")) |key| {
            const val = try std.fmt.allocPrint(alloc, "Bearer {s}", .{key});
            try out.append(alloc, .{ .name = "authorization", .value = val });
        }
        return out.items;
    }
    if (std.mem.startsWith(u8, model_name, "deepseek/")) {
        if (env.get("DEEPSEEK_API_KEY")) |key| {
            const val = try std.fmt.allocPrint(alloc, "Bearer {s}", .{key});
            try out.append(alloc, .{ .name = "authorization", .value = val });
        }
        return out.items;
    }
    if (std.mem.startsWith(u8, model_name, "groq/")) {
        if (env.get("GROQ_API_KEY")) |key| {
            const val = try std.fmt.allocPrint(alloc, "Bearer {s}", .{key});
            try out.append(alloc, .{ .name = "authorization", .value = val });
        }
        return out.items;
    }
    if (std.mem.startsWith(u8, model_name, "mistral/")) {
        if (env.get("MISTRAL_API_KEY")) |key| {
            const val = try std.fmt.allocPrint(alloc, "Bearer {s}", .{key});
            try out.append(alloc, .{ .name = "authorization", .value = val });
        }
        return out.items;
    }
    if (env.get("OPENAI_API_KEY")) |key| {
        const val = try std.fmt.allocPrint(alloc, "Bearer {s}", .{key});
        try out.append(alloc, .{ .name = "authorization", .value = val });
    }
    return out.items;
}

// ---------- tabla de costos ----------

pub const CostEntry = struct {
    input_cost_per_token: f64,
    output_cost_per_token: f64,
};

const CostRow = struct { name: []const u8, entry: CostEntry };

var cost_table: std.ArrayList(CostRow) = .empty;

pub fn registerCosts(alloc: std.mem.Allocator, src: []const u8) !void {
    const gpa = std.heap.page_allocator;
    const parsed = try std.json.parseFromSliceLeaky(Value, alloc, src, .{});
    if (parsed != .array) return error.InvalidRegistry;
    for (parsed.array.items) |item| {
        if (item != .object) continue;
        const name = item.object.get("model_name") orelse continue;
        if (name != .string) continue;
        const in_tok = item.object.get("input_cost_per_token") orelse continue;
        const out_tok = item.object.get("output_cost_per_token") orelse continue;
        try cost_table.append(gpa, .{
            .name = try gpa.dupe(u8, name.string),
            .entry = .{
                .input_cost_per_token = num(in_tok),
                .output_cost_per_token = num(out_tok),
            },
        });
    }
}

fn num(v: Value) f64 {
    return switch (v) {
        .float => |f| f,
        .integer => |i| @floatFromInt(i),
        else => 0,
    };
}

pub fn registeredCostFor(name: []const u8) ?CostEntry {
    for (cost_table.items) |row| {
        if (std.mem.eql(u8, row.name, name)) return row.entry;
    }
    return null;
}

pub fn clearRegisteredCostsForTests() void {
    const gpa = std.heap.page_allocator;
    for (cost_table.items) |row| gpa.free(row.name);
    cost_table.clearRetainingCapacity();
}

pub fn loadRegistryFile(alloc: std.mem.Allocator, path: []const u8) !void {
    const src = try fsutil.readFileAlloc(alloc, path);
    try registerCosts(alloc, src);
}

// ---------- helpers ----------

pub fn strOf(v: ?Value) []const u8 {
    if (v) |x| {
        if (x == .string) return x.string;
    }
    return "";
}

pub fn floatOf(v: ?Value) ?f64 {
    if (v) |x| {
        return switch (x) {
            .float => |f| f,
            .integer => |i| @floatFromInt(i),
            else => null,
        };
    }
    return null;
}

pub fn intOf(v: ?Value) ?i64 {
    if (v) |x| {
        return switch (x) {
            .integer => |i| i,
            .float => |f| blk: {
                if (std.math.isNan(f) or std.math.isInf(f)) break :blk null;
                if (f > @as(f64, @floatFromInt(std.math.maxInt(i64)))) break :blk std.math.maxInt(i64);
                if (f < @as(f64, @floatFromInt(std.math.minInt(i64)))) break :blk std.math.minInt(i64);
                break :blk @intFromFloat(f);
            },
            else => null,
        };
    }
    return null;
}

fn errNameToError(name: []const u8) anyerror {
    if (std.mem.eql(u8, name, "FormatError")) return error.FormatError;
    if (std.mem.eql(u8, name, "Submitted")) return error.Submitted;
    if (std.mem.eql(u8, name, "LimitsExceeded")) return error.LimitsExceeded;
    if (std.mem.eql(u8, name, "TimeExceeded")) return error.TimeExceeded;
    if (std.mem.eql(u8, name, "UserInterruption")) return error.UserInterruption;
    if (std.mem.eql(u8, name, "UserNewTask")) return error.UserNewTask;
    if (std.mem.eql(u8, name, "UserRejection")) return error.UserRejection;
    if (std.mem.eql(u8, name, "RepeatedFormatError")) return error.RepeatedFormatError;
    return error.UnknownModelError;
}

// ---------- LitellmModel ----------

pub const Options = struct {
    model_name: []const u8 = "",
    model_kwargs: Value = .{ .object = std.json.ObjectMap.empty },
    cost_tracking: []const u8 = "",
    litellm_model_registry: ?[]const u8 = null,
    set_cache_control: ?[]const u8 = null,
    /// Identidad estable de la sesión para el gateway local: cliproxy ata la
    /// afinidad de credencial por `prompt_cache_key`, y esa misma clave hace
    /// que el prompt cache del proveedor pegue entre turnos.
    prompt_cache_key: []const u8 = "",
    format_error_template: []const u8 = DEFAULT_FORMAT_ERROR_TEMPLATE,
    observation_template: []const u8 = DEFAULT_OBSERVATION_TEMPLATE,
    multimodal_regex: []const u8 = "",
    /// Buscador expuesto al modelo (MSWEA_SEARCH_TOOL). Con `bash` el arnes
    /// manda UN tool, como siempre; con `grepy` manda bash + Grepy.
    search_tool: ?SearchTool = null,
    /// bash con `description` opcional (la TUI lo pinta como título del
    /// paso). También se enciende con THRIFTY_DESCRIBE_COMMANDS=1; apagado,
    /// el tool es el BASH_TOOL de siempre.
    describe_commands: bool = false,
};

/// Que buscador ve el modelo. El default mantiene el arnes de un solo tool.
pub const SearchTool = enum { bash, grepy };

fn envFlagOn(value: ?[]const u8) bool {
    const v = value orelse return false;
    return std.mem.eql(u8, v, "1") or std.ascii.eqlIgnoreCase(v, "on") or std.ascii.eqlIgnoreCase(v, "true");
}

pub fn parseSearchTool(s: []const u8) SearchTool {
    if (std.mem.eql(u8, s, "grepy")) return .grepy;
    return .bash;
}

const AUTH_HINT = " You can permanently set your API key with \x60mini-extra config set KEY VALUE\x60.";

pub const LitellmModel = struct {
    opts: Options,
    env: EnvMap,
    runtime: Runtime,
    cost_error_text: []const u8 = "",
    auth_error_text: []const u8 = "",
    provider_error_text: []const u8 = "",

    pub fn init(alloc: std.mem.Allocator, opts: Options, env: ?*const EnvMap, runtime: Runtime) !*LitellmModel {
        const self = try alloc.create(LitellmModel);
        const env_copy = if (env) |e| e.* else EnvMap.init(alloc);
        self.* = .{
            .opts = .{
                .model_name = try alloc.dupe(u8, opts.model_name),
                .model_kwargs = try serialize_mod.deepCopy(alloc, opts.model_kwargs),
                .cost_tracking = if (opts.cost_tracking.len > 0)
                    try alloc.dupe(u8, opts.cost_tracking)
                else if (env_copy.get("MSWEA_COST_TRACKING")) |ct|
                    try alloc.dupe(u8, ct)
                else
                    "strict",
                .litellm_model_registry = if (opts.litellm_model_registry) |r| try alloc.dupe(u8, r) else null,
                .set_cache_control = if (opts.set_cache_control) |s| try alloc.dupe(u8, s) else null,
                .prompt_cache_key = if (opts.prompt_cache_key.len > 0)
                    try alloc.dupe(u8, opts.prompt_cache_key)
                else if (env_copy.get("THRIFTY_CACHE_SESSION")) |key|
                    try alloc.dupe(u8, key)
                else
                    "",
                .format_error_template = try alloc.dupe(u8, opts.format_error_template),
                .observation_template = try alloc.dupe(u8, opts.observation_template),
                .multimodal_regex = try alloc.dupe(u8, opts.multimodal_regex),
                // La bandera viaja por env (MSWEA_SEARCH_TOOL) y el opt la
                // puede fijar en codigo; con "bash" todo queda como siempre.
                // Sin opt explicito manda la bandera; por defecto, bash.
                .search_tool = opts.search_tool orelse parseSearchTool(env_copy.get("MSWEA_SEARCH_TOOL") orelse "bash"),
                .describe_commands = opts.describe_commands or envFlagOn(env_copy.get("THRIFTY_DESCRIBE_COMMANDS")),
            },
            .env = env_copy,
            .runtime = runtime,
        };
        // litellm_model.py:61-62: registro de costos en el init
        if (self.opts.litellm_model_registry) |reg| {
            loadRegistryFile(alloc, reg) catch {};
        } else if (env_copy.get("LITELLM_MODEL_REGISTRY_PATH")) |reg| {
            loadRegistryFile(alloc, reg) catch {};
        }
        return self;
    }

    fn costTrackingStrict(self: *const LitellmModel) bool {
        return !std.mem.eql(u8, self.opts.cost_tracking, "ignore_errors");
    }

    pub fn lastCostError(self: *const LitellmModel) []const u8 {
        return self.cost_error_text;
    }

    pub fn lastAuthErrorText(self: *const LitellmModel) []const u8 {
        return self.auth_error_text;
    }

    pub fn lastProviderErrorText(self: *const LitellmModel) []const u8 {
        return self.provider_error_text;
    }

    /// mensajes sin extra + thinking reordenado + cache control
    pub fn prepareMessagesForApi(self: *const LitellmModel, alloc: std.mem.Allocator, messages: []const Value) ![]Value {
        var cleaned: std.ArrayList(Value) = .empty;
        for (messages) |m| {
            if (m != .object) continue;
            var copy: std.json.ObjectMap = .empty;
            var it = m.object.iterator();
            while (it.next()) |e| {
                if (std.mem.eql(u8, e.key_ptr.*, "extra")) continue;
                try copy.put(alloc, e.key_ptr.*, e.value_ptr.*);
            }
            try cleaned.append(alloc, .{ .object = copy });
        }
        var out: []Value = cleaned.items;
        out = try anthropic_utils.reorderAnthropicThinkingBlocks(alloc, out);
        if (self.opts.set_cache_control) |mode| {
            const m = cache_control.parseMode(mode) catch null;
            if (m != null) {
                out = try cache_control.setCacheControl(alloc, out, m, 0);
            }
        }
        return out;
    }

    /// costo por tokens desde la tabla de registro
    pub fn calculateCost(self: *const LitellmModel, alloc: std.mem.Allocator, response: Value) !f64 {
        const usage = if (response == .object) response.object.get("usage") else null;
        const prompt: f64 = @floatFromInt(intOf(if (usage) |u| (if (u == .object) u.object.get("prompt_tokens") else null) else null) orelse 0);
        const completion: f64 = @floatFromInt(intOf(if (usage) |u| (if (u == .object) u.object.get("completion_tokens") else null) else null) orelse 0);
        const entry = registeredCostFor(self.opts.model_name) orelse {
            const txt = try std.fmt.allocPrint(
                alloc,
                "Error calculating cost for model {s}: model not in cost registry, perhaps it's not registered?",
                .{self.opts.model_name},
            );
            @constCast(self).cost_error_text = txt;
            if (self.costTrackingStrict()) return error.CostCalculationError;
            return 0;
        };
        return prompt * entry.input_cost_per_token + completion * entry.output_cost_per_token;
    }

    fn waitRetry(self: *LitellmModel, seconds: f64, cancel: ?*const std.atomic.Value(bool)) void {
        self.runtime.waitRetry(seconds, cancel);
    }

    pub fn runTransport(self: *LitellmModel, alloc: std.mem.Allocator, req: Request) anyerror!Response {
        self.provider_error_text = "";
        self.auth_error_text = "";
        var state = retry_mod.RetryState{ .policy = retry_mod.policyFromEnv(&self.env) };
        if (self.opts.model_kwargs == .object) {
            if (self.opts.model_kwargs.object.get("num_retries")) |nr| {
                if (nr == .integer and nr.integer >= 0) state.policy.stop_after_attempt = @intCast(nr.integer);
            } else if (self.opts.model_kwargs.object.get("max_retries")) |mr| {
                if (mr == .integer and mr.integer >= 0) state.policy.stop_after_attempt = @intCast(mr.integer);
            }
        }
        while (true) {
            // Abort del usuario: ni el primer intento ni un reintento más.
            if (req.cancel) |c| if (c.load(.acquire)) return error.Aborted;
            if (self.runtime.transport.call(self.runtime.transport.ctx, alloc, req)) |resp| {
                if (resp.status == 200) return resp;
                // 400 es ambiguo: casi todos los proveedores lo usan para el
                // desbordamiento de contexto en vez del 413 estándar. Sin esta
                // lectura, el turno muere en vez de compactar y reintentar.
                const api_err = if (resp.status == 400 and bodyMentionsContextOverflow(resp.body))
                    ApiError.context_window_exceeded_error
                else
                    classifyHttpError(resp.status);
                if (resp.status == 429) {
                    if (isZaiQuotaExhausted(resp.body)) {
                        @constCast(self).provider_error_text = try std.fmt.allocPrint(alloc, "Quota exceeded: {s}", .{resp.body});
                        return error.PermissionDeniedError;
                    }
                    @constCast(self).provider_error_text = if (resp.body.len > 0)
                        try std.fmt.allocPrint(alloc, "Rate limit exceeded (HTTP 429): {s}", .{resp.body})
                    else
                        "Rate limit exceeded";
                } else {
                    @constCast(self).provider_error_text = try std.fmt.allocPrint(alloc, "HTTP {d}: {s}", .{ resp.status, resp.body });
                }
                if (isAbortError(api_err)) {
                    if (api_err == .authentication_error) {
                        @constCast(self).auth_error_text = try std.fmt.allocPrint(alloc, "Authentication failed: {s}.{s}", .{ resp.body, AUTH_HINT });
                    }
                    return apiErrorToZig(api_err);
                }
                const d = state.recordError(apiErrorToZig(api_err), struct {
                    fn f(_: anyerror) bool {
                        return false;
                    }
                }.f);
                switch (d) {
                    .abort => |e| return e,
                    .give_up => |e| return e,
                    .retry_wait_s => |w| self.waitRetry(w, req.cancel),
                }
            } else |err| {
                if (err == error.Aborted) return error.Aborted;
                if (req.cancel) |c| if (c.load(.acquire)) return error.Aborted;
                if (err == error.InvalidUrl or err == error.UnsupportedUriScheme) return err;
                @constCast(self).provider_error_text = try std.fmt.allocPrint(alloc, "Request failed: {any}", .{err});
                const d = state.recordError(error.ApiConnectionError, struct {
                    fn f(_: anyerror) bool {
                        return false;
                    }
                }.f);
                switch (d) {
                    .abort => |e| return e,
                    .give_up => |e| return e,
                    .retry_wait_s => |w| self.waitRetry(w, req.cancel),
                }
            }
        }
    }

    pub fn query(self: *LitellmModel, alloc: std.mem.Allocator, messages: []const Value, ib: *const exceptions.InterruptBuffer) anyerror!Value {
        const prepared = try self.prepareMessagesForApi(alloc, messages);
        var body: std.json.ObjectMap = .empty;
        try body.put(alloc, "model", .{ .string = apiModelName(self.opts.model_name) });
        var msgs_arr = std.json.Array.init(alloc);
        for (prepared) |m| try msgs_arr.append(m);
        try body.put(alloc, "messages", .{ .array = msgs_arr });
        // Gateway local (cliproxy): afinidad de sesión + clave de prompt cache.
        // Sin esto cada turno puede caer en una credencial distinta y el cache
        // del proveedor nunca pega (la config de cliproxy ata por
        // `prompt_cache_key` cuando no hay cabecera de sesión explícita).
        if (self.opts.prompt_cache_key.len > 0) {
            if (model_registry.find(self.opts.model_name)) |entry| {
                if (entry.route == .cliproxy) {
                    try body.put(alloc, "prompt_cache_key", .{ .string = self.opts.prompt_cache_key });
                    var meta: std.json.ObjectMap = .empty;
                    try meta.put(alloc, "session_id", .{ .string = self.opts.prompt_cache_key });
                    try body.put(alloc, "metadata", .{ .object = meta });
                }
            }
        }
        var tools = std.json.Array.init(alloc);
        try tools.append(if (self.opts.describe_commands)
            try actions_toolcall.bashToolDescribed(alloc)
        else
            try actions_toolcall.bashTool(alloc));
        if (self.opts.search_tool == .grepy) {
            try tools.append(try actions_toolcall.grepyTool(alloc));
        }
        try body.put(alloc, "tools", .{ .array = tools });
        if (self.opts.model_kwargs == .object) {
            var it = self.opts.model_kwargs.object.iterator();
            while (it.next()) |e| {
                if (isLitellmInternalParam(e.key_ptr.*)) continue;
                try body.put(alloc, e.key_ptr.*, e.value_ptr.*);
            }
        }
        const body_str = try template.tojson(alloc, .{ .object = body });
        var base = providerBaseUrl(self.opts.model_name, &self.env);
        if (self.opts.model_kwargs == .object) {
            if (self.opts.model_kwargs.object.get("api_base")) |ab| {
                if (ab == .string and ab.string.len > 0) base = ab.string;
            } else if (self.opts.model_kwargs.object.get("base_url")) |bu| {
                if (bu == .string and bu.string.len > 0) base = bu.string;
            }
        }
        const url = try chatCompletionsUrl(alloc, base);
        var auth = try authHeaders(alloc, self.opts.model_name, &self.env);
        if (self.opts.model_kwargs == .object) {
            if (self.opts.model_kwargs.object.get("api_key")) |ak| {
                if (ak == .string and ak.string.len > 0) {
                    var custom_auth: std.ArrayList(Header) = .empty;
                    try custom_auth.append(alloc, .{ .name = "authorization", .value = try std.fmt.allocPrint(alloc, "Bearer {s}", .{ak.string}) });
                    auth = custom_auth.items;
                }
            }
        }
        const req = Request{ .url = url, .headers = auth, .body = body_str, .cancel = &ib.abort };

        const response = try self.runTransport(alloc, req);

        // debug: volcar el response crudo si la env lo pide
        if (self.env.get("MSWEA_DEBUG_RESPONSE_FILE")) |dbg_path| {
            const fsutil_dbg = @import("../fsutil.zig");
            fsutil_dbg.writeFile(alloc, dbg_path, response.body) catch {};
        }

        const parsed = try std.json.parseFromSliceLeaky(Value, alloc, response.body, .{});
        if (parsed != .object) {
            self.provider_error_text = try std.fmt.allocPrint(alloc, "Invalid provider response (expected JSON object, got {s}): {s}", .{ @tagName(parsed), response.body });
            return error.InvalidProviderResponse;
        }
        const cost = try self.calculateCost(alloc, parsed);
        try models_mod.globalStats().add(alloc, cost);

        const choices = parsed.object.get("choices") orelse Value{ .array = std.json.Array.init(alloc) };
        const first = if (choices == .array and choices.array.items.len > 0) choices.array.items[0] else Value{ .object = std.json.ObjectMap.empty };
        const message = if (first == .object) first.object.get("message") orelse Value{ .object = std.json.ObjectMap.empty } else Value{ .object = std.json.ObjectMap.empty };
        const finish_reason = strOf(if (first == .object) first.object.get("finish_reason") else null);
        var kwargs: std.json.ObjectMap = .empty;
        if (finish_reason.len > 0) {
            try kwargs.put(alloc, "finish_reason", .{ .string = finish_reason });
        }
        var calls: []const Value = &.{};
        if (message == .object) {
            if (message.object.get("tool_calls")) |tc| {
                if (tc == .array) calls = tc.array.items;
            }
        }
        const parsed_actions = try actions_toolcall.parseToolcallActionsWith(alloc, calls, self.opts.format_error_template, if (kwargs.count() > 0) Value{ .object = kwargs } else null, .{ .forbid_bash_search = self.opts.search_tool == .grepy });
        switch (parsed_actions) {
            .format_error => |fe| {
                var fe_obj = fe.object;
                var extra = if (fe_obj.get("extra")) |x| x.object else std.json.ObjectMap.empty;
                try extra.put(alloc, "cost", .{ .float = cost });
                try extra.put(alloc, "response", parsed);
                // Thrifty UX (PLAN_CARCASA post-entrega 4): conservar el
                // contenido textual crudo cuando el modelo responde sin
                // tool calls, y los tokens del turno, para que la carcasa
                // muestre la respuesta real en vez del template de error.
                // Aditivo: el contrato del formato no cambia.
                if (message == .object) {
                    if (message.object.get("content")) |c| {
                        if (c == .string) try extra.put(alloc, "raw_content", c);
                    }
                }
                const usage_fe = if (parsed == .object) parsed.object.get("usage") else null;
                try putUsageTokens(alloc, &extra, usage_fe);
                try fe_obj.put(alloc, "extra", .{ .object = extra });
                const msgs = try alloc.alloc(Value, 1);
                msgs[0] = .{ .object = fe_obj };
                ib.set(.{ .err = error.FormatError, .messages = msgs });
                return error.FormatError;
            },
            .actions => |acts| {
                var extra: std.json.ObjectMap = .empty;
                var arr = std.json.Array.init(alloc);
                for (acts) |ac| try arr.append(ac);
                try extra.put(alloc, "actions", .{ .array = arr });
                try extra.put(alloc, "cost", .{ .float = cost });
                try extra.put(alloc, "response", parsed);
                try extra.put(alloc, "timestamp", .{ .float = fsutil.nowF64() });
                // Thrifty UX (post-entrega 4): tokens del turno para la
                // línea resumen "Ns (↑a ↓b)" del transcript.
                const usage_ok = if (parsed == .object) parsed.object.get("usage") else null;
                try putUsageTokens(alloc, &extra, usage_ok);
                var out: std.json.ObjectMap = .empty;
                try out.put(alloc, "role", .{ .string = "assistant" });
                if (message == .object) {
                    if (message.object.get("content")) |c| try out.put(alloc, "content", c);
                    if (message.object.get("tool_calls")) |tc| try out.put(alloc, "tool_calls", tc);
                    if (message.object.get("reasoning_content")) |rc| try out.put(alloc, "reasoning_content", rc);
                }
                try out.put(alloc, "extra", .{ .object = extra });
                return .{ .object = out };
            },
        }
    }

    pub fn formatObservationMessages(self: *const LitellmModel, alloc: std.mem.Allocator, message: Value, outputs: []const Value, template_vars: ?Value) ![]Value {
        return actions_toolcall.formatToolcallObservationMessages(alloc, actionsOf(message), outputs, templateOverride(template_vars) orelse self.opts.observation_template, template_vars, self.opts.multimodal_regex);
    }

    pub fn getTemplateVars(self: *const LitellmModel, alloc: std.mem.Allocator) !Value {
        var vars: std.json.ObjectMap = .empty;
        try vars.put(alloc, "model_name", .{ .string = self.opts.model_name });
        try vars.put(alloc, "model_kwargs", self.opts.model_kwargs);
        try vars.put(alloc, "cost_tracking", .{ .string = self.opts.cost_tracking });
        try vars.put(alloc, "format_error_template", .{ .string = self.opts.format_error_template });
        try vars.put(alloc, "observation_template", .{ .string = self.opts.observation_template });
        try vars.put(alloc, "multimodal_regex", .{ .string = self.opts.multimodal_regex });
        return .{ .object = vars };
    }

    pub fn serialize(self: *const LitellmModel, alloc: std.mem.Allocator) !Value {
        var model: std.json.ObjectMap = .empty;
        try model.put(alloc, "model_name", .{ .string = self.opts.model_name });
        try model.put(alloc, "model_kwargs", self.opts.model_kwargs);
        try model.put(alloc, "cost_tracking", .{ .string = self.opts.cost_tracking });
        if (self.opts.set_cache_control) |s| {
            try model.put(alloc, "set_cache_control", .{ .string = s });
        }
        if (self.opts.litellm_model_registry) |r| {
            try model.put(alloc, "litellm_model_registry", .{ .string = r });
        }
        return modelType(alloc, "minisweagent.models.litellm_model.LitellmModel", model);
    }

    pub fn interface(self: *LitellmModel) models_mod.Model {
        return .{ .litellm = self };
    }
};

pub fn actionsOf(message: Value) []const Value {
    if (message == .object) {
        if (message.object.get("extra")) |extra| {
            if (extra == .object) {
                if (extra.object.get("actions")) |acts| {
                    if (acts == .array) return acts.array.items;
                }
            }
        }
    }
    return &.{};
}

pub fn modelType(alloc: std.mem.Allocator, type_name: []const u8, model: std.json.ObjectMap) !Value {
    var config: std.json.ObjectMap = .empty;
    try config.put(alloc, "model_type", .{ .string = type_name });
    try config.put(alloc, "model", .{ .object = model });
    var info: std.json.ObjectMap = .empty;
    try info.put(alloc, "config", .{ .object = config });
    var root: std.json.ObjectMap = .empty;
    try root.put(alloc, "info", .{ .object = info });
    return .{ .object = root };
}

// ---------- LitellmTextbasedModel ----------

pub const TEXTBASED_DEFAULT_ACTION_REGEX = "```mswea_bash_command\\s*\\n(.*?)\\n```";

pub const TextbasedOptions = struct {
    model_name: []const u8 = "",
    model_kwargs: Value = .{ .object = std.json.ObjectMap.empty },
    cost_tracking: []const u8 = "",
    litellm_model_registry: ?[]const u8 = null,
    action_regex: []const u8 = TEXTBASED_DEFAULT_ACTION_REGEX,
    format_error_template: []const u8 = actions_text.DEFAULT_FORMAT_ERROR_TEMPLATE,
    observation_template: []const u8 = DEFAULT_OBSERVATION_TEMPLATE,
    multimodal_regex: []const u8 = "",
};

pub const LitellmTextbasedModel = struct {
    inner: *LitellmModel,
    action_regex: []const u8,

    pub const Options = TextbasedOptions;

    pub fn init(alloc: std.mem.Allocator, opts: TextbasedOptions, env: ?*const EnvMap, runtime: Runtime) !*LitellmTextbasedModel {
        const self = try alloc.create(LitellmTextbasedModel);
        const inner = try LitellmModel.init(alloc, .{
            .model_name = opts.model_name,
            .model_kwargs = opts.model_kwargs,
            .cost_tracking = opts.cost_tracking,
            .litellm_model_registry = opts.litellm_model_registry,
            .format_error_template = opts.format_error_template,
            .observation_template = opts.observation_template,
            .multimodal_regex = opts.multimodal_regex,
        }, env, runtime);
        self.* = .{ .inner = inner, .action_regex = try alloc.dupe(u8, opts.action_regex) };
        return self;
    }

    pub fn query(self: *LitellmTextbasedModel, alloc: std.mem.Allocator, messages: []const Value, ib: *const exceptions.InterruptBuffer) anyerror!Value {
        const prepared = try self.inner.prepareMessagesForApi(alloc, messages);
        var body: std.json.ObjectMap = .empty;
        try body.put(alloc, "model", .{ .string = apiModelName(self.inner.opts.model_name) });
        var msgs_arr = std.json.Array.init(alloc);
        for (prepared) |m| try msgs_arr.append(m);
        try body.put(alloc, "messages", .{ .array = msgs_arr });
        // DELTA textbased: SIN tools
        if (self.inner.opts.model_kwargs == .object) {
            var it = self.inner.opts.model_kwargs.object.iterator();
            while (it.next()) |e| try body.put(alloc, e.key_ptr.*, e.value_ptr.*);
        }
        const body_str = try template.tojson(alloc, .{ .object = body });
        const base = providerBaseUrl(self.inner.opts.model_name, &self.inner.env);
        const url = try chatCompletionsUrl(alloc, base);
        const auth = try authHeaders(alloc, self.inner.opts.model_name, &self.inner.env);
        const req = Request{ .url = url, .headers = auth, .body = body_str, .cancel = &ib.abort };

        const response = try self.inner.runTransport(alloc, req);

        const parsed = try std.json.parseFromSliceLeaky(Value, alloc, response.body, .{});
        if (parsed != .object) {
            self.inner.provider_error_text = try std.fmt.allocPrint(alloc, "Invalid provider response (expected JSON object, got {s}): {s}", .{ @tagName(parsed), response.body });
            return error.InvalidProviderResponse;
        }
        const cost = try self.inner.calculateCost(alloc, parsed);
        try models_mod.globalStats().add(alloc, cost);

        const choices = parsed.object.get("choices") orelse Value{ .array = std.json.Array.init(alloc) };
        const first = if (choices == .array and choices.array.items.len > 0) choices.array.items[0] else Value{ .object = std.json.ObjectMap.empty };
        const message = if (first == .object) first.object.get("message") orelse Value{ .object = std.json.ObjectMap.empty } else Value{ .object = std.json.ObjectMap.empty };
        const content = strOf(if (message == .object) message.object.get("content") else null);
        const finish_reason = strOf(if (first == .object) first.object.get("finish_reason") else null);
        var kwargs: std.json.ObjectMap = .empty;
        if (finish_reason.len > 0) {
            try kwargs.put(alloc, "finish_reason", .{ .string = finish_reason });
        }
        const parsed_actions = try actions_text.parseRegexActions(
            alloc,
            content,
            self.action_regex,
            self.inner.opts.format_error_template,
            if (kwargs.count() > 0) Value{ .object = kwargs } else null,
        );
        switch (parsed_actions) {
            .format_error => |fe| {
                var fe_obj = fe.object;
                var extra = if (fe_obj.get("extra")) |x| x.object else std.json.ObjectMap.empty;
                try extra.put(alloc, "cost", .{ .float = cost });
                try extra.put(alloc, "response", parsed);
                try fe_obj.put(alloc, "extra", .{ .object = extra });
                const msgs = try alloc.alloc(Value, 1);
                msgs[0] = .{ .object = fe_obj };
                ib.set(.{ .err = error.FormatError, .messages = msgs });
                return error.FormatError;
            },
            .actions => |acts| {
                var extra: std.json.ObjectMap = .empty;
                var arr = std.json.Array.init(alloc);
                for (acts) |ac| try arr.append(ac);
                try extra.put(alloc, "actions", .{ .array = arr });
                try extra.put(alloc, "cost", .{ .float = cost });
                try extra.put(alloc, "response", parsed);
                try extra.put(alloc, "timestamp", .{ .float = fsutil.nowF64() });
                var out: std.json.ObjectMap = .empty;
                try out.put(alloc, "role", .{ .string = "assistant" });
                try out.put(alloc, "content", .{ .string = try alloc.dupe(u8, content) });
                try out.put(alloc, "extra", .{ .object = extra });
                return .{ .object = out };
            },
        }
    }

    pub fn formatObservationMessages(self: *const LitellmTextbasedModel, alloc: std.mem.Allocator, message: Value, outputs: []const Value, template_vars: ?Value) ![]Value {
        _ = message;
        return actions_text.formatObservationMessages(alloc, outputs, templateOverride(template_vars) orelse self.inner.opts.observation_template, template_vars, self.inner.opts.multimodal_regex);
    }

    pub fn getTemplateVars(self: *const LitellmTextbasedModel, alloc: std.mem.Allocator) !Value {
        var vars: std.json.ObjectMap = .empty;
        try vars.put(alloc, "model_name", .{ .string = self.inner.opts.model_name });
        try vars.put(alloc, "model_kwargs", self.inner.opts.model_kwargs);
        try vars.put(alloc, "action_regex", .{ .string = self.action_regex });
        try vars.put(alloc, "format_error_template", .{ .string = self.inner.opts.format_error_template });
        return .{ .object = vars };
    }

    pub fn serialize(self: *const LitellmTextbasedModel, alloc: std.mem.Allocator) !Value {
        var model: std.json.ObjectMap = .empty;
        try model.put(alloc, "model_name", .{ .string = self.inner.opts.model_name });
        try model.put(alloc, "model_kwargs", self.inner.opts.model_kwargs);
        try model.put(alloc, "action_regex", .{ .string = self.action_regex });
        try model.put(alloc, "format_error_template", .{ .string = self.inner.opts.format_error_template });
        return modelType(alloc, "minisweagent.models.litellm_textbased_model.LitellmTextbasedModel", model);
    }

    pub fn interface(self: *LitellmTextbasedModel) models_mod.Model {
        return .{ .litellm_textbased = self };
    }
};

/// Si template_vars trae observation_template (el agente lo inyecta desde el
/// config fuente), ese template pisa al del propio modelo.
pub fn templateOverride(template_vars: ?std.json.Value) ?[]const u8 {
    if (template_vars) |v| {
        if (v == .object) {
            if (v.object.get("observation_template")) |t| {
                if (t == .string) return t.string;
            }
        }
    }
    return null;
}
