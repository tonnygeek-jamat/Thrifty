//! Ejecución de procesos con sesión propia (SETSID), captura de salida en
//! archivo (stdout+stderr fusionables), timeout con kill del grupo completo.
const std = @import("std");
const builtin = @import("builtin");
const fsutil = @import("fsutil.zig");

extern "c" fn waitpid(pid: std.c.pid_t, status: *c_int, options: c_int) std.c.pid_t;
extern "c" fn execvpe(file: [*:0]const u8, argv: [*:null]const ?[*:0]const u8, envp: [*:null]const ?[*:0]const u8) c_int;

fn randomBytes(buf: []u8) void {
    fsutil.randomBytes(buf);
}

fn dupeZ(alloc: std.mem.Allocator, s: []const u8) std.mem.Allocator.Error![:0]u8 {
    const z = try alloc.allocSentinel(u8, s.len, 0);
    @memcpy(z, s);
    return z;
}

fn sleepMs(alloc: std.mem.Allocator, ms: u64) void {
    var threaded = std.Io.Threaded.init(alloc, .{});
    const io = threaded.io();
    std.Io.sleep(io, std.Io.Duration.fromMilliseconds(@intCast(ms)), .awake) catch {};
}

const WNOHANG: c_int = 1;

pub const SessionResult = struct {
    returncode: i32,
    output: []const u8,
    timed_out: bool,
    /// El usuario abortó (Esc): el grupo se terminó y output es parcial.
    aborted: bool = false,
};

/// Gracia entre SIGTERM y SIGKILL al abortar (fx 800 ms, maka 2 s): deja a
/// git/npm soltar locks sin hacer esperar al usuario.
const abort_grace_ms: usize = 500;

pub var active_pgid: std.atomic.Value(std.c.pid_t) = std.atomic.Value(std.c.pid_t).init(0);

pub const RunError = error{ SpawnFailed, OutOfMemory, ReadFailed };

/// Corre argv en sesión nueva (líder de grupo), cwd opcional, env dado
/// (slice terminado en null). timeout en segundos; al expirar mata al grupo.
pub fn runSession(
    alloc: std.mem.Allocator,
    argv: []const []const u8,
    cwd: []const u8,
    envp: []const ?[*:0]const u8,
    timeout_s: u32,
    merge_stderr: bool,
) RunError!SessionResult {
    return runSessionAbortable(alloc, argv, cwd, envp, timeout_s, merge_stderr, null);
}

/// runSession con bandera de abort: se sondea en cada vuelta de 20 ms; al
/// levantarse, SIGTERM al grupo, gracia corta y SIGKILL si sigue vivo.
pub fn runSessionAbortable(
    alloc: std.mem.Allocator,
    argv: []const []const u8,
    cwd: []const u8,
    envp: []const ?[*:0]const u8,
    timeout_s: u32,
    merge_stderr: bool,
    abort: ?*const std.atomic.Value(bool),
) RunError!SessionResult {
    var rand_bytes: [8]u8 = undefined;
    randomBytes(&rand_bytes);
    const printed = try std.fmt.allocPrint(alloc, "/tmp/minisweagent-proc-{x}.out", .{&rand_bytes});
    const out_path = try dupeZ(alloc, printed);

    var argv_z: std.ArrayList(?[*:0]const u8) = .empty;
    defer argv_z.deinit(alloc);
    for (argv) |arg| {
        const z = dupeZ(alloc, arg) catch return error.OutOfMemory;
        argv_z.append(alloc, z.ptr) catch return error.OutOfMemory;
    }
    argv_z.append(alloc, null) catch return error.OutOfMemory;

    var pid: std.c.pid_t = -1;
    const path_z = dupeZ(alloc, argv[0]) catch return error.OutOfMemory;
    const cwd_z: ?[:0]u8 = if (cwd.len > 0) (dupeZ(alloc, cwd) catch return error.OutOfMemory) else null;
    const argvp: [*:null]const ?[*:0]const u8 = @ptrCast(argv_z.items.ptr);
    const envpp: [*:null]const ?[*:0]const u8 = @ptrCast(envp.ptr);

    if (builtin.os.tag == .macos) {
        var actions: std.c.posix_spawn_file_actions_t = undefined;
        var attr: std.c.posix_spawnattr_t = undefined;
        _ = std.c.posix_spawn_file_actions_init(&actions);
        _ = std.c.posix_spawnattr_init(&attr);
        const flags = std.c.POSIX_SPAWN{ .SETSID = true };
        _ = std.c.posix_spawnattr_setflags(&attr, flags);

        // stdin del comando: /dev/null.
        _ = std.c.posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", 0, 0);
        const o_flags: c_int = @bitCast(std.posix.O{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true });
        _ = std.c.posix_spawn_file_actions_addopen(&actions, 10, out_path.ptr, o_flags, 0o600);
        _ = std.c.posix_spawn_file_actions_adddup2(&actions, 10, 1);
        if (merge_stderr) {
            _ = std.c.posix_spawn_file_actions_adddup2(&actions, 10, 2);
        } else {
            _ = std.c.posix_spawn_file_actions_addopen(&actions, 11, "/dev/null", 0x1, 0);
            _ = std.c.posix_spawn_file_actions_adddup2(&actions, 11, 2);
            _ = std.c.posix_spawn_file_actions_addclose(&actions, 11);
        }
        _ = std.c.posix_spawn_file_actions_addclose(&actions, 10);
        if (cwd_z) |dir| {
            _ = std.c.posix_spawn_file_actions_addchdir_np(&actions, dir.ptr);
        }

        const src = std.c.posix_spawnp(&pid, path_z.ptr, &actions, &attr, argvp, envpp);
        _ = std.c.posix_spawn_file_actions_destroy(&actions);
        _ = std.c.posix_spawnattr_destroy(&attr);
        if (src != 0) {
            return error.SpawnFailed;
        }
    } else {
        const fork_res = std.posix.fork() catch return error.SpawnFailed;
        if (fork_res == 0) {
            _ = std.posix.setsid() catch {};
            const dev_null_r = std.posix.openZ("/dev/null", .{ .ACCMODE = .RDONLY }, 0) catch -1;
            if (dev_null_r >= 0) {
                _ = std.posix.dup2(dev_null_r, 0) catch {};
                if (dev_null_r != 0) std.posix.close(dev_null_r);
            }
            const out_fd = std.posix.openZ(out_path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o600) catch -1;
            if (out_fd >= 0) {
                _ = std.posix.dup2(out_fd, 1) catch {};
                if (merge_stderr) {
                    _ = std.posix.dup2(out_fd, 2) catch {};
                }
                if (out_fd != 1 and out_fd != 2) std.posix.close(out_fd);
            }
            if (!merge_stderr) {
                const dev_null_w = std.posix.openZ("/dev/null", .{ .ACCMODE = .WRONLY }, 0) catch -1;
                if (dev_null_w >= 0) {
                    _ = std.posix.dup2(dev_null_w, 2) catch {};
                    if (dev_null_w != 2) std.posix.close(dev_null_w);
                }
            }
            if (cwd_z) |dir| {
                std.posix.chdir(dir) catch std.posix.exit(127);
            }
            _ = execvpe(path_z.ptr, argvp, envpp);
            std.posix.exit(127);
        }
        pid = fork_res;
    }
    active_pgid.store(pid, .release);
    defer active_pgid.store(0, .release);

    var status: c_int = 0;
    var timed_out = false;
    var aborted = false;
    const start_time_s = fsutil.nowF64();
    const timeout_limit_s: f64 = @floatFromInt(timeout_s);
    while (true) {
        const r = waitpid(pid, &status, WNOHANG);
        if (r == pid) break;
        if (r < 0) return error.SpawnFailed;
        if (abort) |flag| {
            if (flag.load(.acquire)) {
                aborted = true;
                std.posix.kill(-pid, std.posix.SIG.TERM) catch {};
                var waited: usize = 0;
                var reaped = false;
                while (waited < abort_grace_ms) : (waited += 20) {
                    if (waitpid(pid, &status, WNOHANG) == pid) {
                        reaped = true;
                        break;
                    }
                    sleepMs(alloc, 20);
                }
                // Hijos que ignoraron el TERM (o el líder ya murió y quedan
                // nietos en el grupo): KILL al grupo completo.
                std.posix.kill(-pid, std.posix.SIG.KILL) catch {};
                if (!reaped) _ = waitpid(pid, &status, 0);
                break;
            }
        }
        if (timeout_s > 0 and (fsutil.nowF64() - start_time_s) >= timeout_limit_s) {
            timed_out = true;
            // mata el GRUPO completo (el hijo es líder por SETSID)
            std.posix.kill(-pid, std.posix.SIG.KILL) catch {};
            _ = waitpid(pid, &status, 0);
            break;
        }
        sleepMs(alloc, 20);
    }

    defer fsutil.deleteFile(alloc, out_path) catch {};
    const output = fsutil.readFileAlloc(alloc, out_path) catch |err| blk: {
        if (err == error.FileNotFound) break :blk "";
        if (err == error.FileTooBig) {
            // Salida de más de 64 MiB: leer cabeza y cola para no agotar memoria ni fallar con ReadFailed
            var threaded = std.Io.Threaded.init(alloc, .{});
            defer threaded.deinit();
            const io = threaded.io();
            const file = std.Io.Dir.cwd().openFile(io, out_path, .{}) catch break :blk "... [output exceeded 64 MiB and could not be read] ...";
            defer file.close(io);
            const size = file.length(io) catch 64 * 1024 * 1024;
            var head_buf: [16 * 1024]u8 = undefined;
            const head_read = file.readPositionalAll(io, &head_buf, 0) catch 0;
            const head = head_buf[0..head_read];

            const tail_offset = if (size > 16 * 1024) size - 16 * 1024 else 0;
            var tail_buf: [16 * 1024]u8 = undefined;
            const tail_read = file.readPositionalAll(io, &tail_buf, tail_offset) catch 0;
            const tail = tail_buf[0..tail_read];

            break :blk std.fmt.allocPrint(
                alloc,
                "{s}\n... [output truncated: {d} bytes elided, total {d} bytes] ...\n{s}",
                .{ head, size -| (head_read + tail_read), size, tail },
            ) catch "... [output exceeded 64 MiB] ...";
        }
        return error.ReadFailed;
    };

    var rc: i32 = -1;
    if (!timed_out and !aborted) {
        const sig = status & 0x7f;
        if (sig == 0) {
            rc = (status >> 8) & 0xff;
        } else {
            rc = -sig;
        }
    }
    return .{ .returncode = rc, .output = output, .timed_out = timed_out, .aborted = aborted };
}

/// Envuelve una salida dict estándar {output, returncode, exception_info[, extra]}.
pub const ExecOutcome = struct {
    output: std.json.Value,
};

/// Observación de un comando que el usuario cortó (Esc): salida parcial,
/// returncode -1 y una exception_info que el modelo entiende al retomar.
pub const aborted_info = "The command was interrupted by the user (Esc) before it finished; the captured output may be partial and its effects may be incomplete.";

pub fn abortedDict(alloc: std.mem.Allocator, partial: []const u8) std.mem.Allocator.Error!std.json.Value {
    var extra: std.json.ObjectMap = .empty;
    try extra.put(alloc, "exception_type", .{ .string = "UserInterrupt" });
    var o: std.json.ObjectMap = .empty;
    try o.put(alloc, "output", .{ .string = try alloc.dupe(u8, partial) });
    try o.put(alloc, "returncode", .{ .integer = -1 });
    try o.put(alloc, "exception_info", .{ .string = aborted_info });
    try o.put(alloc, "extra", .{ .object = extra });
    return .{ .object = o };
}

pub fn timeoutDict(alloc: std.mem.Allocator, command: []const u8, timeout_s: u32, partial: []const u8) std.mem.Allocator.Error!std.json.Value {
    var extra: std.json.ObjectMap = .empty;
    try extra.put(alloc, "exception_type", .{ .string = "TimeoutExpired" });
    var o: std.json.ObjectMap = .empty;
    try o.put(alloc, "output", .{ .string = try alloc.dupe(u8, partial) });
    try o.put(alloc, "returncode", .{ .integer = -1 });
    try o.put(alloc, "exception_info", .{ .string = try std.fmt.allocPrint(
        alloc,
        "An error occurred while executing the command: TimeoutExpired: Command '{s}' timed out after {d} seconds",
        .{ command, timeout_s },
    ) });
    try o.put(alloc, "extra", .{ .object = extra });
    return .{ .object = o };
}
