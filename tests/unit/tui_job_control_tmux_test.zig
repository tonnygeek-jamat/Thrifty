//! CONTRATO unit:tui-job-control-tmux — dentro de tmux no se negocia kitty
//! y Ctrl-Z en reposo devuelve el terminal antes de suspender el proceso.
const std = @import("std");
const miniswe = @import("miniswe");

const tui = miniswe.tui;
const app_mod = tui.app;
const exit_guard = tui.exit_guard;
const terminal = tui.terminal;

const SuspendHook = struct {
    calls: usize = 0,

    fn suspendNow(ctx: *anyopaque) void {
        const self: *SuspendHook = @ptrCast(@alignCast(ctx));
        self.calls += 1;
    }
};

const WireSink = struct {
    bytes: std.ArrayList(u8) = .empty,

    fn write(ctx: *anyopaque, chunk: []const u8) void {
        const self: *WireSink = @ptrCast(@alignCast(ctx));
        self.bytes.appendSlice(std.testing.allocator, chunk) catch {};
    }
};

test "la salida normal tiene rama tmux sin kitty pop" {
    try std.testing.expectEqualStrings(
        exit_guard.inline_exit_full_restore,
        exit_guard.normalExitRestoreSequence(false),
    );
    const tmux = exit_guard.normalExitRestoreSequence(true);
    try std.testing.expect(std.mem.indexOf(u8, tmux, "\x1b[<u") == null);
    try std.testing.expect(std.mem.indexOf(u8, tmux, "\x1b[>4;0m") != null);
    try std.testing.expect(std.mem.indexOf(u8, tmux, "\x1b[?7h") != null);
    try std.testing.expect(std.mem.indexOf(u8, exit_guard.startupAbortRestoreSequence(true), "\x1b[<u") == null);
    try std.testing.expect(std.mem.indexOf(u8, exit_guard.startupAbortRestoreSequence(false), "\x1b[<u") != null);
}

test "la rama normal sigue derivando de la restauración de fx" {
    const restored = exit_guard.normalExitRestoreSequence(false);
    try std.testing.expect(std.mem.endsWith(u8, terminal.inline_exit_restore_sequence, "\x1b[<u\x1b[>4;0m"));
    try std.testing.expect(std.mem.indexOf(u8, restored, "\x1b[?2004l") != null);
    try std.testing.expect(std.mem.indexOf(u8, restored, "\x1b[<u\x1b[>4;0m") != null);
}

test "Ctrl-Z en reposo llama el job control y reconstruye el frame" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var hook = SuspendHook{};
    var sink = WireSink{};
    defer sink.bytes.deinit(std.testing.allocator);
    var app = try app_mod.ThriftyApp.init(a, .{
        .rows = 24,
        .cols = 80,
        .start_row = 1,
        .frame_sink = .{ .ctx = &sink, .write = WireSink.write },
        .job_control = .{ .ctx = &hook, .suspend_now = SuspendHook.suspendNow },
    });
    defer app.deinit();

    try app.ingestByte(0x1a);
    try std.testing.expectEqual(@as(usize, 1), hook.calls);
    try std.testing.expect(std.mem.indexOf(u8, sink.bytes.items, "\x1b[H\x1b[J") != null);
}

test "sin job control ni durante un turno Ctrl-Z no hace nada" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var plain = try app_mod.ThriftyApp.init(a, .{ .rows = 24, .cols = 80 });
    defer plain.deinit();
    try plain.composer.edit_state.setText(a, "hola");
    try plain.ingestByte(0x1a);
    try std.testing.expectEqualStrings("hola", plain.composer.edit_state.input.items);

    var hook = SuspendHook{};
    var busy = try app_mod.ThriftyApp.init(a, .{
        .rows = 24,
        .cols = 80,
        .job_control = .{ .ctx = &hook, .suspend_now = SuspendHook.suspendNow },
    });
    defer busy.deinit();
    busy.stream.active = true;
    busy.handleTurnInput(&.{0x1a});
    try std.testing.expectEqual(@as(usize, 0), hook.calls);
}
