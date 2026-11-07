//! CONTRATO unit:tui-resize-teclas — ronda 5 (R1): mientras un resize se
//! asienta y mientras la app espera la respuesta de su sonda (el tamaño de
//! la grilla y el caret), toda tecla que empieza con ESC llega igual que sin
//! la sonda, y Esc a mitad de turno cancela.
//!
//! La respuesta del terminal también empieza con ESC. En la ronda 4 la app
//! retenía un ESC del usuario como posible principio de la respuesta y, al
//! llegar la respuesta, lo soltaba junto con el ESC de ésta: el decoder
//! recibía «ESC ESC [ fila ; col R», la respuesta se partía (el caret nunca
//! se medía) y el Esc se perdía; el agente seguía con su comando siguiente.
//! Un ESC solo retenido cuando la sonda vencía se tiraba.
//!
//! Cada caso compara dos sesiones iguales tras el mismo resize: una sin
//! sonda (el reconcile al instante) y otra con la sonda en vuelo, que recibe
//! además la respuesta del terminal (la de un VT) antes, junto, después o
//! partida alrededor de la tecla, o ninguna (la sonda vence). Lo que ve el
//! usuario tiene que ser lo mismo: texto y cursor del composer, la
//! cancelación del turno, el menú slash, el visor de ctrl+o, el pegado y el
//! steering; ninguna respuesta se escribe en el composer y, si llegó, la
//! sonda la usó. Teclas: Esc, Esc Esc, Esc y una tecla al rato, flechas
//! (CSI y SS3), Ctrl+flecha, Alt+tecla, Alt+Enter, Shift-Tab, F1, F5, Supr,
//! un pegado entre corchetes y el Esc de kitty; en reposo, a mitad de turno,
//! con el menú slash abierto y con el visor de ctrl+o abierto.
const std = @import("std");
const root = @import("miniswe");
const tui = root.tui;
const app_mod = tui.app;
const vt_mod = @import("test_vt");
const testing = std.testing;

const ROWS: u16 = 16;
const COLS: u16 = 60;
const NEW_ROWS: u16 = 13;

const Wire = struct {
    alloc: std.mem.Allocator,
    bytes: std.ArrayList(u8) = .empty,

    fn write(ctx: *anyopaque, data: []const u8) void {
        const self: *Wire = @ptrCast(@alignCast(ctx));
        self.bytes.appendSlice(self.alloc, data) catch {};
    }

    fn sink(self: *Wire) app_mod.FrameSink {
        return .{ .ctx = self, .write = write };
    }
};

fn noCancel(_: *anyopaque) bool {
    return false;
}

const Mode = enum { idle, turn, slash, viewer };

/// Dónde cae la respuesta del terminal respecto de la tecla.
const Placement = enum {
    /// La tecla llega mientras el tamaño se asienta (la sonda todavía no
    /// salió).
    settle,
    /// [tecla] [respuesta]
    before,
    /// [tecla + respuesta] en una sola lectura.
    together,
    /// [respuesta + tecla]
    after,
    /// [tecla + principio de la respuesta] [resto]
    split,
    /// [tecla] y el terminal no contesta: la sonda vence.
    no_reply,
};

const Key = struct {
    name: []const u8,
    /// Lecturas separadas (entre una y otra pasa el tiempo de un Esc).
    chunks: []const []const u8,
};

const keys = [_]Key{
    .{ .name = "Esc", .chunks = &.{"\x1b"} },
    .{ .name = "Esc Esc", .chunks = &.{"\x1b\x1b"} },
    .{ .name = "Esc y una tecla al rato", .chunks = &.{ "\x1b", "a" } },
    .{ .name = "flecha izquierda", .chunks = &.{"\x1b[D"} },
    .{ .name = "flecha arriba", .chunks = &.{"\x1b[A"} },
    .{ .name = "flecha SS3", .chunks = &.{"\x1bOD"} },
    .{ .name = "Ctrl+flecha", .chunks = &.{"\x1b[1;5D"} },
    .{ .name = "Alt+b", .chunks = &.{"\x1bb"} },
    .{ .name = "Alt+Enter", .chunks = &.{"\x1b\r"} },
    .{ .name = "Shift-Tab", .chunks = &.{"\x1b[Z"} },
    .{ .name = "F1", .chunks = &.{"\x1bOP"} },
    .{ .name = "F5", .chunks = &.{"\x1b[15~"} },
    .{ .name = "Supr", .chunks = &.{"\x1b[3~"} },
    .{ .name = "pegado", .chunks = &.{"\x1b[200~pegado uno\x1b[201~"} },
    .{ .name = "Esc de kitty", .chunks = &.{"\x1b[27u"} },
};

fn toolcallReply(alloc: std.mem.Allocator, cmd: []const u8) !std.json.Value {
    var function: std.json.ObjectMap = .empty;
    try function.put(alloc, "name", .{ .string = "bash" });
    const quoted = try std.json.Stringify.valueAlloc(alloc, cmd, .{});
    try function.put(alloc, "arguments", .{ .string = try std.fmt.allocPrint(alloc, "{{\"command\":{s}}}", .{quoted}) });
    var call: std.json.ObjectMap = .empty;
    try call.put(alloc, "id", .{ .string = "c1" });
    try call.put(alloc, "type", .{ .string = "function" });
    try call.put(alloc, "function", .{ .object = function });
    var calls = std.json.Array.init(alloc);
    try calls.append(.{ .object = call });
    var act: std.json.ObjectMap = .empty;
    try act.put(alloc, "command", .{ .string = cmd });
    try act.put(alloc, "tool_call_id", .{ .string = "c1" });
    var actions = std.json.Array.init(alloc);
    try actions.append(.{ .object = act });
    var extra: std.json.ObjectMap = .empty;
    try extra.put(alloc, "actions", .{ .array = actions });
    var m: std.json.ObjectMap = .empty;
    try m.put(alloc, "role", .{ .string = "assistant" });
    try m.put(alloc, "content", .{ .string = "" });
    try m.put(alloc, "tool_calls", .{ .array = calls });
    try m.put(alloc, "extra", .{ .object = extra });
    return .{ .object = m };
}

fn finalReply(alloc: std.mem.Allocator, text: []const u8) !std.json.Value {
    var m: std.json.ObjectMap = .empty;
    try m.put(alloc, "role", .{ .string = "assistant" });
    try m.put(alloc, "content", .{ .string = text });
    return .{ .object = m };
}

fn sleepMs(threaded: *std.Io.Threaded, ms: u64) void {
    std.Io.sleep(threaded.io(), std.Io.Duration.fromMilliseconds(@intCast(ms)), .awake) catch {};
}

/// Una sesión del contrato: la app, lo que escribe y el VT que hace de
/// terminal (contesta las sondas).
const Session = struct {
    app: *app_mod.ThriftyApp,
    wire: *Wire,
    vt: vt_mod.Vt,
    fed: usize = 0,
    mode: Mode,

    fn start(alloc: std.mem.Allocator, threaded: *std.Io.Threaded, mode: Mode, probe: bool, settle_ms: u16) !Session {
        const wire = try alloc.create(Wire);
        wire.* = .{ .alloc = alloc };
        const replies = [_]std.json.Value{ try toolcallReply(alloc, "printf 'VISOR-%s\\n' uno"), try finalReply(alloc, "fin del turno") };
        const app = try app_mod.ThriftyApp.init(alloc, .{
            .rows = ROWS,
            .cols = COLS,
            .start_row = 1,
            .tmux = true,
            .frame_sink = wire.sink(),
            .resize_measure = probe,
            .resize_settle_ms = settle_ms,
            .reply_values = if (mode == .viewer) alloc.dupe(std.json.Value, &replies) catch unreachable else &.{},
            .env = if (mode == .viewer) .{ .local = try root.environments.local.LocalEnvironment.init(alloc, .{}) } else null,
            .cancel_hook = noCancel,
            .cancel_ctx = @ptrCast(wire),
        });
        var s: Session = .{ .app = app, .wire = wire, .vt = try vt_mod.Vt.init(alloc, ROWS, COLS, true), .mode = mode };
        s.vt.scroll_on_clear = true;
        s.vt.reflow_narrow = true;
        try s.commit();
        var doc: std.ArrayList(u8) = .empty;
        for (1..31) |i| try doc.print(alloc, "fila-{d:0>2}\n", .{i});
        try app.shell.writeTranscriptClassified(alloc, &app.metrics, doc.items, true, .unknown_raw);
        try s.commit();
        switch (mode) {
            .idle, .viewer => {},
            .turn => {
                app.thinking = true;
                app.turn_in_flight = true;
                try s.paint();
            },
            .slash => {
                try s.idleChunk(threaded, "/");
            },
        }
        if (mode == .viewer) {
            // Un turno con un comando: el visor tiene qué mostrar.
            for ("tarea") |b| try app.ingestByte(b);
            try app.ingestByte('\r');
            try s.commit();
        }
        try s.pumpVt();
        s.vt.replies.clearRetainingCapacity();
        return s;
    }

    fn deinit(self: *Session) void {
        self.app.deinit();
    }

    fn commit(self: *Session) !void {
        var should_exit = false;
        const cb = self.app.callbacks(&should_exit);
        while (cb.next_collected_byte(cb.ctx)) |b| try cb.handle_byte(cb.ctx, b);
        try cb.commit_frame(cb.ctx);
    }

    fn paint(self: *Session) !void {
        try self.app.paintFrameForTesting();
    }

    /// Lo escrito desde la última vez, al VT (que contesta las sondas).
    fn pumpVt(self: *Session) !void {
        try self.vt.feed(self.wire.bytes.items[self.fed..]);
        self.fed = self.wire.bytes.items.len;
    }

    /// Una lectura en reposo (el event loop: los bytes, después el commit)
    /// y el tiempo que tarda un Esc en resolverse.
    fn idleChunk(self: *Session, threaded: *std.Io.Threaded, bytes: []const u8) !void {
        var should_exit = false;
        const cb = self.app.callbacks(&should_exit);
        while (cb.next_collected_byte(cb.ctx)) |b| try cb.handle_byte(cb.ctx, b);
        for (bytes) |b| try cb.handle_byte(cb.ctx, b);
        try cb.commit_frame(cb.ctx);
        sleepMs(threaded, 30);
        try self.commit();
        try self.pumpVt();
    }

    /// Una lectura en reposo sin esperar después (abrir el visor con la
    /// sonda ya en vuelo, sin gastar su plazo).
    fn fastChunk(self: *Session, bytes: []const u8) !void {
        var should_exit = false;
        const cb = self.app.callbacks(&should_exit);
        for (bytes) |b| try cb.handle_byte(cb.ctx, b);
        try cb.commit_frame(cb.ctx);
        try self.pumpVt();
    }

    /// Una lectura a mitad de turno (pollCancelled) y el frame que sigue.
    fn turnChunk(self: *Session, bytes: []const u8) !void {
        self.app.handleTurnInput(bytes);
        try self.paint();
        try self.pumpVt();
    }

    fn chunk(self: *Session, threaded: *std.Io.Threaded, bytes: []const u8) !void {
        if (self.mode == .turn) return self.turnChunk(bytes);
        return self.idleChunk(threaded, bytes);
    }

    /// El terminal cambia de tamaño y la app lo ve.
    fn resize(self: *Session) !void {
        try self.vt.resize(NEW_ROWS, COLS);
        try self.app.applyTerminalSize(NEW_ROWS, COLS);
    }

    /// El frame siguiente al resize (con la sonda: sale la consulta).
    fn frameAfterResize(self: *Session) !void {
        if (self.mode == .turn) try self.paint() else try self.commit();
        try self.pumpVt();
    }

    fn takeReply(self: *Session, alloc: std.mem.Allocator) ![]u8 {
        const r = try alloc.dupe(u8, self.vt.replies.items);
        self.vt.replies.clearRetainingCapacity();
        return r;
    }
};

const Snapshot = struct {
    text: []const u8,
    cursor: usize,
    cancelled: bool,
    viewer: bool,
    slash_suppressed: bool,
    slash_index: usize,
    paste: bool,
    steering: usize,

    fn of(alloc: std.mem.Allocator, app: *app_mod.ThriftyApp) !Snapshot {
        return .{
            .text = try alloc.dupe(u8, app.composer.edit_state.input.items),
            .cursor = app.composer.edit_state.cursor,
            .cancelled = app.cancel_requested,
            .viewer = app.detail.open,
            .slash_suppressed = app.composer.picker.isInlinePickerSuppressed(.slash),
            .slash_index = app.composer.picker.slash_completion_index,
            .paste = app.paste.active(),
            .steering = app.steeringCountForTesting(),
        };
    }

    fn same(a: Snapshot, b: Snapshot) bool {
        return std.mem.eql(u8, a.text, b.text) and a.cursor == b.cursor and a.cancelled == b.cancelled and
            a.viewer == b.viewer and a.slash_suppressed == b.slash_suppressed and a.slash_index == b.slash_index and
            a.paste == b.paste and a.steering == b.steering;
    }

    fn print(self: Snapshot, label: []const u8) void {
        std.debug.print("  {s}: texto «{f}» cursor {d} cancelado {} visor {} slash suprimido {} índice {d} pegado {} steering {d}\n", .{
            label,
            std.zig.fmtString(self.text),
            self.cursor,
            self.cancelled,
            self.viewer,
            self.slash_suppressed,
            self.slash_index,
            self.paste,
            self.steering,
        });
    }
};

fn runCase(mode: Mode, key: Key, placement: Placement) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var threaded = std.Io.Threaded.init(testing.allocator, .{});
    defer threaded.deinit();

    // Sin sonda: el resize se repinta al instante.
    var control = try Session.start(alloc, &threaded, mode, false, 0);
    defer control.deinit();
    try control.resize();
    try control.frameAfterResize();
    if (mode == .viewer) try control.fastChunk("\x0f");

    // Con la sonda: en vuelo (o asentándose) cuando llega la tecla.
    var probed = try Session.start(alloc, &threaded, mode, true, if (placement == .settle) 150 else 0);
    defer probed.deinit();
    try probed.resize();
    try probed.frameAfterResize();
    if (placement == .settle) {
        try testing.expect(!probed.app.resizeProbePendingForTesting());
    } else {
        try testing.expect(probed.app.resizeProbePendingForTesting());
    }
    // La respuesta del terminal a la consulta (si ya salió).
    var reply = try probed.takeReply(alloc);
    if (mode == .viewer) try probed.fastChunk("\x0f");

    for (key.chunks, 0..) |k, i| {
        const first = i == 0;
        try control.chunk(&threaded, k);
        switch (placement) {
            .settle, .before, .no_reply => try probed.chunk(&threaded, k),
            .together => try probed.chunk(&threaded, if (first) try std.mem.concat(alloc, u8, &.{ k, reply }) else k),
            .after => try probed.chunk(&threaded, if (first) try std.mem.concat(alloc, u8, &.{ reply, k }) else k),
            .split => {
                if (first) {
                    const cut = @min(@as(usize, 6), reply.len);
                    try probed.chunk(&threaded, try std.mem.concat(alloc, u8, &.{ k, reply[0..cut] }));
                    try control.chunk(&threaded, "");
                    try probed.chunk(&threaded, reply[cut..]);
                } else try probed.chunk(&threaded, k);
            },
        }
        if (first) {
            switch (placement) {
                .before => {
                    try control.chunk(&threaded, "");
                    try probed.chunk(&threaded, reply);
                },
                .settle => {
                    // Se asienta: sale la consulta y llega la respuesta.
                    sleepMs(&threaded, 150);
                    try control.chunk(&threaded, "");
                    try probed.chunk(&threaded, "");
                    reply = try probed.takeReply(alloc);
                    // Con el visor abierto no se mide (el cursor está en la
                    // pantalla alterna): la sonda sale al cerrarlo.
                    if (mode != .viewer) try testing.expect(probed.app.resizeProbePendingForTesting());
                    try control.chunk(&threaded, "");
                    try probed.chunk(&threaded, reply);
                },
                .no_reply => {
                    probed.app.expireResizeProbeForTesting();
                    try control.chunk(&threaded, "");
                    try probed.chunk(&threaded, "");
                },
                .together, .after, .split => {},
            }
        }
    }
    // Dos frames más (el reconcile y el siguiente); una sonda que salió
    // después (al cerrar el visor) recibe su respuesta.
    for (0..2) |_| {
        try control.chunk(&threaded, "");
        const late = try probed.takeReply(alloc);
        try probed.chunk(&threaded, late);
    }

    const want = try Snapshot.of(alloc, control.app);
    const got = try Snapshot.of(alloc, probed.app);
    const pending = probed.app.resizeProbePendingForTesting();
    if (!Snapshot.same(want, got) or pending) {
        std.debug.print("\n--- {s} · «{s}» · respuesta {s}: con la sonda la tecla no llega igual\n", .{ @tagName(mode), key.name, @tagName(placement) });
        want.print("sin sonda");
        got.print("con sonda");
        if (pending) std.debug.print("  la sonda sigue esperando su respuesta (se partió)\n", .{});
        return error.KeyChangedByProbe;
    }
    if (mode == .turn and std.mem.eql(u8, key.name, "Esc")) try testing.expect(got.cancelled);
}

fn runMode(mode: Mode) !void {
    var failures: usize = 0;
    for (keys) |key| {
        for (std.enums.values(Placement)) |placement| {
            runCase(mode, key, placement) catch |err| {
                if (err != error.KeyChangedByProbe) return err;
                failures += 1;
            };
        }
    }
    if (failures > 0) {
        std.debug.print("\n{d} casos de {d} cambian con la sonda ({s})\n", .{ failures, keys.len * std.enums.values(Placement).len, @tagName(mode) });
        return error.KeysChangedByProbe;
    }
}

test "R1: a mitad de turno, Esc tras un resize cancela y ninguna tecla con ESC cambia mientras la sonda espera" {
    try runMode(.turn);
}

test "R1: en reposo, ninguna tecla con ESC cambia mientras el resize se asienta o la sonda espera" {
    try runMode(.idle);
}

test "R1: con el menú slash abierto, Esc lo cierra y las flechas lo recorren igual con la sonda en vuelo" {
    try runMode(.slash);
}

test "R1: con el visor de ctrl+o abierto, Esc lo cierra igual con la sonda en vuelo" {
    try runMode(.viewer);
}
