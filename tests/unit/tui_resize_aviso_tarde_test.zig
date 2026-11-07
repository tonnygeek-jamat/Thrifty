//! CONTRATO unit:tui-resize-aviso-tarde — ronda 5 (R2): tmux avisa el
//! tamaño nuevo de un panel hasta 250 ms DESPUÉS de cambiar su grilla. A
//! mitad de turno el frame de ese hueco (la vista previa del razonamiento,
//! el reloj) se pinta con CUP absolutos de la geometría vieja sobre la
//! grilla nueva y deja el cursor donde él lo puso, no donde tmux llevó su
//! línea. La sonda del resize mide entonces la fila del frame: «medido», el
//! reconcile creía que nada se había movido y borraba las filas que tmux
//! había bajado del historial al crecer (Za del arnés: 3-5 filas perdidas
//! en cada corrida, con cualquier terminal nombrado).
//!
//! Ahora una medida igual a la fila donde el último frame dejó el cursor,
//! con un frame escrito poco antes de ver el resize, no se usa: el reconcile
//! cuenta con el modelo conservador (repetir, nunca perder). Si la medida
//! difiere, el terminal movió el cursor después del frame y vale (lo exacto
//! de tui-resize-medido no cambia).
const std = @import("std");
const tui = @import("miniswe").tui;
const app_mod = tui.app;
const vt_mod = @import("test_vt");
const testing = std.testing;

const ROWS: u16 = 16;
const COLS: u16 = 60;
const DOC_LINES = 30;

const Wire = struct {
    alloc: std.mem.Allocator,
    bytes: std.ArrayList(u8) = .empty,
    fed: usize = 0,

    fn write(ctx: *anyopaque, data: []const u8) void {
        const self: *Wire = @ptrCast(@alignCast(ctx));
        self.bytes.appendSlice(self.alloc, data) catch {};
    }

    fn sink(self: *Wire) app_mod.FrameSink {
        return .{ .ctx = self, .write = write };
    }

    /// Lo escrito desde la última vez, al terminal.
    fn flush(self: *Wire, vt: *vt_mod.Vt) !void {
        try vt.feed(self.bytes.items[self.fed..]);
        self.fed = self.bytes.items.len;
    }
};

fn isBandRow(line: []const u8) bool {
    const t = std.mem.trim(u8, line, " ");
    if (t.len >= 30 * "─".len and std.mem.startsWith(u8, t, "─")) return true;
    return std.mem.eql(u8, t, "┃") or std.mem.indexOf(u8, t, "esc to interrupt") != null or std.mem.startsWith(u8, t, "ask ·");
}

/// Historial + pantalla sobre el footer: cada fila del documento al menos
/// una vez, en orden; nada de la banda en el historial.
fn expectNeverLost(alloc: std.mem.Allocator, vt: *vt_mod.Vt, what: []const u8) !void {
    const sep = (try vt.lastSeparatorRow(alloc)) orelse return error.NoFooter;
    const all = try vt.history(alloc, sep - 1);
    var last: usize = 0;
    for (1..DOC_LINES + 1) |i| {
        const mark = try std.fmt.allocPrint(alloc, "fila-{d:0>2}", .{i});
        var at: ?usize = null;
        for (all, 0..) |line, k| {
            if (std.mem.eql(u8, line, mark)) {
                at = k;
                break;
            }
        }
        if (at == null or at.? < last) {
            std.debug.print("\n--- {s}: «{s}» se perdió o quedó fuera de orden\n", .{ what, mark });
            vt_mod.dump(all, 0, all.len);
            return error.RowLost;
        }
        last = at.?;
    }
    for (vt.scrollback.items) |line| {
        if (isBandRow(line)) {
            std.debug.print("\n--- {s}: fila de la banda en el historial: «{s}»\n", .{ what, line });
            return error.BandInHistory;
        }
    }
}

fn commitOnce(app: *app_mod.ThriftyApp) !void {
    var should_exit = false;
    const cb = app.callbacks(&should_exit);
    try cb.commit_frame(cb.ctx);
}

/// Un turno en vuelo, tmux cambia su grilla, un frame del turno sale con la
/// geometría vieja (cae sobre la nueva) y recién después llega el aviso del
/// tamaño: la app lo ve, mide y repinta.
fn lateNotice(new_rows: u16, new_cols: u16) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var wire: Wire = .{ .alloc = alloc };
    const app = try app_mod.ThriftyApp.init(alloc, .{
        .rows = ROWS,
        .cols = COLS,
        .start_row = 1,
        .tmux = true,
        .frame_sink = wire.sink(),
        .resize_measure = true,
    });
    defer app.deinit();
    var vt = try vt_mod.Vt.init(alloc, ROWS, COLS, true);
    vt.scroll_on_clear = true;
    vt.reflow_narrow = true;
    // Historial del shell para que crecer baje filas.
    for (1..41) |i| try vt.feed(try std.fmt.allocPrint(alloc, "pre-{d:0>2}\r\n", .{i}));
    try commitOnce(app);
    var doc: std.ArrayList(u8) = .empty;
    for (1..DOC_LINES + 1) |i| try doc.print(alloc, "fila-{d:0>2}\n", .{i});
    try app.shell.writeTranscriptClassified(alloc, &app.metrics, doc.items, true, .unknown_raw);
    try commitOnce(app);
    app.thinking = true;
    app.turn_in_flight = true;
    try app.paintFrameForTesting();
    try wire.flush(&vt);
    const what = try std.fmt.allocPrint(alloc, "aviso tarde: {d}x{d} -> {d}x{d}", .{ COLS, ROWS, new_cols, new_rows });
    try expectNeverLost(alloc, &vt, what);

    // tmux cambia su grilla; el aviso todavía no llegó.
    try vt.resize(new_rows, new_cols);
    // Un frame del turno (el reloj de la fila de actividad cambió) con la
    // geometría vieja cae sobre la grilla nueva.
    app.thinking = false;
    try app.paintFrameForTesting();
    app.thinking = true;
    try app.paintFrameForTesting();
    try wire.flush(&vt);
    // Llega el aviso: la app ve el tamaño, mide y repinta.
    try app.applyTerminalSize(new_rows, new_cols);
    var round: usize = 0;
    while (round < 6) : (round += 1) {
        try app.paintFrameForTesting();
        try wire.flush(&vt);
        if (!app.resizeProbePendingForTesting()) break;
        const reply = try alloc.dupe(u8, vt.replies.items);
        vt.replies.clearRetainingCapacity();
        app.handleTurnInput(reply);
    }
    try app.paintFrameForTesting();
    try wire.flush(&vt);
    try expectNeverLost(alloc, &vt, what);
}

test "R2: tmux crece y un frame del turno cae sobre la grilla nueva antes del aviso: las filas que tmux bajó del historial no se borran" {
    try lateNotice(ROWS + 6, COLS);
    try lateNotice(ROWS + 6, COLS + 12);
}

test "R2: lo mismo al encoger y al angostar" {
    try lateNotice(ROWS - 4, COLS);
    try lateNotice(ROWS - 3, COLS - 14);
}
