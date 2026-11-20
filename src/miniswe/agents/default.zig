//! Clon de minisweagent/agents/default.py.
const std = @import("std");
const Value = std.json.Value;
const EnvMap = std.process.Environ.Map;
const exceptions = @import("../exceptions.zig");
const template = @import("../template.zig");
const fsutil = @import("../fsutil.zig");
const serialize_mod = @import("../serialize.zig");
const litellm = @import("../models/litellm.zig");
const models_mod = @import("../models.zig");
const environments = @import("../environments.zig");

pub const AGENT_TYPE_NAME = "minisweagent.agents.default.DefaultAgent";

pub const AgentConfig = struct {
    system_template: []const u8 = "",
    instance_template: []const u8 = "",
    step_limit: i64 = 0,
    cost_limit: f64 = 3.0,
    wall_time_limit_seconds: i64 = 0,
    max_consecutive_format_errors: i64 = 3,
    output_path: ?[]const u8 = null,
    /// Template de observación del config fuente (sección model del yaml);
    /// se inyecta como variable al renderizar observaciones. No forma parte
    /// del dump de 7 claves (upstream lo lleva el modelo).
    observation_template: ?[]const u8 = null,
    /// Bloque que se ANEXA al system prompt solo cuando el buscador unificado
    /// esta encendido (MSWEA_SEARCH_TOOL=grepy). Vive en el YAML para que la
    /// redaccion sea configurable sin tocar codigo.
    search_template: ?[]const u8 = null,
    /// System prompt propio de la TUI (`tui/config/system_prompt.zig`); sin
    /// él la TUI usa el de fábrica. El flujo batch no lo lee.
    tui_system_template: ?[]const u8 = null,
    /// Modo de ejecución: "confirm" (pide confirmación) o "yolo" (sin confirmación).
    mode: []const u8 = "confirm",
    /// Guard de la TUI: solo los comandos destructivos piden confirmación.
    /// La configuración puede apagarlo con `agent.guard_destructive: false`.
    guard_destructive: bool = true,
    /// Vista previa del razonamiento bajo «• Thinking» en la TUI (pide el
    /// request en streaming). `agent.show_thinking: false` la apaga.
    show_thinking: bool = true,
    /// Format error propio de la TUI (`tui/config/format_error.zig`); sin él
    /// la TUI usa el de fábrica. El flujo batch sigue con el del modelo.
    tui_format_error_template: ?[]const u8 = null,
    /// Ejecución paralela de comandos de lectura (MULTITASK).
    multitask: ?bool = null,

    pub fn fromValue(alloc: std.mem.Allocator, v: Value) !AgentConfig {
        if (v != .object) return .{};
        const o = v.object;
        const sys = litellm.strOf(o.get("system_template"));
        const inst = litellm.strOf(o.get("instance_template"));
        const outp = litellm.strOf(o.get("output_path"));
        const sl = litellm.intOf(o.get("step_limit"));
        const wt = litellm.intOf(o.get("wall_time_limit_seconds"));
        const mfe = litellm.intOf(o.get("max_consecutive_format_errors"));
        const mode_str = litellm.strOf(o.get("mode"));
        const guard_value = o.get("guard_destructive");
        const thinking_value = o.get("show_thinking");
        return .{
            .system_template = try alloc.dupe(u8, sys),
            .instance_template = try alloc.dupe(u8, inst),
            .step_limit = sl orelse 0,
            .cost_limit = litellm.floatOf(o.get("cost_limit")) orelse 3.0,
            .wall_time_limit_seconds = wt orelse 0,
            .max_consecutive_format_errors = mfe orelse 3,
            .output_path = if (outp.len > 0) try alloc.dupe(u8, outp) else null,
            .observation_template = if (litellm.strOf(o.get("observation_template")).len > 0)
                try alloc.dupe(u8, litellm.strOf(o.get("observation_template")))
            else
                null,
            .search_template = if (litellm.strOf(o.get("search_template")).len > 0)
                try alloc.dupe(u8, litellm.strOf(o.get("search_template")))
            else
                null,
            .tui_system_template = if (litellm.strOf(o.get("tui_system_template")).len > 0)
                try alloc.dupe(u8, litellm.strOf(o.get("tui_system_template")))
            else
                null,
            .mode = if (mode_str.len > 0) try alloc.dupe(u8, mode_str) else try alloc.dupe(u8, "confirm"),
            .guard_destructive = if (guard_value) |guard| guard == .bool and guard.bool else true,
            .show_thinking = if (thinking_value) |thinking| !(thinking == .bool and !thinking.bool) else true,
            .tui_format_error_template = if (litellm.strOf(o.get("tui_format_error_template")).len > 0)
                try alloc.dupe(u8, litellm.strOf(o.get("tui_format_error_template")))
            else
                null,
            .multitask = if (o.get("multitask")) |m| (if (m == .bool) m.bool else null) else null,
        };
    }

    pub fn dump(self: AgentConfig, alloc: std.mem.Allocator) !Value {
        var o: std.json.ObjectMap = .empty;
        try o.put(alloc, "system_template", .{ .string = self.system_template });
        try o.put(alloc, "instance_template", .{ .string = self.instance_template });
        try o.put(alloc, "step_limit", .{ .integer = self.step_limit });
        try o.put(alloc, "cost_limit", .{ .float = self.cost_limit });
        try o.put(alloc, "wall_time_limit_seconds", .{ .integer = self.wall_time_limit_seconds });
        try o.put(alloc, "max_consecutive_format_errors", .{ .integer = self.max_consecutive_format_errors });
        try o.put(alloc, "output_path", if (self.output_path) |p| Value{ .string = p } else Value{ .null = {} });
        return .{ .object = o };
    }
};

fn floatOfExtra(v: Value) ?f64 {
    if (v == .object) {
        if (v.object.get("extra")) |extra| {
            if (extra == .object) return litellm.floatOf(extra.object.get("cost"));
        }
    }
    return null;
}

pub const StepHook = struct {
    ctx: *anyopaque,
    pre_step: *const fn (ctx: *anyopaque, agent: *DefaultAgent) void,
};

pub const DefaultAgent = struct {
    model: models_mod.Model,
    environment: environments.Environment,
    config: AgentConfig,
    messages: std.ArrayList(Value) = .empty,
    n_calls: u64 = 0,
    cost: f64 = 0,
    ib: exceptions.InterruptBuffer = .{},
    consecutive_format_errors: i64 = 0,
    start: f64 = 0,
    task: []const u8 = "",
    exit_status: ?[]const u8 = null,
    submission: []const u8 = "",
    exit_messages: []const Value = &.{},
    /// Hook de progreso por paso (runners batch): se invoca ANTES de cada
    /// step con el agente (equivalente de ProgressTrackingAgent upstream).
    step_hook: ?StepHook = null,
    /// Vars extra de template (p.ej. {"instance": {...}} en programbench).
    extra_template_vars: Value = .{ .null = {} },

    pub fn init(alloc: std.mem.Allocator, model: models_mod.Model, environment: environments.Environment, config: AgentConfig) !*DefaultAgent {
        const self = try alloc.create(DefaultAgent);
        self.* = .{
            .model = model,
            .environment = environment,
            .config = .{
                .system_template = try alloc.dupe(u8, config.system_template),
                .instance_template = try alloc.dupe(u8, config.instance_template),
                .step_limit = config.step_limit,
                .cost_limit = config.cost_limit,
                .wall_time_limit_seconds = config.wall_time_limit_seconds,
                .max_consecutive_format_errors = config.max_consecutive_format_errors,
                .output_path = if (config.output_path) |p| try alloc.dupe(u8, p) else null,
                .observation_template = if (config.observation_template) |t| try alloc.dupe(u8, t) else null,
                .search_template = if (config.search_template) |s| try alloc.dupe(u8, s) else null,
                .tui_system_template = if (config.tui_system_template) |t| try alloc.dupe(u8, t) else null,
                .tui_format_error_template = if (config.tui_format_error_template) |t| try alloc.dupe(u8, t) else null,
                .mode = try alloc.dupe(u8, config.mode),
                .guard_destructive = config.guard_destructive,
                .show_thinking = config.show_thinking,
                .multitask = config.multitask,
            },
            .start = fsutil.nowF64(),
        };
        return self;
    }

    pub fn addMessages(self: *DefaultAgent, alloc: std.mem.Allocator, msgs: []const Value) !void {
        for (msgs) |m| try self.messages.append(alloc, m);
    }

    /// query del modelo con facturación (también en interrupciones).
    pub fn query(self: *DefaultAgent, alloc: std.mem.Allocator) anyerror!Value {
        const msg = self.model.query(alloc, self.messages.items, &self.ib) catch |err| {
            self.n_calls += 1;
            if (self.ib.take()) |interrupt| {
                if (interrupt.messages.len > 0) {
                    if (floatOfExtra(interrupt.messages[0])) |c| self.cost += c;
                }
                self.exit_messages = interrupt.messages;
            }
            return err;
        };
        self.n_calls += 1;
        if (floatOfExtra(msg)) |c| self.cost += c;
        try self.messages.append(alloc, msg);
        return msg;
    }

    pub fn step(self: *DefaultAgent, alloc: std.mem.Allocator) anyerror!void {
        const msg = self.query(alloc) catch |err| {
            if (err == error.FormatError) {
                self.consecutive_format_errors += 1;
                for (self.exit_messages) |m| try self.messages.append(alloc, m);
                if (self.config.max_consecutive_format_errors > 0 and
                    self.consecutive_format_errors >= self.config.max_consecutive_format_errors)
                {
                    return error.RepeatedFormatError;
                }
                return;
            }
            return err;
        };
        self.consecutive_format_errors = 0;
        const actions = litellm.actionsOf(msg);
        if (actions.len == 0) return;
        var outputs: std.ArrayList(Value) = .empty;
        for (actions) |action| {
            var cmd: std.json.ObjectMap = .empty;
            try cmd.put(alloc, "command", action.object.get("command") orelse Value{ .string = "" });
            const out = try self.environment.execute(alloc, .{ .object = cmd }, "", null, &self.ib);
            if (self.ib.take()) |interrupt| {
                self.exit_messages = interrupt.messages;
                return interrupt.err;
            }
            try outputs.append(alloc, out);
        }
        var obs_vars = try self.getTemplateVars(alloc, null);
        if (self.config.observation_template) |t| {
            try obs_vars.object.put(alloc, "observation_template", .{ .string = t });
        }
        const obs = try self.model.formatObservationMessages(alloc, msg, outputs.items, obs_vars);
        try self.addMessages(alloc, obs);
    }

    pub fn getTemplateVars(self: *DefaultAgent, alloc: std.mem.Allocator, env_extra: ?*EnvMap) !Value {
        _ = env_extra;
        var vars: std.json.ObjectMap = .empty;
        const evars = try self.environment.getTemplateVars(alloc);
        if (evars == .object) {
            var eit = evars.object.iterator();
            while (eit.next()) |e| try vars.put(alloc, e.key_ptr.*, e.value_ptr.*);
        }
        const cfg_dump = try self.config.dump(alloc);
        var it = cfg_dump.object.iterator();
        while (it.next()) |e| try vars.put(alloc, e.key_ptr.*, e.value_ptr.*);
        try vars.put(alloc, "task", .{ .string = self.task });
        try vars.put(alloc, "n_model_calls", .{ .integer = @intCast(self.n_calls) });
        try vars.put(alloc, "model_cost", .{ .float = self.cost });
        const elapsed: i64 = @intFromFloat(fsutil.nowF64() - self.start);
        try vars.put(alloc, "elapsed_seconds", .{ .integer = elapsed });
        const mvars = try self.model.getTemplateVars(alloc);
        if (mvars == .object) {
            var mit = mvars.object.iterator();
            while (mit.next()) |e| try vars.put(alloc, e.key_ptr.*, e.value_ptr.*);
        }
        if (self.extra_template_vars == .object) {
            var xit = self.extra_template_vars.object.iterator();
            while (xit.next()) |e| try vars.put(alloc, e.key_ptr.*, e.value_ptr.*);
        }
        return .{ .object = vars };
    }

    pub fn renderTemplate(self: *DefaultAgent, alloc: std.mem.Allocator, tpl: []const u8) ![]const u8 {
        const vars = try self.getTemplateVars(alloc, null);
        return template.render(alloc, tpl, vars);
    }

    fn elapsedSeconds(self: *const DefaultAgent) f64 {
        return fsutil.nowF64() - self.start;
    }

    pub fn run(self: *DefaultAgent, alloc: std.mem.Allocator, task: []const u8, env_extra: ?*EnvMap) anyerror!Value {
        self.task = try self.allocDupTask(alloc, task);
        self.messages = .empty;
        var vars = try self.getTemplateVars(alloc, env_extra);
        try vars.object.put(alloc, "task", .{ .string = self.task });
        const system = try template.render(alloc, self.config.system_template, vars);
        const instance = try template.render(alloc, self.config.instance_template, vars);
        try self.addMessages(alloc, &[_]Value{
            try msgOf(alloc, "system", system),
            try msgOf(alloc, "user", instance),
        });

        var exit_err: ?anyerror = null;
        run_loop: while (true) {
            if (self.step_hook) |hook| hook.pre_step(hook.ctx, self);
            self.step(alloc) catch |err| {
                if (exceptions.errorToStatus(err)) |st| {
                    self.exit_status = exceptions.statusName(st);
                    if (st == .submitted) {
                        if (self.exit_messages.len > 0) {
                            if (self.exit_messages[0].object.get("extra")) |ex| {
                                if (ex == .object) {
                                    self.submission = litellm.strOf(ex.object.get("submission"));
                                }
                            }
                        }
                    }
                    break :run_loop;
                }
                // excepción no capturada: exit + re-raise tras guardar
                self.exit_status = @errorName(err);
                const m = try exceptions.uncaughtExitMessage(alloc, @errorName(err), @errorName(err), "Zig error (no traceback)");
                try self.messages.append(alloc, m);
                exit_err = err;
                break :run_loop;
            };
            // límites: step/cost ANTES que wall time (default.py:132 < :140)
            if (self.config.step_limit > 0 and self.n_calls >= @as(u64, @intCast(self.config.step_limit))) {
                self.exit_status = "LimitsExceeded";
                break :run_loop;
            }
            if (self.config.cost_limit > 0 and self.cost > self.config.cost_limit) {
                self.exit_status = "LimitsExceeded";
                break :run_loop;
            }
            if (self.config.wall_time_limit_seconds > 0 and
                self.elapsedSeconds() >= @as(f64, @floatFromInt(self.config.wall_time_limit_seconds)))
            {
                self.exit_status = "TimeExceeded";
                break :run_loop;
            }
        }

        // mensaje exit
        if (self.exit_status) |st| {
            if (std.mem.eql(u8, st, "Submitted") and self.exit_messages.len > 0) {
                try self.messages.append(alloc, self.exit_messages[0]);
            } else if (std.mem.eql(u8, st, "LimitsExceeded")) {
                try self.messages.append(alloc, try exceptions.limitsExceededMessage(alloc));
            } else if (std.mem.eql(u8, st, "TimeExceeded")) {
                try self.messages.append(alloc, try exceptions.timeExceededMessage(alloc));
            } else if (std.mem.eql(u8, st, "RepeatedFormatError")) {
                try self.messages.append(alloc, try exceptions.repeatedFormatErrorMessage(alloc));
            } else if (self.exit_messages.len > 0) {
                try self.messages.append(alloc, self.exit_messages[0]);
            }
        }

        // finally: guardar trayectoria
        if (self.config.output_path) |p| {
            _ = self.save(alloc, p, &.{}) catch {};
        }
        if (exit_err) |e| return e;

        var info: std.json.ObjectMap = .empty;
        try info.put(alloc, "exit_status", .{ .string = self.exit_status orelse "null" });
        try info.put(alloc, "submission", .{ .string = self.submission });
        return .{ .object = info };
    }

    fn allocDupTask(_: *DefaultAgent, alloc: std.mem.Allocator, task: []const u8) ![]const u8 {
        return try alloc.dupe(u8, task);
    }

    pub fn serialize(self: *DefaultAgent, alloc: std.mem.Allocator, extra_dicts: []const Value) !Value {
        var info: std.json.ObjectMap = .empty;
        try info.put(alloc, "mini_version", .{ .string = "2.4.6" });
        try info.put(alloc, "exit_status", if (self.exit_status) |s| Value{ .string = s } else Value{ .null = {} });
        try info.put(alloc, "submission", .{ .string = self.submission });
        var stats: std.json.ObjectMap = .empty;
        try stats.put(alloc, "instance_cost", .{ .float = self.cost });
        try stats.put(alloc, "api_calls", .{ .integer = @intCast(self.n_calls) });
        try info.put(alloc, "model_stats", .{ .object = stats });

        const model_s = try self.model.serialize(alloc);
        const env_s = try self.environment.serialize(alloc);
        const model_cfg = model_s.object.get("info").?.object.get("config").?;
        const env_cfg = env_s.object.get("info").?.object.get("config").?;

        var cfg: std.json.ObjectMap = .empty;
        try cfg.put(alloc, "agent_type", .{ .string = AGENT_TYPE_NAME });
        try cfg.put(alloc, "model_type", model_cfg.object.get("model_type") orelse Value{ .null = {} });
        try cfg.put(alloc, "environment_type", env_cfg.object.get("environment_type") orelse Value{ .null = {} });
        try cfg.put(alloc, "agent", try self.config.dump(alloc));
        try cfg.put(alloc, "model", model_cfg.object.get("model") orelse Value{ .null = {} });
        try cfg.put(alloc, "environment", try mergedEnvironmentConfig(alloc, env_cfg));
        try info.put(alloc, "config", .{ .object = cfg });

        var msgs = std.json.Array.init(alloc);
        for (self.messages.items) |m| try msgs.append(m);

        var root: std.json.ObjectMap = .empty;
        try root.put(alloc, "trajectory_format", .{ .string = "mini-swe-agent-1.1" });
        try root.put(alloc, "info", .{ .object = info });
        var out = Value{ .object = root };
        for (extra_dicts) |extra| {
            out = try serialize_mod.recursiveMerge(alloc, &[_]?Value{ out, extra });
        }
        var final_o = out.object;
        try final_o.put(alloc, "messages", .{ .array = msgs });
        return .{ .object = final_o };
    }

    pub fn save(self: *DefaultAgent, alloc: std.mem.Allocator, path: ?[]const u8, extra_dicts: []const Value) !Value {
        const out = try self.serialize(alloc, extra_dicts);
        if (path) |p| {
            if (std.fs.path.dirname(p)) |dir| {
                if (dir.len > 0) fsutil.makeDirPath(alloc, dir) catch {};
            }
            var aw = std.Io.Writer.Allocating.init(alloc);
            try std.json.Stringify.value(out, .{ .whitespace = .indent_2 }, &aw.writer);
            try fsutil.writeFile(alloc, p, aw.written());
        }
        return out;
    }
};

/// Los defaults de environment.env del default.yaml builtin (PAGER=cat, ...)
/// aparecen en la trayectoria incluso cuando el entorno se construyó con
/// opciones vacías: se fusionan ANTES del config real del entorno (que pisa).
fn mergedEnvironmentConfig(alloc: std.mem.Allocator, env_cfg: Value) !Value {
    const etype = litellm.strOf(env_cfg.object.get("environment_type"));
    const current = env_cfg.object.get("environment") orelse Value{ .null = {} };
    if (!std.mem.endsWith(u8, etype, "local.LocalEnvironment") or current != .object) return current;
    var defaults_env: std.json.ObjectMap = .empty;
    try defaults_env.put(alloc, "PAGER", .{ .string = "cat" });
    try defaults_env.put(alloc, "MANPAGER", .{ .string = "cat" });
    try defaults_env.put(alloc, "LESS", .{ .string = "-R" });
    try defaults_env.put(alloc, "PIP_PROGRESS_BAR", .{ .string = "off" });
    try defaults_env.put(alloc, "TQDM_DISABLE", .{ .string = "1" });
    var defaults: std.json.ObjectMap = .empty;
    try defaults.put(alloc, "env", .{ .object = defaults_env });
    return try serialize_mod.recursiveMerge(alloc, &[_]?Value{ .{ .object = defaults }, current });
}

fn msgOf(alloc: std.mem.Allocator, role: []const u8, content: []const u8) !Value {
    var o: std.json.ObjectMap = .empty;
    try o.put(alloc, "role", .{ .string = try alloc.dupe(u8, role) });
    try o.put(alloc, "content", .{ .string = content });
    return .{ .object = o };
}
