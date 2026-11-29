//! Registro de modelos + stats globales (minisweagent/models/__init__.py).
const std = @import("std");
const Value = std.json.Value;
const EnvMap = std.process.Environ.Map;

pub const actions_text = @import("models/actions_text.zig");
pub const actions_toolcall = @import("models/actions_toolcall.zig");
pub const actions_toolcall_response = @import("models/actions_toolcall_response.zig");
pub const content_string = @import("models/content_string.zig");
pub const openai_multimodal = @import("models/openai_multimodal.zig");
pub const cache_control = @import("models/cache_control.zig");
pub const usage_tokens = @import("models/usage_tokens.zig");
pub const context_windows = @import("models/context_windows.zig");
pub const model_registry = @import("models/model_registry.zig");
pub const provider_routes = @import("models/provider_routes.zig");
pub const vertex_auth = @import("models/vertex_auth.zig");
pub const gemini_cache = @import("models/gemini_cache.zig");
pub const response_guard = @import("models/response_guard.zig");
pub const error_text = @import("models/error_text.zig");
pub const anthropic_utils = @import("models/anthropic_utils.zig");
pub const retry = @import("models/retry.zig");
pub const test_models = @import("models/test_models.zig");
pub const sse_stream = @import("models/sse_stream.zig");
pub const litellm = @import("models/litellm.zig");
pub const litellm_response = @import("models/litellm_response.zig");
pub const providers = @import("models/providers.zig");
pub const roulette = @import("models/roulette.zig");

// ---------- stats globales ----------

pub const ModelStats = struct {
    cost_limit: f64 = 0,
    call_limit: u64 = 0,
    total_cost: f64 = 0,
    total_calls: u64 = 0,
    /// Texto del último corte global, en memoria propia: antes era un slice
    /// del allocator del query, que la compactación libera al terminar.
    last_error: error_text.Slot(256) = .{},

    pub fn init(env: ?*EnvMap) ModelStats {
        var s = ModelStats{};
        if (env) |e| {
            if (e.get("MSWEA_GLOBAL_COST_LIMIT")) |v| {
                s.cost_limit = std.fmt.parseFloat(f64, v) catch 0;
            }
            if (e.get("MSWEA_GLOBAL_CALL_LIMIT")) |v| {
                s.call_limit = std.fmt.parseInt(u64, v, 10) catch 0;
            }
        }
        return s;
    }

    pub fn add(self: *ModelStats, alloc: std.mem.Allocator, amount: f64) !void {
        // La firma conserva el allocator (contrato de los callers); el texto
        // ya no se asigna con él.
        _ = alloc;
        var threaded: std.Io.Threaded = .init_single_threaded;
        const io = threaded.io();
        stats_mutex.lockUncancelable(io);
        defer stats_mutex.unlock(io);
        self.total_cost += amount;
        self.total_calls += 1;
        const over_cost = self.cost_limit > 0 and self.total_cost > self.cost_limit;
        const over_calls = self.call_limit > 0 and self.call_limit < self.total_calls + 1;
        if (over_cost or over_calls) {
            self.last_error.print("Global cost/call limit exceeded: ${d:.4} / {d}", .{ self.total_cost, self.total_calls });
            return error.GlobalLimitExceeded;
        }
    }

    pub fn cost(self: *const ModelStats) f64 {
        var threaded: std.Io.Threaded = .init_single_threaded;
        const io = threaded.io();
        stats_mutex.lockUncancelable(io);
        defer stats_mutex.unlock(io);
        return self.total_cost;
    }

    pub fn nCalls(self: *const ModelStats) u64 {
        var threaded: std.Io.Threaded = .init_single_threaded;
        const io = threaded.io();
        stats_mutex.lockUncancelable(io);
        defer stats_mutex.unlock(io);
        return self.total_calls;
    }

    pub fn lastErrorText(self: *const ModelStats) []const u8 {
        var threaded: std.Io.Threaded = .init_single_threaded;
        const io = threaded.io();
        stats_mutex.lockUncancelable(io);
        defer stats_mutex.unlock(io);
        return self.last_error.get();
    }
};

var stats_mutex: std.Io.Mutex = .init;
var global_stats: ModelStats = .{};

pub fn globalStats() *ModelStats {
    return &global_stats;
}

pub fn resetGlobalStatsForTests() void {
    var threaded: std.Io.Threaded = .init_single_threaded;
    const io = threaded.io();
    stats_mutex.lockUncancelable(io);
    defer stats_mutex.unlock(io);
    global_stats = .{};
}

pub fn startupMessage(alloc: std.mem.Allocator, env: *EnvMap) ?[]const u8 {
    if (env.get("MSWEA_SILENT_STARTUP")) |sv| {
        if (sv.len > 0) return null;
    }
    const cost_limit = blk: {
        if (env.get("MSWEA_GLOBAL_COST_LIMIT")) |v| break :blk std.fmt.parseFloat(f64, v) catch 0;
        break :blk 0;
    };
    const call_limit = blk: {
        if (env.get("MSWEA_GLOBAL_CALL_LIMIT")) |v| break :blk std.fmt.parseInt(u64, v, 10) catch 0;
        break :blk 0;
    };
    if (cost_limit <= 0 and call_limit <= 0) return null;
    return std.fmt.allocPrint(alloc, "Global cost/call limit: ${d:.4} / {d}", .{ cost_limit, call_limit }) catch null;
}

// ---------- nombres ----------

pub const NO_DEFAULT_MODEL_MSG = "No default model set. Please run `mini-extra config setup` to set one.";

pub fn getModelName(alloc: std.mem.Allocator, input: ?[]const u8, config: ?*const Value, env: ?*const EnvMap) ![]const u8 {
    if (input) |i| return try alloc.dupe(u8, i);
    if (config) |c| {
        if (c.* == .object) {
            if (c.object.get("model_name")) |n| {
                if (n == .string) return try alloc.dupe(u8, n.string);
            }
        }
    }
    if (env) |e| {
        if (e.get("MSWEA_MODEL_NAME")) |n| return try alloc.dupe(u8, n);
    }
    return error.NoDefaultModel;
}

// ---------- clases ----------

pub const MODEL_CLASS_SHORTCUTS = [_][]const u8{
    "litellm",       "litellm_textbased",    "litellm_response",
    "openrouter",    "openrouter_textbased", "openrouter_response",
    "portkey",       "portkey_response",     "requesty",
    "deterministic",
};

pub const ModelClassKind = enum {
    litellm,
    litellm_textbased,
    litellm_response,
    openrouter,
    openrouter_textbased,
    openrouter_response,
    portkey,
    portkey_response,
    requesty,
    deterministic,
};

fn isDeterministicKind(kind: ModelClassKind) bool {
    return kind == .deterministic;
}

pub fn resolveModelClass(name: []const u8) error{UnknownModelClass}!ModelClassKind {
    if (name.len == 0) return .litellm;
    const kinds = [_]ModelClassKind{ .litellm, .litellm_textbased, .litellm_response, .openrouter, .openrouter_textbased, .openrouter_response, .portkey, .portkey_response, .requesty, .deterministic };
    for (MODEL_CLASS_SHORTCUTS, 0..) |shortcut, i| {
        if (std.mem.eql(u8, shortcut, name)) return kinds[i];
    }
    return error.UnknownModelClass;
}

/// Returns whether the configured `model_class` routes to `LitellmModel`,
/// which is currently the only backend wiring the `Grepy` tool schema and
/// bash-search veto.
pub fn supportsGrepyTool(config: ?*const Value) bool {
    var class_str: []const u8 = "";
    if (config) |cfg| {
        if (cfg.* == .object) {
            if (cfg.object.get("model_class")) |c| {
                if (c == .string) class_str = c.string;
            }
        }
    }
    const kind = resolveModelClass(class_str) catch return false;
    return kind == .litellm;
}

pub fn isAnthropicModelName(name: []const u8) bool {
    var buf: [128]u8 = undefined;
    if (name.len > buf.len) return false;
    const lower = std.ascii.lowerString(&buf, name);
    // Las cuatro del original (minisweagent) más las familias que el
    // catálogo también ofrece sin el prefijo `claude-` (alias `fable-5-2`,
    // `fable-5.1`…): sin reconocerlas, esas sesiones viajaban sin puntos de
    // cache y sin el aviso de cache vencido.
    const needles = [_][]const u8{ "anthropic", "sonnet", "opus", "claude", "fable", "haiku", "mythos" };
    for (needles) |n| {
        if (std.mem.indexOf(u8, lower, n) != null) return true;
    }
    return false;
}

/// Proveedores/rutas cuyos hits dependen de marcadores `cache_control`
/// explícitos en bloques de mensaje: Anthropic y Google Gemini vía OpenRouter
/// (OpenRouter traduce `cache_control` a `cachedContents` de Google; las rutas
/// directas `vertex/` y `gemini/` usan `gemini_cache.zig` nativo).
pub fn usesCacheControlBreakpoints(name: []const u8) bool {
    if (isAnthropicModelName(name)) return true;
    const or_prefix = "openrouter/";
    if (name.len > or_prefix.len and std.ascii.eqlIgnoreCase(name[0..or_prefix.len], or_prefix)) {
        return model_registry.isGeminiModelName(name);
    }
    return false;
}

// ---------- union Model ----------

pub const Model = union(enum) {
    deterministic: *test_models.DeterministicModel,
    deterministic_toolcall: *test_models.DeterministicToolcallModel,
    deterministic_response: *test_models.DeterministicResponseAPIToolcallModel,
    litellm: *litellm.LitellmModel,
    litellm_textbased: *litellm.LitellmTextbasedModel,
    litellm_response: *litellm_response.LitellmResponseModel,
    provider: *providers.ProviderModel,
    roulette: roulette.RouletteModel,
    interleaving: roulette.InterleavingModel,

    /// El modelo pide acciones como tool calls (varias por respuesta); los de
    /// texto parsean un único bloque de comando por respuesta.
    pub fn returnsToolCalls(self: Model) bool {
        return switch (self) {
            .litellm, .litellm_response, .deterministic_toolcall, .deterministic_response => true,
            .provider => |m| m.spec.sends_tools,
            .deterministic, .litellm_textbased, .roulette, .interleaving => false,
        };
    }

    pub fn query(self: Model, alloc: std.mem.Allocator, messages: []const Value, ib: anytype) anyerror!Value {
        return switch (self) {
            .deterministic => |m| m.query(alloc, messages, ib),
            .deterministic_toolcall => |m| m.query(alloc, messages, ib),
            .deterministic_response => |m| m.query(alloc, messages, ib),
            .litellm => |m| m.query(alloc, messages, ib),
            .litellm_textbased => |m| m.query(alloc, messages, ib),
            .litellm_response => |m| m.query(alloc, messages, ib),
            .provider => |m| m.query(alloc, messages, ib),
            .roulette => |m| m.query(alloc, messages, ib),
            .interleaving => |m| m.query(alloc, messages, ib),
        };
    }

    pub fn formatObservationMessages(self: Model, alloc: std.mem.Allocator, message: Value, outputs: []const Value, template_vars: ?Value) anyerror![]Value {
        return switch (self) {
            .deterministic => |m| m.formatObservationMessages(alloc, message, outputs, template_vars),
            .deterministic_toolcall => |m| m.formatObservationMessages(alloc, message, outputs, template_vars),
            .deterministic_response => |m| m.formatObservationMessages(alloc, message, outputs, template_vars),
            .litellm => |m| m.formatObservationMessages(alloc, message, outputs, template_vars),
            .litellm_textbased => |m| m.formatObservationMessages(alloc, message, outputs, template_vars),
            .litellm_response => |m| m.formatObservationMessages(alloc, message, outputs, template_vars),
            .provider => |m| m.formatObservationMessages(alloc, message, outputs, template_vars),
            .roulette => |m| m.formatObservationMessages(alloc, message, outputs, template_vars),
            .interleaving => |m| m.formatObservationMessages(alloc, message, outputs, template_vars),
        };
    }

    pub fn getTemplateVars(self: Model, alloc: std.mem.Allocator) anyerror!Value {
        return switch (self) {
            .deterministic => |m| m.getTemplateVars(alloc),
            .deterministic_toolcall => |m| m.getTemplateVars(alloc),
            .deterministic_response => |m| m.getTemplateVars(alloc),
            .litellm => |m| m.getTemplateVars(alloc),
            .litellm_textbased => |m| m.getTemplateVars(alloc),
            .litellm_response => |m| m.getTemplateVars(alloc),
            .provider => |m| m.getTemplateVars(alloc),
            .roulette => |m| m.getTemplateVars(alloc),
            .interleaving => |m| m.getTemplateVars(alloc),
        };
    }

    /// Fija la clave de prompt cache (afinidad de credencial en el gateway).
    /// La TUI la ata al id de la sesión: restaurar una sesión vuelve a la
    /// credencial donde su prefijo ya está cacheado. Sin HTTP, no hace nada.
    pub fn setPromptCacheKey(self: Model, alloc: std.mem.Allocator, key: []const u8) !void {
        switch (self) {
            .litellm => |m| m.opts.prompt_cache_key = try alloc.dupe(u8, key),
            .litellm_textbased => |m| m.inner.opts.prompt_cache_key = try alloc.dupe(u8, key),
            else => {},
        }
    }

    pub fn promptCacheKey(self: Model) []const u8 {
        return switch (self) {
            .litellm => |m| m.opts.prompt_cache_key,
            .litellm_textbased => |m| m.inner.opts.prompt_cache_key,
            else => "",
        };
    }

    pub fn activeCacheExpirySeconds(self: Model) ?f64 {
        return switch (self) {
            .litellm => |m| m.activeCacheExpirySeconds(),
            .litellm_textbased => |m| m.inner.activeCacheExpirySeconds(),
            else => null,
        };
    }

    pub fn releaseExplicitCache(self: Model, alloc: std.mem.Allocator, force: bool) void {
        switch (self) {
            .litellm => |m| m.releaseExplicitCache(alloc, force),
            .litellm_textbased => |m| m.inner.releaseExplicitCache(alloc, force),
            else => {},
        }
    }

    /// Texto del último error del proveedor ("HTTP 426: {...}"), o "" si el
    /// modelo no habla HTTP. El TUI lo usa para explicar un fallo REAL.
    pub fn lastProviderErrorText(self: Model) []const u8 {
        return switch (self) {
            .litellm => |m| m.lastProviderErrorText(),
            .litellm_textbased => |m| m.inner.lastProviderErrorText(),
            .litellm_response => |m| m.lastProviderErrorText(),
            .provider => |m| m.lastProviderErrorText(),
            else => "",
        };
    }

    /// Por dónde viajan los requests de este modelo (gateway local o ruta
    /// directa) y con qué clave: el TUI lo usa para no culpar al gateway de
    /// un 401 de z.ai. Sin HTTP, el contexto por defecto (el de siempre).
    pub fn errorContext(self: Model) model_registry.ErrorContext {
        return switch (self) {
            .litellm => |m| litellm.errorContextFor(m.opts.model_name, &m.env),
            .litellm_textbased => |m| litellm.errorContextFor(m.inner.opts.model_name, &m.inner.env),
            .litellm_response => |m| litellm.errorContextFor(m.opts.model_name, &m.env),
            .provider => |m| .{
                .gateway = false,
                .provider_label = m.opts.spec_name,
                .key_env = m.spec.auth_env,
                .key_present = litellm.envNonEmpty(&m.env, m.spec.auth_env),
            },
            else => .{},
        };
    }

    pub fn serialize(self: Model, alloc: std.mem.Allocator) anyerror!Value {
        return switch (self) {
            .deterministic => |m| m.serialize(alloc),
            .deterministic_toolcall => |m| m.serialize(alloc),
            .deterministic_response => |m| m.serialize(alloc),
            .litellm => |m| m.serialize(alloc),
            .litellm_textbased => |m| m.serialize(alloc),
            .litellm_response => |m| m.serialize(alloc),
            .provider => |m| m.serialize(alloc),
            .roulette => |m| m.serialize(alloc),
            .interleaving => |m| m.serialize(alloc),
        };
    }
};

// ---------- effort ----------

/// Config del modelo con el reasoning effort elegido. Va en `model_kwargs`,
/// que es lo que se fusiona en el body del request; en el nivel superior nadie
/// lo lee (bug real: el selector cambiaba solo la etiqueta). "auto" lo quita
/// para dejar el default del proveedor. Copia: la config original no cambia.
pub fn configWithReasoningEffort(alloc: std.mem.Allocator, cfg: Value, effort: []const u8) !Value {
    var top: std.json.ObjectMap = .empty;
    var kwargs: std.json.ObjectMap = .empty;
    if (cfg == .object) {
        var it = cfg.object.iterator();
        while (it.next()) |e| {
            // Clave heredada del bug: no debe sobrevivir arriba.
            if (std.mem.eql(u8, e.key_ptr.*, "reasoning_effort")) continue;
            if (std.mem.eql(u8, e.key_ptr.*, "model_kwargs")) {
                if (e.value_ptr.* == .object) {
                    var kit = e.value_ptr.object.iterator();
                    while (kit.next()) |k| try kwargs.put(alloc, k.key_ptr.*, k.value_ptr.*);
                }
                continue;
            }
            try top.put(alloc, e.key_ptr.*, e.value_ptr.*);
        }
    }
    if (std.mem.eql(u8, effort, "auto") or effort.len == 0) {
        _ = kwargs.orderedRemove("reasoning_effort");
    } else {
        try kwargs.put(alloc, "reasoning_effort", .{ .string = try alloc.dupe(u8, effort) });
    }
    try top.put(alloc, "model_kwargs", .{ .object = kwargs });
    return .{ .object = top };
}

// ---------- get_model ----------

pub const GetModelOptions = struct {
    /// Multitask de la TUI (el binario pasa su valor efectivo: flag, env o
    /// agent.multitask). Los CLIs batch corren en serie y no lo piden.
    multitask: bool = false,
};

pub fn getModel(
    alloc: std.mem.Allocator,
    input_model_name: ?[]const u8,
    config: *const Value,
    env: ?*const EnvMap,
    opts: GetModelOptions,
) anyerror!Model {
    var class_str: []const u8 = "";
    if (config.* == .object) {
        if (config.object.get("model_class")) |c| {
            if (c == .string) class_str = c.string;
        }
    }
    const kind = try resolveModelClass(class_str);
    const model_name = getModelName(alloc, input_model_name, config, env) catch |e| blk: {
        // los modelos de prueba deterministas no exigen nombre explicito
        if (e == error.NoDefaultModel and isDeterministicKind(kind)) break :blk try alloc.dupe(u8, "deterministic");
        return e;
    };

    // kwargs: config sin model_class / model_name
    var kwargs: std.json.ObjectMap = .empty;
    if (config.* == .object) {
        var it = config.object.iterator();
        while (it.next()) |e| {
            if (std.mem.eql(u8, e.key_ptr.*, "model_class")) continue;
            if (std.mem.eql(u8, e.key_ptr.*, "model_name")) continue;
            try kwargs.put(alloc, e.key_ptr.*, e.value_ptr.*);
        }
    }
    // inyección de marcadores cache_control=default_end (Anthropic y Gemini vía OpenRouter) si no está en el config
    if (usesCacheControlBreakpoints(model_name) and kwargs.get("set_cache_control") == null) {
        try kwargs.put(alloc, "set_cache_control", .{ .string = "default_end" });
    }
    const kv = Value{ .object = kwargs };
    const runtime = litellm.defaultRuntime();

    switch (kind) {
        .litellm => {
            const m = try litellm.LitellmModel.init(alloc, .{
                .model_name = model_name,
                .model_kwargs = kv.object.get("model_kwargs") orelse Value{ .object = std.json.ObjectMap.empty },
                .cost_tracking = litellm.strOf(kv.object.get("cost_tracking")),
                .search_tool = if (kv.object.get("search_tool")) |st| litellm.parseSearchTool(litellm.strOf(st)) else null,
                .litellm_model_registry = if (kv.object.get("litellm_model_registry")) |r| (if (r == .string) r.string else null) else null,
                .set_cache_control = if (kv.object.get("set_cache_control")) |s| (if (s == .string) s.string else null) else null,
                .format_error_template = if (litellm.strOf(kv.object.get("format_error_template")).len > 0) litellm.strOf(kv.object.get("format_error_template")) else litellm.DEFAULT_FORMAT_ERROR_TEMPLATE,
                .observation_template = if (litellm.strOf(kv.object.get("observation_template")).len > 0) litellm.strOf(kv.object.get("observation_template")) else litellm.DEFAULT_OBSERVATION_TEMPLATE,
                .multimodal_regex = litellm.strOf(kv.object.get("multimodal_regex")),
                .edit_tool = if (kv.object.get("edit_tool")) |et| (if (et == .bool) et.bool else false) else false,
                .todo_tool = if (kv.object.get("todo_tool")) |tt| (if (tt == .bool) tt.bool else false) else false,
                .multitask = opts.multitask,
                .replay_reasoning = if (kv.object.get("replay_reasoning")) |r| (if (r == .bool) r.bool else true) else true,
            }, env, runtime);
            return .{ .litellm = m };
        },
        .litellm_textbased => {
            const m = try litellm.LitellmTextbasedModel.init(alloc, .{
                .model_name = model_name,
                .model_kwargs = kv.object.get("model_kwargs") orelse Value{ .object = std.json.ObjectMap.empty },
                .cost_tracking = litellm.strOf(kv.object.get("cost_tracking")),
                .litellm_model_registry = if (kv.object.get("litellm_model_registry")) |r| (if (r == .string) r.string else null) else null,
                .set_cache_control = if (kv.object.get("set_cache_control")) |s| (if (s == .string) s.string else null) else null,
                .action_regex = if (litellm.strOf(kv.object.get("action_regex")).len > 0) litellm.strOf(kv.object.get("action_regex")) else litellm.TEXTBASED_DEFAULT_ACTION_REGEX,
                .format_error_template = if (litellm.strOf(kv.object.get("format_error_template")).len > 0) litellm.strOf(kv.object.get("format_error_template")) else actions_text.DEFAULT_FORMAT_ERROR_TEMPLATE,
                .observation_template = if (litellm.strOf(kv.object.get("observation_template")).len > 0) litellm.strOf(kv.object.get("observation_template")) else litellm.DEFAULT_OBSERVATION_TEMPLATE,
                .multimodal_regex = litellm.strOf(kv.object.get("multimodal_regex")),
            }, env, runtime);
            return .{ .litellm_textbased = m };
        },
        .litellm_response => {
            const m = try litellm_response.LitellmResponseModel.init(alloc, .{
                .model_name = model_name,
                .model_kwargs = kv.object.get("model_kwargs") orelse Value{ .object = std.json.ObjectMap.empty },
                .cost_tracking = litellm.strOf(kv.object.get("cost_tracking")),
                .format_error_template = if (litellm.strOf(kv.object.get("format_error_template")).len > 0) litellm.strOf(kv.object.get("format_error_template")) else litellm.DEFAULT_FORMAT_ERROR_TEMPLATE,
                .observation_template = if (litellm.strOf(kv.object.get("observation_template")).len > 0) litellm.strOf(kv.object.get("observation_template")) else litellm.DEFAULT_OBSERVATION_TEMPLATE,
                .multimodal_regex = litellm.strOf(kv.object.get("multimodal_regex")),
            }, env, runtime);
            return .{ .litellm_response = m };
        },
        .openrouter, .openrouter_textbased, .openrouter_response, .portkey, .portkey_response, .requesty => {
            const spec_name = switch (kind) {
                .openrouter => "openrouter",
                .openrouter_textbased => "openrouter_textbased",
                .openrouter_response => "openrouter_response",
                .portkey => "portkey",
                .portkey_response => "portkey_response",
                .requesty => "requesty",
                else => unreachable,
            };
            const m = try providers.ProviderModel.init(alloc, .{
                .spec_name = spec_name,
                .model_name = model_name,
                .model_kwargs = kv.object.get("model_kwargs") orelse Value{ .object = std.json.ObjectMap.empty },
                .cost_tracking = litellm.strOf(kv.object.get("cost_tracking")),
                .provider = if (kv.object.get("provider")) |p| (if (p == .string) p.string else null) else null,
                .litellm_model_name_override = if (kv.object.get("litellm_model_name_override")) |o| (if (o == .string) o.string else null) else null,
                .format_error_template = if (litellm.strOf(kv.object.get("format_error_template")).len > 0) litellm.strOf(kv.object.get("format_error_template")) else litellm.DEFAULT_FORMAT_ERROR_TEMPLATE,
                .action_regex = if (litellm.strOf(kv.object.get("action_regex")).len > 0) litellm.strOf(kv.object.get("action_regex")) else null,
                .multitask = opts.multitask,
            }, env, runtime);
            return .{ .provider = m };
        },
        .deterministic => {
            var cfg = try test_models.DeterministicConfig.fromValue(alloc, kv);
            cfg.model_name = model_name;
            return .{ .deterministic = try test_models.DeterministicModel.init(alloc, cfg) };
        },
    }
}
