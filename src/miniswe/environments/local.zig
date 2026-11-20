//! Clon de minisweagent/environments/local.py: shell local (/bin/sh -c),
//! env fusionado (host <- config), cwd arg>config>getcwd, timeout killpg.
const std = @import("std");
const Value = std.json.Value;
const exceptions = @import("../exceptions.zig");
const procrun = @import("../procrun.zig");
const fsutil = @import("../fsutil.zig");
const utf8safe = @import("../utf8safe.zig");

pub const ENVIRONMENT_TYPE_NAME = "minisweagent.environments.local.LocalEnvironment";
pub const COMPLETE_MARKER = "COMPLETE_TASK_AND_SUBMIT_FINAL_OUTPUT";

pub const Options = struct {
    cwd: []const u8 = "",
    env: Value = .{ .object = std.json.ObjectMap.empty },
    timeout: u32 = 30,
};

pub const LocalEnvironment = struct {
    opts: Options,

    pub fn init(alloc: std.mem.Allocator, opts: Options) std.mem.Allocator.Error!LocalEnvironment {
        return .{ .opts = try dupeOpts(alloc, opts) };
    }

    /// exec de Python: /bin/sh -c con env del host + config (config pisa).
    pub fn execute(
        self: LocalEnvironment,
        alloc: std.mem.Allocator,
        command_msg: Value,
        cwd: []const u8,
        extra_env: ?*std.process.Environ.Map,
        ib: *const exceptions.InterruptBuffer,
    ) !Value {
        const command = strOf(command_msg);
        const eff_cwd = if (cwd.len > 0) cwd else self.opts.cwd;
        const envp = try buildEnvp(alloc, self.opts.env, extra_env);
        const shell_bin = if (fsutil.fileExists(alloc, "/bin/bash")) "/bin/bash" else "/bin/sh";
        const timeout = timeoutOf(command_msg) orelse self.opts.timeout;
        const res = try procrun.runSessionAbortableOpts(
            alloc,
            &[_][]const u8{ shell_bin, "-c", command },
            eff_cwd,
            envp,
            timeout,
            true,
            .{
                .abort = &ib.abort,
                .progress = ib.command_progress,
                .role = .foreground,
            },
        );
        var o: std.json.ObjectMap = .empty;
        if (res.aborted) {
            return try procrun.abortedDict(alloc, res.output);
        }
        if (res.timed_out) {
            return try procrun.timeoutDict(alloc, command, timeout, res.output);
        }
        // decode("utf-8", errors="replace") de local.py: la salida que va al
        // modelo (y la entrega de COMPLETE_TASK) es siempre UTF-8 válido.
        try o.put(alloc, "output", .{ .string = try utf8safe.sanitizeDupe(alloc, res.output) });
        try o.put(alloc, "returncode", .{ .integer = res.returncode });
        try o.put(alloc, "exception_info", .{ .string = "" });
        const out = Value{ .object = o };
        _ = try checkFinished(alloc, out, ib);
        return out;
    }

    pub fn getTemplateVars(self: LocalEnvironment, alloc: std.mem.Allocator) !Value {
        var vars: std.json.ObjectMap = .empty;
        // os.environ primero; las claves explícitas pisan
        var i: usize = 0;
        while (std.c.environ[i]) |entry| : (i += 1) {
            const s = std.mem.span(entry);
            if (std.mem.indexOfScalar(u8, s, '=')) |eq| {
                try vars.put(alloc, s[0..eq], .{ .string = s[eq + 1 ..] });
            }
        }
        const cwd_val = if (self.opts.cwd.len > 0)
            self.opts.cwd
        else
            (fsutil.getCwd(alloc) catch try alloc.dupe(u8, ""));
        try vars.put(alloc, "cwd", .{ .string = try alloc.dupe(u8, cwd_val) });
        try vars.put(alloc, "env", self.opts.env);
        try vars.put(alloc, "timeout", .{ .integer = @intCast(self.opts.timeout) });
        try putUname(alloc, &vars);
        return .{ .object = vars };
    }

    pub fn serialize(self: LocalEnvironment, alloc: std.mem.Allocator) std.mem.Allocator.Error!Value {
        var environment: std.json.ObjectMap = .empty;
        try environment.put(alloc, "cwd", .{ .string = try alloc.dupe(u8, self.opts.cwd) });
        try environment.put(alloc, "timeout", .{ .integer = @intCast(self.opts.timeout) });
        try environment.put(alloc, "env", self.opts.env);
        return typeInfo(alloc, ENVIRONMENT_TYPE_NAME, environment);
    }

    pub fn interface(self: LocalEnvironment) @import("../environments.zig").Environment {
        return .{ .local = self };
    }

    pub fn cleanup(_: LocalEnvironment, _: std.mem.Allocator) !void {}

    /// check_finished de Python: rc 0 + output lstrip empieza con el marcador.
    pub fn checkFinished(alloc: std.mem.Allocator, output: Value, ib: *const exceptions.InterruptBuffer) std.mem.Allocator.Error!bool {
        if (output != .object) return false;
        const rc = output.object.get("returncode") orelse return false;
        if (rc != .integer or rc.integer != 0) return false;
        const out_v = output.object.get("output") orelse return false;
        if (out_v != .string) return false;
        const lstripped = std.mem.trimStart(u8, out_v.string, " \t\n\r\x0b\x0c");
        if (!std.mem.startsWith(u8, lstripped, COMPLETE_MARKER)) return false;
        const submission = std.mem.trimStart(u8, lstripped[COMPLETE_MARKER.len..], " \t\n\r\x0b\x0c");
        const msgs = try alloc.alloc(Value, 1);
        msgs[0] = try exceptions.submittedMessage(alloc, submission);
        ib.set(.{ .err = error.Submitted, .messages = msgs });
        return true;
    }
};

fn dupeZ(alloc: std.mem.Allocator, s: []const u8) std.mem.Allocator.Error![:0]u8 {
    const z = try alloc.allocSentinel(u8, s.len, 0);
    @memcpy(z, s);
    return z;
}

/// Tope de ESTA llamada (`execute(..., timeout=)` de local.py): clave
/// `timeout` del dict del comando, entero > 0, que sustituye al del entorno.
/// La pone el arnés (no el modelo) para sus propios comandos.
fn timeoutOf(command: Value) ?u32 {
    if (command != .object) return null;
    const t = command.object.get("timeout") orelse return null;
    if (t != .integer or t.integer <= 0) return null;
    return @intCast(@min(t.integer, std.math.maxInt(u32)));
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

pub fn putUname(alloc: std.mem.Allocator, vars: *std.json.ObjectMap) std.mem.Allocator.Error!void {
    const u = std.posix.uname();
    try vars.put(alloc, "system", .{ .string = try alloc.dupe(u8, std.mem.sliceTo(&u.sysname, 0)) });
    try vars.put(alloc, "node", .{ .string = try alloc.dupe(u8, std.mem.sliceTo(&u.nodename, 0)) });
    try vars.put(alloc, "release", .{ .string = try alloc.dupe(u8, std.mem.sliceTo(&u.release, 0)) });
    try vars.put(alloc, "version", .{ .string = try alloc.dupe(u8, std.mem.sliceTo(&u.version, 0)) });
    try vars.put(alloc, "machine", .{ .string = try alloc.dupe(u8, std.mem.sliceTo(&u.machine, 0)) });
}

fn dupeOpts(alloc: std.mem.Allocator, opts: Options) std.mem.Allocator.Error!Options {
    return .{
        .cwd = try alloc.dupe(u8, opts.cwd),
        .env = try @import("../serialize.zig").deepCopy(alloc, opts.env),
        .timeout = opts.timeout,
    };
}

fn containsIgnoreCaseAscii(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0 or haystack.len < needle.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

/// Claves sensibles que el modelo NO hereda del host. Una explicita en
/// `environment.env` o `extra_env` (por ejemplo un test/fake) sí pasa: aquí
/// sólo se filtra la herencia implícita.
pub fn isSensitiveHostEnvKey(key: []const u8) bool {
    if (std.ascii.eqlIgnoreCase(key, "SSH_AUTH_SOCK")) return false;
    if (key.len >= 4 and std.ascii.eqlIgnoreCase(key[0..4], "AWS_") and containsIgnoreCaseAscii(key, "KEY")) return true;
    const sensitive_words = [_][]const u8{ "TOKEN", "SECRET", "PASSWORD", "API_KEY", "PRIVATE_KEY", "CREDENTIAL", "PASSPHRASE", "AUTH" };
    for (sensitive_words) |word| {
        if (containsIgnoreCaseAscii(key, word)) return true;
    }
    return key.len >= 4 and std.ascii.eqlIgnoreCase(key[key.len - 4 ..], "_KEY");
}

/// envp: config primero (pisa), luego extra, luego el host sin duplicados.
pub fn buildEnvp(alloc: std.mem.Allocator, config_env: Value, extra: ?*std.process.Environ.Map) std.mem.Allocator.Error![]const ?[*:0]const u8 {
    var list: std.ArrayList(?[*:0]const u8) = .empty;
    var seen: std.ArrayList([]const u8) = .empty;
    if (config_env == .object) {
        var it = config_env.object.iterator();
        while (it.next()) |e| {
            if (e.value_ptr.* != .string) continue;
            const printed = try std.fmt.allocPrint(alloc, "{s}={s}", .{ e.key_ptr.*, e.value_ptr.*.string });
            const entry = try dupeZ(alloc, printed);
            try list.append(alloc, entry.ptr);
            try seen.append(alloc, e.key_ptr.*);
        }
    }
    if (extra) |m| {
        for (m.keys(), m.values()) |k, v| {
            if (containsKey(seen.items, k)) continue;
            const printed = try std.fmt.allocPrint(alloc, "{s}={s}", .{ k, v });
            const entry = try dupeZ(alloc, printed);
            try list.append(alloc, entry.ptr);
            try seen.append(alloc, k);
        }
    }
    var i: usize = 0;
    while (std.c.environ[i]) |entry_ptr| : (i += 1) {
        const s = std.mem.span(entry_ptr);
        const eq = std.mem.indexOfScalar(u8, s, '=') orelse continue;
        if (containsKey(seen.items, s[0..eq])) continue;
        if (isSensitiveHostEnvKey(s[0..eq])) continue;
        try list.append(alloc, entry_ptr);
    }
    try list.append(alloc, null);
    return list.items;
}

fn containsKey(keys: []const []const u8, key: []const u8) bool {
    for (keys) |k| {
        if (std.mem.eql(u8, k, key)) return true;
    }
    return false;
}
