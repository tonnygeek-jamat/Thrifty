//! Entorno bubblewrap (extra/bubblewrap.py de upstream): sandbox bwrap con
//! wrapper_args fijos, directorio de trabajo temporal y checkFinished igual
//! que el entorno local. Contrato unit:bubblewrap-env.
const std = @import("std");
const Value = std.json.Value;
const EnvMap = std.process.Environ.Map;
const exceptions = @import("../exceptions.zig");
const procrun = @import("../procrun.zig");
const fsutil = @import("../fsutil.zig");
const utf8safe = @import("../utf8safe.zig");
const litellm = @import("../models/litellm.zig");
const serialize_mod = @import("../serialize.zig");

pub const ENVIRONMENT_TYPE_NAME = "minisweagent.environments.extra.bubblewrap.BubblewrapEnvironment";

/// Argumentos exactos del wrapper (upstream BubblewrapEnvironmentConfig).
pub const DEFAULT_WRAPPER_ARGS = [_][]const u8{
    "--unshare-user-try",
    "--ro-bind",
    "/usr",
    "/usr",
    "--ro-bind",
    "/bin",
    "/bin",
    "--ro-bind",
    "/lib",
    "/lib",
    "--ro-bind",
    "/lib64",
    "/lib64",
    "--ro-bind",
    "/etc",
    "/etc",
    "--tmpfs",
    "/tmp",
    "--proc",
    "/proc",
    "--dev",
    "/dev",
    "--new-session",
    "--setenv",
    "PATH",
    "/usr/local/bin:/usr/sbin:/usr/bin:/bin",
};

pub const Options = struct {
    cwd: []const u8 = "",
    env: Value = .{ .object = std.json.ObjectMap.empty },
    timeout: u32 = 30,
    executable: []const u8 = "bwrap",
    wrapper_args: []const []const u8 = &DEFAULT_WRAPPER_ARGS,
};

/// MSWEA_BUBBLEWRAP_EXECUTABLE pisa el ejecutable por defecto.
pub fn optsFromValue(alloc: std.mem.Allocator, v: Value, env_map: ?*EnvMap) !Options {
    var o = Options{};
    if (v == .object) {
        const obj = v.object;
        if (obj.get("cwd")) |cv| {
            if (cv == .string) o.cwd = try alloc.dupe(u8, cv.string);
        }
        if (obj.get("env")) |ev| o.env = try serialize_mod.deepCopy(alloc, ev);
        if (obj.get("timeout")) |tv| {
            if (tv == .integer and tv.integer >= 0) o.timeout = @intCast(tv.integer);
        }
        if (obj.get("executable")) |ev| {
            if (ev == .string and ev.string.len > 0) o.executable = try alloc.dupe(u8, ev.string);
        }
        if (obj.get("wrapper_args")) |wv| {
            if (wv == .array) {
                var args: std.ArrayList([]const u8) = .empty;
                for (wv.array.items) |item| {
                    if (item == .string) try args.append(alloc, try alloc.dupe(u8, item.string));
                }
                o.wrapper_args = args.items;
            }
        }
    }
    if (env_map) |em| {
        if (em.get("MSWEA_BUBBLEWRAP_EXECUTABLE")) |exe| {
            if (exe.len > 0) o.executable = try alloc.dupe(u8, exe);
        }
    }
    return o;
}

/// argv completo del sandbox: [exe] ++ wrapper ++ bind/chdir cwd ++ setenvs ++ bash -c cmd.
pub fn buildCommand(alloc: std.mem.Allocator, opts: Options, cwd: []const u8, command: []const u8) ![]const []const u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.append(alloc, opts.executable);
    try argv.appendSlice(alloc, opts.wrapper_args);
    try argv.appendSlice(alloc, &[_][]const u8{ "--bind", cwd, cwd, "--chdir", cwd });
    if (opts.env == .object) {
        var it = opts.env.object.iterator();
        while (it.next()) |e| {
            if (e.value_ptr.* != .string) continue;
            try argv.appendSlice(alloc, &[_][]const u8{ "--setenv", e.key_ptr.*, e.value_ptr.*.string });
        }
    }
    try argv.appendSlice(alloc, &[_][]const u8{ "bash", "-c", command });
    return argv.items;
}

pub const BubblewrapEnvironment = struct {
    opts: Options,
    working_dir: []const u8,

    pub fn init(alloc: std.mem.Allocator, opts: Options) !*BubblewrapEnvironment {
        const self = try alloc.create(BubblewrapEnvironment);
        // working dir temporal aleatorio por entorno
        const tmp = tmpdirFromEnviron(alloc);
        var bytes: [6]u8 = undefined;
        fsutil.randomBytes(&bytes);
        var hex: [12]u8 = undefined;
        _ = std.fmt.bufPrint(&hex, "{x}", .{&bytes}) catch unreachable;
        const working = try std.fmt.allocPrint(alloc, "{s}/minisweagent-{s}", .{ std.mem.trimEnd(u8, tmp, "/"), hex });
        fsutil.makeDirPath(alloc, working) catch {};
        self.* = .{ .opts = opts, .working_dir = working };
        return self;
    }

    pub fn execute(
        self: *BubblewrapEnvironment,
        alloc: std.mem.Allocator,
        command_msg: Value,
        cwd: []const u8,
        extra_env: ?*EnvMap,
        ib: *const exceptions.InterruptBuffer,
    ) !Value {
        _ = extra_env;
        if (command_msg != .object) return error.InvalidCommand;
        const command = litellm.strOf(command_msg.object.get("command"));
        const eff_cwd = if (cwd.len > 0) cwd else if (self.opts.cwd.len > 0) self.opts.cwd else self.working_dir;
        const argv = try buildCommand(alloc, self.opts, eff_cwd, command);
        // entorno del proceso: el sandbox setea el suyo via --setenv
        const envp = try @import("local.zig").buildEnvp(alloc, .{ .object = std.json.ObjectMap.empty }, null);
        const res = try procrun.runSession(alloc, argv, eff_cwd, envp, self.opts.timeout, true);
        var o: std.json.ObjectMap = .empty;
        if (res.timed_out) {
            return try procrun.timeoutDict(alloc, command, self.opts.timeout, res.output);
        }
        try o.put(alloc, "output", .{ .string = try utf8safe.sanitizeDupe(alloc, res.output) });
        try o.put(alloc, "returncode", .{ .integer = res.returncode });
        try o.put(alloc, "exception_info", .{ .string = "" });
        const out = Value{ .object = o };
        _ = try checkFinished(alloc, out, ib);
        return out;
    }

    pub fn checkFinished(alloc: std.mem.Allocator, output: Value, ib: *const exceptions.InterruptBuffer) !bool {
        return @import("local.zig").LocalEnvironment.checkFinished(alloc, output, ib);
    }

    pub fn getTemplateVars(self: *BubblewrapEnvironment, alloc: std.mem.Allocator) !Value {
        var vars: std.json.ObjectMap = .empty;
        try vars.put(alloc, "cwd", .{ .string = self.opts.cwd });
        try vars.put(alloc, "env", self.opts.env);
        try vars.put(alloc, "timeout", .{ .integer = @intCast(self.opts.timeout) });
        try vars.put(alloc, "executable", .{ .string = self.opts.executable });
        var wargs = std.json.Array.init(alloc);
        for (self.opts.wrapper_args) |w| try wargs.append(.{ .string = w });
        try vars.put(alloc, "wrapper_args", .{ .array = wargs });
        return .{ .object = vars };
    }

    pub fn serialize(self: *BubblewrapEnvironment, alloc: std.mem.Allocator) !Value {
        var environment: std.json.ObjectMap = .empty;
        try environment.put(alloc, "cwd", .{ .string = try alloc.dupe(u8, self.opts.cwd) });
        try environment.put(alloc, "env", self.opts.env);
        try environment.put(alloc, "timeout", .{ .integer = @intCast(self.opts.timeout) });
        try environment.put(alloc, "executable", .{ .string = try alloc.dupe(u8, self.opts.executable) });
        var wargs = std.json.Array.init(alloc);
        for (self.opts.wrapper_args) |w| try wargs.append(.{ .string = w });
        try environment.put(alloc, "wrapper_args", .{ .array = wargs });
        var info: std.json.ObjectMap = .empty;
        const config: std.json.ObjectMap = blk: {
            var c: std.json.ObjectMap = .empty;
            try c.put(alloc, "environment", .{ .object = environment });
            try c.put(alloc, "environment_type", .{ .string = ENVIRONMENT_TYPE_NAME });
            break :blk c;
        };
        try info.put(alloc, "config", .{ .object = config });
        var root: std.json.ObjectMap = .empty;
        try root.put(alloc, "info", .{ .object = info });
        return .{ .object = root };
    }

    pub fn cleanup(self: *BubblewrapEnvironment, alloc: std.mem.Allocator) void {
        _ = alloc;
        if (self.working_dir.len == 0 or std.mem.eql(u8, self.working_dir, "/")) return;
        var threaded: std.Io.Threaded = .init_single_threaded;
        const io = threaded.io();
        if (std.fs.path.isAbsolute(self.working_dir)) {
            const parent = std.fs.path.dirname(self.working_dir) orelse return;
            const base = std.fs.path.basename(self.working_dir);
            if (base.len == 0) return;
            var dir = std.Io.Dir.openDirAbsolute(io, parent, .{}) catch return;
            defer dir.close(io);
            dir.deleteTree(io, base) catch {};
        } else {
            std.Io.Dir.cwd().deleteTree(io, self.working_dir) catch {};
        }
    }

    pub fn interface(self: *BubblewrapEnvironment) @import("../environments.zig").Environment {
        return .{ .bubblewrap = self };
    }
};

fn tmpdirFromEnviron(alloc: std.mem.Allocator) []const u8 {
    const e = std.c.environ;
    var i: usize = 0;
    while (e[i]) |entry| : (i += 1) {
        const s2 = std.mem.span(entry);
        if (std.mem.startsWith(u8, s2, "TMPDIR=")) return s2["TMPDIR=".len..];
    }
    _ = alloc;
    return "/tmp";
}
