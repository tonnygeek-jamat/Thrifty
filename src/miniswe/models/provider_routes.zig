//! Ruta de un modelo de la clase litellm: catálogo → prefijo → fallback
//! OpenAI, resuelta en UN solo lugar.
//!
//! Antes providerBaseUrl, authHeaders y errorContextFor decidían cada una por
//! su cuenta y el fallback OpenAI atrapaba casi todo: un typo en /model
//! («glm-5.4») mandaba la conversación completa a OPENAI_API_BASE o a
//! api.openai.com con la clave de OpenAI, y openrouter/kimi usaban esa misma
//! clave aunque fueran a otro proveedor. resolve() fija base + clave + estilo
//! de auth por nombre y entorno; los cortes antes de enviar (clave que falta,
//! prefijo sin ruta) viven en el query de cada modelo.
const std = @import("std");
const EnvMap = std.process.Environ.Map;
const model_registry = @import("model_registry.zig");
const vertex_auth = @import("vertex_auth.zig");

/// `google_oauth`: Bearer con el access token del service account de Vertex
/// AI (vertex_auth.accessToken), no una clave fija del entorno.
pub const AuthStyle = enum { none, bearer, x_api_key, google_oauth };

pub const Kind = enum {
    catalog_cliproxy,
    catalog_zai,
    catalog_kimi,
    catalog_deepseek,
    /// Vertex AI pay per use (`vertex/<modelo>`): endpoint OpenAI-compatible
    /// del proyecto del service account.
    catalog_vertex,
    /// Prefijo con tabla propia (zai/, gemini/, openrouter/, openai/…).
    prefix,
    /// Sin prefijo conocido: OPENAI_API_BASE o api.openai.com, sin exigir
    /// clave (servidores locales compatibles).
    openai_fallback,
    /// azure/, google/, portkey/, requesty/: litellm los conoce pero esta
    /// clase no tiene ruta para ellos.
    unroutable,
};

pub const Resolved = struct {
    kind: Kind,
    /// Base del endpoint, SIN /chat/completions.
    base: []const u8,
    /// La base vino de la variable *_API_BASE del entorno: el usuario apuntó
    /// la ruta a su propio endpoint y no se corta por falta de clave.
    base_overridden: bool,
    /// Variable de la clave que viaja en la cabecera ("" si no usa clave).
    key_env: []const u8,
    /// La clave existe y no está vacía.
    key: []const u8,
    auth: AuthStyle,
    /// Cortar antes de enviar si falta la clave y la base no fue sobreescrita.
    require_key: bool,
    /// Quién sirve el modelo («z.ai», «Kimi»…), para avisos.
    label: []const u8,
    /// Sólo con kind == .unroutable: el prefijo reconocido sin ruta.
    prefix: []const u8 = "",
};

const PrefixRoute = struct {
    prefix: []const u8,
    /// Variable que re-apunta la base ("" = no sobreescribible, como hoy).
    base_env: []const u8,
    default_base: []const u8,
    key_env: []const u8,
    auth: AuthStyle,
    require_key: bool,
    label: []const u8,
    /// Se reconoce por startsOn sin slash («anthropic/…» y «anthropic-…»).
    loose: bool = false,
};

/// Tabla de prefijos. require_key corta el query antes de enviar cuando la
/// clave falta: reintentar un 401 con la clave de OTRO proveedor no lleva a
/// nada. openai/ no la exige (endpoint local compatible sin clave).
const prefix_routes = [_]PrefixRoute{
    .{ .prefix = "openrouter/", .base_env = "OPENROUTER_API_BASE", .default_base = "https://openrouter.ai/api/v1", .key_env = "OPENROUTER_API_KEY", .auth = .bearer, .require_key = true, .label = "OpenRouter" },
    .{ .prefix = "gemini/", .base_env = "GEMINI_API_BASE", .default_base = "https://generativelanguage.googleapis.com/v1beta/openai", .key_env = "GEMINI_API_KEY", .auth = .bearer, .require_key = true, .label = "Gemini" },
    .{ .prefix = "deepseek/", .base_env = "DEEPSEEK_API_BASE", .default_base = model_registry.deepseek_default_base, .key_env = "DEEPSEEK_API_KEY", .auth = .bearer, .require_key = true, .label = "DeepSeek" },
    .{ .prefix = "deepseek-", .base_env = "DEEPSEEK_API_BASE", .default_base = model_registry.deepseek_default_base, .key_env = "DEEPSEEK_API_KEY", .auth = .bearer, .require_key = true, .label = "DeepSeek" },
    .{ .prefix = "groq/", .base_env = "GROQ_API_BASE", .default_base = "https://api.groq.com/openai/v1", .key_env = "GROQ_API_KEY", .auth = .bearer, .require_key = true, .label = "Groq" },
    .{ .prefix = "mistral/", .base_env = "MISTRAL_API_BASE", .default_base = "https://api.mistral.ai/v1", .key_env = "MISTRAL_API_KEY", .auth = .bearer, .require_key = true, .label = "Mistral" },
    .{ .prefix = "xai/", .base_env = "XAI_API_BASE", .default_base = "https://api.x.ai/v1", .key_env = "XAI_API_KEY", .auth = .bearer, .require_key = true, .label = "xAI" },
    .{ .prefix = "moonshotai/", .base_env = "MOONSHOT_API_BASE", .default_base = "https://api.moonshot.ai/v1", .key_env = "MOONSHOT_API_KEY", .auth = .bearer, .require_key = true, .label = "Moonshot" },
    .{ .prefix = "zai/", .base_env = "ZAI_API_BASE", .default_base = model_registry.zai_default_base, .key_env = "GLM_API_KEY", .auth = .bearer, .require_key = true, .label = "z.ai" },
    .{ .prefix = "anthropic", .loose = true, .base_env = "", .default_base = "https://api.anthropic.com/v1", .key_env = "ANTHROPIC_API_KEY", .auth = .x_api_key, .require_key = false, .label = "Anthropic" },
    .{ .prefix = "openai/", .base_env = "OPENAI_API_BASE", .default_base = "https://api.openai.com/v1", .key_env = "OPENAI_API_KEY", .auth = .bearer, .require_key = false, .label = "OpenAI" },
    .{ .prefix = "openai-", .base_env = "OPENAI_API_BASE", .default_base = "https://api.openai.com/v1", .key_env = "OPENAI_API_KEY", .auth = .bearer, .require_key = false, .label = "OpenAI" },
};

/// Prefijos que litellm conoce pero esta clase no sabe rutear: el corte del
/// query sugiere la clase correcta o la forma openai/<id>.
const unroutable_prefixes = [_][]const u8{ "azure/", "google/", "portkey/", "requesty/" };

fn fromCatalog(entry: model_registry.Entry, env: *const EnvMap) Resolved {
    switch (entry.route) {
        .cliproxy => {
            const base = env.get("CLIPROXY_API_BASE");
            return .{
                .kind = .catalog_cliproxy,
                .base = base orelse model_registry.cliproxy_default_base,
                .base_overridden = base != null,
                .key_env = "",
                .key = "",
                .auth = .none,
                .require_key = false,
                .label = "el gateway local",
            };
        },
        .zai => return direct(.catalog_zai, env, "ZAI_API_BASE", model_registry.zai_default_base, "GLM_API_KEY", "z.ai", false),
        // Decisión del dueño (opción A): Kimi sin KIMI_API_KEY corta
        // ANTES de enviar; la clave de OpenAI ya no puede acabar en
        // api.kimi.com por un fallback heredado de Maka.
        .kimi => return direct(.catalog_kimi, env, "KIMI_API_BASE", model_registry.kimi_default_base, "KIMI_API_KEY", "Kimi", true),
        .deepseek => return direct(.catalog_deepseek, env, "DEEPSEEK_API_BASE", model_registry.deepseek_default_base, "DEEPSEEK_API_KEY", "DeepSeek", true),
        .vertex => return vertexRoute(env),
    }
}

/// Vertex AI: la «clave» es el service account JSON (VERTEX_CREDENTIALS o
/// GOOGLE_APPLICATION_CREDENTIALS); sin él se corta antes de enviar. Con
/// VERTEX_API_BASE (proxy o test) la base es esa y no se exige el JSON.
fn vertexRoute(env: *const EnvMap) Resolved {
    const overridden = env.get("VERTEX_API_BASE") != null;
    return .{
        .kind = .catalog_vertex,
        .base = vertex_auth.routeBase(env) orelse "",
        .base_overridden = overridden,
        .key_env = "VERTEX_CREDENTIALS",
        .key = vertex_auth.credentialsPath(env) orelse "",
        .auth = .google_oauth,
        .require_key = true,
        .label = "Vertex AI",
    };
}

fn routePrefixMatchesCatalog(model_name: []const u8, entry: model_registry.Entry) bool {
    const slash = std.mem.indexOfScalar(u8, model_name, '/') orelse return false;
    const prefix = model_name[0..slash];
    return switch (entry.route) {
        .zai => std.ascii.eqlIgnoreCase(prefix, "zai"),
        .kimi => std.ascii.eqlIgnoreCase(prefix, "kimi"),
        .deepseek => std.ascii.eqlIgnoreCase(prefix, "deepseek"),
        .cliproxy => std.ascii.eqlIgnoreCase(prefix, "cliproxy"),
        .vertex => std.ascii.eqlIgnoreCase(prefix, "vertex"),
    };
}

/// Resuelve la ruta de `model_name`: id exacto/cuenta del catálogo ->
/// prefijo directo del propio catálogo (zai/, kimi/, deepseek/) ->
/// prefijos conocidos (openrouter/, anthropic/, openai/...) -> sin ruta
/// (azure/, google/, ...) -> búsqueda bare en catálogo -> fallback OpenAI.
pub fn resolve(model_name: []const u8, env: *const EnvMap) Resolved {
    if (model_registry.findExactOrAccount(model_name)) |entry| {
        return fromCatalog(entry, env);
    }
    if (std.mem.indexOfScalar(u8, model_name, '/') != null) {
        if (model_registry.find(model_name)) |entry| {
            if (routePrefixMatchesCatalog(model_name, entry)) {
                return fromCatalog(entry, env);
            }
        }
    }
    // `vertex/<publisher>/<modelo>` fuera del catálogo también es Vertex: sin
    // esto la búsqueda bare lo mandaba al gateway con el id recortado.
    if (std.mem.startsWith(u8, model_name, "vertex/")) return vertexRoute(env);
    for (prefix_routes) |r| {
        if (!std.mem.startsWith(u8, model_name, r.prefix)) continue;
        const base = if (r.base_env.len > 0) env.get(r.base_env) else null;
        return .{
            .kind = .prefix,
            .base = base orelse r.default_base,
            .base_overridden = base != null,
            .key_env = r.key_env,
            .key = env.get(r.key_env) orelse "",
            .auth = r.auth,
            .require_key = r.require_key,
            .label = r.label,
        };
    }
    for (unroutable_prefixes) |p| {
        if (std.mem.startsWith(u8, model_name, p)) {
            return .{
                .kind = .unroutable,
                .base = "",
                .base_overridden = false,
                .key_env = "",
                .key = "",
                .auth = .none,
                .require_key = false,
                .label = p[0 .. p.len - 1],
                .prefix = p,
            };
        }
    }
    if (model_registry.find(model_name)) |entry| {
        return fromCatalog(entry, env);
    }
    const base = env.get("OPENAI_API_BASE");
    return .{
        .kind = .openai_fallback,
        .base = base orelse "https://api.openai.com/v1",
        .base_overridden = base != null,
        .key_env = "OPENAI_API_KEY",
        .key = env.get("OPENAI_API_KEY") orelse "",
        .auth = .bearer,
        .require_key = false,
        .label = if (base != null) "el endpoint de OPENAI_API_BASE" else "OpenAI",
    };
}

fn direct(kind: Kind, env: *const EnvMap, base_env: []const u8, default_base: []const u8, key_env: []const u8, label: []const u8, require_key: bool) Resolved {
    const base = env.get(base_env);
    return .{
        .kind = kind,
        .base = base orelse default_base,
        .base_overridden = base != null,
        .key_env = key_env,
        .key = env.get(key_env) orelse "",
        .auth = .bearer,
        .require_key = require_key,
        .label = label,
    };
}

fn isLoopbackUrl(url: []const u8) bool {
    const uri = std.Uri.parse(url) catch return false;
    if (!std.ascii.eqlIgnoreCase(uri.scheme, "http")) return false;
    const raw_host = switch (uri.host orelse return false) {
        .raw => |h| h,
        .percent_encoded => |h| h,
    };
    const host = if (raw_host.len >= 2 and raw_host[0] == '[' and raw_host[raw_host.len - 1] == ']')
        raw_host[1 .. raw_host.len - 1]
    else
        raw_host;
    if (std.ascii.eqlIgnoreCase(host, "localhost") or std.ascii.eqlIgnoreCase(host, "::1")) return true;
    const suffix = ".localhost";
    if (host.len > suffix.len and std.ascii.eqlIgnoreCase(host[host.len - suffix.len ..], suffix)) return true;
    var octets: [4]u8 = undefined;
    var count: usize = 0;
    var parts = std.mem.splitScalar(u8, host, '.');
    while (parts.next()) |part| {
        if (count == octets.len) return false;
        octets[count] = std.fmt.parseInt(u8, part, 10) catch return false;
        count += 1;
    }
    return count == 4 and octets[0] == 127;
}

/// ¿La petición va realmente hacia CLIProxyAPI (por catálogo o por base)?
/// Cubre tanto modelos catalogados (incluidos sufijos `(xhigh)`) como
/// modelos custom/no listados servidos vía `CLIPROXY_API_BASE` o `:18317`.
pub fn isCliproxy(resolved: Resolved, custom_base: ?[]const u8, env: *const EnvMap) bool {
    const raw = custom_base orelse resolved.base;
    const effective = std.mem.trimEnd(u8, raw, "/");
    const default_base = std.mem.trimEnd(u8, model_registry.cliproxy_default_base, "/");
    if (std.mem.eql(u8, effective, default_base)) return true;
    if (env.get("CLIPROXY_API_BASE")) |env_raw| {
        const env_trimmed = std.mem.trim(u8, env_raw, " \t\r\n");
        if (env_trimmed.len > 0) {
            const env_base = std.mem.trimEnd(u8, env_trimmed, "/");
            if (std.mem.eql(u8, effective, env_base)) return true;
        }
    }
    if (resolved.kind != .catalog_cliproxy) return false;
    if (custom_base == null) return true;
    return isLoopbackUrl(effective);
}

/// ¿El nombre tiene adónde ir (catálogo o prefijo conocido)? Un id sin
/// entrada y sin prefijo es un typo de /model: la TUI lo rechaza con una
/// sugerencia en vez de mandar la conversación al fallback OpenAI.
pub fn isKnownName(model_name: []const u8) bool {
    if (model_registry.find(model_name) != null) return true;
    if (std.mem.startsWith(u8, model_name, "vertex/")) return true;
    for (prefix_routes) |r| {
        if (std.mem.startsWith(u8, model_name, r.prefix)) return true;
    }
    for (unroutable_prefixes) |p| {
        if (std.mem.startsWith(u8, model_name, p)) return true;
    }
    return false;
}

/// Id del catálogo más parecido a `name` (distancia de edición; empates gana
/// el orden de la tabla). Sólo lo usa el aviso de /model.
pub fn closestCatalogId(name: []const u8) ?[]const u8 {
    var best: ?[]const u8 = null;
    var best_dist: usize = std.math.maxInt(usize);
    for (model_registry.entries) |entry| {
        if (entry.id.len > 64 or name.len > 64) continue;
        const d = editDistance(name, entry.id);
        if (d < best_dist) {
            best_dist = d;
            best = entry.id;
        }
    }
    return best;
}

/// Levenshtein clásico sobre dos strings cortos (≤64).
fn editDistance(a: []const u8, b: []const u8) usize {
    var row: [65]usize = undefined;
    var prev: [65]usize = undefined;
    for (0..b.len + 1) |j| prev[j] = j;
    for (a, 0..) |ca, i| {
        row[0] = i + 1;
        for (b, 0..) |cb, j| {
            const cost: usize = if (ca == cb) 0 else 1;
            row[j + 1] = @min(@min(row[j] + 1, prev[j + 1] + 1), prev[j] + cost);
        }
        @memcpy(&prev, &row);
    }
    return prev[b.len];
}

test "resolve: catálogo primero, prefijos con su clave, fallback sin exigir" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var env = EnvMap.init(a);
    // Catálogo: cliproxy sin clave, z.ai con GLM_API_KEY.
    const proxy = resolve("claude-opus-5-5", &env);
    try std.testing.expectEqual(Kind.catalog_cliproxy, proxy.kind);
    try std.testing.expectEqualStrings(model_registry.cliproxy_default_base, proxy.base);
    try std.testing.expectEqual(AuthStyle.none, proxy.auth);
    const zai = resolve("zai/glm-5.3-flash", &env);
    try std.testing.expectEqual(Kind.catalog_zai, zai.kind);
    try std.testing.expectEqualStrings(model_registry.zai_default_base, zai.base);
    try std.testing.expectEqualStrings("GLM_API_KEY", zai.key_env);

    // openrouter/ nunca usa la clave de OpenAI, aunque exista.
    var or_env = EnvMap.init(a);
    try or_env.put("OPENAI_API_KEY", "sk-openai");
    try or_env.put("OPENROUTER_API_KEY", "or-key");
    const orr = resolve("openrouter/qwen/qwq", &or_env);
    try std.testing.expectEqual(Kind.prefix, orr.kind);
    try std.testing.expectEqualStrings("or-key", orr.key);
    try std.testing.expectEqualStrings("https://openrouter.ai/api/v1", orr.base);

    // Fallback OpenAI: sin prefijo conocido no se corta por falta de clave.
    const fb = resolve("test/registry-model", &env);
    try std.testing.expectEqual(Kind.openai_fallback, fb.kind);
    try std.testing.expectEqualStrings("https://api.openai.com/v1", fb.base);

    // Sin ruta en esta clase.
    const az = resolve("azure/gpt-deploy", &env);
    try std.testing.expectEqual(Kind.unroutable, az.kind);
    try std.testing.expectEqualStrings("azure/", az.prefix);
}

test "resolve: vertex/ siempre va a Vertex AI con token OAuth" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = EnvMap.init(a);
    try env.put("VERTEX_PROJECT_ID", "p1");
    try env.put("VERTEX_CREDENTIALS", "/cfg/sa.json");
    for ([_][]const u8{ "vertex/gemini-4-neon", "vertex/gemini-4-carbon", "vertex/google/gemini-3-flash" }) |name| {
        const r = resolve(name, &env);
        try std.testing.expectEqual(Kind.catalog_vertex, r.kind);
        try std.testing.expectEqual(AuthStyle.google_oauth, r.auth);
        try std.testing.expectEqualStrings("https://aiplatform.googleapis.com/v1/projects/p1/locations/global/endpoints/openapi", r.base);
        try std.testing.expect(isKnownName(name));
    }
    // El Neon de CLIProxy sigue en el gateway local, sin clave.
    const cp = resolve("cliproxy/gemini-4-neon-xhigh", &env);
    try std.testing.expectEqual(Kind.catalog_cliproxy, cp.kind);
    try std.testing.expectEqual(AuthStyle.none, cp.auth);
}

test "closestCatalogId: sugiere el vecino de un typo" {
    try std.testing.expect(isKnownName("glm-5.3"));
    try std.testing.expect(isKnownName("openai/lo-que-sea"));
    try std.testing.expect(isKnownName("azure/gpt"));
    try std.testing.expect(!isKnownName("glm-5.4"));
    const close = closestCatalogId("glm-5.4").?;
    try std.testing.expect(std.mem.startsWith(u8, close, "glm-5."));
}
