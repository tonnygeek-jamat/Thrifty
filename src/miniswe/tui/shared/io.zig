//! Porte tallado desde fx: src/core/shared/io.zig (archivo fx completo: 1870
//! líneas). PLAN_TUI.md §3.2: sólo lo que el arnés TUI usa.
//!
//! Consumidores del arnés y lo que usan de aquí:
//!   - shell_runtime.zig: tcgetattr, tcsetattr, milliTimestamp, getenv,
//!     sleep, getIo. (El "helper de escritura" que usa shell_runtime,
//!     `writeStreamingAll`, NO vive en io.zig: es método de `std.Io.File`,
//!     llamado como `file.writeStreamingAll(io, bytes)` — fx
//!     shell_runtime.zig:177,206,219,224,229,234,239,665,709 y fx
//!     debug_trace.zig:410.)
//!   - debug_trace.zig: getIo, milliTimestamp, getenv, homeDir,
//!     dirRealpathAlloc, readFileToEnd (incluye sus tests in-file).
//!   - question_prompt.zig (tests): dirRealpathAlloc, getIo, readFileToEnd.
//!
//! Patrón fx del Io global (fx:22-34):
//!   - `setIo` instala el Io del proceso antes de spawnear threads y queda
//!     read-only (fx:7-8).
//!   - `getIo` (fx:30-34): devuelve `real_io` si main lo instaló; si no, en
//!     builds de test (`builtin.is_test`) devuelve `std.testing.io` sin
//!     tocar estado; si no, devuelve el fallback `std.Io.Threaded` de
//!     single-thread (fx:10-12), usado sólo por código no-test que nunca
//!     llamó `setIo`.
//!   - Cómo inicializa main el Io global en fx: la entrada C (`mainC`, fx
//!     src/main.zig:3562-3610) llama `io_mod.setRawEnviron(raw_env)` con el
//!     envp crudo (`[*:null]?[*:0]u8`) y luego construye
//!     `std.Io.Threaded.init(alloc, opciones)` y llama
//!     `io_mod.setIo(threaded.io())` antes de dispatchear (fx main.zig:3628,
//!     3648, 3657). La entrada `std.process.Init` (fx runWasmTerminal,
//!     main.zig:3526-3527) llama `io_mod.setIo(init.io)` +
//!     `io_mod.setEnvironMap(init.environ_map)`.
//!   - Thrifty: los binarios usan `std.process.Init.Minimal` (sin campo
//!     `io`); su campo `environ: std.process.Environ` expone `.block`. El
//!     cable natural en fase B es `io_mod.setIo(<io propio del binario>)` +
//!     `io_mod.setEnvironBlock(init.environ.block)` (o construir un Map con
//!     `std.process.Environ.createMap` y `setEnvironMap`). Sin install,
//!     `getenv` devuelve null para todo.
//!
//! Tallado (lo que se quita, con líneas fx):
//!   - darwin_process_spawn.zig y `process_io_for` (fx:3, 26-28): en macOS fx
//!     envuelve el Io para reemplazar `processSpawn` por su spawn nativo.
//!     Thrifty no lo necesita (PLAN_TUI.md §3.2).
//!   - Archivos durables y seguridad de archivos: openDirAbsoluteNoFollow,
//!     openExistingRegularFile*, verifyOpenedRegularFile*, VerifiedDir,
//!     DurableOps, LockOps, TimedAdvisoryLock, durableReplace*,
//!     acquireTimedAdvisoryLock*, openOrCreateVerifiedPrivate*, writeFileAtomic,
//!     copyFileAtomic, makeDirRecursive, openedFilePathAlloc,
//!     e2eFailIfDurableMutationAttempted y sus tests (fx:36-399, 478-482,
//!     585-607, 609-1022, 1069-1085, 1128-1141, 1597-1870).
//!   - Gestión del environ más allá de lo que getenv exige: environMap,
//!     cloneEnvironMap, mapFromRaw, resetEnvironForTest (fx:435-446, 484-514).
//!     Los cuatro setters de environ se conservan porque son la única forma
//!     de instalar un entorno que `getenv` lea.
//!   - readFileToEndZ (fx:567-573) y nanoTimestamp (fx:580-583): sin
//!     consumidores en el arnés.
//!
//! Desviaciones del verbatim (las únicas):
//!   - setIo (fx:22-24): `real_io = zio;` directo, sin el wrap
//!     `process_io_for` de fx:23 (darwin_process_spawn excluido).
//!   - getIo (fx:30-34): retorna `std.testing.io` / `fallback_threaded.io()`
//!     directos, sin `process_io_for` (fx:32-33).
//!
//! Verbatim conservado (líneas fx): RawEnviron (5), real_io + comentarios
//! (7-8), fallback_threaded + comentario (10-12), globals de environ (14-20),
//! setEnvironMap (401-406), setEnvironBlock (408-413), setRawEnviron con doc
//! (415-422), setLibcEnviron con doc (424-433), getenv (448-459),
//! liveLibcEnviron (461-466), homeDir con doc (468-476), getenvFromBlock
//! (516-531), getenvFromRaw (533-542), getenvFromLibc (544-553),
//! readFileToEnd (555-565), milliTimestamp (575-578), sleep (1024-1026),
//! tcgetattr con doc (1028-1042), tcsetattr con doc (1044-1059), realpathAlloc
//! (1087-1107), handlePathAlloc (1109-1126), dirRealpathAlloc (1143-1170),
//! writeTempFile/readTempFile (1172-1182, helpers de los tests).
//! Tests conservados verbatim: "tcgetattr reports a regular file as not a
//! terminal" (1061-1067), "getenv returns null before setEnvironMap"
//! (1184-1190), "getenv returns set value after setEnvironMap" (1192-1204),
//! "homeDir accepts only an absolute HOME" (1206-1224), "readFileToEnd: ..."
//! (1393-1403, 1405-1417, 1419-1431), "dirRealpathAlloc resolves tmp file"
//! (1556-1566), "realpathAlloc on nonexistent path returns FileNotFound"
//! (1568-1578), "realpathAlloc distinguishes non-directory and symlink-loop
//! paths" (1580-1595). El test "timestamp wrappers..." (fx:1448-1451) se
//! quita porque ejercita `nanoTimestamp`, tallado.

const std = @import("std");
const builtin = @import("builtin");

pub const RawEnviron = [*:null]const ?[*:0]const u8;

// Process globals are installed before threads start and remain read-only.
var real_io: ?std.Io = null;

// Fallback used by non-test code only when setIo was not called. The real
// application installs `real_io` from main before spawning threads.
var fallback_threaded: std.Io.Threaded = .init_single_threaded;

var global_environ: ?*const std.process.Environ.Map = null;
var global_environ_block: ?std.process.Environ.Block = null;
var global_raw_environ: ?RawEnviron = null;
// Set when another program owns the process environment and may change it,
// as Node.js does for the N-API addon: the environment is read from libc at
// each use and no pointer to it is kept.
var global_libc_environ: bool = false;

pub fn setIo(zio: std.Io) void {
    real_io = zio;
}

pub fn getIo() std.Io {
    if (real_io) |zio| return zio;
    if (comptime builtin.is_test) return std.testing.io;
    return fallback_threaded.io();
}

pub fn setEnvironMap(m: *const std.process.Environ.Map) void {
    global_environ = m;
    global_environ_block = null;
    global_raw_environ = null;
    global_libc_environ = false;
}

pub fn setEnvironBlock(block: std.process.Environ.Block) void {
    global_environ = null;
    global_environ_block = block;
    global_raw_environ = null;
    global_libc_environ = false;
}

/// Installs the environment `main` received. libc never frees that array,
/// so it stays readable even after the process changes its environment.
pub fn setRawEnviron(raw: RawEnviron) void {
    global_environ = null;
    global_environ_block = null;
    global_raw_environ = raw;
    global_libc_environ = false;
}

/// Reads the environment from libc at each use, for a library loaded into a
/// process whose host can change the environment at any time. Growing the
/// environment lets libc move its array and free the old one, so no pointer
/// to it is kept between uses.
pub fn setLibcEnviron() void {
    global_environ = null;
    global_environ_block = null;
    global_raw_environ = null;
    global_libc_environ = true;
}

pub fn getenv(key: []const u8) ?[]const u8 {
    if (global_environ) |m| return m.get(key);
    if (global_environ_block) |block| return getenvFromBlock(block, key);
    if (global_raw_environ) |raw| return getenvFromLibc(key) orelse getenvFromRaw(raw, key);
    if (global_libc_environ) {
        if (getenvFromLibc(key)) |value| return value;
        // getenvFromLibc copies the key into a 128-byte buffer.
        if (key.len < 128) return null;
        return getenvFromRaw(liveLibcEnviron() orelse return null, key);
    }
    return null;
}

/// The environment array libc holds now, valid only until the process next
/// changes its environment.
fn liveLibcEnviron() ?RawEnviron {
    if (comptime !builtin.link_libc) return null;
    return @ptrCast(std.c.environ);
}

/// The home directory tx keeps its own files under: `HOME` when it is an
/// absolute path, otherwise null. An empty or relative `HOME` counts as
/// unset, so tx never builds profile paths relative to the current folder.
/// Child processes still inherit `HOME` unchanged.
pub fn homeDir() ?[]const u8 {
    const home = getenv("HOME") orelse return null;
    if (!std.Io.Dir.path.isAbsolute(home)) return null;
    return home;
}

fn getenvFromBlock(block: std.process.Environ.Block, key: []const u8) ?[]const u8 {
    if (comptime builtin.target.os.tag == .windows or builtin.target.os.tag == .freestanding or builtin.target.os.tag == .other) {
        return null;
    }
    if (comptime (builtin.target.os.tag == .wasi or builtin.target.os.tag == .emscripten) and !builtin.link_libc) {
        return null;
    }

    const view = block.view();
    for (view.slice) |entry_z| {
        const entry = std.mem.sliceTo(entry_z, 0);
        if (entry.len <= key.len or entry[key.len] != '=') continue;
        if (std.mem.eql(u8, entry[0..key.len], key)) return entry[key.len + 1 ..];
    }
    return null;
}

fn getenvFromRaw(raw: RawEnviron, key: []const u8) ?[]const u8 {
    @setRuntimeSafety(false);
    var i: usize = 0;
    while (raw[i]) |entry_z| : (i += 1) {
        const entry = std.mem.sliceTo(entry_z, 0);
        if (entry.len <= key.len or entry[key.len] != '=') continue;
        if (std.mem.eql(u8, entry[0..key.len], key)) return entry[key.len + 1 ..];
    }
    return null;
}

fn getenvFromLibc(key: []const u8) ?[]const u8 {
    if (comptime !builtin.link_libc) return null;
    if (key.len >= 128) return null;

    var key_buf: [128]u8 = undefined;
    @memcpy(key_buf[0..key.len], key);
    key_buf[key.len] = 0;
    const value_z = std.c.getenv(key_buf[0..key.len :0].ptr) orelse return null;
    return std.mem.sliceTo(value_z, 0);
}

pub fn readFileToEnd(alloc: std.mem.Allocator, file: *std.Io.File, max_bytes: usize) ![]u8 {
    const zio = getIo();
    var read_buf: [8192]u8 = undefined;
    var r = file.reader(zio, &read_buf);
    // A file of exactly `max_bytes` is too long. `appendRemaining` keeps that
    // boundary, while `allocRemaining` accepts it.
    var content: std.ArrayList(u8) = .empty;
    defer content.deinit(alloc);
    try r.interface.appendRemaining(alloc, &content, .limited(max_bytes));
    return content.toOwnedSlice(alloc);
}

pub fn milliTimestamp() i64 {
    const ts = std.Io.Timestamp.now(getIo(), .real);
    return @intCast(@divFloor(ts.nanoseconds, 1_000_000));
}

pub fn sleep(ns: u64) void {
    getIo().sleep(.{ .nanoseconds = @intCast(ns) }, .real) catch {};
}

/// Reads terminal attributes. Linux issues the kernel ioctl directly because
/// Zig 0.17 sizes `std.posix.termios` to the kernel struct, while
/// `std.posix.tcgetattr` calls into libc, which writes its larger struct and
/// overruns the caller's stack.
pub fn tcgetattr(fd: std.posix.fd_t) std.posix.TermiosGetError!std.posix.termios {
    if (builtin.target.os.tag != .linux) return std.posix.tcgetattr(fd);
    var term = std.mem.zeroes(std.posix.termios);
    while (true) switch (std.os.linux.errno(std.os.linux.tcgetattr(fd, &term))) {
        .SUCCESS => return term,
        .INTR => continue,
        .BADF => unreachable,
        .NOTTY => return error.NotATerminal,
        else => |err| return std.posix.unexpectedErrno(err),
    };
}

/// Sets terminal attributes. See `tcgetattr` for why Linux bypasses libc.
pub fn tcsetattr(
    fd: std.posix.fd_t,
    action: std.posix.TCSA,
    term: std.posix.termios,
) std.posix.TermiosSetError!void {
    if (builtin.target.os.tag != .linux) return std.posix.tcsetattr(fd, action, term);
    while (true) switch (std.os.linux.errno(std.os.linux.tcsetattr(fd, action, &term))) {
        .SUCCESS => return,
        .INTR => continue,
        .BADF, .INVAL => unreachable,
        .NOTTY => return error.NotATerminal,
        .IO => return error.ProcessOrphaned,
        else => |err| return std.posix.unexpectedErrno(err),
    };
}

test "tcgetattr reports a regular file as not a terminal" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var file = try tmp.dir.createFile(std.testing.io, "plain", .{});
    defer file.close(std.testing.io);
    try std.testing.expectError(error.NotATerminal, tcgetattr(file.handle));
}

pub fn realpathAlloc(alloc: std.mem.Allocator, path: []const u8) ![]u8 {
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_z = std.mem.printSentinel(&buf, "{s}", .{path}, 0) catch return error.NameTooLong;
    var result_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const ptr = std.c.realpath(path_z, &result_buf) orelse {
        return switch (std.posix.errno(-1)) {
            .NOENT => error.FileNotFound,
            .NOTDIR => error.NotDir,
            .LOOP => error.SymLinkLoop,
            .ACCES => error.AccessDenied,
            .PERM => error.PermissionDenied,
            .NAMETOOLONG => error.NameTooLong,
            .INVAL => error.BadPathName,
            .IO => error.InputOutput,
            .NOMEM => error.OutOfMemory,
            else => |err| std.posix.unexpectedErrno(err),
        };
    };
    const resolved = std.mem.sliceTo(ptr, 0);
    return alloc.dupe(u8, resolved);
}

fn handlePathAlloc(alloc: std.mem.Allocator, handle: std.Io.File.Handle) ![]u8 {
    if (comptime builtin.target.os.tag == .macos or builtin.target.os.tag == .ios) {
        // F_GETPATH (macOS fcntl command 50): resolve filesystem path for an fd.
        var path_buf: [std.Io.Dir.max_path_bytes:0]u8 = undefined;
        const rc = std.c.fcntl(handle, @as(c_int, 50), @intFromPtr(&path_buf));
        if (rc == -1) return error.HandlePathUnavailable;
        return alloc.dupe(u8, std.mem.sliceTo(&path_buf, 0));
    } else if (comptime builtin.target.os.tag == .linux) {
        var fd_path_buf: [64:0]u8 = undefined;
        _ = std.mem.printSentinel(&fd_path_buf, "/proc/self/fd/{d}", .{handle}, 0) catch return error.HandlePathUnavailable;
        var link_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const rc = std.c.readlink(&fd_path_buf, &link_buf, link_buf.len);
        if (rc < 0) return error.HandlePathUnavailable;
        return alloc.dupe(u8, link_buf[0..@intCast(rc)]);
    } else {
        return error.HandlePathUnavailable;
    }
}

pub fn dirRealpathAlloc(alloc: std.mem.Allocator, dir: std.Io.Dir, sub_path: []const u8) ![]u8 {
    if (comptime builtin.target.os.tag == .macos or builtin.target.os.tag == .ios) {
        const dir_path = handlePathAlloc(alloc, dir.handle) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.FileNotFound,
        };
        if (sub_path.len == 0) return dir_path;
        defer alloc.free(dir_path);
        const joined = try std.Io.Dir.path.join(alloc, &.{ dir_path, sub_path });
        defer alloc.free(joined);
        return realpathAlloc(alloc, joined);
    } else if (comptime builtin.target.os.tag == .linux) {
        const dir_path = handlePathAlloc(alloc, dir.handle) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.FileNotFound,
        };
        if (sub_path.len == 0) return dir_path;
        defer alloc.free(dir_path);
        const joined = try std.Io.Dir.path.join(alloc, &.{ dir_path, sub_path });
        defer alloc.free(joined);
        return realpathAlloc(alloc, joined);
    } else if (comptime builtin.target.os.tag == .wasi) {
        if (std.Io.Dir.path.isAbsolute(sub_path)) return alloc.dupe(u8, sub_path);
        return std.Io.Dir.path.resolveAlloc(alloc, &.{sub_path});
    } else {
        @compileError("dirRealpathAlloc not implemented for this OS");
    }
}

fn writeTempFile(dir: std.Io.Dir, name: []const u8, content: []const u8) !void {
    var file = try dir.createFile(getIo(), name, .{ .truncate = true });
    defer file.close(getIo());
    try file.writeStreamingAll(getIo(), content);
}

fn readTempFile(alloc: std.mem.Allocator, dir: std.Io.Dir, name: []const u8, max_bytes: usize) ![]u8 {
    var file = try dir.openFile(getIo(), name, .{});
    defer file.close(getIo());
    return readFileToEnd(alloc, &file, max_bytes);
}

test "getenv returns null before setEnvironMap" {
    const previous = global_environ;
    global_environ = null;
    defer global_environ = previous;

    try std.testing.expect(getenv("TX_IO_TEST") == null);
}

test "getenv returns set value after setEnvironMap" {
    const previous = global_environ;
    global_environ = null;
    defer global_environ = previous;

    var environ = std.process.Environ.Map.init(std.testing.allocator);
    defer environ.deinit();
    try environ.put("TX_IO_TEST", "present");

    setEnvironMap(&environ);
    try std.testing.expectEqualStrings("present", getenv("TX_IO_TEST").?);
    global_environ = null;
}

test "homeDir accepts only an absolute HOME" {
    const previous = global_environ;
    defer global_environ = previous;

    var environ = std.process.Environ.Map.init(std.testing.allocator);
    defer environ.deinit();
    setEnvironMap(&environ);
    try std.testing.expect(homeDir() == null);

    for ([_][]const u8{ "", "relative/home", "./home", "~" }) |value| {
        try environ.put("HOME", value);
        try std.testing.expect(homeDir() == null);
        // The raw value stays available to code that passes it on.
        try std.testing.expectEqualStrings(value, getenv("HOME").?);
    }

    try environ.put("HOME", "/Users/example");
    try std.testing.expectEqualStrings("/Users/example", homeDir().?);
}

test "readFileToEnd: file under cap returns full content" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTempFile(tmp.dir, "under.txt", "0123456789");

    const data = try readTempFile(alloc, tmp.dir, "under.txt", 100);
    defer alloc.free(data);
    try std.testing.expectEqual(@as(usize, 10), data.len);
    try std.testing.expectEqualStrings("0123456789", data);
}

test "readFileToEnd: file at exact cap returns error.StreamTooLong" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTempFile(tmp.dir, "exact.txt", "0123456789");

    if (readTempFile(alloc, tmp.dir, "exact.txt", 10)) |data| {
        defer alloc.free(data);
        try std.testing.expect(false);
    } else |err| {
        try std.testing.expectEqual(error.StreamTooLong, err);
    }
}

test "readFileToEnd: file over cap returns error.StreamTooLong" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTempFile(tmp.dir, "over.txt", "0123456789");

    if (readTempFile(alloc, tmp.dir, "over.txt", 9)) |data| {
        defer alloc.free(data);
        try std.testing.expect(false);
    } else |err| {
        try std.testing.expectEqual(error.StreamTooLong, err);
    }
}

test "dirRealpathAlloc resolves tmp file" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTempFile(tmp.dir, "resolved.txt", "content");

    const resolved = try dirRealpathAlloc(alloc, tmp.dir, "resolved.txt");
    defer alloc.free(resolved);
    try std.testing.expect(std.Io.Dir.path.isAbsolute(resolved));
    try std.testing.expect(std.mem.endsWith(u8, resolved, std.Io.Dir.path.sep_str ++ "resolved.txt"));
}

test "realpathAlloc on nonexistent path returns FileNotFound" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const missing = try std.Io.Dir.path.join(alloc, &.{ root, "missing-realpath-target" });
    defer alloc.free(missing);

    try std.testing.expectError(error.FileNotFound, realpathAlloc(alloc, missing));
}

test "realpathAlloc distinguishes non-directory and symlink-loop paths" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTempFile(tmp.dir, "file", "content");
    try tmp.dir.symLink(getIo(), "loop", "loop", .{});
    const root = try dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const not_dir = try std.Io.Dir.path.join(alloc, &.{ root, "file/child" });
    defer alloc.free(not_dir);
    const loop = try std.Io.Dir.path.join(alloc, &.{ root, "loop/child" });
    defer alloc.free(loop);

    try std.testing.expectError(error.NotDir, realpathAlloc(alloc, not_dir));
    try std.testing.expectError(error.SymLinkLoop, realpathAlloc(alloc, loop));
}

/// C2 (PLAN_CARCASA): VERBATIM de fx/src/core/shared/io.zig:580-583. Lo usa
/// copyVerifiedImageAttachmentToDir (images/image_attachments.zig) para el
/// nombre del archivo temporal del clon.
pub fn nanoTimestamp() i128 {
    const ts = std.Io.Timestamp.now(getIo(), .real);
    return @intCast(ts.nanoseconds);
}

/// C2 (PLAN_CARCASA): VERBATIM de fx/src/core/shared/io.zig:688-703. Lo usa
/// syncSnapshotDirectory (images/image_attachments.zig) tras el rename del
/// snapshot verificado.
pub fn syncVerifiedDir(dir: std.Io.Dir) !void {
    if (comptime builtin.target.os.tag == .windows) return error.OperationUnsupported;
    while (true) {
        const rc = std.c.fsync(dir.handle);
        if (rc == 0) return;
        switch (std.c.errno(rc)) {
            .INTR => continue,
            .INVAL, .OPNOTSUPP => return error.OperationUnsupported,
            .NOSPC => return error.NoSpaceLeft,
            .DQUOT => return error.DiskQuota,
            .ROFS => return error.ReadOnlyFileSystem,
            else => return error.DirectorySyncFailed,
        }
    }
}

/// C3 (PLAN_CARCASA): VERBATIM de fx/src/core/shared/io.zig. Lo usan
/// record_tape (grabación del pipeline) y sus tests.
pub fn makeDirRecursive(path: []const u8) !void {
    const zio = getIo();
    if (std.Io.Dir.path.isAbsolute(path)) {
        std.Io.Dir.createDirAbsolute(zio, path, .default_dir) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => {
                if (std.Io.Dir.path.dirname(path)) |parent| try makeDirRecursive(parent);
                try std.Io.Dir.createDirAbsolute(zio, path, .default_dir);
            },
        };
    } else {
        std.Io.Dir.cwd().createDirPath(zio, path) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => return err,
        };
    }
}

/// Test-only: removes the installed environment, returning to the state a
/// test binary starts in. `getenv` then finds nothing, as with an empty map,
/// but child processes inherit the test runner's environment instead of none.
/// A fixture that installs its own environment calls this on teardown, so a
/// later test sees the same environment whichever tests ran before it.
pub fn resetEnvironForTest() void {
    if (comptime !builtin.is_test) @compileError("resetEnvironForTest is test-only");
    global_environ = null;
    global_environ_block = null;
    global_raw_environ = null;
    global_libc_environ = false;
}
