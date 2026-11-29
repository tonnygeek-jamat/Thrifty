//! Motor de modelos alternativos: openrouter (x3), requesty, portkey (x2).
//! Todos hablan el protocolo OpenAI via el cliente litellm del clon; los
//! DELTAS por proveedor (URLs, headers, usage.include, fuente de costo,
//! abort lists y mensajes de error) están pineados por contrato.
const std = @import("std");
const Value = std.json.Value;
const EnvMap = std.process.Environ.Map;
const litellm = @import("litellm.zig");
const cache_control = @import("cache_control.zig");
const usage_tokens = @import("usage_tokens.zig");
const actions_toolcall = @import("actions_toolcall.zig");
const actions_toolcall_response = @import("actions_toolcall_response.zig");
const actions_text = @import("actions_text.zig");
const anthropic_utils = @import("anthropic_utils.zig");
const template = @import("../template.zig");
const fsutil = @import("../fsutil.zig");
const serialize_mod = @import("../serialize.zig");
const exceptions = @import("../exceptions.zig");
const retry_mod = @import("retry.zig");
const response_guard = @import("response_guard.zig");
const models_mod = @import("../models.zig");
const utf8safe = @import("../utf8safe.zig");

pub const AuthStyle = enum { bearer };

pub const CostSource = enum {
    usage_cost,
    token_table_strict_positive,
    token_table_reconciled,
};

const requesty_headers = [_]litellm.Header{
    .{ .name = "HTTP-Referer", .value = "https://github.com/SWE-agent/mini-swe-agent" },
    .{ .name = "X-Title", .value = "mini-swe-agent" },
};

pub const Spec = struct {
    base_url: []const u8,
    auth_env: []const u8,
    auth_style: AuthStyle,
    usage_include: bool,
    cost_source: CostSource,
    requires_key_at_init: bool,
    extra_headers: []const litellm.Header,
    sends_tools: bool = true,
    applies_cache_control: bool = true,
    response_api: bool = false,
    default_action_regex: ?[]const u8 = null,
    default_format_error_template: ?[]const u8 = null,
    has_cost_tracking: bool,
    supports_provider: bool = false,
    model_type: []const u8,
};

pub fn specFor(name: []const u8) error{UnknownProvider}!Spec {
    if (std.mem.eql(u8, name, "openrouter")) return .{
        .base_url = "https://openrouter.ai/api/v1/chat/completions",
        .auth_env = "OPENROUTER_API_KEY",
        .auth_style = .bearer,
        .usage_include = true,
        .cost_source = .usage_cost,
        .requires_key_at_init = false,
        .extra_headers = &.{},
        .has_cost_tracking = true,
        .model_type = "minisweagent.models.openrouter_model.OpenRouterModel",
    };
    if (std.mem.eql(u8, name, "openrouter_textbased")) return .{
        .base_url = "https://openrouter.ai/api/v1/chat/completions",
        .auth_env = "OPENROUTER_API_KEY",
        .auth_style = .bearer,
        .usage_include = true,
        .cost_source = .usage_cost,
        .requires_key_at_init = false,
        .extra_headers = &.{},
        .sends_tools = false,
        .default_action_regex = litellm.TEXTBASED_DEFAULT_ACTION_REGEX,
        .default_format_error_template = actions_text.DEFAULT_FORMAT_ERROR_TEMPLATE,
        .has_cost_tracking = true,
        .model_type = "minisweagent.models.openrouter_textbased_model.OpenRouterTextbasedModel",
    };
    if (std.mem.eql(u8, name, "openrouter_response")) return .{
        .base_url = "https://openrouter.ai/api/v1/responses",
        .auth_env = "OPENROUTER_API_KEY",
        .auth_style = .bearer,
        .usage_include = false,
        .cost_source = .usage_cost,
        .requires_key_at_init = false,
        .extra_headers = &.{},
        .applies_cache_control = false,
        .response_api = true,
        .has_cost_tracking = true,
        .model_type = "minisweagent.models.openrouter_response_model.OpenRouterResponseModel",
    };
    if (std.mem.eql(u8, name, "requesty")) return .{
        .base_url = "https://router.requesty.ai/v1/chat/completions",
        .auth_env = "REQUESTY_API_KEY",
        .auth_style = .bearer,
        .usage_include = false,
        .cost_source = .usage_cost,
        .requires_key_at_init = false,
        .extra_headers = &requesty_headers,
        .has_cost_tracking = false,
        .model_type = "minisweagent.models.requesty_model.RequestyModel",
    };
    if (std.mem.eql(u8, name, "portkey")) return .{
        .base_url = "https://api.portkey.ai/v1/chat/completions",
        .auth_env = "PORTKEY_API_KEY",
        .auth_style = .bearer,
        .usage_include = false,
        .cost_source = .token_table_reconciled,
        .requires_key_at_init = true,
        .extra_headers = &.{},
        .has_cost_tracking = true,
        .supports_provider = true,
        .model_type = "minisweagent.models.portkey_model.PortkeyModel",
    };
    if (std.mem.eql(u8, name, "portkey_response")) return .{
        .base_url = "https://api.portkey.ai/v1/responses",
        .auth_env = "PORTKEY_API_KEY",
        .auth_style = .bearer,
        .usage_include = false,
        .cost_source = .token_table_strict_positive,
        .requires_key_at_init = true,
        .extra_headers = &.{},
        .applies_cache_control = false,
        .response_api = true,
        .has_cost_tracking = true,
        .supports_provider = false,
        .model_type = "minisweagent.models.portkey_response_model.PortkeyResponseModel",
    };
    return error.UnknownProvider;
}

// ---------- textos de error exactos ----------

pub fn authErrorText(alloc: std.mem.Allocator, spec_name: []const u8) ![]const u8 {
    const spec = try specFor(spec_name);
    return std.fmt.allocPrint(
        alloc,
        "Authentication failed. You can permanently set your API key with `mini-extra config set {s} YOUR_KEY`.",
        .{spec.auth_env},
    );
}

pub fn zeroCostErrorText(alloc: std.mem.Allocator, spec_name: []const u8, model_name: []const u8) ![]const u8 {
    if (std.mem.eql(u8, spec_name, "requesty")) {
        return std.fmt.allocPrint(
            alloc,
            "No cost information available from Requesty API for model {s}. Cost tracking is required but not provided by the API response.",
            .{model_name},
        );
    }
    return std.fmt.allocPrint(
        alloc,
        "No valid cost information available from OpenRouter API for model {s}. Set MSWEA_COST_TRACKING='ignore_errors' to disable cost tracking.",
        .{model_name},
    );
}

pub fn portkeyApiKeyErrorText(alloc: std.mem.Allocator) ![]const u8 {
    return std.fmt.allocPrint(alloc, "Portkey API key is required. Set it via the PORTKEY_API_KEY environment variable. You can permanently set it with `mini-extra config set PORTKEY_API_KEY YOUR_KEY`.", .{});
}

pub const PortkeyClientConfig = struct {
    api_key: []const u8,
    virtual_key: ?[]const u8 = null,
    provider: ?[]const u8 = null,
};

pub fn portkeyClientConfig(alloc: std.mem.Allocator, config: Value, env: *EnvMap) !PortkeyClientConfig {
    _ = alloc;
    var out = PortkeyClientConfig{
        .api_key = env.get("PORTKEY_API_KEY") orelse "",
    };
    if (env.get("PORTKEY_VIRTUAL_KEY")) |vk| {
        if (vk.len > 0) {
            out.virtual_key = vk;
            return out;
        }
    }
    if (config == .object) {
        if (config.object.get("provider")) |p| {
            if (p == .string) out.provider = p.string;
        }
    }
    return out;
}

pub fn isAbortError(spec_name: []const u8, err: anyerror) bool {
    if (std.mem.eql(u8, spec_name, "portkey") or std.mem.eql(u8, spec_name, "portkey_response")) {
        return err == error.TypeError or err == error.ValueError;
    }
    // openrouter*, requesty: abortan en auth
    return err == error.AuthenticationError;
}

// ---------- ProviderModel ----------

pub const Options = struct {
    spec_name: []const u8,
    model_name: []const u8 = "",
    model_kwargs: Value = .{ .object = std.json.ObjectMap.empty },
    cost_tracking: []const u8 = "",
    provider: ?[]const u8 = null,
    litellm_model_name_override: ?[]const u8 = null,
    format_error_template: []const u8 = "{{ error }}",
    action_regex: ?[]const u8 = null,
    /// Multitask de la TUI (ver litellm.parallelToolCallsFor).
    multitask: bool = false,
};

pub const ProviderModel = struct {
    opts: Options,
    spec: Spec,
    env: EnvMap,
    runtime: litellm.Runtime,
    /// Textos del último error, en memoria del propio modelo: el slice del
    /// allocator del query quedaba colgando cuando la compactación liberaba
    /// su arena. Se limpian al empezar cada request.
    cost_error: litellm.CostErrorSlot = .{},
    auth_error: litellm.ProviderErrorSlot = .{},
    provider_error: litellm.ProviderErrorSlot = .{},
    /// Plazo de inactividad de cada request (litellm.resolveHttpTimeout, fijado en init).
    timeout_s: u32 = litellm.default_http_timeout_s,
    /// Tope total de cada request (litellm.resolveHttpTotalTimeout, fijado en init).
    total_timeout_s: u32 = litellm.default_http_total_timeout_s,

    pub fn init(alloc: std.mem.Allocator, opts: Options, env: ?*const EnvMap, runtime: litellm.Runtime) !*ProviderModel {
        const spec = try specFor(opts.spec_name);
        const env_copy = if (env) |e| try e.clone(alloc) else EnvMap.init(alloc);
        if (spec.requires_key_at_init) {
            const key = env_copy.get(spec.auth_env) orelse return error.ValueError;
            if (key.len == 0) return error.ValueError;
        }
        const self = try alloc.create(ProviderModel);
        self.* = .{
            .opts = .{
                .spec_name = try alloc.dupe(u8, opts.spec_name),
                .model_name = try alloc.dupe(u8, opts.model_name),
                .model_kwargs = try serialize_mod.deepCopy(alloc, opts.model_kwargs),
                .cost_tracking = if (opts.cost_tracking.len > 0)
                    try alloc.dupe(u8, opts.cost_tracking)
                else if (env_copy.get("MSWEA_COST_TRACKING")) |ct|
                    try alloc.dupe(u8, ct)
                else
                    "",
                .provider = if (opts.provider) |p| try alloc.dupe(u8, p) else null,
                .litellm_model_name_override = if (opts.litellm_model_name_override) |o| try alloc.dupe(u8, o) else null,
                .format_error_template = blk_fmt: {
                    // el template por defecto del spec (p.ej. textbased) gana
                    // sobre el genérico "{{ error }}" del motor
                    if (spec.default_format_error_template) |d| {
                        if (opts.format_error_template.len == 0 or std.mem.eql(u8, opts.format_error_template, "{{ error }}")) {
                            break :blk_fmt try alloc.dupe(u8, d);
                        }
                    }
                    break :blk_fmt try alloc.dupe(u8, opts.format_error_template);
                },
                .action_regex = if (opts.action_regex) |ar| try alloc.dupe(u8, ar) else null,
                .multitask = opts.multitask,
            },
            .spec = spec,
            .env = env_copy,
            .runtime = runtime,
        };
        self.timeout_s = litellm.resolveHttpTimeout(self.opts.model_kwargs, &self.env);
        self.total_timeout_s = litellm.resolveHttpTotalTimeout(&self.env);
        return self;
    }

    fn ignoresCostErrors(self: *const ProviderModel) bool {
        return std.mem.eql(u8, self.opts.cost_tracking, "ignore_errors");
    }

    pub fn lastCostError(self: *const ProviderModel) []const u8 {
        return self.cost_error.get();
    }

    pub fn lastProviderErrorText(self: *const ProviderModel) []const u8 {
        return self.provider_error.get();
    }

    pub fn lastAuthErrorText(self: *const ProviderModel) []const u8 {
        return self.auth_error.get();
    }

    /// Cada query empieza sin el error del anterior: un 503 ya recuperado no
    /// puede explicar un SyntaxError de otro turno.
    pub fn clearErrors(self: *ProviderModel) void {
        self.provider_error.clear();
        self.auth_error.clear();
        self.cost_error.clear();
    }

    /// Responses API: aplana objetos response a sus output items (sin extra).
    pub fn flattenMessages(self: *const ProviderModel, alloc: std.mem.Allocator, messages: []const Value) ![]Value {
        _ = self;
        var out: std.ArrayList(Value) = .empty;
        for (messages) |m| {
            if (m != .object) continue;
            if (m.object.get("object")) |obj| {
                if (obj == .string and std.mem.eql(u8, obj.string, "response")) {
                    if (m.object.get("output")) |output| {
                        if (output == .array) {
                            for (output.array.items) |item| {
                                if (item != .object) continue;
                                var copy: std.json.ObjectMap = .empty;
                                var it = item.object.iterator();
                                while (it.next()) |e| {
                                    if (std.mem.eql(u8, e.key_ptr.*, "extra")) continue;
                                    try copy.put(alloc, e.key_ptr.*, e.value_ptr.*);
                                }
                                try out.append(alloc, .{ .object = copy });
                            }
                        }
                    }
                    continue;
                }
            }
            if (m != .object) continue;
            var copy: std.json.ObjectMap = .empty;
            var it = m.object.iterator();
            while (it.next()) |e| {
                if (std.mem.eql(u8, e.key_ptr.*, "extra")) continue;
                try copy.put(alloc, e.key_ptr.*, e.value_ptr.*);
            }
            try out.append(alloc, .{ .object = copy });
        }
        return out.items;
    }

    pub fn prepareMessagesForApi(self: *const ProviderModel, alloc: std.mem.Allocator, messages: []const Value) ![]Value {
        if (self.spec.response_api) {
            return self.flattenMessages(alloc, messages);
        }
        var out: std.ArrayList(Value) = .empty;
        for (messages) |m| {
            if (m != .object) continue;
            var copy: std.json.ObjectMap = .empty;
            var it = m.object.iterator();
            while (it.next()) |e| {
                if (std.mem.eql(u8, e.key_ptr.*, "extra")) continue;
                try copy.put(alloc, e.key_ptr.*, e.value_ptr.*);
            }
            try out.append(alloc, .{ .object = copy });
        }
        return out.items;
    }

    /// format_message del Responses API: message/input_text.
    pub fn formatMessage(self: *const ProviderModel, alloc: std.mem.Allocator, input: anytype) !Value {
        _ = self;
        const content_v: Value = if (@TypeOf(input.content) == Value) input.content else Value{ .string = try alloc.dupe(u8, input.content) };
        var msg: std.json.ObjectMap = .empty;
        try msg.put(alloc, "type", .{ .string = "message" });
        try msg.put(alloc, "role", .{ .string = try alloc.dupe(u8, input.role) });
        if (content_v == .string) {
            var content_item: std.json.ObjectMap = .empty;
            try content_item.put(alloc, "type", .{ .string = "input_text" });
            try content_item.put(alloc, "text", content_v);
            var content = std.json.Array.init(alloc);
            try content.append(.{ .object = content_item });
            try msg.put(alloc, "content", .{ .array = content });
        } else {
            try msg.put(alloc, "content", content_v);
        }
        if (@hasField(@TypeOf(input), "extra")) {
            const e = input.extra;
            const ev: ?Value = if (@TypeOf(e) == Value)
                (if (e == .null) @as(?Value, null) else @as(?Value, e))
            else
                @as(?Value, e);
            if (ev) |x| try msg.put(alloc, "extra", x);
        }
        return .{ .object = msg };
    }

    fn calculateCost(self: *ProviderModel, alloc: std.mem.Allocator, response: Value) !f64 {
        _ = alloc;
        const usage = if (response == .object) response.object.get("usage") else null;
        switch (self.spec.cost_source) {
            .usage_cost => {
                const cost = litellm.floatOf(if (usage) |u| (if (u == .object) u.object.get("cost") else null) else null);
                if (cost != null and cost.? > 0) return cost.?;
                if (self.ignoresCostErrors()) return 0;
                if (std.mem.eql(u8, self.opts.spec_name, "requesty")) {
                    @constCast(self).cost_error.print("No cost information available from Requesty API for model {s}. Cost tracking is required but not provided by the API response.", .{self.opts.model_name});
                } else {
                    @constCast(self).cost_error.print("No valid cost information available from OpenRouter API for model {s}. Set MSWEA_COST_TRACKING='ignore_errors' to disable cost tracking.", .{self.opts.model_name});
                }
                if (std.mem.eql(u8, self.opts.spec_name, "requesty")) {
                    return error.ApiError; // retryable en Python
                }
                return error.CostCalculationError;
            },
            .token_table_reconciled => {
                var tokens = usage_tokens.normalize(usage);
                const total: ?i64 = litellm.intOf(if (usage) |u| (if (u == .object) u.object.get("total_tokens") else null) else null);
                if (total) |t| {
                    const completion: i64 = @intCast(tokens.completion);
                    const prompt: i64 = @intCast(tokens.prompt);
                    const reconciled = t -| prompt -| completion;
                    if (reconciled != 0) {
                        tokens.prompt = @intCast(@max(0, t -| completion));
                    }
                }
                const cost_model = self.opts.litellm_model_name_override orelse self.opts.model_name;
                const entry = litellm.registeredCostFor(cost_model) orelse {
                    @constCast(self).cost_error.print("Error calculating cost for model {s}: model not in cost registry, perhaps it's not registered?", .{cost_model});
                    if (self.ignoresCostErrors()) return 0;
                    return error.CostCalculationError;
                };
                return litellm.tokenCost(entry, tokens);
            },
            .token_table_strict_positive => {
                const tokens = usage_tokens.normalize(usage);
                const entry = litellm.registeredCostFor(self.opts.model_name) orelse {
                    @constCast(self).cost_error.print("Error calculating cost for model {s}: model not in cost registry, perhaps it's not registered?", .{self.opts.model_name});
                    if (self.ignoresCostErrors()) return 0;
                    return error.CostCalculationError;
                };
                const cost = litellm.tokenCost(entry, tokens);
                if (cost <= 0 and !self.ignoresCostErrors()) {
                    @constCast(self).cost_error.print("Error calculating cost for model {s}: cost must be positive.", .{self.opts.model_name});
                    return error.CostCalculationError;
                }
                return cost;
            },
        }
    }

    fn runTransport(self: *ProviderModel, alloc: std.mem.Allocator, req: litellm.Request) anyerror!litellm.Response {
        // Se limpia al ENTRAR (no al tener éxito): el motivo de un reintento
        // recuperado sigue legible tras esta llamada y nunca explica la
        // siguiente.
        self.provider_error.clear();
        self.auth_error.clear();
        var state = retry_mod.RetryState{ .policy = retry_mod.policyFromEnv(&self.env) };
        var timeouts: u32 = 0;
        while (true) {
            // Abort del usuario: ni el primer intento ni un reintento más.
            if (req.cancel) |c| if (c.load(.acquire)) return error.Aborted;
            if (self.runtime.transport.call(self.runtime.transport.ctx, alloc, req)) |resp| {
                if (resp.status == 200) return resp;
                const safe_body = try utf8safe.sanitizeDupe(alloc, resp.body);
                defer alloc.free(safe_body);
                const api_err = if (resp.status == 400 and litellm.bodyMentionsContextOverflow(resp.body))
                    litellm.ApiError.context_window_exceeded_error
                else
                    litellm.classifyHttpError(resp.status);
                const zig_err = litellm.apiErrorToZig(api_err);
                if (resp.status == 429) {
                    if (litellm.isZaiQuotaExhausted(resp.body)) {
                        self.provider_error.print("HTTP 429: {s}", .{safe_body});
                        return error.RateLimitError;
                    }
                    self.provider_error.set("Rate limit exceeded");
                } else {
                    self.provider_error.print("HTTP {d}: {s}", .{ resp.status, safe_body });
                }
                const abort_auth = api_err == .authentication_error and isAbortError(self.opts.spec_name, zig_err);
                const abort_non_retryable = api_err != .authentication_error and (isAbortError(self.opts.spec_name, zig_err) or litellm.isAbortError(api_err));
                if (abort_auth or abort_non_retryable) {
                    if (api_err == .authentication_error) {
                        const spec = try specFor(self.opts.spec_name);
                        self.auth_error.print("Authentication failed. You can permanently set your API key with `mini-extra config set {s} YOUR_KEY`.", .{spec.auth_env});
                    }
                    return zig_err;
                }
                const d = state.recordError(zig_err, struct {
                    fn f(_: anyerror) bool {
                        return false;
                    }
                }.f);
                switch (d) {
                    .abort => |e| return e,
                    .give_up => |e| return e,
                    .retry_wait_s => |w| {
                        var wait = w;
                        if ((resp.status == 429 or resp.status == 503 or resp.status == 529) and resp.retry_after_s != null) {
                            const ra = resp.retry_after_s.?;
                            if (ra > litellm.max_retry_after_s) {
                                self.provider_error.print("HTTP {d} (Retry-After {d}s): {s}", .{ resp.status, ra, safe_body });
                                return error.RateLimitError;
                            }
                            wait = @max(wait, @as(f64, @floatFromInt(ra)));
                        }
                        self.runtime.waitRetry(wait, req.cancel);
                    },
                }
            } else |err| {
                if (err == error.Aborted) return error.Aborted;
                if (req.cancel) |c| if (c.load(.acquire)) return error.Aborted;
                // Plazo vencido: un reintento como mucho (si no, 10 × 600 s).
                if (litellm.isTransportTimeout(err)) {
                    timeouts += 1;
                    litellm.printTimeoutText(&self.provider_error, err, req);
                    if (timeouts >= litellm.max_timeouts_per_query) return error.TimeoutError;
                    const d = state.recordError(error.TimeoutError, struct {
                        fn f(_: anyerror) bool {
                            return false;
                        }
                    }.f);
                    switch (d) {
                        .abort => |e| return e,
                        .give_up => |e| return e,
                        .retry_wait_s => |w| self.runtime.waitRetry(w, req.cancel),
                    }
                    continue;
                }
                self.provider_error.print("Request failed: {any}", .{err});
                const d = state.recordError(error.ApiConnectionError, struct {
                    fn f(_: anyerror) bool {
                        return false;
                    }
                }.f);
                switch (d) {
                    .abort => |e| return e,
                    .give_up => |e| return e,
                    .retry_wait_s => |w| self.runtime.waitRetry(w, req.cancel),
                }
            }
        }
    }

    pub fn query(self: *ProviderModel, alloc: std.mem.Allocator, messages: []const Value, ib: *const exceptions.InterruptBuffer) anyerror!Value {
        // Como en LitellmModel: cada query empieza sin el error del anterior
        // (el cost_error se limpia aquí y no dentro de calculateCost, que los
        // tests llaman suelto).
        self.clearErrors();
        const prepared = try self.prepareMessagesForApi(alloc, messages);
        var body: std.json.ObjectMap = .empty;
        try body.put(alloc, "model", .{ .string = litellm.apiModelName(self.opts.model_name) });
        const summary_no_tools = cache_control.isSummaryNoTools();
        const summary_reuse_only = cache_control.isSummaryReuseOnly();
        if (self.spec.response_api) {
            var input_arr = std.json.Array.init(alloc);
            for (prepared) |m| try input_arr.append(m);
            try body.put(alloc, "input", .{ .array = input_arr });
            if (self.spec.sends_tools and !summary_no_tools) {
                var tools = std.json.Array.init(alloc);
                try tools.append(try actions_toolcall_response.bashToolResponseApi(alloc));
                try body.put(alloc, "tools", .{ .array = tools });
            }
        } else {
            var msgs_arr = std.json.Array.init(alloc);
            for (prepared) |m| try msgs_arr.append(m);
            try body.put(alloc, "messages", .{ .array = msgs_arr });
            if (self.spec.sends_tools and !summary_no_tools) {
                var tools = std.json.Array.init(alloc);
                try tools.append(try actions_toolcall.bashTool(alloc));
                try body.put(alloc, "tools", .{ .array = tools });
                if (litellm.parallelToolCallsFor(self.opts.model_name, self.opts.multitask)) |parallel| {
                    try body.put(alloc, "parallel_tool_calls", .{ .bool = parallel });
                }
            }
        }
        if (self.spec.usage_include) {
            var usage_obj: std.json.ObjectMap = .empty;
            try usage_obj.put(alloc, "include", .{ .bool = true });
            try body.put(alloc, "usage", .{ .object = usage_obj });
        }
        if (self.opts.model_kwargs == .object) {
            var it = self.opts.model_kwargs.object.iterator();
            while (it.next()) |e| {
                if (litellm.isLitellmInternalParam(e.key_ptr.*)) continue;
                if ((summary_no_tools or summary_reuse_only) and std.mem.eql(u8, e.key_ptr.*, "tool_choice")) continue;
                try body.put(alloc, e.key_ptr.*, e.value_ptr.*);
            }
        }
        const body_str = try template.tojson(alloc, .{ .object = body });

        var headers: std.ArrayList(litellm.Header) = .empty;
        if (self.env.get(self.spec.auth_env)) |key| {
            const val = try std.fmt.allocPrint(alloc, "Bearer {s}", .{key});
            try headers.append(alloc, .{ .name = "authorization", .value = val });
        }
        for (self.spec.extra_headers) |h| try headers.append(alloc, h);
        const req = litellm.Request{ .url = self.spec.base_url, .headers = headers.items, .body = body_str, .cancel = &ib.abort, .timeout_s = self.timeout_s, .total_timeout_s = self.total_timeout_s, .keep_alive = litellm.keepAliveFrom(&self.env) };

        const response = try self.runTransport(alloc, req);
        // Un 200 cuyo JSON no es objeto es un error del proveedor, no un panic.
        const parsed = response_guard.parseObject(alloc, response.body) catch |e| {
            if (try response_guard.parseErrorText(alloc, response.body, e)) |text| self.provider_error.set(text);
            return e;
        };
        const cost = try self.calculateCost(alloc, parsed);
        try models_mod.globalStats().add(alloc, cost);

        if (self.spec.response_api) {
            const finish_reason = try actions_toolcall_response.finishReasonFromResponsesApi(alloc, parsed);
            var kwargs: std.json.ObjectMap = .empty;
            if (finish_reason) |fr| {
                try kwargs.put(alloc, "finish_reason", .{ .string = fr });
            }
            var items: []const Value = &.{};
            if (parsed == .object) {
                if (parsed.object.get("output")) |o| {
                    if (o == .array) items = o.array.items;
                }
            }
            const parsed_actions = try actions_toolcall_response.parseToolcallActionsResponse(
                alloc,
                items,
                self.opts.format_error_template,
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
                    try extra.put(alloc, "timestamp", .{ .float = fsutil.nowF64() });
                    try litellm.putUsageTokens(alloc, &extra, if (parsed == .object) parsed.object.get("usage") else null);
                    var out = try serialize_mod.deepCopy(alloc, parsed);
                    try out.object.put(alloc, "extra", .{ .object = extra });
                    return out;
                },
            }
        }

        if (parsed != .object) {
            return error.InvalidProviderResponse;
        }

        const choices = parsed.object.get("choices") orelse Value{ .array = std.json.Array.init(alloc) };
        const first = if (choices == .array and choices.array.items.len > 0) choices.array.items[0] else Value{ .object = std.json.ObjectMap.empty };
        const message = if (first == .object) first.object.get("message") orelse Value{ .object = std.json.ObjectMap.empty } else Value{ .object = std.json.ObjectMap.empty };
        const finish_reason = litellm.strOf(if (first == .object) first.object.get("finish_reason") else null);
        var kwargs: std.json.ObjectMap = .empty;
        if (finish_reason.len > 0) {
            try kwargs.put(alloc, "finish_reason", .{ .string = finish_reason });
        }

        if (self.spec.default_action_regex != null) {
            // textbased: parse por regex sobre el content
            const content = litellm.strOf(if (message == .object) message.object.get("content") else null);
            const action_regex = self.opts.action_regex orelse self.spec.default_action_regex.?;
            const fmt_tpl = if (self.opts.format_error_template.len > 0) self.opts.format_error_template else self.spec.default_format_error_template.?;
            const parsed_actions = try actions_text.parseRegexActions(
                alloc,
                content,
                action_regex,
                fmt_tpl,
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
                    try litellm.putUsageTokens(alloc, &extra, if (parsed == .object) parsed.object.get("usage") else null);
                    var out: std.json.ObjectMap = .empty;
                    try out.put(alloc, "role", .{ .string = "assistant" });
                    try out.put(alloc, "content", .{ .string = try alloc.dupe(u8, content) });
                    try out.put(alloc, "extra", .{ .object = extra });
                    return .{ .object = out };
                },
            }
        }

        // chat con toolcalls
        var calls: []const Value = &.{};
        if (message == .object) {
            if (message.object.get("tool_calls")) |tc| {
                if (tc == .array) calls = tc.array.items;
            }
        }
        const parsed_actions = try actions_toolcall.parseToolcallActions(alloc, calls, self.opts.format_error_template, if (kwargs.count() > 0) Value{ .object = kwargs } else null);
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
                try litellm.putUsageTokens(alloc, &extra, if (parsed == .object) parsed.object.get("usage") else null);
                var out: std.json.ObjectMap = .empty;
                try out.put(alloc, "role", .{ .string = "assistant" });
                if (message == .object) {
                    if (message.object.get("content")) |c| try out.put(alloc, "content", c);
                    if (message.object.get("tool_calls")) |tc| try out.put(alloc, "tool_calls", tc);
                }
                try out.put(alloc, "extra", .{ .object = extra });
                return .{ .object = out };
            },
        }
    }

    pub fn formatObservationMessages(self: *const ProviderModel, alloc: std.mem.Allocator, message: Value, outputs: []const Value, template_vars: ?Value) ![]Value {
        const tpl = litellm.templateOverride(template_vars) orelse litellm.DEFAULT_OBSERVATION_TEMPLATE;
        if (self.spec.response_api) {
            return actions_toolcall_response.formatToolcallObservationMessages(alloc, litellm.actionsOf(message), outputs, tpl, template_vars, "");
        }
        if (self.spec.default_action_regex != null) {
            return actions_text.formatObservationMessages(alloc, outputs, tpl, template_vars, "");
        }
        return actions_toolcall.formatToolcallObservationMessages(alloc, litellm.actionsOf(message), outputs, tpl, template_vars, "");
    }

    pub fn getTemplateVars(self: *const ProviderModel, alloc: std.mem.Allocator) !Value {
        var vars: std.json.ObjectMap = .empty;
        try vars.put(alloc, "model_name", .{ .string = self.opts.model_name });
        try vars.put(alloc, "model_kwargs", self.opts.model_kwargs);
        return .{ .object = vars };
    }

    pub fn serialize(self: *const ProviderModel, alloc: std.mem.Allocator) !Value {
        var model: std.json.ObjectMap = .empty;
        try model.put(alloc, "model_name", .{ .string = self.opts.model_name });
        try model.put(alloc, "model_kwargs", self.opts.model_kwargs);
        if (self.opts.provider) |p| {
            try model.put(alloc, "provider", .{ .string = p });
        }
        if (self.opts.litellm_model_name_override) |o| {
            try model.put(alloc, "litellm_model_name_override", .{ .string = o });
        }
        return litellm.modelType(alloc, self.spec.model_type, model);
    }

    pub fn interface(self: *ProviderModel) models_mod.Model {
        return .{ .provider = self };
    }
};
