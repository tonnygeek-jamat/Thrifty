//! CONTRATO integration:tui-job-control-tmux — Ctrl-Z devuelve un terminal
//! cocido mientras el proceso está detenido y rearma raw + modos al volver.
const std = @import("std");
const builtin = @import("builtin");
const miniswe = @import("miniswe");

const tui = miniswe.tui;
const app_mod = tui.app;
const exit_guard = tui.exit_guard;
const testing = std.testing;

const supports_pty = switch (builtin.target.os.tag) {
    .linux, .macos => true,
    else => false,
};

const c = struct {
    extern "c" fn posix_openpt(flags: c_int) c_int;
    extern "c" fn grantpt(fd: c_int) c_int;
    extern "c" fn unlockpt(fd: c_int) c_int;
    extern "c" fn ptsname(fd: c_int) ?[*:0]u8;
    extern "c" fn tcgetattr(fd: c_int, termios_p: *std.posix.termios) c_int;
    extern "c" fn write(fd: c_int, buf: [*]const u8, n: usize) isize;
    extern "c" fn close(fd: c_int) c_int;
};

const o_rdwr: c_int = 0x2;
const tiocswinsz: c_int = switch (builtin.target.os.tag) {
    .macos => @bitCast(@as(u32, 0x80087467)),
    .linux => @intCast(std.os.linux.T.IOCSWINSZ),
    else => 0,
};

const Pty = struct {
    master: std.posix.fd_t,
    slave: std.posix.fd_t,

    fn open(rows: u16, cols: u16) !Pty {
        const master = c.posix_openpt(o_rdwr);
        if (master < 0) return error.OpenptFailed;
        if (c.grantpt(master) != 0 or c.unlockpt(master) != 0) return error.GrantptFailed;
        const name = c.ptsname(master) orelse return error.PtsnameFailed;
        const slave = try std.posix.openatZ(std.posix.AT.FDCWD, name, .{
            .ACCMODE = .RDWR,
            .NOCTTY = true,
            .CLOEXEC = true,
        }, 0);
        var ws: std.posix.winsize = .{ .row = rows, .col = cols, .xpixel = 0, .ypixel = 0 };
        _ = std.c.ioctl(master, tiocswinsz, &ws);
        return .{ .master = master, .slave = slave };
    }

    fn drain(self: Pty, alloc: std.mem.Allocator, out: *std.ArrayList(u8)) !void {
        while (true) {
            var fds = [_]std.posix.pollfd{.{ .fd = self.master, .events = std.posix.POLL.IN, .revents = 0 }};
            const n = std.posix.poll(&fds, 30) catch return;
            if (n == 0) return;
            var buf: [4096]u8 = undefined;
            const got = std.posix.read(self.master, &buf) catch return;
            if (got == 0) return;
            try out.appendSlice(alloc, buf[0..got]);
        }
    }

    fn close(self: Pty) void {
        _ = c.close(self.slave);
        _ = c.close(self.master);
    }
};

const MasterReader = struct {
    master: std.posix.fd_t,
    buf: [1 << 18]u8 = undefined,
    len: usize = 0,
    stop: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,

    fn start(self: *MasterReader) !void {
        self.thread = try std.Thread.spawn(.{}, MasterReader.run, .{self});
    }

    fn run(self: *MasterReader) void {
        while (true) {
            const stopping = self.stop.load(.acquire);
            var fds = [_]std.posix.pollfd{.{ .fd = self.master, .events = std.posix.POLL.IN, .revents = 0 }};
            const n = std.posix.poll(&fds, 20) catch return;
            if (n > 0 and self.len < self.buf.len) {
                const got = std.posix.read(self.master, self.buf[self.len..]) catch return;
                self.len += got;
                continue;
            }
            if (stopping) return;
        }
    }

    fn finish(self: *MasterReader) []const u8 {
        self.stop.store(true, .release);
        if (self.thread) |t| t.join();
        self.thread = null;
        return self.buf[0..self.len];
    }
};

const JobHarness = struct {
    state: *tui.shell_runtime.TerminalState,
    fd: std.posix.fd_t,
    tmux: ?[]const u8,
    stopped_termios: ?std.posix.termios = null,

    pub fn write(self: *JobHarness, bytes: []const u8) void {
        _ = c.write(self.fd, bytes.ptr, bytes.len);
    }

    fn stop() void {
        // El stub ocupa el lugar de raise(TSTP): como no detiene el proceso,
        // el test puede inspeccionar el termios cocido y seguir al CONT.
        var ctx = current orelse return;
        var termios: std.posix.termios = undefined;
        if (c.tcgetattr(ctx.fd, &termios) == 0) ctx.stopped_termios = termios;
    }

    var current: ?*JobHarness = null;

    fn suspendNow(ctx: *anyopaque) void {
        const self: *JobHarness = @ptrCast(@alignCast(ctx));
        current = self;
        exit_guard.suspendCycle(self.state, self, self.tmux, stop);
    }
};

test "Ctrl-Z entrega modo cocido y rearma raw con kitty fuera de tmux" {
    if (!supports_pty) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    exit_guard.resetForTesting();
    const pty = try Pty.open(24, 80);
    defer pty.close();
    var reader = MasterReader{ .master = pty.master };
    try reader.start();
    defer _ = reader.finish();

    var state = tui.shell_runtime.TerminalState{ .stdin_fd = pty.slave };
    try state.captureOriginalTermios();
    exit_guard.armTermios(pty.slave, state.original_termios);
    try state.enableRawMode();
    exit_guard.noteRawMode(true);
    _ = c.write(pty.slave, tui.terminal.interactive_mode_enable_sequence.ptr, tui.terminal.interactive_mode_enable_sequence.len);
    exit_guard.armModes(pty.slave);

    var harness = JobHarness{ .state = &state, .fd = pty.slave, .tmux = null };
    var app = try app_mod.ThriftyApp.init(a, .{
        .rows = 24,
        .cols = 80,
        .start_row = 1,
        .job_control = .{ .ctx = &harness, .suspend_now = JobHarness.suspendNow },
    });
    defer app.deinit();
    try app.ingestByte(0x1a);

    try testing.expect(harness.stopped_termios != null);
    const cooked = harness.stopped_termios.?;
    try testing.expect(cooked.lflag.ICANON);
    try testing.expect(cooked.lflag.ECHO);
    var resumed: std.posix.termios = undefined;
    try testing.expect(c.tcgetattr(pty.slave, &resumed) == 0);
    try testing.expect(!resumed.lflag.ICANON);
    try testing.expect(!resumed.lflag.ECHO);

    const wire = reader.finish();
    const restore_2004 = std.mem.lastIndexOf(u8, wire, "\x1b[?2004l").?;
    const restore_kitty = std.mem.lastIndexOf(u8, wire, "\x1b[<u").?;
    const restore_wrap = std.mem.lastIndexOf(u8, wire, "\x1b[?7h").?;
    const rearm_kitty = std.mem.lastIndexOf(u8, wire, "\x1b[>1u").?;
    const rearm_wrap = std.mem.lastIndexOf(u8, wire, "\x1b[?7l").?;
    try testing.expect(restore_2004 < restore_kitty and restore_kitty < restore_wrap);
    try testing.expect(restore_wrap < rearm_kitty and rearm_kitty < rearm_wrap);
}

test "la variante tmux no negocia kitty en ningún lado" {
    if (!supports_pty) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    exit_guard.resetForTesting();
    const pty = try Pty.open(24, 80);
    defer pty.close();
    var reader = MasterReader{ .master = pty.master };
    try reader.start();
    defer _ = reader.finish();

    var state = tui.shell_runtime.TerminalState{ .stdin_fd = pty.slave };
    try state.captureOriginalTermios();
    exit_guard.armTermios(pty.slave, state.original_termios);
    try state.enableRawMode();
    exit_guard.noteRawMode(true);
    const enable = tui.terminal.interactiveModeEnableSequence("x");
    _ = c.write(pty.slave, enable.ptr, enable.len);
    exit_guard.armModesFor(pty.slave, true);

    var harness = JobHarness{ .state = &state, .fd = pty.slave, .tmux = "x" };
    var app = try app_mod.ThriftyApp.init(a, .{
        .rows = 24,
        .cols = 80,
        .start_row = 1,
        .job_control = .{ .ctx = &harness, .suspend_now = JobHarness.suspendNow },
    });
    defer app.deinit();
    try app.ingestByte(0x1a);

    const wire = reader.finish();
    try testing.expect(std.mem.indexOf(u8, wire, "\x1b[<u") == null);
    try testing.expect(std.mem.indexOf(u8, wire, "\x1b[>1u") == null);
    try testing.expect(std.mem.indexOf(u8, wire, "\x1b[>4;0m") != null);
    try testing.expect(std.mem.indexOf(u8, wire, "\x1b[?7l") != null);
}
