//! CONTRATO unit:fix-terminal-salida — auditoría, lote terminal-salida.
//!
//! Lo que el terminal recibe al cerrar la sesión (salida normal, error de
//! arranque, señal o crash) y al arrancarla (sonda CPR y empuje al
//! scrollback), probado sobre las piezas de la librería: secuencias de
//! exit_guard, el registro de grupos vivos de procrun, la sonda de
//! startup_probe y el epílogo de session_exit. Cada test nombra su cluster.
const std = @import("std");
const builtin = @import("builtin");
const miniswe = @import("miniswe");
const tui = miniswe.tui;
const testing = std.testing;

const exit_guard = tui.exit_guard;

/// Grid del motor VT de fx alimentado con `wire` (cols x rows).
fn gridOf(alloc: std.mem.Allocator, wire: []const u8, cols: u16, rows: u16) !tui.vt.Grid {
    var grid = try tui.vt.Grid.init(alloc, cols, rows);
    try grid.feed(wire);
    return grid;
}

// ---------- autowrap-apagado-al-salir ----------

test "autowrap-apagado-al-salir: la restauración completa agrega SGR 0, ?7h y ?25h" {
    try testing.expectEqualStrings(
        tui.terminal.inline_exit_restore_sequence ++ "\x1b[0m\x1b[?7h\x1b[?25h",
        exit_guard.inline_exit_full_restore,
    );
    try testing.expect(std.mem.endsWith(u8, exit_guard.inline_exit_full_restore, "\x1b[?25h"));
    try testing.expect(std.mem.indexOf(u8, exit_guard.inline_exit_full_restore, "?7l") == null);
    try testing.expect(std.mem.indexOf(u8, exit_guard.inline_exit_full_restore, "?25l") == null);
    try testing.expect(std.mem.indexOf(u8, exit_guard.inline_exit_full_restore, "?1049") == null);
}

test "autowrap-apagado-al-salir: tras la sesión el terminal vuelve con autowrap y cursor" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    // Arranque (?7l), un cuerpo que abre y cierra el autowrap como el
    // frame inline, el cursor oculto del último frame y la salida.
    const wire = tui.terminal.interactive_mode_enable_sequence ++
        "x\x1b[?7h..\x1b[?7l\x1b[?25l" ++ exit_guard.inline_exit_full_restore;
    var grid = try gridOf(alloc, wire, 40, 10);
    defer grid.deinit();
    try testing.expect(grid.autowrap);
    try testing.expect(grid.cursor_visible);
    // Control: con la secuencia verbatim de fx sola, el autowrap seguía apagado.
    var old = try gridOf(alloc, tui.terminal.interactive_mode_enable_sequence ++
        "x\x1b[?7h..\x1b[?7l\x1b[?25l" ++ tui.terminal.inline_exit_restore_sequence, 40, 10);
    defer old.deinit();
    try testing.expect(!old.autowrap);
}

// ---------- arranque-error-sin-restaurar ----------

test "arranque-error-sin-restaurar: la restauración de un arranque fallido revierte todos los modos" {
    const seq = exit_guard.startup_abort_restore;
    for ([_][]const u8{ "\x1b[?2004l", "\x1b[<u", "\x1b[>4;0m", "\x1b[?7h", "\x1b[?25h" }) |needle| {
        try testing.expect(std.mem.indexOf(u8, seq, needle) != null);
    }
    // El «Error: …» que sigue cae al principio de su propia fila.
    try testing.expect(std.mem.endsWith(u8, seq, "\r\n"));

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var grid = try gridOf(arena.allocator(), tui.terminal.interactive_mode_enable_sequence ++ seq, 40, 10);
    defer grid.deinit();
    try testing.expect(grid.autowrap);
    try testing.expect(grid.cursor_visible);
}
