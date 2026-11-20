//! Helpers compartidos por todos los contratos (tests).
//! Capa de compatibilidad contra std de Zig 0.17: fs vía `std.Io`,
//! entorno vía `std.process.Environ.Map`, subprocess vía `std.process.spawn`
//! (stdout/stderr redirigidos a archivos) y json con ObjectMap unmanaged /
//! Array managed. Los contratos SOLO usan estas funciones, nunca std directo.
const std = @import("std");
const builtin = @import("builtin");

pub const EnvMap = std.process.Environ.Map;

// ---------- json ----------

pub fn parseJson(alloc: std.mem.Allocator, src: []const u8) !std.json.Value {
    return std.json.parseFromSliceLeaky(std.json.Value, alloc, src, .{});
}

pub fn arrayOf(alloc: std.mem.Allocator, items: []const std.json.Value) !std.json.Value {
    var arr = std.json.Array.init(alloc);
    try arr.appendSlice(items);
    return .{ .array = arr };
}

pub fn str(v: std.json.Value) []const u8 {
    return switch (v) {
        .string => |s| s,
        else => "",
    };
}

pub fn strOrEmpty(v: ?std.json.Value) []const u8 {
    return if (v) |x| str(x) else "";
}

pub fn i64v(v: std.json.Value) i64 {
    return switch (v) {
        .integer => |i| i,
        .float => |f| @intFromFloat(f),
        .number_string => |s| std.fmt.parseInt(i64, s, 10) catch 0,
        else => 0,
    };
}

pub fn f64v(v: std.json.Value) f64 {
    return switch (v) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        .number_string => |s| std.fmt.parseFloat(f64, s) catch 0,
        else => 0,
    };
}

pub fn boolv(v: std.json.Value) bool {
    return switch (v) {
        .bool => |b| b,
        else => false,
    };
}

pub fn isFloat(v: std.json.Value) bool {
    return v == .float;
}

/// Igualdad profunda estilo Python: los enteros y flotantes comparan por valor
/// (3 == 3.0), los objetos ignoran el orden de llaves, bool solo iguala a bool.
pub fn jsonEq(a: std.json.Value, b: std.json.Value) bool {
    switch (a) {
        .null => return b == .null,
        .bool => |x| return b == .bool and b.bool == x,
        .integer => |x| return switch (b) {
            .integer => |y| x == y,
            .float => |y| @as(f64, @floatFromInt(x)) == y,
            .number_string => |s| x == (std.fmt.parseInt(i64, s, 10) catch std.math.minInt(i64)),
            else => false,
        },
        .float => |x| return switch (b) {
            .float => |y| x == y,
            .integer => |y| x == @as(f64, @floatFromInt(y)),
            .number_string => |s| x == (std.fmt.parseFloat(f64, s) catch std.math.nan(f64)),
            else => false,
        },
        .number_string => |s| return switch (b) {
            .number_string => |t| std.mem.eql(u8, s, t),
            else => jsonEq(parseNumberString(s), b),
        },
        .string => |x| return b == .string and std.mem.eql(u8, x, b.string),
        .array => |x| {
            if (b != .array) return false;
            if (x.items.len != b.array.items.len) return false;
            for (x.items, b.array.items) |ai, bi| {
                if (!jsonEq(ai, bi)) return false;
            }
            return true;
        },
        .object => |x| {
            if (b != .object) return false;
            if (x.count() != b.object.count()) return false;
            var it = x.iterator();
            while (it.next()) |e| {
                const bv = b.object.get(e.key_ptr.*) orelse return false;
                if (!jsonEq(e.value_ptr.*, bv)) return false;
            }
            return true;
        },
    }
}

fn parseNumberString(s: []const u8) std.json.Value {
    if (std.fmt.parseInt(i64, s, 10)) |i| {
        return .{ .integer = i };
    } else |_| {}
    if (std.fmt.parseFloat(f64, s)) |f| {
        return .{ .float = f };
    } else |_| {}
    return .{ .string = s };
}

pub fn expectJsonEq(expected: std.json.Value, actual: std.json.Value) !void {
    if (!jsonEq(expected, actual)) {
        std.debug.print("\nesperado != obtenido\nesperado: {any}\nobtenido:  {any}\n", .{ expected, actual });
        return error.TestExpectedJsonEqual;
    }
}

/// content como string ("" si es null/lista), igual que get_text de los tests Python.
pub fn msgText(m: std.json.Value) []const u8 {
    const c = m.object.get("content") orelse return "";
    return switch (c) {
        .string => |s| s,
        .array => |items| if (items.items.len > 0) str(items.items[0]) else "",
        else => "",
    };
}

// ---------- entorno ----------

/// Mapa de entorno nuevo (vacío). Para hijos de proceso completos usa
/// processEnv y añade las variables que necesites.
pub fn makeEnv(alloc: std.mem.Allocator, pairs: []const [2][]const u8) !EnvMap {
    var m = EnvMap.init(alloc);
    for (pairs) |p| try m.put(p[0], p[1]);
    return m;
}

/// Entorno base SINTÉTICO para hijos de proceso en e2e (determinista):
/// PATH estándar de macOS. Los tests añaden sus MSWEA_* encima.
pub fn processEnv(alloc: std.mem.Allocator) !EnvMap {
    return makeEnv(alloc, &[_][2][]const u8{
        .{ "PATH", "/usr/bin:/bin:/usr/sbin:/sbin" },
        .{ "TMPDIR", "/tmp" },
        // Los contratos e2e ejercitan el arnes de UN tool (bash). El camino
        // Grepy se prueba en su propio escenario.
        .{ "MSWEA_SEARCH_TOOL", "bash" },
    });
}

// ---------- filesystem (vía std.Io, Zig 0.17) ----------

pub fn writeFile(alloc: std.mem.Allocator, path: []const u8, data: []const u8) !void {
    var threaded = std.Io.Threaded.init(alloc, .{});
    const io = threaded.io();
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = data });
}

/// Crea un directorio (y los padres que falten), tipo `mkdir -p`.
pub fn makeDir(alloc: std.mem.Allocator, path: []const u8) !void {
    var threaded = std.Io.Threaded.init(alloc, .{});
    const io = threaded.io();
    try std.Io.Dir.cwd().createDirPath(io, path);
}

pub fn readFileAlloc(alloc: std.mem.Allocator, path: []const u8) ![]u8 {
    var threaded = std.Io.Threaded.init(alloc, .{});
    const io = threaded.io();
    return std.Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(1 << 26));
}

pub fn fileExists(alloc: std.mem.Allocator, path: []const u8) bool {
    var threaded = std.Io.Threaded.init(alloc, .{});
    const io = threaded.io();
    std.Io.Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}

// ---------- subprocess (spawn + redirección a archivos, Zig 0.17) ----------

pub const ChildResult = struct { code: u8, stdout: []const u8, stderr: []const u8 };

/// Ejecuta un hijo capturando stdout/stderr (redirigidos a archivos temporales).
/// `env == null` usa el entorno sintético de `processEnv`: PATH/TMPDIR y modo
/// bash determinista. Evita heredar por accidente credenciales del usuario y
/// también el entorno vacío que `std.process.spawn` produce con null.
pub fn runChild(alloc: std.mem.Allocator, argv: []const []const u8, env: ?*EnvMap) !ChildResult {
    if (env) |e| return runChildImpl(alloc, argv, e, null);
    var synthetic = try processEnv(alloc);
    defer synthetic.deinit();
    return runChildImpl(alloc, argv, &synthetic, null);
}

/// Como runChild pero alimentando `stdin_data` por stdin (análogo a `echo data | cmd`).
/// El hijo lee hasta EOF — es la vía determinista para probar prompts interactivos.
pub fn runChildWithStdin(
    alloc: std.mem.Allocator,
    argv: []const []const u8,
    env: ?*EnvMap,
    stdin_data: []const u8,
) !ChildResult {
    return runChildImpl(alloc, argv, env, stdin_data);
}

// ---------- PTY compartida: nunca terminar con SIGTERM + wait4 sin drenar ----------

const pty_c = struct {
    extern "c" fn posix_openpt(flags: c_int) c_int;
    extern "c" fn grantpt(fd: c_int) c_int;
    extern "c" fn unlockpt(fd: c_int) c_int;
    extern "c" fn ptsname(fd: c_int) ?[*:0]u8;
};

const pty_o_rdwr: c_int = 0x2;
const pty_tiocswinsz: c_int = switch (builtin.target.os.tag) {
    .macos => @bitCast(@as(u32, 0x80087467)),
    .linux => @intCast(std.os.linux.T.IOCSWINSZ),
    else => 0,
};

pub const Pty = struct {
    alloc: std.mem.Allocator,
    io: std.Io,
    master: std.posix.fd_t,
    slave: std.posix.fd_t,
    child: std.process.Child,
    captured: std.ArrayList(u8) = .empty,

    pub fn send(self: *Pty, text: []const u8) void {
        _ = std.posix.write(self.master, text) catch 0;
    }

    pub fn pump(self: *Pty, wait_ms: i32) !void {
        var fds = [_]std.posix.pollfd{.{ .fd = self.master, .events = std.posix.POLL.IN, .revents = 0 }};
        const n = std.posix.poll(&fds, wait_ms) catch return;
        if (n == 0) return;
        var buf: [8192]u8 = undefined;
        const got = std.posix.read(self.master, &buf) catch 0;
        if (got > 0) try self.captured.appendSlice(self.alloc, buf[0..got]);
    }

    pub fn deinit(self: *Pty) void {
        self.terminateAndDrain();
        (std.Io.File{ .handle = self.slave, .flags = .{ .nonblocking = false } }).close(self.io);
        (std.Io.File{ .handle = self.master, .flags = .{ .nonblocking = false } }).close(self.io);
        self.captured.deinit(self.alloc);
    }

    fn terminateAndDrain(self: *Pty) void {
        if (self.child.id == null) return;
        const pid = self.child.id.?;
        std.posix.kill(pid, .TERM) catch {};
        const deadline = @divFloor(std.Io.Timestamp.now(self.io, .real).nanoseconds, 1_000_000) + 2_000;
        var exited = false;
        while (@divFloor(std.Io.Timestamp.now(self.io, .real).nanoseconds, 1_000_000) < deadline) {
            self.pump(20) catch {};
            var status: c_int = 0;
            const reaped = std.c.waitpid(pid, &status, std.posix.W.NOHANG);
            if (reaped == pid) {
                exited = true;
                break;
            }
            if (reaped < 0) break;
            std.Io.sleep(
                self.io,
                std.Io.Duration.fromMilliseconds(10),
                .awake,
            ) catch {};
        }
        // Drena el último eco/salida pendiente antes de esperar al hijo.
        self.pump(20) catch {};
        if (exited) {
            self.child.id = null;
        } else {
            self.child.kill(self.io);
        }
    }
};

/// Termina un hijo de PTY sin el cuelgue clásico SIGTERM+wait4: primero manda
/// TERM, drena el master mientras el hijo baja y sólo entonces espera (KILL si
/// no salió en 2 s). Se puede usar desde contratos con su propio harness PTY.
pub fn killChildDraining(
    alloc: std.mem.Allocator,
    io: std.Io,
    child: *std.process.Child,
    master: std.posix.fd_t,
    captured: ?*std.ArrayList(u8),
) void {
    if (child.id == null) return;
    const pid = child.id.?;
    std.posix.kill(pid, .TERM) catch {};
    const deadline = @divFloor(std.Io.Timestamp.now(io, .real).nanoseconds, 1_000_000) + 2_000;
    var exited = false;
    while (@divFloor(std.Io.Timestamp.now(io, .real).nanoseconds, 1_000_000) < deadline) {
        drainPtyOnce(alloc, master, captured) catch {};
        var status: c_int = 0;
        const reaped = std.c.waitpid(pid, &status, std.posix.W.NOHANG);
        if (reaped == pid) {
            exited = true;
            break;
        }
        if (reaped < 0) break;
        std.Io.sleep(io, std.Io.Duration.fromMilliseconds(10), .awake) catch {};
    }
    drainPtyOnce(alloc, master, captured) catch {};
    if (exited) child.id = null else child.kill(io);
}

fn drainPtyOnce(alloc: std.mem.Allocator, master: std.posix.fd_t, captured: ?*std.ArrayList(u8)) !void {
    var fds = [_]std.posix.pollfd{.{ .fd = master, .events = std.posix.POLL.IN, .revents = 0 }};
    const n = std.posix.poll(&fds, 20) catch return;
    if (n == 0) return;
    var buf: [8192]u8 = undefined;
    const got = std.posix.read(master, &buf) catch 0;
    if (got > 0) {
        if (captured) |out| try out.appendSlice(alloc, buf[0..got]);
    }
}

pub fn spawnPty(
    alloc: std.mem.Allocator,
    io: std.Io,
    argv: []const []const u8,
    env: *EnvMap,
    cwd: []const u8,
    rows: u16,
    cols: u16,
) !Pty {
    if (builtin.os.tag != .macos and builtin.os.tag != .linux) return error.PtyUnsupported;
    const master = pty_c.posix_openpt(pty_o_rdwr);
    if (master < 0) return error.PtyOpenFailed;
    if (pty_c.grantpt(master) != 0 or pty_c.unlockpt(master) != 0) {
        (std.Io.File{ .handle = master, .flags = .{ .nonblocking = false } }).close(io);
        return error.PtyPrepareFailed;
    }
    const slave_name = pty_c.ptsname(master) orelse {
        (std.Io.File{ .handle = master, .flags = .{ .nonblocking = false } }).close(io);
        return error.PtsnameFailed;
    };
    const slave = std.posix.openatZ(std.posix.AT.FDCWD, slave_name, .{
        .ACCMODE = .RDWR,
        .NOCTTY = true,
        .CLOEXEC = true,
    }, 0) catch |err| {
        (std.Io.File{ .handle = master, .flags = .{ .nonblocking = false } }).close(io);
        return err;
    };
    errdefer {
        (std.Io.File{ .handle = slave, .flags = .{ .nonblocking = false } }).close(io);
        (std.Io.File{ .handle = master, .flags = .{ .nonblocking = false } }).close(io);
    }
    var ws: std.posix.winsize = .{ .row = rows, .col = cols, .xpixel = 0, .ypixel = 0 };
    _ = std.c.ioctl(master, pty_tiocswinsz, &ws);
    const slave_file = std.Io.File{ .handle = slave, .flags = .{ .nonblocking = false } };
    const child = try std.process.spawn(io, .{
        .argv = argv,
        .environ_map = env,
        .cwd = .{ .path = cwd },
        .stdin = .{ .file = slave_file },
        .stdout = .{ .file = slave_file },
        .stderr = .{ .file = slave_file },
    });
    return .{ .alloc = alloc, .io = io, .master = master, .slave = slave, .child = child };
}

fn runChildImpl(alloc: std.mem.Allocator, argv: []const []const u8, env: ?*EnvMap, stdin_data: ?[]const u8) !ChildResult {
    var threaded = std.Io.Threaded.init(alloc, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const out_f = try tmp.dir.createFile(io, "out.txt", .{});
    defer out_f.close(io);
    const err_f = try tmp.dir.createFile(io, "err.txt", .{});
    defer err_f.close(io);

    const term = if (stdin_data) |data| term: {
        try tmp.dir.writeFile(io, .{ .sub_path = "in.txt", .data = data });
        const in_f = try tmp.dir.openFile(io, "in.txt", .{});
        defer in_f.close(io);
        var child = try std.process.spawn(io, .{
            .argv = argv,
            .environ_map = env,
            .stdin = .{ .file = in_f },
            .stdout = .{ .file = out_f },
            .stderr = .{ .file = err_f },
        });
        break :term try child.wait(io);
    } else term: {
        var child = try std.process.spawn(io, .{
            .argv = argv,
            .environ_map = env,
            .stdin = .ignore,
            .stdout = .{ .file = out_f },
            .stderr = .{ .file = err_f },
        });
        break :term try child.wait(io);
    };

    const out_data = try tmp.dir.readFileAlloc(io, "out.txt", alloc, .limited(1 << 26));
    const err_data = try tmp.dir.readFileAlloc(io, "err.txt", alloc, .limited(1 << 26));
    const code: u8 = switch (term) {
        .exited => |c| c,
        else => 99,
    };
    return .{ .code = code, .stdout = out_data, .stderr = err_data };
}

test {
    _ = std.testing.refAllDecls(@This());
}

test "runChild(null) arranca con un entorno utilizable, no vacío" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const result = try runChild(alloc, &.{ "/usr/bin/env", "printenv", "TMPDIR" }, null);
    try std.testing.expectEqual(@as(u8, 0), result.code);
    try std.testing.expectEqualStrings("/tmp\n", result.stdout);
}
