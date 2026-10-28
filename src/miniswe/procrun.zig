//! Ejecución de procesos con sesión propia (SETSID), captura de salida en
//! archivo (stdout+stderr fusionables), timeout con kill del grupo completo.
const std = @import("std");
const fsutil = @import("fsutil.zig");

extern "c" fn waitpid(pid: std.c.pid_t, status: *c_int, options: c_int) std.c.pid_t;
extern "c" fn arc4random_buf(buf: *anyopaque, len: usize) void;

fn randomBytes(buf: []u8) void {
    arc4random_buf(buf.ptr, buf.len);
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

    var actions: std.c.posix_spawn_file_actions_t = undefined;
    var attr: std.c.posix_spawnattr_t = undefined;
    _ = std.c.posix_spawn_file_actions_init(&actions);
    _ = std.c.posix_spawnattr_init(&attr);
    const flags = std.c.POSIX_SPAWN{ .SETSID = true };
    _ = std.c.posix_spawnattr_setflags(&attr, flags);

    // stdin del comando: /dev/null. Heredar la terminal de la TUI dejaba que
    // un comando interactivo se comiera las teclas del usuario y, cuando la
    // TUI no tiene terminal controladora, que la sesión nueva del comando se
    // adueñara del PTY y lo colgara al terminar (la TUI quedaba sin salida).
    _ = std.c.posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", 0, 0);
    const O_WRONLY_TRUNC: c_int = 0x1 | 0x200 | 0x400; // O_WRONLY|O_CREAT|O_TRUNC
    _ = std.c.posix_spawn_file_actions_addopen(&actions, 10, out_path.ptr, O_WRONLY_TRUNC, 0o600);
    _ = std.c.posix_spawn_file_actions_adddup2(&actions, 10, 1);
    if (merge_stderr) {
        _ = std.c.posix_spawn_file_actions_adddup2(&actions, 10, 2);
    } else {
        _ = std.c.posix_spawn_file_actions_addopen(&actions, 11, "/dev/null", 0x1, 0);
        _ = std.c.posix_spawn_file_actions_adddup2(&actions, 11, 2);
        _ = std.c.posix_spawn_file_actions_addclose(&actions, 11);
    }
    _ = std.c.posix_spawn_file_actions_addclose(&actions, 10);
    if (cwd.len > 0) {
        const cwd_z = dupeZ(alloc, cwd) catch return error.OutOfMemory;
        _ = std.c.posix_spawn_file_actions_addchdir_np(&actions, cwd_z.ptr);
    }

    var argv_z: std.ArrayList(?[*:0]const u8) = .empty;
    defer argv_z.deinit(alloc);
    for (argv) |arg| {
        const z = dupeZ(alloc, arg) catch return error.OutOfMemory;
        argv_z.append(alloc, z.ptr) catch return error.OutOfMemory;
    }
    argv_z.append(alloc, null) catch return error.OutOfMemory;

    var pid: std.c.pid_t = -1;
    const path_z = dupeZ(alloc, argv[0]) catch return error.OutOfMemory;
    const argvp: [*:null]const ?[*:0]const u8 = @ptrCast(argv_z.items.ptr);
    const envpp: [*:null]const ?[*:0]const u8 = @ptrCast(envp.ptr);
    const src = std.c.posix_spawnp(&pid, path_z.ptr, &actions, &attr, argvp, envpp);
    _ = std.c.posix_spawn_file_actions_destroy(&actions);
    _ = std.c.posix_spawnattr_destroy(&attr);
    if (src != 0) {
        return error.SpawnFailed;
    }

    var status: c_int = 0;
    var timed_out = false;
    var aborted = false;
    var iters: usize = 0;
    const max_iters: usize = @as(usize, timeout_s) * 50; // 20 ms por iteración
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
        if (timeout_s > 0 and iters >= max_iters) {
            timed_out = true;
            // mata el GRUPO completo (el hijo es líder por SETSID)
            std.posix.kill(-pid, std.posix.SIG.KILL) catch {};
            _ = waitpid(pid, &status, 0);
            break;
        }
        sleepMs(alloc, 20);
        iters += 1;
    }

    const output = fsutil.readFileAlloc(alloc, out_path) catch |err| blk: {
        if (err == error.FileNotFound) break :blk "";
        return error.ReadFailed;
    };
    fsutil.deleteFile(alloc, out_path) catch {};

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
pub const aborted_info = "The command was interrupted by the user (Esc) before it finished; the output above may be partial and its effects may be incomplete.";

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
