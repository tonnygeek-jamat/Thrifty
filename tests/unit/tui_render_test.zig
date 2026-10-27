//! CONTRATO unit:tui-render — primitivas de render del cascarón fx portado
//! VERBATIM: composición de filas del footer (row_text, con estilos del
//! módulo theme) y piezas puras del diff de frames (terminal_diff). Se
//! pinean sólo las funciones puras verificables sin terminal; el flush
//! completo de frame queda cubierto por la integración.
//!
//! Fuentes fx:
//!   - src/ui/footer/row_text.zig:10-124 (composición y recorte; tests
//!     in-file :188-263 pineados aquí) — el divisor usa los estilos que en
//!     fx vienen de src/ui/render.zig:17,26 (reset_style, divider_style de
//!     fx_dark, src/core/shared/theme.zig:75-86) y aquí del módulo theme.
//!   - src/ui/render_engine/terminal_diff.zig:15-123 (los 4 tipos puros:
//!     ShadowCommitState, FrameReset, TerminalMovementSegment,
//!     FrameScrollAttribution).
//!
//! Superficie pública plana (PLAN_TUI §2): miniswe.tui.{row_text,
//! terminal_diff, theme}. Estado contract-first: ROJO hasta la fase B.
const std = @import("std");
const miniswe = @import("miniswe");

const tui = miniswe.tui;
const row_text = tui.row_text;
const terminal_diff = tui.terminal_diff;
const theme = tui.theme;

// ---------- row_text: filas del footer ----------

test "composeDividerRow compone theme.divider_style + width celdas ─ + theme.reset_style" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const row = try row_text.composeDividerRow(a, 5);

    // Estructura verbatim (fx row_text.zig:12-21): estilo del divisor del
    // theme, width celdas de línea horizontal (U+2500) y cierre con el reset
    // del theme. NO se pinean bytes de color: se pinea el uso del módulo
    // theme, así el divisor sigue al tema (fx_dark) sin duplicar literales.
    var expected: std.ArrayList(u8) = .empty;
    try expected.appendSlice(a, theme.divider_style);
    var col: usize = 0;
    while (col < 5) : (col += 1) {
        try expected.appendSlice(a, "\xe2\x94\x80"); // ─ (U+2500)
    }
    try expected.appendSlice(a, theme.reset_style);
    try std.testing.expectEqualStrings(expected.items, row.items);

    // Exactamente 5 celdas de línea horizontal y cierre con reset.
    try std.testing.expectEqual(@as(usize, 5), std.mem.count(u8, row.items, "\xe2\x94\x80"));
    try std.testing.expect(std.mem.endsWith(u8, row.items, theme.reset_style));

    // El pin no es vacuo: fx_dark provee estilos reales y distintos.
    try std.testing.expect(theme.divider_style.len > 0);
    try std.testing.expect(theme.reset_style.len > 0);
    try std.testing.expect(!std.mem.eql(u8, theme.divider_style, theme.reset_style));

    // Ancho 0: sólo queda estilo + reset, sin celdas.
    var expected_empty: std.ArrayList(u8) = .empty;
    try expected_empty.appendSlice(a, theme.divider_style);
    try expected_empty.appendSlice(a, theme.reset_style);
    const empty = try row_text.composeDividerRow(a, 0);
    try std.testing.expectEqualStrings(expected_empty.items, empty.items);
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, empty.items, "\xe2\x94\x80"));
}

test "appendClipped corta al ancho visible exacto" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var out: std.ArrayList(u8) = .empty;
    try row_text.appendClipped(a, &out, "hola", 2);
    try std.testing.expectEqualStrings("ho", out.items);
}

test "appendClipped deja pasar secuencias ANSI sin contarlas al ancho" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var out: std.ArrayList(u8) = .empty;
    try row_text.appendClipped(a, &out, "\x1b[31mabc\x1b[0m", 3);
    try std.testing.expectEqualStrings("\x1b[31mabc\x1b[0m", out.items);

    // Con ancho 2 el texto visible se corta pero las secuencias sobreviven.
    var out2: std.ArrayList(u8) = .empty;
    try row_text.appendClipped(a, &out2, "\x1b[31mabc\x1b[0m", 2);
    try std.testing.expect(std.mem.startsWith(u8, out2.items, "\x1b[31mab"));
    try std.testing.expect(std.mem.indexOf(u8, out2.items, "c") == null);
}

test "appendClipped aplana saltos de línea a espacios" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var out: std.ArrayList(u8) = .empty;
    try row_text.appendClipped(a, &out, "a\nb", 5);
    try std.testing.expectEqualStrings("a b", out.items);
}

test "appendClipped nunca parte unidades de display Unicode (fx:204-223)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Mujer-tecnóloga: secuencia ZWJ, una sola unidad de display de 2 celdas.
    const emoji = "\u{1F469}\u{200D}\u{1F4BB}";

    var narrow: std.ArrayList(u8) = .empty;
    try row_text.appendClipped(a, &narrow, emoji, 1);
    try std.testing.expectEqualStrings("", narrow.items);

    var exact: std.ArrayList(u8) = .empty;
    try row_text.appendClipped(a, &exact, emoji, 2);
    try std.testing.expectEqualStrings(emoji, exact.items);

    // Selector de presentación de texto: cuenta como parte de la misma celda.
    const text_presentation = "\u{2600}\u{FE0E}";
    var text: std.ArrayList(u8) = .empty;
    try row_text.appendClipped(a, &text, text_presentation, 1);
    try std.testing.expectEqualStrings(text_presentation, text.items);
}

test "appendSingleLineEllipsized: texto corto pasa intacto" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var out: std.ArrayList(u8) = .empty;
    try row_text.appendSingleLineEllipsized(a, &out, "hola", 10);
    try std.testing.expectEqualStrings("hola", out.items);
}

test "appendSingleLineEllipsized: texto largo se recorta con elipsis final" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var out: std.ArrayList(u8) = .empty;
    try row_text.appendSingleLineEllipsized(a, &out, "abcdef", 4);
    try std.testing.expectEqualStrings("abc…", out.items);

    // Ancho 1: sólo la elipsis.
    var out1: std.ArrayList(u8) = .empty;
    try row_text.appendSingleLineEllipsized(a, &out1, "xyz", 1);
    try std.testing.expectEqualStrings("…", out1.items);

    // Los saltos de línea se normalizan a espacio antes de medir.
    var out2: std.ArrayList(u8) = .empty;
    try row_text.appendSingleLineEllipsized(a, &out2, "ab\ncdef", 4);
    try std.testing.expectEqualStrings("ab …", out2.items);
}

test "appendSingleLineMiddleEllipsized conserva inicio y fin" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var out: std.ArrayList(u8) = .empty;
    try row_text.appendSingleLineMiddleEllipsized(a, &out, "abcdefgh", 6);
    // content=5, prefix=(5+1)/2=3, suffix=2 → "abc…gh"
    try std.testing.expectEqualStrings("abc…gh", out.items);
}

test "appendAbsoluteColumn emite el CSI de columna absoluta" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var out: std.ArrayList(u8) = .empty;
    try row_text.appendAbsoluteColumn(a, &out, 13);
    try std.testing.expectEqualStrings("\x1b[13G", out.items);

    var out2: std.ArrayList(u8) = .empty;
    try row_text.appendAbsoluteColumn(a, &out2, 1);
    try std.testing.expectEqualStrings("\x1b[1G", out2.items);
}

test "constante de presupuesto de fila superior" {
    try std.testing.expectEqual(@as(usize, 512), row_text.max_top_row_len);
}

// ---------- terminal_diff: piezas puras (fx:15-123) ----------

test "FrameReset.fromPlan responde al plan de repaint y al modo RIS" {
    const F = terminal_diff.FrameReset;
    try std.testing.expectEqual(F.none, F.fromPlan(false, false));
    try std.testing.expectEqual(F.none, F.fromPlan(false, true));
    try std.testing.expectEqual(F.clear, F.fromPlan(true, false));
    try std.testing.expectEqual(F.ris, F.fromPlan(true, true));
}

test "TerminalMovementSegment.hasBytes exige rango no vacío" {
    const S = terminal_diff.TerminalMovementSegment;
    try std.testing.expect(!(S{}).hasBytes());
    try std.testing.expect(!(S{ .start = 4, .end = 4 }).hasBytes());
    try std.testing.expect((S{ .start = 4, .end = 9 }).hasBytes());
}

test "FrameScrollAttribution reparte el scroll entre movimiento y neutral" {
    var attr: terminal_diff.FrameScrollAttribution = .{};
    attr.control_prefix_scroll_rows = 1;
    attr.document_append_scroll_rows = 2;
    attr.alignment_scroll_rows = 3;
    attr.movement_gap_scroll_rows = 4;
    attr.paint_tail_scroll_rows = 5;

    try std.testing.expectEqual(@as(u16, 5), attr.movementScrollRows());
    try std.testing.expectEqual(@as(u16, 10), attr.neutralScrollRows());
    try std.testing.expectEqual(@as(u16, 15), attr.totalScrollRows());

    // Vacío: cero en las tres vistas.
    const empty: terminal_diff.FrameScrollAttribution = .{};
    try std.testing.expectEqual(@as(u16, 0), empty.movementScrollRows());
    try std.testing.expectEqual(@as(u16, 0), empty.neutralScrollRows());
    try std.testing.expectEqual(@as(u16, 0), empty.totalScrollRows());
}

test "ShadowCommitState sólo considera committed como confirmado" {
    try std.testing.expect(terminal_diff.ShadowCommitState.committed.is_committed());
    try std.testing.expect(!terminal_diff.ShadowCommitState.terminal_partial_write.is_committed());
    try std.testing.expect(!terminal_diff.ShadowCommitState.shadow_feed_failed.is_committed());
}

// ---------- referencia de módulos del arnés (colección de tests: ver reporte) ----------
// OJO (verificado empíricamente en Zig 0.17): este bloque referencia los
// módulos del arnés en la superficie plana (falla si no existen), pero NO
// colecciona los tests in-file de row_text (fx:188-263, menos el test de
// badges de imagen que depende de módulos fx fuera del plan) — Zig no cruza
// la frontera del módulo `miniswe` para test discovery. Para correrlos hace
// falta en fase B un paso de test propio con root en el árbol del arnés.

test {
    _ = miniswe.tui.row_text;
    _ = miniswe.tui.terminal_diff;
    _ = miniswe.tui.theme;
}
