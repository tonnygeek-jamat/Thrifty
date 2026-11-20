//! Ejecución de procesos con sesión propia (SETSID), captura de salida en
//! archivo (stdout+stderr fusionables), timeout con kill del grupo completo.
const std = @import("std");
const builtin = @import("builtin");
const fsutil = @import("fsutil.zig");
const utf8safe = @import("utf8safe.zig");

extern "c" fn waitpid(pid: std.c.pid_t, status: *c_int, options: c_int) std.c.pid_t;
extern "c" fn execvpe(file: [*:0]const u8, argv: [*:null]const ?[*:0]const u8, envp: [*:null]const ?[*:0]const u8) c_int;

const mac_c = if (builtin.os.tag == .macos) struct {
    const PROC_PGRP_ONLY: u32 = 2;
    const PROC_PIDTASKALLINFO: c_int = 2;
    const CTL_KERN: c_int = 1;
    const KERN_PROCARGS2: c_int = 49;

    const MachTimebaseInfo = extern struct {
        numer: u32 = 1,
        denom: u32 = 1,
    };

    const ProcBsdInfo = extern struct {
        pbi_flags: u32,
        pbi_status: u32,
        pbi_xstatus: u32,
        pbi_pid: u32,
        pbi_ppid: u32,
        pbi_uid: u32,
        pbi_gid: u32,
        pbi_ruid: u32,
        pbi_rgid: u32,
        pbi_svuid: u32,
        pbi_svgid: u32,
        rfu_1: u32,
        pbi_comm: [16]u8,
        pbi_name: [32]u8,
        pbi_nfiles: u32,
        pbi_pgid: u32,
        pbi_pjobc: u32,
        e_tdev: u32,
        e_tpgid: u32,
        pbi_nice: i32,
        pbi_start_tvsec: u64,
        pbi_start_tvusec: u64,
    };

    const ProcTaskInfo = extern struct {
        pti_virtual_size: u64,
        pti_resident_size: u64,
        pti_total_user: u64,
        pti_total_system: u64,
        pti_threads_user: u64,
        pti_threads_system: u64,
        pti_policy: i32,
        pti_faults: i32,
        pti_pageins: i32,
        pti_cow_faults: i32,
        pti_messages_sent: i32,
        pti_messages_received: i32,
        pti_syscalls_mach: i32,
        pti_syscalls_unix: i32,
        pti_csw: i32,
        pti_threadnum: i32,
        pti_numrunning: i32,
        pti_priority: i32,
    };

    const ProcTaskAllInfo = extern struct {
        pbsd: ProcBsdInfo,
        ptinfo: ProcTaskInfo,
    };

    comptime {
        std.debug.assert(@sizeOf(ProcTaskAllInfo) == 232);
        std.debug.assert(@offsetOf(ProcTaskAllInfo, "pbsd") + @offsetOf(ProcBsdInfo, "pbi_pid") == 12);
        std.debug.assert(@offsetOf(ProcTaskAllInfo, "pbsd") + @offsetOf(ProcBsdInfo, "pbi_ppid") == 16);
        std.debug.assert(@offsetOf(ProcTaskAllInfo, "pbsd") + @offsetOf(ProcBsdInfo, "pbi_comm") == 48);
        std.debug.assert(@offsetOf(ProcTaskAllInfo, "pbsd") + @offsetOf(ProcBsdInfo, "pbi_name") == 64);
        std.debug.assert(@offsetOf(ProcTaskAllInfo, "ptinfo") + @offsetOf(ProcTaskInfo, "pti_total_user") == 152);
        std.debug.assert(@offsetOf(ProcTaskAllInfo, "ptinfo") + @offsetOf(ProcTaskInfo, "pti_total_system") == 160);
        std.debug.assert(@offsetOf(ProcTaskAllInfo, "ptinfo") + @offsetOf(ProcTaskInfo, "pti_numrunning") == 224);
    }

    extern "c" fn proc_listpids(type_: u32, typeinfo: u32, buffer: ?*anyopaque, buffersize: c_int) c_int;
    extern "c" fn proc_pidinfo(pid: c_int, flavor: c_int, arg: u64, buffer: ?*anyopaque, buffersize: c_int) c_int;
    extern "c" fn mach_timebase_info(info: *MachTimebaseInfo) c_int;
    extern "c" fn sysctl(name: [*]const c_int, namelen: c_uint, oldp: ?*anyopaque, oldlenp: *usize, newp: ?*const anyopaque, newlen: usize) c_int;
} else struct {};

fn randomBytes(buf: []u8) void {
    fsutil.randomBytes(buf);
}

fn dupeZ(alloc: std.mem.Allocator, s: []const u8) std.mem.Allocator.Error![:0]u8 {
    const z = try alloc.allocSentinel(u8, s.len, 0);
    @memcpy(z, s);
    return z;
}

fn nowMs() i64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(std.c.CLOCK.REALTIME, &ts);
    return @as(i64, @intCast(ts.sec)) * 1000 + @divFloor(@as(i64, @intCast(ts.nsec)), 1_000_000);
}

fn monotonicMs() i64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(std.c.CLOCK.MONOTONIC, &ts);
    return @as(i64, @intCast(ts.sec)) * 1000 + @divFloor(@as(i64, @intCast(ts.nsec)), 1_000_000);
}

fn waitpidNoIntr(pid: std.c.pid_t, status: *c_int, options: c_int) std.c.pid_t {
    while (true) {
        const r = waitpid(pid, status, options);
        if (r < 0 and std.c.errno(r) == .INTR) continue;
        return r;
    }
}

fn sleepIoMs(io: std.Io, ms: u64) void {
    std.Io.sleep(io, std.Io.Duration.fromMilliseconds(@intCast(ms)), .awake) catch {};
}

const WNOHANG: c_int = 1;

pub const LiveRole = enum(u8) {
    background = 0,
    foreground = 1,
};

pub const LiveSnapshot = struct {
    active: bool = false,
    pid: std.c.pid_t = 0,
    started_ms: i64 = 0,
    last_output_ms: i64 = 0,
    last_cpu_ms: i64 = 0,
    output_bytes: u64 = 0,
    cpu_ns: u64 = 0,
    proc_count: u16 = 0,
    running_threads: u16 = 0,
    out_path_len: usize = 0,
    out_path_buf: [96]u8 = @splat(0),
    child_name_len: usize = 0,
    child_name_buf: [64]u8 = @splat(0),

    pub fn outPath(self: *const LiveSnapshot) []const u8 {
        return self.out_path_buf[0..self.out_path_len];
    }

    pub fn childName(self: *const LiveSnapshot) []const u8 {
        return self.child_name_buf[0..self.child_name_len];
    }

    pub fn elapsedMs(self: *const LiveSnapshot, now_ms: i64) i64 {
        if (self.started_ms <= 0) return 0;
        return @max(0, now_ms - self.started_ms);
    }

    pub fn silentMs(self: *const LiveSnapshot, now_ms: i64) i64 {
        const ref = if (self.last_output_ms > 0) self.last_output_ms else self.started_ms;
        if (ref <= 0) return 0;
        return @max(0, now_ms - ref);
    }

    pub fn cpuActiveRecently(self: *const LiveSnapshot, now_ms: i64, window_ms: i64) bool {
        if (self.running_threads > 0) return true;
        if (self.cpu_ns == 0 or self.last_cpu_ms <= self.started_ms) return false;
        return (now_ms - self.last_cpu_ms) <= window_ms;
    }
};

/// Estado vivo de un comando en curso (actualizado por procrun, leído sin
/// bloqueos largos por la TUI en cada frame).
pub const LiveProgress = struct {
    busy: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    active: bool = false,
    pid: std.c.pid_t = 0,
    started_ms: i64 = 0,
    last_output_ms: i64 = 0,
    last_cpu_ms: i64 = 0,
    output_bytes: u64 = 0,
    cpu_ns: u64 = 0,
    proc_count: u16 = 0,
    running_threads: u16 = 0,
    out_path_len: usize = 0,
    out_path_buf: [96]u8 = @splat(0),
    child_name_len: usize = 0,
    child_name_buf: [64]u8 = @splat(0),

    fn lock(self: *LiveProgress) void {
        while (self.busy.cmpxchgWeak(false, true, .acquire, .monotonic) != null) std.atomic.spinLoopHint();
    }

    fn unlock(self: *LiveProgress) void {
        self.busy.store(false, .release);
    }

    pub fn reset(self: *LiveProgress) void {
        self.lock();
        defer self.unlock();
        self.active = false;
        self.pid = 0;
        self.started_ms = 0;
        self.last_output_ms = 0;
        self.last_cpu_ms = 0;
        self.output_bytes = 0;
        self.cpu_ns = 0;
        self.proc_count = 0;
        self.running_threads = 0;
        self.out_path_len = 0;
        self.child_name_len = 0;
    }

    pub fn begin(self: *LiveProgress, pid: std.c.pid_t, out_path: []const u8, start_ms: i64) void {
        self.lock();
        defer self.unlock();
        self.active = true;
        self.pid = pid;
        self.started_ms = start_ms;
        self.last_output_ms = start_ms;
        self.last_cpu_ms = start_ms;
        self.output_bytes = 0;
        self.cpu_ns = 0;
        self.proc_count = 1;
        self.running_threads = 0;
        const plen = @min(out_path.len, self.out_path_buf.len);
        @memcpy(self.out_path_buf[0..plen], out_path[0..plen]);
        self.out_path_len = plen;
        self.child_name_len = 0;
    }

    pub fn finish(self: *LiveProgress) void {
        self.lock();
        defer self.unlock();
        self.active = false;
    }

    pub fn updateOutput(self: *LiveProgress, bytes: u64, at_ms: i64) void {
        self.lock();
        defer self.unlock();
        if (bytes != self.output_bytes) {
            self.output_bytes = bytes;
            self.last_output_ms = at_ms;
        }
    }

    pub fn updateProc(
        self: *LiveProgress,
        cpu_ns: u64,
        proc_count: u16,
        running_threads: u16,
        child_name: []const u8,
        at_ms: i64,
    ) void {
        self.lock();
        defer self.unlock();
        if (cpu_ns > self.cpu_ns +| 10_000) {
            self.cpu_ns = cpu_ns;
            self.last_cpu_ms = at_ms;
        } else if (cpu_ns > self.cpu_ns) {
            self.cpu_ns = cpu_ns;
        }
        self.proc_count = proc_count;
        self.running_threads = running_threads;
        if (child_name.len > 0) {
            const clen = @min(child_name.len, self.child_name_buf.len);
            @memcpy(self.child_name_buf[0..clen], child_name[0..clen]);
            self.child_name_len = clen;
        }
    }

    pub fn snapshot(self: *LiveProgress) LiveSnapshot {
        self.lock();
        defer self.unlock();
        return .{
            .active = self.active,
            .pid = self.pid,
            .started_ms = self.started_ms,
            .last_output_ms = self.last_output_ms,
            .last_cpu_ms = self.last_cpu_ms,
            .output_bytes = self.output_bytes,
            .cpu_ns = self.cpu_ns,
            .proc_count = self.proc_count,
            .running_threads = self.running_threads,
            .out_path_len = self.out_path_len,
            .out_path_buf = self.out_path_buf,
            .child_name_len = self.child_name_len,
            .child_name_buf = self.child_name_buf,
        };
    }

    /// Para tests y depuración: fija timestamps/contadores sin esperar un proceso real.
    pub fn setForTesting(self: *LiveProgress, snap: LiveSnapshot) void {
        self.lock();
        defer self.unlock();
        self.active = snap.active;
        self.pid = snap.pid;
        self.started_ms = snap.started_ms;
        self.last_output_ms = snap.last_output_ms;
        self.last_cpu_ms = snap.last_cpu_ms;
        self.output_bytes = snap.output_bytes;
        self.cpu_ns = snap.cpu_ns;
        self.proc_count = snap.proc_count;
        self.running_threads = snap.running_threads;
        self.out_path_len = snap.out_path_len;
        self.out_path_buf = snap.out_path_buf;
        self.child_name_len = snap.child_name_len;
        self.child_name_buf = snap.child_name_buf;
    }
};

pub const SessionResult = struct {
    returncode: i32,
    output: []const u8,
    timed_out: bool,
    /// El usuario abortó (Esc): el grupo se terminó y output es parcial.
    aborted: bool = false,
};

pub const RunOptions = struct {
    abort: ?*const std.atomic.Value(bool) = null,
    progress: ?*LiveProgress = null,
    role: LiveRole = .foreground,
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
var live_roles: [max_live_groups]std.atomic.Value(u8) = @splat(std.atomic.Value(u8).init(0));
var live_seq: [max_live_groups]std.atomic.Value(u32) = @splat(std.atomic.Value(u32).init(0));

/// Comandos que corrieron sin slot (la tabla estaba llena): sin limpieza
/// ante una señal. Debe quedar en 0; lo miran los contratos.
var unregistered_sessions = std.atomic.Value(usize).init(0);

/// Comandos que no cupieron en la tabla de limpieza desde el arranque.
pub fn unregisteredSessionCount() usize {
    return unregistered_sessions.load(.acquire);
}

/// Anota un grupo vivo. Sin slot libre devuelve null y el comando corre
/// igual (solo pierde la limpieza ante una señal) y se cuenta.
fn registerLiveGroup(pid: std.c.pid_t, out_path: []const u8, role: LiveRole) ?usize {
    for (&live_pids, 0..) |*slot, i| {
        if (slot.cmpxchgStrong(0, slot_reserving, .acq_rel, .monotonic) != null) continue;
        const seq = live_seq[i].load(.monotonic);
        live_seq[i].store(seq +% 1, .release);
        if (out_path.len < live_paths[i].len) {
            @memcpy(live_paths[i][0..out_path.len], out_path);
            live_paths[i][out_path.len] = 0;
        } else {
            live_paths[i][0] = 0;
        }
        live_roles[i].store(@backingInt(role), .release);
        live_seq[i].store(seq +% 2, .release);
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
    const seq = live_seq[i].load(.monotonic);
    live_seq[i].store(seq +% 1, .release);
    live_paths[i][0] = 0;
    live_roles[i].store(0, .release);
    live_seq[i].store(seq +% 2, .release);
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

fn copySlotPath(i: usize, pid: std.c.pid_t, out: *[96]u8) ?[]const u8 {
    var attempts: usize = 0;
    while (attempts < 4) : (attempts += 1) {
        const s1 = live_seq[i].load(.acquire);
        if ((s1 & 1) != 0) continue;
        if (live_pids[i].load(.acquire) != pid) return null;
        var local: [96]u8 = undefined;
        var len: usize = 0;
        while (len < local.len) : (len += 1) {
            const b = live_paths[i][len];
            local[len] = b;
            if (b == 0) break;
        }
        const s2 = live_seq[i].load(.acquire);
        if (s1 != s2) continue;
        if (live_pids[i].load(.acquire) != pid) return null;
        if (len == 0 or len >= out.len) return null;
        @memcpy(out[0..len], local[0..len]);
        out[len] = 0;
        return out[0..len];
    }
    return null;
}

/// Copia la ruta del archivo temporal de salida de un comando activo de forma
/// atómica y libre de locks para que la TUI pueda inspeccionar las últimas
/// líneas mientras el proceso corre. Prefiere comandos foreground sobre
/// helpers/indexadores en segundo plano. Devuelve null si no hay activos.
pub fn copyFirstLivePath(out: *[96]u8) ?[]const u8 {
    for (&live_pids, 0..) |*slot, i| {
        const pid = slot.load(.acquire);
        if (pid <= 0) continue;
        if (live_roles[i].load(.acquire) != @backingInt(LiveRole.foreground)) continue;
        if (copySlotPath(i, pid, out)) |p| return p;
    }
    for (&live_pids, 0..) |*slot, i| {
        const pid = slot.load(.acquire);
        if (pid <= 0) continue;
        if (copySlotPath(i, pid, out)) |p| return p;
    }
    return null;
}

const GroupProbe = struct {
    cpu_ns: u64 = 0,
    proc_count: u16 = 0,
    running_threads: u16 = 0,
    child_len: usize = 0,
    child_buf: [64]u8 = @splat(0),

    fn childName(self: *const GroupProbe) []const u8 {
        return self.child_buf[0..self.child_len];
    }

    fn setChild(self: *GroupProbe, text: []const u8) void {
        const n = @min(text.len, self.child_buf.len);
        @memcpy(self.child_buf[0..n], text[0..n]);
        self.child_len = n;
    }
};

fn isShellOrInterpreterName(name: []const u8) bool {
    const exact = [_][]const u8{ "bash", "sh", "zsh", "dash", "python", "Python", "node", "ruby", "perl", "php" };
    for (exact) |e| {
        if (std.mem.eql(u8, name, e)) return true;
    }
    return std.mem.startsWith(u8, name, "python3") or std.mem.startsWith(u8, name, "Python3");
}

fn sanitizePrintableName(src: []const u8, dst: []u8) usize {
    var n: usize = 0;
    for (src) |ch| {
        if (n >= dst.len) break;
        if (ch >= 0x20 and ch < 0x7f) {
            dst[n] = ch;
            n += 1;
        }
    }
    return n;
}

fn baseToken(arg: []const u8) []const u8 {
    if (std.mem.lastIndexOfScalar(u8, arg, '/')) |slash| {
        if (slash + 1 < arg.len) return arg[slash + 1 ..];
    }
    return arg;
}

fn formatInterpreterLabel(args: []const []const u8, comm: []const u8, dst: []u8) usize {
    if (args.len <= 1) return sanitizePrintableName(comm, dst);
    var first_idx: ?usize = null;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (a.len == 0) continue;
        if (std.mem.eql(u8, a, "-m") and i + 1 < args.len) {
            first_idx = i + 1;
            break;
        }
        if (a[0] == '-') continue;
        first_idx = i;
        break;
    }
    const idx = first_idx orelse return sanitizePrintableName(comm, dst);
    const primary = baseToken(args[idx]);
    if (primary.len == 0) return sanitizePrintableName(comm, dst);

    var n = sanitizePrintableName(primary, dst);
    var j = idx + 1;
    while (j < args.len) : (j += 1) {
        const sub = args[j];
        if (sub.len == 0 or sub[0] == '-' or std.mem.indexOfScalar(u8, sub, '=') != null) continue;
        if (n + 2 >= dst.len) break;
        const sub_base = baseToken(sub);
        if (sub_base.len == 0) continue;
        dst[n] = ' ';
        n += 1;
        n += sanitizePrintableName(sub_base, dst[n..]);
        break;
    }
    return n;
}

fn probeMacChildArgsLabel(pid: std.c.pid_t, comm: []const u8, dst: []u8) usize {
    if (comptime builtin.os.tag != .macos) return sanitizePrintableName(comm, dst);
    if (!isShellOrInterpreterName(comm)) return sanitizePrintableName(comm, dst);

    var raw: [16384]u8 = undefined;
    var len: usize = raw.len;
    var mib = [_]c_int{ mac_c.CTL_KERN, mac_c.KERN_PROCARGS2, pid };
    if (mac_c.sysctl(&mib, 3, &raw, &len, null, 0) != 0 or len <= 8) {
        return sanitizePrintableName(comm, dst);
    }
    const bounded_len = @min(len, raw.len);
    const argc_raw = std.mem.readInt(i32, raw[0..4], .little);
    if (argc_raw <= 1) return sanitizePrintableName(comm, dst);
    const argc: usize = @min(@as(usize, @intCast(argc_raw)), 8);

    var pos: usize = 4;
    while (pos < bounded_len and raw[pos] != 0) : (pos += 1) {}
    while (pos < bounded_len and raw[pos] == 0) : (pos += 1) {}

    var arg_slices: [8][]const u8 = undefined;
    var found: usize = 0;
    while (found < argc and pos < bounded_len) {
        const start = pos;
        while (pos < bounded_len and raw[pos] != 0) : (pos += 1) {}
        if (pos > start) {
            arg_slices[found] = raw[start..pos];
            found += 1;
        }
        pos += 1;
    }
    return formatInterpreterLabel(arg_slices[0..found], comm, dst);
}

fn probeGroupInfo(pgid: std.c.pid_t) GroupProbe {
    var result: GroupProbe = .{};
    if (pgid <= 0) return result;
    if (comptime builtin.os.tag == .macos) {
        var pids: [64]i32 = @splat(0);
        const bytes = mac_c.proc_listpids(mac_c.PROC_PGRP_ONLY, @intCast(pgid), &pids, @sizeOf(@TypeOf(pids)));
        if (bytes <= 0) return result;
        const n = @min(@divTrunc(@as(usize, @intCast(bytes)), @sizeOf(i32)), pids.len);

        var tb: mac_c.MachTimebaseInfo = .{};
        _ = mac_c.mach_timebase_info(&tb);
        if (tb.denom == 0) tb.denom = 1;

        const Entry = struct {
            pid: i32,
            ppid: i32,
            running: bool,
            comm_len: usize,
            comm: [32]u8,
        };
        var entries: [64]Entry = undefined;
        var count: usize = 0;
        var cpu_total: u128 = 0;
        var run_total: u16 = 0;

        for (pids[0..n]) |p| {
            if (p <= 0) continue;
            var info: mac_c.ProcTaskAllInfo = undefined;
            const ret = mac_c.proc_pidinfo(p, mac_c.PROC_PIDTASKALLINFO, 0, &info, @sizeOf(mac_c.ProcTaskAllInfo));
            if (ret < @sizeOf(mac_c.ProcTaskAllInfo)) continue;

            const user_mach: u128 = info.ptinfo.pti_total_user;
            const sys_mach: u128 = info.ptinfo.pti_total_system;
            cpu_total += ((user_mach + sys_mach) * tb.numer) / tb.denom;
            const thr_run: u16 = @intCast(@max(0, info.ptinfo.pti_numrunning));
            run_total +|= thr_run;

            const name_slice = std.mem.sliceTo(&info.pbsd.pbi_name, 0);
            const comm_slice = if (name_slice.len > 0) name_slice else std.mem.sliceTo(&info.pbsd.pbi_comm, 0);
            var e = Entry{
                .pid = @intCast(info.pbsd.pbi_pid),
                .ppid = @intCast(info.pbsd.pbi_ppid),
                .running = info.pbsd.pbi_status == 2 or thr_run > 0,
                .comm_len = @min(comm_slice.len, 32),
                .comm = @splat(0),
            };
            @memcpy(e.comm[0..e.comm_len], comm_slice[0..e.comm_len]);
            entries[count] = e;
            count += 1;
        }

        result.proc_count = @intCast(count);
        result.running_threads = run_total;
        result.cpu_ns = @intCast(@min(cpu_total, std.math.maxInt(u64)));
        if (count == 0) return result;

        var chosen_idx: usize = 0;
        var chosen_score: i32 = -1;
        for (entries[0..count], 0..) |e, idx| {
            var is_parent = false;
            for (entries[0..count]) |other| {
                if (other.ppid == e.pid and other.pid != e.pid) {
                    is_parent = true;
                    break;
                }
            }
            const comm = e.comm[0..e.comm_len];
            var score: i32 = 0;
            if (e.pid != pgid) score += 100;
            if (!is_parent) score += 50;
            if (!isShellOrInterpreterName(comm)) score += 20;
            if (e.running) score += 10;
            if (score > chosen_score or (score == chosen_score and e.pid > entries[chosen_idx].pid)) {
                chosen_score = score;
                chosen_idx = idx;
            }
        }
        const best = entries[chosen_idx];
        var label_buf: [64]u8 = @splat(0);
        const label_len = probeMacChildArgsLabel(best.pid, best.comm[0..best.comm_len], &label_buf);
        result.setChild(label_buf[0..label_len]);
    }
    return result;
}

fn probeOutBytes(io: std.Io, out_path: []const u8) ?u64 {
    const st = std.Io.Dir.cwd().statFile(io, out_path, .{}) catch return null;
    return st.size;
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
        for (termed, 0..) |pid, i| {
            if (pid > 0 and live_pids[i].load(.acquire) == pid) {
                _ = std.c.kill(-pid, std.posix.SIG.KILL);
            }
        }
    }
    for (&live_pids, 0..) |*slot, i| {
        const state = slot.load(.acquire);
        if ((state > 0 or state == slot_reaped) and live_paths[i][0] != 0) {
            _ = std.c.unlink(@ptrCast(&live_paths[i]));
        }
    }
}

/// Copia `std.c.environ` a un slice terminado en `null`.
pub fn inheritedEnvp(alloc: std.mem.Allocator) std.mem.Allocator.Error![]const ?[*:0]const u8 {
    var env: std.ArrayList(?[*:0]const u8) = .empty;
    errdefer env.deinit(alloc);
    var i: usize = 0;
    while (std.c.environ[i]) |entry| : (i += 1) {
        try env.append(alloc, entry);
    }
    try env.append(alloc, null);
    return try env.toOwnedSlice(alloc);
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
    return runSessionAbortableOpts(alloc, argv, cwd, envp, timeout_s, merge_stderr, .{ .role = .background });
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
    return runSessionAbortableOpts(alloc, argv, cwd, envp, timeout_s, merge_stderr, .{
        .abort = abort,
        .role = .foreground,
    });
}

pub fn runSessionAbortableOpts(
    alloc: std.mem.Allocator,
    argv: []const []const u8,
    cwd: []const u8,
    envp: []const ?[*:0]const u8,
    timeout_s: u32,
    merge_stderr: bool,
    opts: RunOptions,
) RunError!SessionResult {
    if (argv.len == 0) return error.SpawnFailed;

    var spawn_arena = std.heap.ArenaAllocator.init(alloc);
    defer spawn_arena.deinit();
    const sa = spawn_arena.allocator();

    var rand_bytes: [8]u8 = undefined;
    randomBytes(&rand_bytes);
    const printed = try std.fmt.allocPrint(sa, "/tmp/minisweagent-proc-{x}.out", .{&rand_bytes});
    const out_path = try dupeZ(sa, printed);

    var argv_z: std.ArrayList(?[*:0]const u8) = .empty;
    for (argv) |arg| {
        const z = dupeZ(sa, arg) catch return error.OutOfMemory;
        argv_z.append(sa, z.ptr) catch return error.OutOfMemory;
    }
    argv_z.append(sa, null) catch return error.OutOfMemory;

    var empty_env = [_:null]?[*:0]const u8{null};
    const envpp: [*:null]const ?[*:0]const u8 = blk: {
        if (envp.len > 0 and envp[envp.len - 1] == null) {
            break :blk @ptrCast(envp.ptr);
        }
        if (envp.len == 0) {
            break :blk &empty_env;
        }
        const copied = sa.alloc(?[*:0]const u8, envp.len + 1) catch return error.OutOfMemory;
        @memcpy(copied[0..envp.len], envp);
        copied[envp.len] = null;
        break :blk @ptrCast(copied.ptr);
    };

    var pid: std.c.pid_t = -1;
    const path_z = dupeZ(sa, argv[0]) catch return error.OutOfMemory;
    const cwd_z: ?[:0]u8 = if (cwd.len > 0) (dupeZ(sa, cwd) catch return error.OutOfMemory) else null;
    const argvp: [*:null]const ?[*:0]const u8 = @ptrCast(argv_z.items.ptr);

    if (builtin.os.tag == .macos) {
        var actions: std.c.posix_spawn_file_actions_t = undefined;
        var attr: std.c.posix_spawnattr_t = undefined;
        _ = std.c.posix_spawn_file_actions_init(&actions);
        _ = std.c.posix_spawnattr_init(&attr);
        const flags = std.c.POSIX_SPAWN{ .SETSID = true, .CLOEXEC_DEFAULT = true };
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
            var fd: c_int = 3;
            while (fd < 4096) : (fd += 1) _ = std.c.close(fd);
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
    const live = registerLiveGroup(pid, out_path, opts.role);
    defer unregisterLiveGroup(live);
    defer fsutil.deleteFile(alloc, out_path) catch {};

    const start_ms = nowMs();
    if (opts.progress) |p| p.begin(pid, out_path, start_ms);
    defer if (opts.progress) |p| p.finish();

    var threaded = std.Io.Threaded.init(alloc, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var status: c_int = 0;
    var timed_out = false;
    var aborted = false;
    const start_mono_ms = monotonicMs();
    const timeout_limit_ms: i64 = @as(i64, @intCast(timeout_s)) * 1000;
    var last_io_probe_ms: i64 = start_ms;
    var last_proc_probe_ms: i64 = start_ms;
    var probed_proc_once = false;

    // Sondeo con backoff (1, 2, 4… hasta 20 ms): un comando de 3 ms vuelve
    // en ~3 ms en vez de pagar siempre los 20 ms del primer sueño; abort y
    // timeout se siguen mirando en cada vuelta.
    var poll_ms: u64 = 1;
    while (true) {
        const r = waitpidNoIntr(pid, &status, WNOHANG);
        if (r == pid) break;
        if (r < 0) {
            std.posix.kill(-pid, std.posix.SIG.KILL) catch {};
            _ = waitpidNoIntr(pid, &status, 0);
            markLiveGroupReaped(live);
            return error.SpawnFailed;
        }
        if (opts.abort) |flag| {
            if (flag.load(.acquire)) {
                aborted = true;
                std.posix.kill(-pid, std.posix.SIG.TERM) catch {};
                var waited: usize = 0;
                var reaped = false;
                while (waited < abort_grace_ms) : (waited += 20) {
                    if (waitpidNoIntr(pid, &status, WNOHANG) == pid) {
                        reaped = true;
                        break;
                    }
                    sleepIoMs(io, 20);
                }
                // Hijos que ignoraron el TERM (o el líder ya murió y quedan
                // nietos en el grupo): KILL al grupo completo.
                std.posix.kill(-pid, std.posix.SIG.KILL) catch {};
                if (!reaped) _ = waitpidNoIntr(pid, &status, 0);
                break;
            }
        }
        if (opts.progress) |p| {
            const loop_now_ms = nowMs();
            if (loop_now_ms - last_io_probe_ms >= 200) {
                last_io_probe_ms = loop_now_ms;
                if (probeOutBytes(io, out_path)) |sz| p.updateOutput(sz, loop_now_ms);
            }
            const due_proc = (!probed_proc_once and loop_now_ms - start_ms >= 120) or
                (probed_proc_once and loop_now_ms - last_proc_probe_ms >= 500);
            if (due_proc) {
                probed_proc_once = true;
                last_proc_probe_ms = loop_now_ms;
                const g = probeGroupInfo(pid);
                p.updateProc(g.cpu_ns, g.proc_count, g.running_threads, g.childName(), loop_now_ms);
            }
        }
        if (timeout_s > 0 and (monotonicMs() - start_mono_ms) >= timeout_limit_ms) {
            timed_out = true;
            // mata el GRUPO completo (el hijo es líder por SETSID)
            std.posix.kill(-pid, std.posix.SIG.KILL) catch {};
            _ = waitpidNoIntr(pid, &status, 0);
            break;
        }
        sleepIoMs(io, poll_ms);
        poll_ms = @min(poll_ms * 2, 20);
    }
    // El líder ya se cosechó: su pid puede reciclarse. Desde aquí el handler
    // solo borra el temporal.
    markLiveGroupReaped(live);

    const output = fsutil.readFileAlloc(alloc, out_path) catch |err| blk: {
        if (err == error.FileNotFound) break :blk "";
        if (err == error.FileTooBig) {
            // Salida de más de 64 MiB: leer cabeza y cola para no agotar memoria ni fallar con ReadFailed
            const file = std.Io.Dir.cwd().openFile(io, out_path, .{}) catch {
                break :blk alloc.dupe(u8, "... [output exceeded 64 MiB and could not be read] ...") catch "";
            };
            defer file.close(io);
            const size = file.length(io) catch 64 * 1024 * 1024;
            var head_buf: [16 * 1024]u8 = undefined;
            const head_read = file.readPositionalAll(io, &head_buf, 0) catch 0;
            var head_end = head_read;
            if (head_read == head_buf.len and head_end > 0) {
                var back: usize = head_end - 1;
                var steps: usize = 0;
                while (back > 0 and steps < 3 and (head_buf[back] & 0xC0) == 0x80) : (steps += 1) {
                    back -= 1;
                }
                const seq_len = std.unicode.utf8ByteSequenceLength(head_buf[back]) catch 1;
                if (back + seq_len > head_end) head_end = back;
            }
            const head = head_buf[0..head_end];

            const tail_offset = @max(head_end, if (size > 16 * 1024) size - 16 * 1024 else 0);
            var tail_buf: [16 * 1024]u8 = undefined;
            const tail_read = file.readPositionalAll(io, &tail_buf, tail_offset) catch 0;
            const tail_raw = tail_buf[0..tail_read];
            const tail_start = if (tail_offset > 0) utf8safe.forwardBoundary(tail_raw, 0) else 0;
            const tail = tail_raw[tail_start..];

            break :blk std.fmt.allocPrint(
                alloc,
                "{s}\n... [output truncated: {d} bytes elided, total {d} bytes] ...\n{s}",
                .{ head, size -| (head.len + tail.len), size, tail },
            ) catch (alloc.dupe(u8, "... [output exceeded 64 MiB] ...") catch "");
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
    return .{
        .returncode = rc,
        .output = output,
        .timed_out = timed_out,
        .aborted = aborted,
    };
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
