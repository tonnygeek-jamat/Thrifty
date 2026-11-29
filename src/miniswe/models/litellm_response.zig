//! Clon de minisweagent/models/litellm_response_model.py.
const std = @import("std");
const Value = std.json.Value;
const EnvMap = std.process.Environ.Map;
const litellm = @import("litellm.zig");
const cache_control = @import("cache_control.zig");
const usage_tokens = @import("usage_tokens.zig");
const actions_toolcall_response = @import("actions_toolcall_response.zig");
const template = @import("../template.zig");
const fsutil = @import("../fsutil.zig");
const serialize_mod = @import("../serialize.zig");
const exceptions = @import("../exceptions.zig");
const retry_mod = @import("retry.zig");
const response_guard = @import("response_guard.zig");
const models_mod = @import("../models.zig");

const AUTH_HINT = " You can permanently set your API key with \x60mini-extra config set KEY VALUE\x60.";

pub const Options = struct {
    model_name: []const u8 = "",
    model_kwargs: Value = .{ .object = std.json.ObjectMap.empty },
    cost_tracking: []const u8 = "",
    format_error_template: []const u8 = "{{ error }}",
    observation_template: []const u8 = litellm.DEFAULT_OBSERVATION_TEMPLATE,
    multimodal_regex: []const u8 = "",
};

pub const LitellmResponseModel = struct {
    opts: Options,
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

    pub fn init(alloc: std.mem.Allocator, opts: Options, env: ?*const EnvMap, runtime: litellm.Runtime) !*LitellmResponseModel {
        const self = try alloc.create(LitellmResponseModel);
        const env_copy = if (env) |e| try e.clone(alloc) else EnvMap.init(alloc);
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
                .format_error_template = try alloc.dupe(u8, opts.format_error_template),
                .observation_template = try alloc.dupe(u8, opts.observation_template),
                .multimodal_regex = try alloc.dupe(u8, opts.multimodal_regex),
            },
            .env = env_copy,
            .runtime = runtime,
        };
        self.timeout_s = litellm.resolveHttpTimeout(self.opts.model_kwargs, &self.env);
        self.total_timeout_s = litellm.resolveHttpTotalTimeout(&self.env);
        return self;
    }

    fn costTrackingStrict(self: *const LitellmResponseModel) bool {
        return !std.mem.eql(u8, self.opts.cost_tracking, "ignore_errors");
    }

    pub fn lastCostError(self: *const LitellmResponseModel) []const u8 {
        return self.cost_error.get();
    }

    pub fn lastAuthErrorText(self: *const LitellmResponseModel) []const u8 {
        return self.auth_error.get();
    }

    pub fn lastProviderErrorText(self: *const LitellmResponseModel) []const u8 {
        return self.provider_error.get();
    }

    /// Cada query empieza sin el error del anterior: un 503 ya recuperado no
    /// puede explicar un SyntaxError de otro turno.
    pub fn clearErrors(self: *LitellmResponseModel) void {
        self.provider_error.clear();
        self.auth_error.clear();
        self.cost_error.clear();
    }

    /// aplanado stateless: objetos response -> sus output items sin extra.
    pub fn prepareMessagesForApi(self: *const LitellmResponseModel, alloc: std.mem.Allocator, messages: []const Value) ![]Value {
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

    fn calculateCost(self: *const LitellmResponseModel, alloc: std.mem.Allocator, response: Value) !f64 {
        _ = alloc;
        const usage = if (response == .object) response.object.get("usage") else null;
        const entry = litellm.registeredCostFor(self.opts.model_name) orelse {
            @constCast(self).cost_error.print(
                "Error calculating cost for model {s}: model not in cost registry, perhaps it's not registered?",
                .{self.opts.model_name},
            );
            if (self.costTrackingStrict()) return error.CostCalculationError;
            return 0;
        };
        return litellm.tokenCost(entry, usage_tokens.normalize(usage));
    }

    pub fn query(self: *LitellmResponseModel, alloc: std.mem.Allocator, messages: []const Value, ib: *const exceptions.InterruptBuffer) anyerror!Value {
        // Se limpia al ENTRAR (no al tener éxito): el motivo de un reintento
        // recuperado sigue legible tras esta llamada y nunca explica la
        // siguiente.
        self.clearErrors();
        // Corte antes de enviar: prefijo sin ruta en esta clase o clave que
        // falta (ruteo-proveedor-y-clave). Sin transporte.
        if (litellm.routeCutError(&self.provider_error, self.opts.model_name, &self.env)) |e| return e;
        const prepared = try self.prepareMessagesForApi(alloc, messages);
        var body: std.json.ObjectMap = .empty;
        try body.put(alloc, "model", .{ .string = litellm.apiModelName(self.opts.model_name) });
        var input_arr = std.json.Array.init(alloc);
        for (prepared) |m| try input_arr.append(m);
        try body.put(alloc, "input", .{ .array = input_arr });
        const summary_no_tools = cache_control.isSummaryNoTools();
        const summary_reuse_only = cache_control.isSummaryReuseOnly();
        if (!summary_no_tools) {
            var tools = std.json.Array.init(alloc);
            try tools.append(try actions_toolcall_response.bashToolResponseApi(alloc));
            try body.put(alloc, "tools", .{ .array = tools });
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
        const base = litellm.providerBaseUrl(self.opts.model_name, &self.env);
        const url = try std.fmt.allocPrint(alloc, "{s}/responses", .{base});
        const auth = try litellm.authHeaders(alloc, self.opts.model_name, &self.env);
        const req = litellm.Request{ .url = url, .headers = auth, .body = body_str, .cancel = &ib.abort, .timeout_s = self.timeout_s, .total_timeout_s = self.total_timeout_s, .retry = @constCast(&ib.retry), .keep_alive = litellm.keepAliveFrom(&self.env) };

        defer if (req.retry) |r| r.clear();
        var state = retry_mod.RetryState{ .policy = retry_mod.policyFromEnv(&self.env) };
        var timeouts: u32 = 0;
        var connection_failures: u32 = 0;
        var response: litellm.Response = undefined;
        while (true) {
            // Abort del usuario: ni el primer intento ni un reintento más.
            if (req.cancel) |c| if (c.load(.acquire)) return error.Aborted;
            if (self.runtime.transport.call(self.runtime.transport.ctx, alloc, req)) |resp| {
                if (resp.status == 200) {
                    response = resp;
                    break;
                }
                const api_err = litellm.classifyHttpError(resp.status);
                // El 429 guarda su cuerpo como cualquier status (cuota agotada
                // de z.ai incluida; ver LitellmModel.runTransport).
                self.provider_error.print("HTTP {d}: {s}", .{ resp.status, resp.body });
                if (resp.status == 429 and litellm.isZaiQuotaExhausted(resp.body)) {
                    return error.RateLimitError;
                }
                if (litellm.isAbortError(api_err)) {
                    if (api_err == .authentication_error) {
                        self.auth_error.setWithSuffix("Authentication failed: ", resp.body, "." ++ AUTH_HINT);
                    }
                    return litellm.apiErrorToZig(api_err);
                }
                const d = state.recordError(litellm.apiErrorToZig(api_err), struct {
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
                                self.provider_error.print("HTTP {d} (Retry-After {d}s): {s}", .{ resp.status, ra, resp.body });
                                return error.RateLimitError;
                            }
                            wait = @max(wait, @as(f64, @floatFromInt(ra)));
                        }
                        litellm.publishRetryShared(req.retry, state.attempt, state.policy.stop_after_attempt, wait, resp.status, .http);
                        self.runtime.waitRetry(wait, req.cancel);
                        litellm.sleptRetryShared(req.retry);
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
                        .retry_wait_s => |w| {
                            litellm.publishRetryShared(req.retry, state.attempt, state.policy.stop_after_attempt, w, 0, .timeout);
                            self.runtime.waitRetry(w, req.cancel);
                            litellm.sleptRetryShared(req.retry);
                        },
                    }
                    continue;
                }
                if (litellm.isInvalidUrlError(err)) {
                    self.provider_error.print("URL inválida {s}: {any}", .{ req.url, err });
                    return error.ApiConnectionError;
                }
                connection_failures += 1;
                self.provider_error.print("{s}", .{try litellm.connectionFailureText(alloc, err, req.url, &self.env)});
                if (connection_failures >= litellm.connection_attempt_cap) return error.ApiConnectionError;
                const d = state.recordError(error.ApiConnectionError, struct {
                    fn f(_: anyerror) bool {
                        return false;
                    }
                }.f);
                switch (d) {
                    .abort => |e| return e,
                    .give_up => |e| return e,
                    .retry_wait_s => |w| {
                        litellm.publishRetryShared(req.retry, state.attempt, state.policy.stop_after_attempt, w, 0, .connection);
                        self.runtime.waitRetry(w, req.cancel);
                        litellm.sleptRetryShared(req.retry);
                    },
                }
            }
        }

        // Un 200 cuyo JSON no es objeto es un error del proveedor, no un panic.
        const parsed = response_guard.parseObject(alloc, response.body) catch |e| {
            if (try response_guard.parseErrorText(alloc, response.body, e)) |text| self.provider_error.set(text);
            return e;
        };
        const cost = try self.calculateCost(alloc, parsed);
        try models_mod.globalStats().add(alloc, cost);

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
                const usage_ok = if (parsed == .object) parsed.object.get("usage") else null;
                try litellm.putUsageTokens(alloc, &extra, usage_ok);
                var out = try serialize_mod.deepCopy(alloc, parsed);
                try out.object.put(alloc, "extra", .{ .object = extra });
                return out;
            },
        }
    }

    pub fn formatObservationMessages(self: *const LitellmResponseModel, alloc: std.mem.Allocator, message: Value, outputs: []const Value, template_vars: ?Value) ![]Value {
        return actions_toolcall_response.formatToolcallObservationMessages(alloc, litellm.actionsOf(message), outputs, litellm.templateOverride(template_vars) orelse self.opts.observation_template, template_vars, "");
    }

    pub fn getTemplateVars(self: *const LitellmResponseModel, alloc: std.mem.Allocator) !Value {
        var vars: std.json.ObjectMap = .empty;
        try vars.put(alloc, "model_name", .{ .string = self.opts.model_name });
        try vars.put(alloc, "model_kwargs", self.opts.model_kwargs);
        try vars.put(alloc, "cost_tracking", .{ .string = self.opts.cost_tracking });
        return .{ .object = vars };
    }

    pub fn serialize(self: *const LitellmResponseModel, alloc: std.mem.Allocator) !Value {
        var model: std.json.ObjectMap = .empty;
        try model.put(alloc, "model_name", .{ .string = self.opts.model_name });
        try model.put(alloc, "model_kwargs", self.opts.model_kwargs);
        try model.put(alloc, "cost_tracking", .{ .string = self.opts.cost_tracking });
        return litellm.modelType(alloc, "minisweagent.models.litellm_response_model.LitellmResponseModel", model);
    }

    pub fn interface(self: *LitellmResponseModel) models_mod.Model {
        return .{ .litellm_response = self };
    }
};
