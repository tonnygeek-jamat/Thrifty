//! Clon de minisweagent/environments/singularity.py: sandbox con reintentos.
const std = @import("std");
const Value = std.json.Value;
const exceptions = @import("../exceptions.zig");
const procrun = @import("../procrun.zig");
const local = @import("local.zig");
const docker = @import("docker.zig");
const fsutil = @import("../fsutil.zig");
const utf8safe = @import("../utf8safe.zig");
const EnvMap = std.process.Environ.Map;

pub const ENVIRONMENT_TYPE_NAME = "minisweagent.environments.singularity.SingularityEnvironment";

pub const RunResult = docker.RunResult;
pub const CommandRunner = docker.CommandRunner;
pub const realRunner = docker.realRunner;

pub const Options = struct {
    image: []const u8 = "",
    cwd: []const u8 = "/",
    env: Value = .{ .object = std.json.ObjectMap.empty },
    forward_env: []const []const u8 = &.{},
    timeout: u32 = 30,
    executable: ?[]const u8 = null,
    sandbox_build_retries: u32 = 3,
    global_args: []const []const u8 = &.{"--quiet"},
    exec_args: []const []const u8 = &.{ "--contain", "--cleanenv", "--fakeroot" },
};

pub const SingularityEnvironment = struct {
    opts: Options,
    executable: []const u8,
    sandbox_dir: []const u8,
    runner: CommandRunner,

    pub fn init(
        alloc: std.mem.Allocator,
        opts: Options,
        env_map: ?*EnvMap,
        runner: CommandRunner,
    ) !SingularityEnvironment {
        const executable = opts.executable orelse blk: {
            if (env_map) |m| {
                if (m.get("MSWEA_SINGULARITY_EXECUTABLE")) |e| break :blk e;
            }
            break :blk "singularity";
        };
        const sandbox_dir = try std.fmt.allocPrint(alloc, "/tmp/{s}", .{try newSandboxDirname(alloc)});
        const build_argv = try buildSandboxCommand(alloc, executable, sandbox_dir, opts.image);
        var attempt: usize = 0;
        while (true) {
            attempt += 1;
            if (runner.call(runner.ctx, alloc, build_argv, opts.timeout)) |res| {
                if (res.returncode == 0) break;
                if (attempt >= opts.sandbox_build_retries) return error.CalledProcessError;
            } else |err| {
                // Contrato: el timeout del runner en el build se tolera.
                if (err == error.CommandTimeout) break;
                if (attempt >= opts.sandbox_build_retries) return err;
            }
        }
        return .{
            .opts = try dupeOpts(alloc, opts, executable),
            .executable = try alloc.dupe(u8, executable),
            .sandbox_dir = sandbox_dir,
            .runner = runner,
        };
    }

    pub fn execute(
        self: SingularityEnvironment,
        alloc: std.mem.Allocator,
        command_msg: Value,
        cwd: []const u8,
        host_env: ?*EnvMap,
        ib: *const exceptions.InterruptBuffer,
    ) !Value {
        const command = strOf(command_msg);
        var empty_env = EnvMap.init(alloc);
        const host: *const EnvMap = if (host_env) |m| m else &empty_env;
        const argv = try buildExecCommand(alloc, self.opts, self.executable, self.sandbox_dir, command, cwd, host);
        const res = runner_call: {
            break :runner_call self.runner.call(self.runner.ctx, alloc, argv, self.opts.timeout) catch |err| {
                if (err == error.CommandTimeout) {
                    return try procrun.timeoutDict(alloc, command, self.opts.timeout, "");
                }
                return err;
            };
        };
        var o: std.json.ObjectMap = .empty;
        try o.put(alloc, "output", .{ .string = try utf8safe.sanitizeDupe(alloc, res.stdout) });
        try o.put(alloc, "returncode", .{ .integer = res.returncode });
        try o.put(alloc, "exception_info", .{ .string = "" });
        const out = Value{ .object = o };
        _ = try local.LocalEnvironment.checkFinished(alloc, out, ib);
        return out;
    }

    pub fn getTemplateVars(self: SingularityEnvironment, alloc: std.mem.Allocator) !Value {
        var vars: std.json.ObjectMap = .empty;
        try putConfig(alloc, &vars, self.opts);
        return .{ .object = vars };
    }

    pub fn serialize(self: SingularityEnvironment, alloc: std.mem.Allocator) std.mem.Allocator.Error!Value {
        var environment: std.json.ObjectMap = .empty;
        try putConfig(alloc, &environment, self.opts);
        return typeInfo(alloc, ENVIRONMENT_TYPE_NAME, environment);
    }

    /// rmtree del sandbox (ignore_errors).
    pub fn interface(self: SingularityEnvironment) @import("../environments.zig").Environment {
        return .{ .singularity = self };
    }

    pub fn cleanup(self: SingularityEnvironment, alloc: std.mem.Allocator) !void {
        _ = alloc;
        if (!std.mem.startsWith(u8, self.sandbox_dir, "/tmp/")) return;
        const basename = self.sandbox_dir["/tmp/".len..];
        if (!docker.isSafeContainerId(basename)) return;
        var threaded: std.Io.Threaded = .init_single_threaded;
        const io = threaded.io();
        var tmp_dir = std.Io.Dir.openDirAbsolute(io, "/tmp", .{}) catch return;
        defer tmp_dir.close(io);
        tmp_dir.deleteTree(io, basename) catch {};
    }
};

fn putConfig(alloc: std.mem.Allocator, o: *std.json.ObjectMap, opts: Options) std.mem.Allocator.Error!void {
    try o.put(alloc, "image", .{ .string = try alloc.dupe(u8, opts.image) });
    try o.put(alloc, "cwd", .{ .string = try alloc.dupe(u8, opts.cwd) });
    try o.put(alloc, "env", opts.env);
    try o.put(alloc, "forward_env", .{ .array = try docker.strArray(alloc, opts.forward_env) });
    try o.put(alloc, "timeout", .{ .integer = @intCast(opts.timeout) });
    try o.put(alloc, "executable", .{ .string = try alloc.dupe(u8, opts.executable orelse "singularity") });
    try o.put(alloc, "sandbox_build_retries", .{ .integer = @intCast(opts.sandbox_build_retries) });
    try o.put(alloc, "global_args", .{ .array = try docker.strArray(alloc, opts.global_args) });
    try o.put(alloc, "exec_args", .{ .array = try docker.strArray(alloc, opts.exec_args) });
}

/// [executable, build, --sandbox, SANDBOX, IMAGE] (global_args NO van aquí).
pub fn buildSandboxCommand(
    alloc: std.mem.Allocator,
    executable: []const u8,
    sandbox_dir: []const u8,
    image: []const u8,
) std.mem.Allocator.Error![]const []const u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.append(alloc, try alloc.dupe(u8, executable));
    try argv.appendSlice(alloc, &.{ "build", "--sandbox", sandbox_dir, image });
    return argv.items;
}

/// exec: [exe, *global_args, exec, *exec_args, [--pwd CWD], --env..., --writable SB, bash -c CMD]
pub fn buildExecCommand(
    alloc: std.mem.Allocator,
    opts: Options,
    executable: []const u8,
    sandbox_dir: []const u8,
    command: []const u8,
    cwd: []const u8,
    host: *const EnvMap,
) std.mem.Allocator.Error![]const []const u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.append(alloc, try alloc.dupe(u8, executable));
    for (opts.global_args) |g| try argv.append(alloc, g);
    try argv.append(alloc, "exec");
    for (opts.exec_args) |e| try argv.append(alloc, e);
    const eff_cwd = if (cwd.len > 0) cwd else opts.cwd;
    if (!std.mem.eql(u8, eff_cwd, "/")) {
        try argv.appendSlice(alloc, &.{ "--pwd", try alloc.dupe(u8, eff_cwd) });
    }
    for (opts.forward_env) |var_name| {
        if (host.get(var_name)) |v| {
            try argv.appendSlice(alloc, &.{ "--env", try std.fmt.allocPrint(alloc, "{s}={s}", .{ var_name, v }) });
        }
    }
    if (opts.env == .object) {
        var it = opts.env.object.iterator();
        while (it.next()) |e| {
            if (e.value_ptr.* != .string) continue;
            try argv.appendSlice(alloc, &.{ "--env", try std.fmt.allocPrint(alloc, "{s}={s}", .{ e.key_ptr.*, e.value_ptr.*.string }) });
        }
    }
    try argv.appendSlice(alloc, &.{ "--writable", sandbox_dir, "bash", "-c", try alloc.dupe(u8, command) });
    return argv.items;
}

pub fn newSandboxDirname(alloc: std.mem.Allocator) std.mem.Allocator.Error![]const u8 {
    var bytes: [4]u8 = undefined;
    fsutil.randomBytes(&bytes);
    var hex: [8]u8 = undefined;
    _ = std.fmt.bufPrint(&hex, "{x}", .{&bytes}) catch unreachable;
    return std.fmt.allocPrint(alloc, "minisweagent-{s}", .{hex});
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
    var forward_env = try alloc.alloc([]const u8, opts.forward_env.len);
    for (opts.forward_env, 0..) |f, i| forward_env[i] = try alloc.dupe(u8, f);
    var global_args = try alloc.alloc([]const u8, opts.global_args.len);
    for (opts.global_args, 0..) |g, i| global_args[i] = try alloc.dupe(u8, g);
    var exec_args = try alloc.alloc([]const u8, opts.exec_args.len);
    for (opts.exec_args, 0..) |e, i| exec_args[i] = try alloc.dupe(u8, e);
    return .{
        .image = try alloc.dupe(u8, opts.image),
        .cwd = try alloc.dupe(u8, opts.cwd),
        .env = try @import("../serialize.zig").deepCopy(alloc, opts.env),
        .forward_env = forward_env,
        .timeout = opts.timeout,
        .executable = try alloc.dupe(u8, executable),
        .sandbox_build_retries = opts.sandbox_build_retries,
        .global_args = global_args,
        .exec_args = exec_args,
    };
}
