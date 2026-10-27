//! CONTRATO unit:tui-shell — el cascarón TUI de fx portado VERBATIM: event
//! loop abstracto (EventLoopCallbacks + ExitCause + pump cooperativo),
//! estado de terminal (PollResult), geometría del layout y secuencias de
//! control estándar. Cero features de la app fx: sólo el arnés.
//!
//! Fuentes fx:
//!   - src/ui/event_loop.zig:6-122 (implementación) y :124-599 (tests
//!     in-file, pineados aquí como contratos): tope de 32 lecturas por ciclo
//!     (fx:16,44,94), commit final tolerante a error (fx:18-24,47,65,97),
//!     settle_delivery_epoch tras el input (fx:69-72,118), ExitCause.
//!   - src/ui/shell_runtime.zig:45-53 (PollResult).
//!   - src/ui/terminal/terminal.zig:4-34,47-91 (geometría y secuencias).
//!
//! Superficie pública plana (PLAN_TUI §2): miniswe.tui.{event_loop,
//! shell_runtime, terminal}. Estado contract-first: ROJO hasta la fase B.
//!
//! Desviación documentada del verbatim: los terminales falsos portados de fx
//! acotan sus polls legibles (p.ej. 4096) donde fx usa un terminal legible
//! infinito. Con la implementación verbatim el ciclo sale en el primer
//! commit (poll 33 como máximo) y la cota nunca se alcanza; evita que el
//! event_loop viejo del árbol pre-fase-B (sin tope de lecturas) cuelgue
//! `zig build test` en un bucle infinito en vez de fallar limpio.
const std = @import("std");
const miniswe = @import("miniswe");

const tui = miniswe.tui;
const event_loop = tui.event_loop;
const shell_runtime = tui.shell_runtime;
const terminal = tui.terminal;

const ExitCause = event_loop.ExitCause;
const run = event_loop.run;
const pump_ready_input = event_loop.pump_ready_input;

// ---------- forma abstracta del event loop (la costura del arnés) ----------

comptime {
    const CB = event_loop.EventLoopCallbacks;
    const st = @typeInfo(CB).@"struct";
    if (st.field_names.len != 7) @compileError("EventLoopCallbacks debe tener exactamente 7 campos");
    for (st.field_names, st.field_types) |name, ftype| {
        if (std.mem.eql(u8, name, "ctx")) {
            if (ftype != *anyopaque) @compileError("ctx debe ser *anyopaque");
        } else if (std.mem.eql(u8, name, "collect_facts")) {
            if (ftype != *const fn (*anyopaque) anyerror!void) @compileError("collect_facts: *const fn (*anyopaque) anyerror!void");
        } else if (std.mem.eql(u8, name, "next_collected_byte")) {
            if (ftype != *const fn (*anyopaque) ?u8) @compileError("next_collected_byte: *const fn (*anyopaque) ?u8");
        } else if (std.mem.eql(u8, name, "handle_byte")) {
            if (ftype != *const fn (*anyopaque, u8) anyerror!void) @compileError("handle_byte: *const fn (*anyopaque, u8) anyerror!void");
        } else if (std.mem.eql(u8, name, "settle_delivery_epoch")) {
            if (ftype != *const fn (*anyopaque) anyerror!void) @compileError("settle_delivery_epoch: *const fn (*anyopaque) anyerror!void");
        } else if (std.mem.eql(u8, name, "commit_frame")) {
            if (ftype != *const fn (*anyopaque) anyerror!void) @compileError("commit_frame: *const fn (*anyopaque) anyerror!void");
        } else if (std.mem.eql(u8, name, "poll_timeout_ms")) {
            if (ftype != ?*const fn (*anyopaque, i32) i32) @compileError("poll_timeout_ms: ?*const fn (*anyopaque, i32) i32");
        } else {
            @compileError("campo inesperado en EventLoopCallbacks: " ++ name);
        }
    }
}

// ---------- PollResult (shell_runtime, fx:45-53) ----------

test "PollResult.closed() cubre exactamente hangup y error" {
    try std.testing.expect(!(shell_runtime.PollResult{}).closed());
    try std.testing.expect(!(shell_runtime.PollResult{ .readable = true }).closed());
    try std.testing.expect((shell_runtime.PollResult{ .hung_up = true }).closed());
    try std.testing.expect((shell_runtime.PollResult{ .has_error = true }).closed());
    try std.testing.expect((shell_runtime.PollResult{ .readable = true, .hung_up = true }).closed());
}

// ---------- geometría (terminal.zig, fx:47-91) ----------

test "layoutFromSize deriva la geometría estándar del footer" {
    const layout = try terminal.layoutFromSize(24, 80, 4);
    try std.testing.expectEqual(@as(u16, 24), layout.rows);
    try std.testing.expectEqual(@as(u16, 80), layout.cols);
    try std.testing.expectEqual(@as(u16, 20), layout.content_bottom);
    try std.testing.expectEqual(@as(u16, 21), layout.divider_top_row);
    try std.testing.expectEqual(@as(u16, 22), layout.input_row);
    try std.testing.expectEqual(@as(u16, 23), layout.divider_bottom_row);
    try std.testing.expectEqual(@as(u16, 24), layout.hint_row);
}

test "layoutFromSize rechaza terminales sin espacio para el footer" {
    try std.testing.expectError(error.TerminalTooSmall, terminal.layoutFromSize(4, 80, 4));
    try std.testing.expectError(error.TerminalTooSmall, terminal.layoutFromSize(3, 80, 4));
    _ = try terminal.layoutFromSize(5, 80, 4);
}

test "isInvalidLayoutError reconoce exactamente los dos errores de layout" {
    try std.testing.expect(terminal.isInvalidLayoutError(error.UnableToReadTerminalSize));
    try std.testing.expect(terminal.isInvalidLayoutError(error.TerminalTooSmall));
    try std.testing.expect(!terminal.isInvalidLayoutError(error.NotATerminal));
    try std.testing.expect(!terminal.isInvalidLayoutError(error.Unexpected));
}

// ---------- secuencias de control estándar (bytes exactos de fx, terminal.zig:4-34) ----------

test "secuencia de entrada a modo interactivo (kitty + bracketed paste + no-wrap)" {
    try std.testing.expectEqualStrings(
        "\x1b[>4;2m\x1b[>1u\x1b[?2004h\x1b[?7l",
        terminal.interactive_mode_enable_sequence,
    );
    // Sin tmux se usa la secuencia completa.
    try std.testing.expectEqualStrings(
        terminal.interactive_mode_enable_sequence,
        terminal.interactiveModeEnableSequence(null),
    );
    // Dentro de tmux la negociación kitty (ESC[>1u) se delega a tmux.
    try std.testing.expectEqualStrings(
        "\x1b[>4;2m\x1b[?2004h\x1b[?7l",
        terminal.interactiveModeEnableSequence(""),
    );
    const tmux_seq = terminal.interactiveModeEnableSequence("");
    try std.testing.expect(std.mem.indexOf(u8, tmux_seq, "\x1b[>1u") == null);
}

test "salida de pantalla alterna respeta el mouse tracking activo" {
    try std.testing.expectEqualStrings("\x1b[?1049l", terminal.alternate_screen_leave_sequence);
    try std.testing.expectEqualStrings(
        "\x1b[?1000l\x1b[?1006l",
        terminal.alternate_mouse_tracking_leave_sequence,
    );
    try std.testing.expectEqualStrings(
        terminal.alternate_screen_leave_sequence,
        terminal.alternateScreenLeaveSequence(false),
    );
    try std.testing.expectEqualStrings(
        terminal.alternate_mouse_tracking_leave_sequence ++ terminal.alternate_screen_leave_sequence,
        terminal.alternateScreenLeaveSequence(true),
    );
}

test "restauración de frame en pantalla alterna deja el cursor oculto" {
    try std.testing.expectEqualStrings(
        terminal.alternate_screen_leave_sequence ++ "\x1b[?25l",
        terminal.alternateScreenFrameRestoreSequence(false),
    );
    try std.testing.expectEqualStrings(
        terminal.alternate_mouse_tracking_leave_sequence ++
            terminal.alternate_screen_leave_sequence ++
            "\x1b[?25l",
        terminal.alternateScreenFrameRestoreSequence(true),
    );
}

test "moveCursorSequence produce CSI {row};{col}H" {
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("\x1b[10;5H", try terminal.moveCursorSequence(&buf, 10, 5));
    try std.testing.expectEqualStrings("\x1b[1;1H", try terminal.moveCursorSequence(&buf, 1, 1));
}

// ---------- semántica del event loop abstracto (arnés del contrato) ----------

/// Registro de llamadas a los callbacks abstractos.
const Recorder = struct {
    alloc: std.mem.Allocator,
    handled: std.ArrayList(u8) = .empty,
    collected: []const u8 = &.{},
    collected_idx: usize = 0,
    commits: usize = 0,
    epochs: usize = 0,
    facts: usize = 0,
    should_exit: *bool,
    exit_on_byte: ?u8 = null,

    fn self(ctx: *anyopaque) *Recorder {
        return @ptrCast(@alignCast(ctx));
    }

    fn collectFacts(ctx: *anyopaque) anyerror!void {
        self(ctx).facts += 1;
    }

    fn nextCollectedByte(ctx: *anyopaque) ?u8 {
        const r = self(ctx);
        if (r.collected_idx >= r.collected.len) return null;
        defer r.collected_idx += 1;
        return r.collected[r.collected_idx];
    }

    fn handleByte(ctx: *anyopaque, byte: u8) anyerror!void {
        const r = self(ctx);
        try r.handled.append(r.alloc, byte);
        if (r.exit_on_byte) |b| {
            if (byte == b) r.should_exit.* = true;
        }
    }

    fn settleEpoch(ctx: *anyopaque) anyerror!void {
        self(ctx).epochs += 1;
    }

    fn commitFrame(ctx: *anyopaque) anyerror!void {
        self(ctx).commits += 1;
    }

    fn callbacks(r: *Recorder) event_loop.EventLoopCallbacks {
        return .{
            .ctx = r,
            .collect_facts = collectFacts,
            .next_collected_byte = nextCollectedByte,
            .handle_byte = handleByte,
            .settle_delivery_epoch = settleEpoch,
            .commit_frame = commitFrame,
        };
    }
};

/// Terminal falso: sirve las líneas del script una por lectura y luego
/// reporta readable una última vez para que read()==0 produzca EOF.
const FakeTerminal = struct {
    lines: []const []const u8,
    idx: usize = 0,

    pub fn pollInput(self: *FakeTerminal, timeout_ms: i32) !shell_runtime.PollResult {
        _ = timeout_ms;
        if (self.idx <= self.lines.len) return .{ .readable = true };
        return .{ .hung_up = true };
    }

    pub fn read(self: *FakeTerminal, out: []u8) !usize {
        if (self.idx >= self.lines.len) return 0;
        const line = self.lines[self.idx];
        self.idx += 1;
        const n = @min(out.len, line.len);
        @memcpy(out[0..n], line[0..n]);
        return n;
    }
};

test "pump_ready_input drena bytes diferidos antes de leer del terminal" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var should_exit = false;
    var rec = Recorder{
        .alloc = arena.allocator(),
        .collected = "AB",
        .should_exit = &should_exit,
    };
    var term = FakeTerminal{ .lines = &.{"C"} };

    const cause = try pump_ready_input(&term, &should_exit, rec.callbacks());

    // Orden exacto: primero los bytes ya coleccionados (A, B), luego el script (C).
    try std.testing.expectEqualStrings("ABC", rec.handled.items);
    try std.testing.expectEqual(ExitCause.input_closed, cause.?);
    // El EOF con entrada procesada provoca el commit final del frame.
    try std.testing.expect(rec.commits >= 1);
    // pump no recolecta facts (eso es de run()).
    try std.testing.expectEqual(@as(usize, 0), rec.facts);
}

test "pump_ready_input corta de inmediato cuando el huésped pide salir" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var should_exit = false;
    var rec = Recorder{
        .alloc = arena.allocator(),
        .should_exit = &should_exit,
        .exit_on_byte = 'x',
    };
    var term = FakeTerminal{ .lines = &.{"axbc"} };

    const cause = try pump_ready_input(&term, &should_exit, rec.callbacks());

    try std.testing.expectEqual(ExitCause.requested_exit, cause.?);
    try std.testing.expectEqualStrings("ax", rec.handled.items);
}

test "run: cicla facts → entrada → commit hasta EOF del terminal" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var should_exit = false;
    var rec = Recorder{
        .alloc = arena.allocator(),
        .should_exit = &should_exit,
    };
    var term = FakeTerminal{ .lines = &.{"hola\n"} };

    const cause = try run(&term, &should_exit, 0, rec.callbacks());

    try std.testing.expectEqual(ExitCause.input_closed, cause);
    try std.testing.expectEqualStrings("hola\n", rec.handled.items);
    try std.testing.expect(rec.facts >= 1);
    try std.testing.expect(rec.commits >= 1);
}

test "run: la bandera de salida durante el manejo gana sobre el resto del script" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var should_exit = false;
    var rec = Recorder{
        .alloc = arena.allocator(),
        .should_exit = &should_exit,
        .exit_on_byte = 'd',
    };
    var term = FakeTerminal{ .lines = &.{ "uno\n", "dos\n" } };

    const cause = try run(&term, &should_exit, 0, rec.callbacks());

    try std.testing.expectEqual(ExitCause.requested_exit, cause);
    // Se detiene en cuanto el byte fatal se maneja; nada del resto se procesa.
    try std.testing.expectEqualStrings("uno\nd", rec.handled.items);
}

// ---------- pins verbatim de los tests in-file de fx (event_loop.zig:124-599) ----------
//
// Arnés portado de fx:129-238: traza alfabética (t=facts, bytes, s=settle,
// c=commit) + terminal con contadores por puntero.

const EventLoopTestTrace = struct {
    bytes: [8]u8 = undefined,
    len: usize = 0,
    collected: [2]u8 = undefined,
    collected_len: usize = 0,
    collected_index: usize = 0,
    should_exit: *bool,

    fn append(self: *EventLoopTestTrace, byte: u8) void {
        self.bytes[self.len] = byte;
        self.len += 1;
    }
};

const EventLoopTestTerminal = struct {
    polls: *usize,
    burst_reads: ?*usize = null,
    observed_timeout_ms: ?*i32 = null,

    pub fn pollInput(self: EventLoopTestTerminal, timeout_ms: i32) !shell_runtime.PollResult {
        self.polls.* += 1;
        if (self.observed_timeout_ms) |observed| {
            if (self.polls.* == 1) observed.* = timeout_ms;
        }
        if (self.burst_reads) |reads| {
            if (reads.* < 2) return .{ .readable = true };
            return if (timeout_ms == 0) .{} else .{ .hung_up = true };
        }
        if (self.polls.* > 1) return .{ .hung_up = true };
        return .{ .readable = true };
    }

    pub fn read(self: EventLoopTestTerminal, buf: []u8) !usize {
        const bytes = if (self.burst_reads) |reads| blk: {
            const chunk = if (reads.* == 0) "ab" else "de";
            reads.* += 1;
            break :blk chunk;
        } else "ab";
        @memcpy(buf[0..bytes.len], bytes);
        return bytes.len;
    }
};

fn collectEventLoopTestFacts(ctx: *anyopaque) anyerror!void {
    const trace: *EventLoopTestTrace = @ptrCast(@alignCast(ctx));
    trace.append('t');
}

fn noCollectedEventLoopByte(_: *anyopaque) ?u8 {
    return null;
}

fn nextCollectedEventLoopByte(ctx: *anyopaque) ?u8 {
    const trace: *EventLoopTestTrace = @ptrCast(@alignCast(ctx));
    if (trace.collected_index >= trace.collected_len) return null;
    const byte = trace.collected[trace.collected_index];
    trace.collected_index += 1;
    return byte;
}

fn handleEventLoopTestByte(ctx: *anyopaque, byte: u8) anyerror!void {
    const trace: *EventLoopTestTrace = @ptrCast(@alignCast(ctx));
    trace.append(byte);
}

fn commitEventLoopTestFrame(ctx: *anyopaque) anyerror!void {
    const trace: *EventLoopTestTrace = @ptrCast(@alignCast(ctx));
    trace.append('c');
    trace.should_exit.* = true;
}

fn commitEventLoopTestFrameWithoutExit(ctx: *anyopaque) anyerror!void {
    const trace: *EventLoopTestTrace = @ptrCast(@alignCast(ctx));
    trace.append('c');
}

fn settleEventLoopTestDeliveryEpoch(ctx: *anyopaque) anyerror!void {
    const trace: *EventLoopTestTrace = @ptrCast(@alignCast(ctx));
    trace.append('s');
}

fn collectAndExitEventLoopTest(ctx: *anyopaque) anyerror!void {
    const trace: *EventLoopTestTrace = @ptrCast(@alignCast(ctx));
    trace.append('t');
    trace.should_exit.* = true;
}

fn handleAndExitEventLoopTestByte(ctx: *anyopaque, byte: u8) anyerror!void {
    const trace: *EventLoopTestTrace = @ptrCast(@alignCast(ctx));
    trace.append(byte);
    trace.should_exit.* = true;
}

fn rejectUnexpectedEventLoopByte(_: *anyopaque, _: u8) anyerror!void {
    return error.UnexpectedByte;
}

fn rejectUnexpectedEventLoopCommit(_: *anyopaque) anyerror!void {
    return error.UnexpectedCommit;
}

fn failEventLoopTestCommit(ctx: *anyopaque) anyerror!void {
    const trace: *EventLoopTestTrace = @ptrCast(@alignCast(ctx));
    trace.append('c');
    return error.FinalCommitFailed;
}

fn useLongerPollTimeout(_: *anyopaque, default_timeout_ms: i32) i32 {
    return default_timeout_ms * 2;
}

test "run commitea un frame por cada lectura completa del ciclo (fx:240-256)" {
    var should_exit = false;
    var polls: usize = 0;
    var trace = EventLoopTestTrace{ .should_exit = &should_exit };

    const exit_cause = try run(EventLoopTestTerminal{ .polls = &polls }, &should_exit, 8, .{
        .ctx = &trace,
        .collect_facts = collectEventLoopTestFacts,
        .next_collected_byte = noCollectedEventLoopByte,
        .handle_byte = handleEventLoopTestByte,
        .settle_delivery_epoch = settleEventLoopTestDeliveryEpoch,
        .commit_frame = commitEventLoopTestFrame,
    });

    try std.testing.expectEqual(ExitCause.input_closed, exit_cause);
    try std.testing.expectEqualStrings("tabc", trace.bytes[0..trace.len]);
}

test "run agrupa la entrada ya legible antes de commitear el frame (fx:258-275)" {
    var should_exit = false;
    var polls: usize = 0;
    var reads: usize = 0;
    var trace = EventLoopTestTrace{ .should_exit = &should_exit };

    const exit_cause = try run(EventLoopTestTerminal{ .polls = &polls, .burst_reads = &reads }, &should_exit, 8, .{
        .ctx = &trace,
        .collect_facts = collectEventLoopTestFacts,
        .next_collected_byte = noCollectedEventLoopByte,
        .handle_byte = handleEventLoopTestByte,
        .settle_delivery_epoch = settleEventLoopTestDeliveryEpoch,
        .commit_frame = commitEventLoopTestFrame,
    });

    try std.testing.expectEqual(ExitCause.requested_exit, exit_cause);
    try std.testing.expectEqualStrings("tabdesc", trace.bytes[0..trace.len]);
}

test "pump_ready_input procesa entrada lista sin recolectar facts (fx:277-298)" {
    var should_exit = false;
    var polls: usize = 0;
    var reads: usize = 0;
    var trace = EventLoopTestTrace{ .should_exit = &should_exit };

    const exit_cause = try pump_ready_input(EventLoopTestTerminal{
        .polls = &polls,
        .burst_reads = &reads,
    }, &should_exit, .{
        .ctx = &trace,
        .collect_facts = collectEventLoopTestFacts,
        .next_collected_byte = noCollectedEventLoopByte,
        .handle_byte = handleEventLoopTestByte,
        .settle_delivery_epoch = settleEventLoopTestDeliveryEpoch,
        .commit_frame = commitEventLoopTestFrameWithoutExit,
    });

    try std.testing.expectEqual(@as(?ExitCause, null), exit_cause);
    try std.testing.expect(!should_exit);
    try std.testing.expectEqualStrings("abdesc", trace.bytes[0..trace.len]);
}

test "pump_ready_input en reposo no toca ningún callback y pollea con timeout 0 (fx:300-326)" {
    const Terminal = struct {
        pub fn pollInput(_: @This(), timeout_ms: i32) !shell_runtime.PollResult {
            try std.testing.expectEqual(@as(i32, 0), timeout_ms);
            return .{};
        }

        pub fn read(_: @This(), _: []u8) !usize {
            return error.UnexpectedRead;
        }
    };

    var should_exit = false;
    var trace = EventLoopTestTrace{ .should_exit = &should_exit };
    const exit_cause = try pump_ready_input(Terminal{}, &should_exit, .{
        .ctx = &trace,
        .collect_facts = collectEventLoopTestFacts,
        .next_collected_byte = noCollectedEventLoopByte,
        .handle_byte = rejectUnexpectedEventLoopByte,
        .settle_delivery_epoch = rejectUnexpectedEventLoopCommit,
        .commit_frame = rejectUnexpectedEventLoopCommit,
    });

    try std.testing.expectEqual(@as(?ExitCause, null), exit_cause);
    try std.testing.expect(!should_exit);
    try std.testing.expectEqual(@as(usize, 0), trace.len);
}

test "run liquida la delivery epoch de un ciclo sólo-facts antes del commit (fx:328-352)" {
    // Ciclo sin entrada: collect_facts → settle_delivery_epoch → commit_frame,
    // en ese orden (fx event_loop.zig:118-119). La cota de polls sólo se
    // alcanza con una implementación que ignore should_exit tras el commit.
    const Terminal = struct {
        polls: *usize,

        pub fn pollInput(self: @This(), _: i32) !shell_runtime.PollResult {
            self.polls.* += 1;
            if (self.polls.* <= 1) return .{};
            return .{ .hung_up = true };
        }

        pub fn read(_: @This(), _: []u8) !usize {
            return error.UnexpectedRead;
        }
    };

    var should_exit = false;
    var polls: usize = 0;
    var trace = EventLoopTestTrace{ .should_exit = &should_exit };
    const exit_cause = try run(Terminal{ .polls = &polls }, &should_exit, 8, .{
        .ctx = &trace,
        .collect_facts = collectEventLoopTestFacts,
        .next_collected_byte = noCollectedEventLoopByte,
        .handle_byte = handleEventLoopTestByte,
        .settle_delivery_epoch = settleEventLoopTestDeliveryEpoch,
        .commit_frame = commitEventLoopTestFrame,
    });

    try std.testing.expectEqual(ExitCause.requested_exit, exit_cause);
    try std.testing.expectEqualStrings("tsc", trace.bytes[0..trace.len]);
}

test "run resuelve el poll timeout dinámico vía poll_timeout_ms (fx:354-375)" {
    var should_exit = false;
    var polls: usize = 0;
    var observed_timeout_ms: i32 = 0;
    var trace = EventLoopTestTrace{ .should_exit = &should_exit };

    const exit_cause = try run(EventLoopTestTerminal{
        .polls = &polls,
        .observed_timeout_ms = &observed_timeout_ms,
    }, &should_exit, 8, .{
        .ctx = &trace,
        .collect_facts = collectEventLoopTestFacts,
        .next_collected_byte = noCollectedEventLoopByte,
        .handle_byte = handleEventLoopTestByte,
        .settle_delivery_epoch = settleEventLoopTestDeliveryEpoch,
        .commit_frame = commitEventLoopTestFrame,
        .poll_timeout_ms = useLongerPollTimeout,
    });

    try std.testing.expectEqual(ExitCause.input_closed, exit_cause);
    try std.testing.expectEqual(@as(i32, 16), observed_timeout_ms);
}

test "run despacha la entrada recolectada por probes antes de la entrada polleada (fx:377-397)" {
    var should_exit = false;
    var polls: usize = 0;
    var trace = EventLoopTestTrace{
        .collected = .{ 'x', 0 },
        .collected_len = 1,
        .should_exit = &should_exit,
    };

    const exit_cause = try run(EventLoopTestTerminal{ .polls = &polls }, &should_exit, 8, .{
        .ctx = &trace,
        .collect_facts = collectEventLoopTestFacts,
        .next_collected_byte = nextCollectedEventLoopByte,
        .handle_byte = handleEventLoopTestByte,
        .settle_delivery_epoch = settleEventLoopTestDeliveryEpoch,
        .commit_frame = commitEventLoopTestFrame,
    });

    try std.testing.expectEqual(ExitCause.input_closed, exit_cause);
    try std.testing.expectEqualStrings("txabc", trace.bytes[0..trace.len]);
}

test "run se detiene en seco cuando la recolección de facts pide salir (fx:399-416)" {
    var should_exit = false;
    var polls: usize = 0;
    var trace = EventLoopTestTrace{ .should_exit = &should_exit };

    const exit_cause = try run(EventLoopTestTerminal{ .polls = &polls }, &should_exit, 8, .{
        .ctx = &trace,
        .collect_facts = collectAndExitEventLoopTest,
        .next_collected_byte = noCollectedEventLoopByte,
        .handle_byte = rejectUnexpectedEventLoopByte,
        .settle_delivery_epoch = settleEventLoopTestDeliveryEpoch,
        .commit_frame = rejectUnexpectedEventLoopCommit,
    });

    try std.testing.expectEqual(ExitCause.requested_exit, exit_cause);
    try std.testing.expectEqual(@as(usize, 0), polls);
    try std.testing.expectEqualStrings("t", trace.bytes[0..trace.len]);
}

test "run no commitea frame tras pedir salida durante el manejo de bytes (fx:418-439)" {
    var should_exit = false;
    var polls: usize = 0;
    var trace = EventLoopTestTrace{ .should_exit = &should_exit };

    const exit_cause = try run(
        EventLoopTestTerminal{ .polls = &polls },
        &should_exit,
        8,
        .{
            .ctx = &trace,
            .collect_facts = collectEventLoopTestFacts,
            .next_collected_byte = noCollectedEventLoopByte,
            .handle_byte = handleAndExitEventLoopTestByte,
            .settle_delivery_epoch = settleEventLoopTestDeliveryEpoch,
            .commit_frame = rejectUnexpectedEventLoopCommit,
        },
    );

    try std.testing.expectEqual(ExitCause.requested_exit, exit_cause);
    try std.testing.expectEqualStrings("ta", trace.bytes[0..trace.len]);
}

test "run distingue salida solicitada de cierre de entrada (fx:453-486)" {
    const EventLoopClosedTerminal = struct {
        poll_result: shell_runtime.PollResult,

        pub fn pollInput(self: @This(), _: i32) !shell_runtime.PollResult {
            return self.poll_result;
        }

        pub fn read(_: @This(), _: []u8) !usize {
            return 0;
        }
    };

    var should_exit = false;
    var trace = EventLoopTestTrace{ .should_exit = &should_exit };
    const callbacks = event_loop.EventLoopCallbacks{
        .ctx = &trace,
        .collect_facts = collectEventLoopTestFacts,
        .next_collected_byte = noCollectedEventLoopByte,
        .handle_byte = rejectUnexpectedEventLoopByte,
        .settle_delivery_epoch = settleEventLoopTestDeliveryEpoch,
        .commit_frame = rejectUnexpectedEventLoopCommit,
    };

    try std.testing.expectEqual(
        ExitCause.input_closed,
        try run(
            EventLoopClosedTerminal{ .poll_result = .{ .readable = true } },
            &should_exit,
            8,
            callbacks,
        ),
    );
    try std.testing.expect(!should_exit);

    try std.testing.expectEqual(
        ExitCause.input_closed,
        try run(
            EventLoopClosedTerminal{ .poll_result = .{ .hung_up = true } },
            &should_exit,
            8,
            callbacks,
        ),
    );
    try std.testing.expect(!should_exit);
}

test "run trata un commit final fallido tras hangup como cierre limpio (fx:488-505)" {
    var should_exit = false;
    var polls: usize = 0;
    var trace = EventLoopTestTrace{ .should_exit = &should_exit };

    const exit_cause = try run(EventLoopTestTerminal{ .polls = &polls }, &should_exit, 8, .{
        .ctx = &trace,
        .collect_facts = collectEventLoopTestFacts,
        .next_collected_byte = noCollectedEventLoopByte,
        .handle_byte = handleEventLoopTestByte,
        .settle_delivery_epoch = settleEventLoopTestDeliveryEpoch,
        .commit_frame = failEventLoopTestCommit,
    });

    try std.testing.expectEqual(ExitCause.input_closed, exit_cause);
    try std.testing.expect(!should_exit);
    try std.testing.expectEqualStrings("tabc", trace.bytes[0..trace.len]);
}

test "run commitea un frame antes de que entrada legible sostenida lo starvee: tope de 32 lecturas por ciclo (fx:507-551)" {
    // max_input_reads_per_fact_collection = 32 (fx:16,44,94): alimentamos
    // >32 polls legibles y pineamos que el ciclo corta en exactamente 32
    // lecturas y commitea (el commit pide salir). El settle nunca ocurre
    // con entrada pendiente. Cota de polls defensiva (ver cabecera).
    const Terminal = struct {
        polls: *usize,

        pub fn pollInput(self: @This(), _: i32) !shell_runtime.PollResult {
            self.polls.* += 1;
            if (self.polls.* <= 4096) return .{ .readable = true };
            return .{ .hung_up = true };
        }

        pub fn read(_: @This(), buf: []u8) !usize {
            buf[0] = 'x';
            return 1;
        }
    };
    const Trace = struct {
        handled: usize = 0,
        should_exit: *bool,

        fn collect(_: *anyopaque) anyerror!void {}
        fn next(_: *anyopaque) ?u8 {
            return null;
        }
        fn handle(ctx: *anyopaque, _: u8) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.handled += 1;
        }
        fn settle(_: *anyopaque) anyerror!void {
            return error.UnexpectedSettlement;
        }
        fn commit(ctx: *anyopaque) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.should_exit.* = true;
        }
    };

    var should_exit = false;
    var polls: usize = 0;
    var trace = Trace{ .should_exit = &should_exit };
    const exit_cause = try run(Terminal{ .polls = &polls }, &should_exit, 8, .{
        .ctx = &trace,
        .collect_facts = Trace.collect,
        .next_collected_byte = Trace.next,
        .handle_byte = Trace.handle,
        .settle_delivery_epoch = Trace.settle,
        .commit_frame = Trace.commit,
    });
    try std.testing.expectEqual(ExitCause.requested_exit, exit_cause);
    try std.testing.expectEqual(@as(usize, 32), trace.handled);
}

test "el tope de 32 lecturas no starvea la recolección de facts (fx:16,44)" {
    // Con entrada legible infinita, run() alterna: 32 lecturas → commit →
    // collect_facts de nuevo. Pineamos 3 ciclos completos.
    const Terminal = struct {
        polls: *usize,

        pub fn pollInput(self: @This(), _: i32) !shell_runtime.PollResult {
            self.polls.* += 1;
            if (self.polls.* <= 4096) return .{ .readable = true };
            return .{ .hung_up = true };
        }

        pub fn read(_: @This(), buf: []u8) !usize {
            buf[0] = 'x';
            return 1;
        }
    };
    const Trace = struct {
        facts: usize = 0,
        handled: usize = 0,
        commits: usize = 0,
        should_exit: *bool,

        fn collect(ctx: *anyopaque) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.facts += 1;
        }
        fn next(_: *anyopaque) ?u8 {
            return null;
        }
        fn handle(ctx: *anyopaque, _: u8) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.handled += 1;
        }
        fn settle(_: *anyopaque) anyerror!void {
            return error.UnexpectedSettlement;
        }
        fn commit(ctx: *anyopaque) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.commits += 1;
            if (self.commits >= 3) self.should_exit.* = true;
        }
    };

    var should_exit = false;
    var polls: usize = 0;
    var trace = Trace{ .should_exit = &should_exit };
    const exit_cause = try run(Terminal{ .polls = &polls }, &should_exit, 8, .{
        .ctx = &trace,
        .collect_facts = Trace.collect,
        .next_collected_byte = Trace.next,
        .handle_byte = Trace.handle,
        .settle_delivery_epoch = Trace.settle,
        .commit_frame = Trace.commit,
    });
    try std.testing.expectEqual(ExitCause.requested_exit, exit_cause);
    try std.testing.expectEqual(@as(usize, 3), trace.facts);
    try std.testing.expectEqual(@as(usize, 96), trace.handled);
    try std.testing.expectEqual(@as(usize, 3), trace.commits);
}

test "run commitea la entrada manejada antes del EOF aunque el commit falle (fx:553-599)" {
    // EOF en la segunda lectura: el commit final ocurre exactamente una vez
    // y su error NO se propaga (attemptFinalFrameCommit, fx:18-24,97).
    const Terminal = struct {
        reads: *usize,

        pub fn pollInput(_: @This(), _: i32) !shell_runtime.PollResult {
            return .{ .readable = true };
        }

        pub fn read(self: @This(), buf: []u8) !usize {
            if (self.reads.* > 0) return 0;
            self.reads.* += 1;
            buf[0] = 'x';
            return 1;
        }
    };
    const Trace = struct {
        commits: usize = 0,

        fn collect(_: *anyopaque) anyerror!void {}
        fn next(_: *anyopaque) ?u8 {
            return null;
        }
        fn handle(_: *anyopaque, _: u8) anyerror!void {}
        fn settle(_: *anyopaque) anyerror!void {
            return error.UnexpectedSettlement;
        }
        fn commit(ctx: *anyopaque) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.commits += 1;
            return error.FinalCommitFailed;
        }
    };

    var should_exit = false;
    var reads: usize = 0;
    var trace = Trace{};
    const exit_cause = try run(Terminal{ .reads = &reads }, &should_exit, 8, .{
        .ctx = &trace,
        .collect_facts = Trace.collect,
        .next_collected_byte = Trace.next,
        .handle_byte = Trace.handle,
        .settle_delivery_epoch = Trace.settle,
        .commit_frame = Trace.commit,
    });
    try std.testing.expectEqual(ExitCause.input_closed, exit_cause);
    try std.testing.expect(!should_exit);
    try std.testing.expectEqual(@as(usize, 1), trace.commits);
}

// ---------- referencia de módulos del arnés (colección de tests: ver reporte) ----------
// OJO (verificado empíricamente en Zig 0.17): este bloque referencia los
// módulos del arnés en la superficie plana (falla si no existen), pero NO
// colecciona sus tests in-file — Zig no cruza la frontera del módulo
// `miniswe` para test discovery, ni con `_ =`, ni con refAllDecls. Para
// correr los tests in-file porteados (p.ej. fx event_loop.zig:124-599) hace
// falta en fase B un paso de test propio con root en el árbol del arnés.

test {
    _ = miniswe.tui.event_loop;
    _ = miniswe.tui.shell_runtime;
    _ = miniswe.tui.terminal;
}
