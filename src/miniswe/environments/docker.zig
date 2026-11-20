//! Clon de minisweagent/environments/docker.py con CommandRunner inyectable.
const std = @import("std");
const Value = std.json.Value;
const exceptions = @import("../exceptions.zig");
const procrun = @import("../procrun.zig");
const fsutil = @import("../fsutil.zig");
const local = @import("local.zig");
const utf8safe = @import("../utf8safe.zig");
const EnvMap = std.process.Environ.Map;

pub const ENVIRONMENT_TYPE_NAME = "minisweagent.environments.docker.DockerEnvironment";

pub const RunResult = struct {
    returncode: i32,
    stdout: []const u8,
};

pub const CommandRunner = struct {
    ctx: *anyopaque,
    call: *const fn (ctx: *anyopaque, alloc: std.mem.Allocator, argv: []const []const u8, timeout_s: u32) anyerror!RunResult,
};

/// Runner real: ejecuta el ejecutable docker con captura y timeout.
var real_runner_ctx: u8 = 0;

fn realRunnerCall(_: *anyopaque, alloc: std.mem.Allocator, argv: []const []const u8, timeout_s: u32) anyerror!RunResult {
    const envp = try procrun.inheritedEnvp(alloc);
    const res = try procrun.runSession(alloc, argv, "", envp, timeout_s, true);
    if (res.timed_out) return error.CommandTimeout;
    return .{ .returncode = res.returncode, .stdout = res.output };
}

pub fn isSafeContainerId(id: []const u8) bool {
    if (id.len == 0 or id.len > 256 or id[0] == '-') return false;
    for (id) |c| {
        switch (c) {
            'A'...'Z', 'a'...'z', '0'...'9', '.', '_', '-' => {},
            else => return false,
        }
    }
    return true;
}

pub fn realRunner() CommandRunner {
    return .{ .ctx = &real_runner_ctx, .call = realRunnerCall };
}

pub const Options = struct {
    image: []const u8 = "",
    cwd: []const u8 = "/",
    env: Value = .{ .object = std.json.ObjectMap.empty },
    forward_env: []const []const u8 = &.{},
    timeout: u32 = 30,
    executable: ?[]const u8 = null,
    run_args: []const []const u8 = &.{"--rm"},
    container_timeout: []const u8 = "2h",
    pull_timeout: u32 = 120,
    interpreter: []const []const u8 = &.{ "bash", "-lc" },
};

pub const DockerEnvironment = struct {
    opts: Options,
    executable: []const u8,
    container_id: ?[]const u8,
    runner: CommandRunner,

    pub fn init(
        alloc: std.mem.Allocator,
        opts: Options,
        env_map: ?*EnvMap,
        runner: CommandRunner,
    ) !DockerEnvironment {
        const executable = opts.executable orelse blk: {
            if (env_map) |m| {
                if (m.get("MSWEA_DOCKER_EXECUTABLE")) |e| break :blk e;
            }
            break :blk "docker";
        };
        const name = try generateContainerName(alloc);
        const argv = try buildStartCommand(alloc, opts, executable, name);
        // Contrato: el timeout del runner en el arranque se tolera (container_id
        // queda null); un rc != 0 sí revienta (check=True).
        var cid: ?[]const u8 = null;
        if (runner.call(runner.ctx, alloc, argv, opts.pull_timeout)) |res| {
            if (res.returncode != 0) return error.ContainerStartFailed;
            const trimmed = std.mem.trim(u8, res.stdout, " \t\r\n");
            if (trimmed.len > 0) {
                cid = try alloc.dupe(u8, trimmed);
            }
        } else |err| {
            if (err != error.CommandTimeout) return err;
        }
        return .{
            .opts = try dupeOpts(alloc, opts, executable),
            .executable = try alloc.dupe(u8, executable),
            .container_id = cid,
            .runner = runner,
        };
    }

    pub fn containerId(self: DockerEnvironment) ?[]const u8 {
        return self.container_id;
    }

    pub fn execute(
        self: DockerEnvironment,
        alloc: std.mem.Allocator,
        command_msg: Value,
        cwd: []const u8,
        host_env: ?*EnvMap,
        ib: *const exceptions.InterruptBuffer,
    ) !Value {
        const command = strOf(command_msg);
        const empty_env = EnvMap.init(alloc);
        const host: EnvMap = if (host_env) |m| m.* else empty_env;
        const argv = try buildExecCommand(alloc, self.opts, self.executable, self.container_id orelse "", command, cwd, host);
        const res = runner_call: {
            break :runner_call self.runner.call(self.runner.ctx, alloc, argv, self.opts.timeout) catch |err| {
                if (err == error.CommandTimeout) {
                    return try procrun.timeoutDict(alloc, command, self.opts.timeout, "");
                }
                return err;
            };
        };
        if (res.returncode != 0) {
            // CalledProcessError del runner real (rc != 0) mapea igual que Python
        }
        var o: std.json.ObjectMap = .empty;
        try o.put(alloc, "output", .{ .string = try utf8safe.sanitizeDupe(alloc, res.stdout) });
        try o.put(alloc, "returncode", .{ .integer = res.returncode });
        try o.put(alloc, "exception_info", .{ .string = "" });
        const out = Value{ .object = o };
        _ = try local.LocalEnvironment.checkFinished(alloc, out, ib);
        return out;
    }

    pub fn getTemplateVars(self: DockerEnvironment, alloc: std.mem.Allocator) !Value {
        var vars: std.json.ObjectMap = .empty;
        try putConfig(alloc, &vars, self.opts);
        try local.putUname(alloc, &vars);
        return .{ .object = vars };
    }

    pub fn serialize(self: DockerEnvironment, alloc: std.mem.Allocator) std.mem.Allocator.Error!Value {
        var environment: std.json.ObjectMap = .empty;
        try putConfig(alloc, &environment, self.opts);
        return typeInfo(alloc, ENVIRONMENT_TYPE_NAME, environment);
    }

    /// Lanza el cleanup async (el comando termina en &) y espera al sh.
    pub fn interface(self: DockerEnvironment) @import("../environments.zig").Environment {
        return .{ .docker = self };
    }

    pub fn cleanup(self: DockerEnvironment, alloc: std.mem.Allocator) !void {
        const cid = self.container_id orelse return;
        if (!isSafeContainerId(cid)) return;
        const envp = try procrun.inheritedEnvp(alloc);
        _ = procrun.runSession(alloc, &[_][]const u8{ self.executable, "stop", cid }, "", envp, 60, true) catch {};
        _ = procrun.runSession(alloc, &[_][]const u8{ self.executable, "rm", "-f", cid }, "", envp, 30, true) catch {};
    }
};

fn putConfig(alloc: std.mem.Allocator, o: *std.json.ObjectMap, opts: Options) std.mem.Allocator.Error!void {
    try o.put(alloc, "image", .{ .string = try alloc.dupe(u8, opts.image) });
    try o.put(alloc, "cwd", .{ .string = try alloc.dupe(u8, opts.cwd) });
    try o.put(alloc, "env", opts.env);
    try o.put(alloc, "forward_env", .{ .array = try strArray(alloc, opts.forward_env) });
    try o.put(alloc, "timeout", .{ .integer = @intCast(opts.timeout) });
    try o.put(alloc, "executable", .{ .string = try alloc.dupe(u8, opts.executable orelse "docker") });
    try o.put(alloc, "run_args", .{ .array = try strArray(alloc, opts.run_args) });
    try o.put(alloc, "container_timeout", .{ .string = try alloc.dupe(u8, opts.container_timeout) });
    try o.put(alloc, "pull_timeout", .{ .integer = @intCast(opts.pull_timeout) });
    try o.put(alloc, "interpreter", .{ .array = try strArray(alloc, opts.interpreter) });
}

pub fn strArray(alloc: std.mem.Allocator, items: []const []const u8) std.mem.Allocator.Error!std.json.Array {
    var arr = std.json.Array.init(alloc);
    for (items) |item| try arr.append(.{ .string = try alloc.dupe(u8, item) });
    return arr;
}

/// docker run -d --name N -w CWD *run_args IMAGE sleep TIMEOUT
pub fn buildStartCommand(
    alloc: std.mem.Allocator,
    opts: Options,
    executable: []const u8,
    container_name: []const u8,
) std.mem.Allocator.Error![]const []const u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.append(alloc, try alloc.dupe(u8, executable));
    try argv.appendSlice(alloc, &.{ "run", "-d", "--name", container_name, "-w", opts.cwd });
    for (opts.run_args) |ra| try argv.append(alloc, ra);
    try argv.append(alloc, opts.image);
    try argv.appendSlice(alloc, &.{ "sleep", opts.container_timeout });
    return argv.items;
}

/// docker exec -w CWD [-e forward (host)] [-e config env] CID *interpreter CMD
pub fn buildExecCommand(
    alloc: std.mem.Allocator,
    opts: Options,
    executable: []const u8,
    container_id: []const u8,
    command: []const u8,
    cwd: []const u8,
    host: EnvMap,
) std.mem.Allocator.Error![]const []const u8 {
    const eff_cwd = if (cwd.len > 0) cwd else opts.cwd;
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.append(alloc, try alloc.dupe(u8, executable));
    try argv.appendSlice(alloc, &.{ "exec", "-w", try alloc.dupe(u8, eff_cwd) });
    for (opts.forward_env) |var_name| {
        if (host.get(var_name)) |v| {
            try argv.appendSlice(alloc, &.{ "-e", try std.fmt.allocPrint(alloc, "{s}={s}", .{ var_name, v }) });
        }
    }
    if (opts.env == .object) {
        var it = opts.env.object.iterator();
        while (it.next()) |e| {
            if (e.value_ptr.* != .string) continue;
            try argv.appendSlice(alloc, &.{ "-e", try std.fmt.allocPrint(alloc, "{s}={s}", .{ e.key_ptr.*, e.value_ptr.*.string }) });
        }
    }
    try argv.append(alloc, try alloc.dupe(u8, container_id));
    for (opts.interpreter) |i| try argv.append(alloc, i);
    try argv.append(alloc, try alloc.dupe(u8, command));
    return argv.items;
}

pub fn generateContainerName(alloc: std.mem.Allocator) std.mem.Allocator.Error![]const u8 {
    var bytes: [4]u8 = undefined;
    fsutil.randomBytes(&bytes);
    var hex: [8]u8 = undefined;
    _ = std.fmt.bufPrint(&hex, "{x}", .{&bytes}) catch unreachable;
    return std.fmt.allocPrint(alloc, "minisweagent-{s}", .{hex});
}

pub fn cleanupCommand(alloc: std.mem.Allocator, executable: []const u8, container_id: []const u8) std.mem.Allocator.Error![]const u8 {
    return std.fmt.allocPrint(alloc, "(timeout 60 {s} stop {s} || {s} rm -f {s}) >/dev/null 2>&1 &", .{ executable, container_id, executable, container_id });
}

fn strOf(command: Value) []const u8 {
    if (command == .object) {
        if (command.object.get("command")) |c| {
            if (c == .string) return c.string;
        }
    }
    return "";
}

fn typeInfo(alloc: std.mem.Allocator, type_name: []const u8, environment: std.json.ObjectMap) std.mem.Allocator.Error!Value {
    var config: std.json.ObjectMap = .empty;
    try config.put(alloc, "environment_type", .{ .string = type_name });
    try config.put(alloc, "environment", .{ .object = environment });
    var info: std.json.ObjectMap = .empty;
    try info.put(alloc, "config", .{ .object = config });
    var root: std.json.ObjectMap = .empty;
    try root.put(alloc, "info", .{ .object = info });
    return .{ .object = root };
}

fn dupeOpts(alloc: std.mem.Allocator, opts: Options, executable: []const u8) std.mem.Allocator.Error!Options {
    var run_args = try alloc.alloc([]const u8, opts.run_args.len);
    for (opts.run_args, 0..) |ra, i| run_args[i] = try alloc.dupe(u8, ra);
    var interpreter = try alloc.alloc([]const u8, opts.interpreter.len);
    for (opts.interpreter, 0..) |it, i| interpreter[i] = try alloc.dupe(u8, it);
    var forward_env = try alloc.alloc([]const u8, opts.forward_env.len);
    for (opts.forward_env, 0..) |f, i| forward_env[i] = try alloc.dupe(u8, f);
    return .{
        .image = try alloc.dupe(u8, opts.image),
        .cwd = try alloc.dupe(u8, opts.cwd),
        .env = try @import("../serialize.zig").deepCopy(alloc, opts.env),
        .forward_env = forward_env,
        .timeout = opts.timeout,
        .executable = try alloc.dupe(u8, executable),
        .run_args = run_args,
        .container_timeout = try alloc.dupe(u8, opts.container_timeout),
        .pull_timeout = opts.pull_timeout,
        .interpreter = interpreter,
    };
}
