//! Ejecución de procesos con sesión propia (SETSID), captura de salida en
//! archivo (stdout+stderr fusionables), timeout con kill del grupo completo.
const std = @import("std");
const builtin = @import("builtin");
const fsutil = @import("fsutil.zig");
const utf8safe = @import("utf8safe.zig");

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

pub const RunError = error{ SpawnFailed, OutOfMemory, ReadFailed };

// ---------- grupos vivos (para el handler de señales fatales) ----------
//
// Cada comando en curso se anota aquí con su pid (= pgid, por SETSID) y la
// ruta de su temporal. Si la TUI muere por una señal o un crash,
// terminateLiveGroups los termina y borra sus temporales: sin esto el
// grupo seguía corriendo huérfano y sin timeout. Solo átomos y arreglos
// fijos, porque se lee desde contexto de señal.

/// Cubre un grupo paralelo lleno de la TUI (parallel_execution.max_in_flight)
/// con holgura para el resto de procesos que corran a la vez: el indexador
/// de Grepy, el primer build, los follow-ups y un segundo grupo. Con 16, un
/// grupo de 8 más el indexador ya dejaba poco margen, y un comando sin slot
/// corría sin limpieza ante una señal (auditoría C, 2026-11-01). Cada slot
/// cuesta ~100 B estáticos.
pub const max_live_groups = 64;
/// Estado de un slot: 0 libre, `slot_reserving` mientras se anota, >0 el
/// pid vivo, `slot_reaped` cuando el hilo del comando ya cosechó al líder
/// (su pid puede reciclarse; solo queda borrar el temporal).
const slot_reserving: std.c.pid_t = -1;
const slot_reaped: std.c.pid_t = -2;
var live_pids: [max_live_groups]std.atomic.Value(std.c.pid_t) = @splat(std.atomic.Value(std.c.pid_t).init(0));
var live_paths: [max_live_groups][96]u8 = @splat(@splat(0));

/// Comandos que corrieron sin slot (la tabla estaba llena): sin limpieza
/// ante una señal. Debe quedar en 0; lo miran los contratos.
var unregistered_sessions = std.atomic.Value(usize).init(0);

/// Comandos que no cupieron en la tabla de limpieza desde el arranque.
pub fn unregisteredSessionCount() usize {
    return unregistered_sessions.load(.acquire);
}

/// Anota un grupo vivo. Sin slot libre devuelve null y el comando corre
/// igual (solo pierde la limpieza ante una señal) y se cuenta.
fn registerLiveGroup(pid: std.c.pid_t, out_path: []const u8) ?usize {
    for (&live_pids, 0..) |*slot, i| {
        if (slot.cmpxchgStrong(0, slot_reserving, .acq_rel, .monotonic) != null) continue;
        if (out_path.len < live_paths[i].len) {
            @memcpy(live_paths[i][0..out_path.len], out_path);
            live_paths[i][out_path.len] = 0;
        } else {
            live_paths[i][0] = 0;
        }
        slot.store(pid, .release);
        return i;
    }
    _ = unregistered_sessions.fetchAdd(1, .acq_rel);
    return null;
}

fn markLiveGroupReaped(slot: ?usize) void {
    const i = slot orelse return;
    live_pids[i].store(slot_reaped, .release);
}

fn unregisterLiveGroup(slot: ?usize) void {
    const i = slot orelse return;
    live_pids[i].store(0, .release);
}

/// Comandos en curso (contratos).
pub fn liveGroupCount() usize {
    var n: usize = 0;
    for (&live_pids) |*slot| {
        if (slot.load(.acquire) > 0) n += 1;
    }
    return n;
}

/// Temporal del primer comando en curso (contratos).
pub fn firstLiveGroupPathForTesting() ?[]const u8 {
    for (&live_pids, 0..) |*slot, i| {
        if (slot.load(.acquire) > 0 and live_paths[i][0] != 0) {
            return std.mem.sliceTo(&live_paths[i], 0);
        }
    }
    return null;
}

/// Copia la ruta del archivo temporal de salida de un comando activo de forma
/// atómica y libre de locks para que la TUI pueda inspeccionar las últimas
/// líneas mientras el proceso corre. Devuelve null si no hay procesos activos.
pub fn copyFirstLivePath(out: *[96]u8) ?[]const u8 {
    for (&live_pids, 0..) |*slot, i| {
        const pid = slot.load(.acquire);
        if (pid <= 0) continue;
        const path = std.mem.sliceTo(&live_paths[i], 0);
        if (path.len == 0 or path.len >= out.len) continue;
        @memcpy(out[0..path.len], path);
        out[path.len] = 0;
        if (slot.load(.acquire) != pid) continue;
        return out[0..path.len];
    }
    return null;
}

/// TERM a cada grupo vivo, gracia de abort_grace_ms mientras el hilo de su
/// comando lo cosecha, KILL al grupo (nietos que ignoraron el TERM) y
/// borrado de los temporales. Async-signal-safe: kill, poll y unlink. No
/// cosecha al líder: ese status es del hilo que corre el comando.
pub fn terminateLiveGroups() void {
    var termed: [max_live_groups]std.c.pid_t = @splat(0);
    var any = false;
    for (&live_pids, 0..) |*slot, i| {
        const pid = slot.load(.acquire);
        if (pid <= 0) continue;
        _ = std.c.kill(-pid, std.posix.SIG.TERM);
        termed[i] = pid;
        any = true;
    }
    if (any) {
        var waited: usize = 0;
        while (waited < abort_grace_ms) : (waited += 20) {
            var alive = false;
            for (termed, 0..) |pid, i| {
                if (pid > 0 and live_pids[i].load(.acquire) == pid) alive = true;
            }
            if (!alive) break;
            var none: [1]std.posix.pollfd = undefined;
            _ = std.c.poll(&none, 0, 20);
        }
        for (termed) |pid| {
            if (pid > 0) _ = std.c.kill(-pid, std.posix.SIG.KILL);
        }
    }
    for (&live_pids, 0..) |*slot, i| {
        const state = slot.load(.acquire);
        if ((state > 0 or state == slot_reaped) and live_paths[i][0] != 0) {
            _ = std.c.unlink(@ptrCast(&live_paths[i]));
        }
    }
}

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

/// runSession con bandera de abort: se sondea en cada vuelta (hasta 20 ms); al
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
    // Anotado mientras corre: una señal fatal de la TUI lo termina y borra
    // su temporal en vez de dejarlo huérfano.
    const live = registerLiveGroup(pid, out_path);
    defer unregisterLiveGroup(live);

    var status: c_int = 0;
    var timed_out = false;
    var aborted = false;
    const start_time_s = fsutil.nowF64();
    const timeout_limit_s: f64 = @floatFromInt(timeout_s);
    // Sondeo con backoff (1, 2, 4… hasta 20 ms): un comando de 3 ms vuelve
    // en ~3 ms en vez de pagar siempre los 20 ms del primer sueño; abort y
    // timeout se siguen mirando en cada vuelta.
    var poll_ms: u64 = 1;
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
        sleepMs(alloc, poll_ms);
        poll_ms = @min(poll_ms * 2, 20);
    }
    // El líder ya se cosechó: su pid puede reciclarse. Desde aquí el handler
    // solo borra el temporal.
    markLiveGroupReaped(live);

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
    try o.put(alloc, "output", .{ .string = try utf8safe.sanitizeDupe(alloc, partial) });
    try o.put(alloc, "returncode", .{ .integer = -1 });
    try o.put(alloc, "exception_info", .{ .string = aborted_info });
    try o.put(alloc, "extra", .{ .object = extra });
    return .{ .object = o };
}

pub fn timeoutDict(alloc: std.mem.Allocator, command: []const u8, timeout_s: u32, partial: []const u8) std.mem.Allocator.Error!std.json.Value {
    var extra: std.json.ObjectMap = .empty;
    try extra.put(alloc, "exception_type", .{ .string = "TimeoutExpired" });
    var o: std.json.ObjectMap = .empty;
    try o.put(alloc, "output", .{ .string = try utf8safe.sanitizeDupe(alloc, partial) });
    try o.put(alloc, "returncode", .{ .integer = -1 });
    try o.put(alloc, "exception_info", .{ .string = try std.fmt.allocPrint(
        alloc,
        "An error occurred while executing the command: TimeoutExpired: Command '{s}' timed out after {d} seconds",
        .{ command, timeout_s },
    ) });
    try o.put(alloc, "extra", .{ .object = extra });
    return .{ .object = o };
}
