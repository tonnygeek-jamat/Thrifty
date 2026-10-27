//! CONTRATO unit:tui-vt (PLAN_CARCASA C1) — el motor VT de fx (Grid) que la
//! carcasa consume: surface_frame, painter, row_text y terminal_diff pintan
//! contra un Grid que emula el terminal (feed de bytes → celdas con estilo,
//! hyperlinks OSC 8, geometría de cursor, resize).
//!
//! La fuente (tui/terminal/engine.zig) es VERBATIM de
//! fx/src/core/terminal/engine.zig con sus 88 tests in-file, que corren en el
//! paso tui-harness. Este contrato pinea la SUPERFICIE que el resto de la
//! carcasa usa — incluida la prueba de hyperlink que la talla de row_text de
//! v2 dejó fuera (fx row_text.zig:169-186, removida por §5 de PLAN_TUI).
const std = @import("std");
const miniswe = @import("miniswe");

const vt = miniswe.tui.vt;

test "Grid.feed aterriza texto plano en las celdas y cellAt lo lee" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var grid = try vt.Grid.init(arena.allocator(), 8, 2);
    defer grid.deinit();
    try grid.feed("hola");
    try std.testing.expectEqual(@as(u21, 'h'), grid.cellAt(1, 1).?.codepoint);
    try std.testing.expectEqual(@as(u21, 'a'), grid.cellAt(1, 4).?.codepoint);
    // Celdas no escritas: espacio con estilo default.
    try std.testing.expectEqual(@as(u21, ' '), grid.cellAt(1, 5).?.codepoint);
    const default_fg: vt.Color = .default;
    try std.testing.expect(default_fg.eql(grid.cellAt(1, 5).?.style.fg));
}

test "SGR fija el color de frente de las celdas escritas" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var grid = try vt.Grid.init(arena.allocator(), 8, 2);
    defer grid.deinit();
    try grid.feed("\x1b[38;5;196mX");
    const cell = grid.cellAt(1, 1).?;
    try std.testing.expectEqual(@as(u21, 'X'), cell.codepoint);
    try std.testing.expect((vt.Color{ .indexed = 196 }).eql(cell.style.fg));
}

test "OSC 8 hyperlink queda en el estilo de la celda y se resuelve por id" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var grid = try vt.Grid.init(arena.allocator(), 8, 1);
    defer grid.deinit();
    // Abre hyperlink, escribe, cierra, escribe después del cierre.
    try grid.feed("\x1b]8;;file:///tmp/a.png\x1b\\AB\x1b]8;;\x1b\\Z");
    const badge_cell = grid.cellAt(1, 1).?;
    const following_cell = grid.cellAt(1, 3).?;
    try std.testing.expectEqual(@as(u21, 'A'), badge_cell.codepoint);
    try std.testing.expect(badge_cell.style.hyperlink_id != 0);
    try std.testing.expectEqualStrings(
        "file:///tmp/a.png",
        grid.hyperlinkUrl(badge_cell.style.hyperlink_id).?,
    );
    // La celda tras el cierre de hyperlink NO hereda el id (fx row_text:183).
    try std.testing.expectEqual(@as(u32, 0), following_cell.style.hyperlink_id);
}

test "CUP mueve el cursor: la escritura sigue a la fila y columna" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var grid = try vt.Grid.init(arena.allocator(), 10, 5);
    defer grid.deinit();
    try grid.feed("\x1b[3;4HZ");
    try std.testing.expectEqual(@as(u21, 'Z'), grid.cellAt(3, 4).?.codepoint);
}

test "resize conserva el contenido top-left" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var grid = try vt.Grid.init(arena.allocator(), 10, 5);
    defer grid.deinit();
    try grid.feed("hola");
    try grid.resize(8, 4);
    try std.testing.expectEqual(@as(u21, 'h'), grid.cellAt(1, 1).?.codepoint);
    try std.testing.expectEqual(@as(u21, 'a'), grid.cellAt(1, 4).?.codepoint);
}
