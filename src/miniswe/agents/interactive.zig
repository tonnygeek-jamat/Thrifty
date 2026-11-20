//! Clon de minisweagent/agents/interactive.py.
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
const regexlite = @import("../regexlite.zig");

pub const AGENT_TYPE_NAME = "minisweagent.agents.interactive.InteractiveAgent";
pub const HISTORY_FILENAME = "interactive_history.txt";

pub const Mode = enum { human, confirm, yolo };

pub fn modeName(m: Mode) []const u8 {
    return switch (m) {
        .human => "human",
        .confirm => "confirm",
        .yolo => "yolo",
    };
}

pub fn modeCommandFor(cmd: []const u8) ?Mode {
    if (std.mem.eql(u8, cmd, "/u")) return .human;
    if (std.mem.eql(u8, cmd, "/c")) return .confirm;
    if (std.mem.eql(u8, cmd, "/y")) return .yolo;
    return null;
}

pub fn commandForMode(m: Mode) []const u8 {
    return switch (m) {
        .human => "/u",
        .confirm => "/c",
        .yolo => "/y",
    };
}

pub const IO = struct {
    ctx: *anyopaque,
    readLine: *const fn (ctx: *anyopaque, alloc: std.mem.Allocator) anyerror!?[]const u8,
    write: *const fn (ctx: *anyopaque, bytes: []const u8) void,
    interactive: bool = true,
};

pub const InteractiveConfig = struct {
    mode: Mode = .confirm,
    whitelist_actions: []const []const u8 = &.{},
    confirm_exit: bool = true,
    system_template: []const u8 = "",
    instance_template: []const u8 = "",
    step_limit: i64 = 0,
    cost_limit: f64 = 3.0,
    wall_time_limit_seconds: i64 = 0,
    max_consecutive_format_errors: i64 = 3,
    output_path: ?[]const u8 = null,

    pub fn fromValue(alloc: std.mem.Allocator, v: Value) !InteractiveConfig {
        if (v != .object) return .{};
        const o = v.object;
        var mode = Mode.confirm;
        const ms = litellm.strOf(o.get("mode"));
        if (std.mem.eql(u8, ms, "human")) mode = .human;
        if (std.mem.eql(u8, ms, "yolo")) mode = .yolo;
        var whitelist: []const []const u8 = &.{};
        if (o.get("whitelist_actions")) |wl| {
            if (wl == .array) {
                var list = try alloc.alloc([]const u8, wl.array.items.len);
                for (wl.array.items, 0..) |item, i| {
                    list[i] = try alloc.dupe(u8, litellm.strOf(item));
                }
                whitelist = list;
            }
        }
        const outp = litellm.strOf(o.get("output_path"));
        return .{
            .mode = mode,
            .whitelist_actions = whitelist,
            .confirm_exit = if (o.get("confirm_exit")) |c| (c == .bool and c.bool) else true,
            .system_template = try alloc.dupe(u8, litellm.strOf(o.get("system_template"))),
            .instance_template = try alloc.dupe(u8, litellm.strOf(o.get("instance_template"))),
            .step_limit = litellm.intOf(o.get("step_limit")) orelse 0,
            .cost_limit = litellm.floatOf(o.get("cost_limit")) orelse 3.0,
            .wall_time_limit_seconds = litellm.intOf(o.get("wall_time_limit_seconds")) orelse 0,
            .max_consecutive_format_errors = litellm.intOf(o.get("max_consecutive_format_errors")) orelse 3,
            .output_path = if (outp.len > 0) try alloc.dupe(u8, outp) else null,
        };
    }

    pub fn dump(self: InteractiveConfig, alloc: std.mem.Allocator) !Value {
        var o: std.json.ObjectMap = .empty;
        try o.put(alloc, "mode", .{ .string = modeName(self.mode) });
        var wl = std.json.Array.init(alloc);
        for (self.whitelist_actions) |w| try wl.append(.{ .string = w });
        try o.put(alloc, "whitelist_actions", .{ .array = wl });
        try o.put(alloc, "confirm_exit", .{ .bool = self.confirm_exit });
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

pub fn historyPath(alloc: std.mem.Allocator, global_config_dir: []const u8) ![]const u8 {
    return std.fmt.allocPrint(alloc, "{s}/{s}", .{ global_config_dir, HISTORY_FILENAME });
}

pub fn historyAppendLine(alloc: std.mem.Allocator, path: []const u8, line: []const u8) !void {
    const existing = fsutil.readFileAlloc(alloc, path) catch "";
    const content = try std.fmt.allocPrint(alloc, "{s}{s}\n", .{ existing, line });
    try fsutil.writeFile(alloc, path, content);
}

fn floatOfExtra(v: Value) ?f64 {
    if (v == .object) {
        if (v.object.get("extra")) |extra| {
            if (extra == .object) return litellm.floatOf(extra.object.get("cost"));
        }
    }
    return null;
}

pub const InteractiveAgent = struct {
    model: models_mod.Model,
    environment: environments.Environment,
    config: InteractiveConfig,
    io: IO,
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

    pub fn init(alloc: std.mem.Allocator, model: models_mod.Model, environment: environments.Environment, config: InteractiveConfig, io: IO) !*InteractiveAgent {
        const self = try alloc.create(InteractiveAgent);
        self.* = .{
            .model = model,
            .environment = environment,
            .config = .{
                .mode = config.mode,
                .whitelist_actions = config.whitelist_actions,
                .confirm_exit = config.confirm_exit,
                .system_template = try alloc.dupe(u8, config.system_template),
                .instance_template = try alloc.dupe(u8, config.instance_template),
                .step_limit = config.step_limit,
                .cost_limit = config.cost_limit,
                .wall_time_limit_seconds = config.wall_time_limit_seconds,
                .max_consecutive_format_errors = config.max_consecutive_format_errors,
                .output_path = if (config.output_path) |p| try alloc.dupe(u8, p) else null,
            },
            .io = io,
            .start = fsutil.nowF64(),
        };
        return self;
    }

    fn write(self: *InteractiveAgent, bytes: []const u8) void {
        self.io.write(self.io.ctx, bytes);
    }

    fn readLine(self: *InteractiveAgent, alloc: std.mem.Allocator) ![]const u8 {
        if (try self.io.readLine(self.io.ctx, alloc)) |l| return l;
        return "";
    }

    pub fn stdinIsInteractive(self: *const InteractiveAgent) bool {
        return self.io.interactive;
    }

    pub fn addMessages(self: *InteractiveAgent, alloc: std.mem.Allocator, msgs: []const Value) !void {
        for (msgs) |m| {
            try self.messages.append(alloc, m);
            const role = litellm.strOf(m.object.get("role"));
            if (std.mem.eql(u8, role, "assistant")) {
                const header = try std.fmt.allocPrint(alloc, "mini-swe-agent (step {d}, ${d:.2})\n", .{ self.n_calls, self.cost });
                self.write(header);
                self.write(litellm.strOf(m.object.get("content")));
                self.write("\n");
            } else {
                const header = try std.fmt.allocPrint(alloc, "{s}:\n", .{blk: {
                    if (std.mem.eql(u8, role, "user")) break :blk "User";
                    break :blk role;
                }});
                self.write(header);
                self.write(litellm.strOf(m.object.get("content")));
                self.write("\n");
            }
        }
    }

    pub fn shouldAskConfirmation(self: *const InteractiveAgent, command: []const u8) !bool {
        switch (self.config.mode) {
            .yolo, .human => return false,
            .confirm => {},
        }
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena.deinit();
        const scratch = arena.allocator();
        for (self.config.whitelist_actions) |pattern| {
            if (regexlite.findFirst(scratch, pattern, command) catch null) |m| {
                if (m.whole.start == 0) return false;
            }
        }
        return true;
    }

    pub fn promptAndHandleSlashCommands(self: *InteractiveAgent, alloc: std.mem.Allocator, prompt: []const u8) ![]const u8 {
        while (true) {
            self.write(prompt);
            const line = try self.readLine(alloc);
            if (std.mem.eql(u8, line, "/h")) {
                const help = try std.fmt.allocPrint(
                    alloc,
                    "Current mode: {s}\n" ++
                        "/y to switch to yolo mode\n" ++
                        "/c to switch to confirmation mode\n" ++
                        "/u to switch to human mode\n" ++
                        "/m to enter multiline comment\n",
                    .{modeName(self.config.mode)},
                );
                self.write(help);
                continue;
            }
            if (modeCommandFor(line)) |new_mode| {
                if (new_mode == self.config.mode) {
                    const msg = try std.fmt.allocPrint(alloc, "Already in {s} mode.\n", .{modeName(new_mode)});
                    self.write(msg);
                    continue;
                }
                self.config.mode = new_mode;
                const msg = try std.fmt.allocPrint(alloc, "Switched to {s} mode.\n", .{modeName(new_mode)});
                self.write(msg);
                return line;
            }
            if (std.mem.eql(u8, line, "/m")) {
                var buf: std.ArrayList(u8) = .empty;
                while (true) {
                    const maybe = self.io.readLine(self.io.ctx, alloc) catch break;
                    const ll = maybe orelse break;
                    if (buf.items.len > 0) try buf.append(alloc, '\n');
                    try buf.appendSlice(alloc, ll);
                }
                return buf.items;
            }
            return line;
        }
    }

    fn interruptMsg(alloc: std.mem.Allocator, content: []const u8, interrupt_type: []const u8) !Value {
        var extra: std.json.ObjectMap = .empty;
        try extra.put(alloc, "interrupt_type", .{ .string = interrupt_type });
        var o: std.json.ObjectMap = .empty;
        try o.put(alloc, "role", .{ .string = "user" });
        try o.put(alloc, "content", .{ .string = try alloc.dupe(u8, content) });
        try o.put(alloc, "extra", .{ .object = extra });
        return .{ .object = o };
    }

    pub fn askConfirmationOrInterrupt(self: *InteractiveAgent, alloc: std.mem.Allocator, commands: []const []const u8) !void {
        const q = try std.fmt.allocPrint(alloc, "Execute {d} action(s)? ", .{commands.len});
        self.write(q);
        const answer = try self.readLine(alloc);
        if (answer.len == 0) return;
        if (std.mem.eql(u8, answer, "/y")) {
            self.config.mode = .yolo;
            return;
        }
        if (std.mem.eql(u8, answer, "/u")) {
            self.config.mode = .human;
            const msgs = try alloc.alloc(Value, 1);
            msgs[0] = try interruptMsg(alloc, "Commands not executed. Switching to human mode", "UserRejection");
            self.exit_messages = msgs;
            self.ib.set(.{ .err = error.UserRejection, .messages = msgs });
            return error.UserInterruption;
        }
        const content = try std.fmt.allocPrint(alloc, "Commands not executed. The user rejected your commands with the following message: {s}", .{answer});
        const msgs = try alloc.alloc(Value, 1);
        msgs[0] = try interruptMsg(alloc, content, "UserRejection");
        self.exit_messages = msgs;
        self.ib.set(.{ .err = error.UserRejection, .messages = msgs });
        return error.UserInterruption;
    }

    pub fn checkForNewTaskOrSubmit(self: *InteractiveAgent, alloc: std.mem.Allocator) !void {
        self.write("New task? (press Enter to submit, /u to switch to human mode, or describe a new task)\n");
        const answer = try self.readLine(alloc);
        if (answer.len == 0) return error.Submitted;
        if (std.mem.eql(u8, answer, "/u")) {
            self.config.mode = .human;
            const msgs = try alloc.alloc(Value, 1);
            msgs[0] = try interruptMsg(alloc, "Switched to human mode.", "UserInterruption");
            self.exit_messages = msgs;
            self.ib.set(.{ .err = error.UserInterruption, .messages = msgs });
            return error.UserInterruption;
        }
        const content = try std.fmt.allocPrint(alloc, "The user added a new task: {s}", .{answer});
        const msgs = try alloc.alloc(Value, 1);
        msgs[0] = try interruptMsg(alloc, content, "UserNewTask");
        self.exit_messages = msgs;
        self.ib.set(.{ .err = error.UserNewTask, .messages = msgs });
        return error.UserInterruption;
    }

    /// query en modo human: el comando del usuario como mensaje con acciones.
    pub fn humanQuery(self: *InteractiveAgent, alloc: std.mem.Allocator) !Value {
        self.write("> ");
        const line = try self.readLine(alloc);
        var arr = std.json.Array.init(alloc);
        var action: std.json.ObjectMap = .empty;
        try action.put(alloc, "command", .{ .string = try alloc.dupe(u8, line) });
        try arr.append(.{ .object = action });
        var extra: std.json.ObjectMap = .empty;
        try extra.put(alloc, "actions", .{ .array = arr });
        var o: std.json.ObjectMap = .empty;
        try o.put(alloc, "role", .{ .string = "user" });
        try o.put(alloc, "content", .{ .string = try std.fmt.allocPrint(alloc, "User command: \n```bash\n{s}\n```", .{line}) });
        try o.put(alloc, "extra", .{ .object = extra });
        const msg = Value{ .object = o };
        try self.messages.append(alloc, msg);
        return msg;
    }

    pub fn query(self: *InteractiveAgent, alloc: std.mem.Allocator) anyerror!Value {
        if (self.config.mode == .human) {
            return self.humanQuery(alloc);
        }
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

    pub fn step(self: *InteractiveAgent, alloc: std.mem.Allocator) anyerror!void {
        const msg = blk: {
            if (self.config.mode == .human) {
                break :blk try self.humanQuery(alloc);
            } else {
                break :blk self.query(alloc) catch |err| {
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
                    if (err == error.KeyboardInterrupt) {
                        const answer = try self.readLine(alloc);
                        const comment = if (answer.len == 0) "Temporary interruption caught." else answer;
                        const content = try std.fmt.allocPrint(alloc, "Interrupted by user: {s}", .{comment});
                        const m = try interruptMsg(alloc, content, "UserInterruption");
                        try self.messages.append(alloc, m);
                        return;
                    }
                    return err;
                };
            }
        };
        self.consecutive_format_errors = 0;
        const actions = litellm.actionsOf(msg);
        if (actions.len == 0) return;

        // confirmación previa a ejecutar
        if (self.config.mode == .confirm) {
            var needs = false;
            var commands: std.ArrayList([]const u8) = .empty;
            for (actions) |action| {
                const c = litellm.strOf(action.object.get("command"));
                try commands.append(alloc, c);
                if (try self.shouldAskConfirmation(c)) needs = true;
            }
            if (needs) {
                self.askConfirmationOrInterrupt(alloc, commands.items) catch |err| {
                    // observación de padding antes de propagar el rechazo
                    const obs = try self.model.formatObservationMessages(alloc, msg, &.{}, null);
                    try self.addMessagesRaw(alloc, obs);
                    return err;
                };
            }
        }

        var outputs: std.ArrayList(Value) = .empty;
        var pending_interrupt: ?exceptions.Interrupt = null;
        for (actions) |action| {
            var cmd: std.json.ObjectMap = .empty;
            try cmd.put(alloc, "command", action.object.get("command") orelse Value{ .string = "" });
            const out = try self.environment.execute(alloc, .{ .object = cmd }, "", null, &self.ib);
            try outputs.append(alloc, out);
            if (self.ib.take()) |interrupt| {
                pending_interrupt = interrupt;
                break;
            }
        }
        const obs = try self.model.formatObservationMessages(alloc, msg, outputs.items, null);
        try self.addMessages(alloc, obs);
        if (pending_interrupt) |interrupt| {
            self.exit_messages = interrupt.messages;
            return interrupt.err;
        }
    }

    fn addMessagesRaw(self: *InteractiveAgent, alloc: std.mem.Allocator, msgs: []const Value) !void {
        for (msgs) |m| try self.messages.append(alloc, m);
    }

    fn elapsedSeconds(self: *const InteractiveAgent) f64 {
        return fsutil.nowF64() - self.start;
    }

    pub fn run(self: *InteractiveAgent, alloc: std.mem.Allocator, task: []const u8, env_extra: ?*EnvMap) anyerror!Value {
        _ = env_extra;
        self.task = task;
        self.messages = .empty;
        var vars = try self.getTemplateVars(alloc);
        try vars.object.put(alloc, "task", .{ .string = try alloc.dupe(u8, task) });
        const system = try template.render(alloc, self.config.system_template, vars);
        const instance = try template.render(alloc, self.config.instance_template, vars);
        try self.addMessages(alloc, &[_]Value{
            try msgOf(alloc, "system", system),
            try msgOf(alloc, "user", instance),
        });

        var exit_err: ?anyerror = null;
        run_loop: while (true) {
            self.step(alloc) catch |err| {
                if (err == error.Submitted) {
                    if (self.exit_messages.len > 0) {
                        if (self.exit_messages[0].object.get("extra")) |ex| {
                            if (ex == .object) {
                                self.submission = litellm.strOf(ex.object.get("submission"));
                            }
                        }
                    }
                    if (self.config.confirm_exit and self.stdinIsInteractive()) {
                        self.checkForNewTaskOrSubmit(alloc) catch |cerr| {
                            if (cerr == error.Submitted) {
                                self.exit_status = "Submitted";
                                break :run_loop;
                            }
                            for (self.exit_messages) |m| try self.messages.append(alloc, m);
                            continue :run_loop;
                        };
                        continue :run_loop;
                    }
                    self.exit_status = "Submitted";
                    break :run_loop;
                }
                if (err == error.LimitsExceeded) {
                    if (self.stdinIsInteractive()) {
                        self.write("Limits exceeded.\n");
                        self.write("New step limit: ");
                        const s = try self.readLine(alloc);
                        if (std.fmt.parseInt(i64, s, 10)) |n| {
                            self.config.step_limit = n;
                        } else |_| {}
                        self.write("New cost limit: ");
                        const c = try self.readLine(alloc);
                        if (std.fmt.parseFloat(f64, c)) |f| {
                            self.config.cost_limit = f;
                        } else |_| {}
                        continue :run_loop;
                    }
                    self.exit_status = "LimitsExceeded";
                    break :run_loop;
                }
                if (err == error.TimeExceeded) {
                    // un límite de pared no se puede levantar
                    self.exit_status = "TimeExceeded";
                    break :run_loop;
                }
                if (err == error.UserInterruption or err == error.UserRejection or err == error.UserNewTask) {
                    for (self.exit_messages) |m| try self.messages.append(alloc, m);
                    continue :run_loop;
                }
                if (err == error.RepeatedFormatError) {
                    self.exit_status = "RepeatedFormatError";
                    break :run_loop;
                }
                if (exceptions.errorToStatus(err)) |st| {
                    self.exit_status = exceptions.statusName(st);
                    break :run_loop;
                }
                self.exit_status = @errorName(err);
                const m = try exceptions.uncaughtExitMessage(alloc, @errorName(err), @errorName(err), "Zig error (no traceback)");
                try self.messages.append(alloc, m);
                exit_err = err;
                break :run_loop;
            };
            if (self.config.step_limit > 0 and self.n_calls >= @as(u64, @intCast(self.config.step_limit))) {
                if (self.stdinIsInteractive()) {
                    self.write("Limits exceeded.\n");
                    self.write("New step limit: ");
                    const s = try self.readLine(alloc);
                    if (std.fmt.parseInt(i64, s, 10)) |n| {
                        self.config.step_limit = n;
                    } else |_| {}
                    self.write("New cost limit: ");
                    const c = try self.readLine(alloc);
                    if (std.fmt.parseFloat(f64, c)) |f| {
                        self.config.cost_limit = f;
                    } else |_| {}
                    continue :run_loop;
                }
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

        if (self.exit_status) |st| {
            if (std.mem.eql(u8, st, "Submitted") and self.exit_messages.len > 0) {
                try self.messages.append(alloc, self.exit_messages[0]);
            } else if (std.mem.eql(u8, st, "LimitsExceeded")) {
                try self.messages.append(alloc, try exceptions.limitsExceededMessage(alloc));
            } else if (std.mem.eql(u8, st, "TimeExceeded")) {
                try self.messages.append(alloc, try exceptions.timeExceededMessage(alloc));
            } else if (std.mem.eql(u8, st, "RepeatedFormatError")) {
                try self.messages.append(alloc, try exceptions.repeatedFormatErrorMessage(alloc));
            }
        }

        if (self.config.output_path) |p| {
            _ = self.save(alloc, p, &.{}) catch {};
        }
        if (exit_err) |e| return e;

        var info: std.json.ObjectMap = .empty;
        try info.put(alloc, "exit_status", .{ .string = self.exit_status orelse "null" });
        try info.put(alloc, "submission", .{ .string = self.submission });
        return .{ .object = info };
    }

    pub fn getTemplateVars(self: *InteractiveAgent, alloc: std.mem.Allocator) !Value {
        var vars: std.json.ObjectMap = .empty;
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
        const evars = try self.environment.getTemplateVars(alloc);
        if (evars == .object) {
            var eit = evars.object.iterator();
            while (eit.next()) |e| try vars.put(alloc, e.key_ptr.*, e.value_ptr.*);
        }
        return .{ .object = vars };
    }

    pub fn serialize(self: *InteractiveAgent, alloc: std.mem.Allocator, extra_dicts: []const Value) !Value {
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
        try cfg.put(alloc, "environment", env_cfg.object.get("environment") orelse Value{ .null = {} });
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

    pub fn save(self: *InteractiveAgent, alloc: std.mem.Allocator, path: ?[]const u8, extra_dicts: []const Value) !Value {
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

fn msgOf(alloc: std.mem.Allocator, role: []const u8, content: []const u8) !Value {
    var o: std.json.ObjectMap = .empty;
    try o.put(alloc, "role", .{ .string = try alloc.dupe(u8, role) });
    try o.put(alloc, "content", .{ .string = content });
    return .{ .object = o };
}
