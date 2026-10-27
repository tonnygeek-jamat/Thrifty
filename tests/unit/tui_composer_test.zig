//! Contrato C2 (PLAN_CARCASA.md §C2): el motor de edición del composer de
//! fx — core/input/ portado verbatim (más tallados documentados en cada
//! archivo) — compone la entrada del cascarón bajo el Runtime propio.
//!
//! Este contrato pina la superficie que el arnés de Thrifty consume del
//! composer: composición básica con intents de movimiento, undo/redo, kill
//! ring, historial de borradores, el encuadre completo del bracketed paste
//! (tres pines reubicados de la fase v2 de paste_framing.zig, que vuelve a
//! ser VERBATIM puro de fx) y la inercia de los tallados del cascarón
//! (picker sin completado del arnés fx, entidades vacías, menús inertes).
//! La cobertura exhaustiva del motor llega con los tests in-file de fx
//! (cientos) coleccionados por src/miniswe/tui/harness_tests.zig.

const std = @import("std");
const tui = @import("miniswe").tui;
const composer = tui.composer;
const paste_framing = tui.paste_framing;
const testing = std.testing;

// El marcador de cierre del bracketed paste es privado en el archivo fx
// (los tests in-file lo usan sin pub); el contrato lo define localmente con
// los mismos bytes.
const paste_end_marker = "\x1b[201~";

test "Runtime compone texto con inserciones y mueve el cursor por intents" {
    const alloc = testing.allocator;
    var runtime: composer.Runtime = .{};
    defer runtime.deinit(alloc);

    try runtime.insertionState().insertSlice(alloc, "draft", .clear);
    try testing.expectEqualStrings("draft", runtime.edit_state.input.items);
    try testing.expectEqual(@as(usize, 5), runtime.edit_state.cursor);

    try testing.expect(runtime.moveInputCursor(.{ .kind = .character_left }));
    try testing.expectEqual(@as(usize, 4), runtime.edit_state.cursor);
    try testing.expect(runtime.moveInputCursor(.{ .kind = .line_start }));
    try testing.expectEqual(@as(usize, 0), runtime.edit_state.cursor);
    try testing.expect(runtime.moveInputCursor(.{ .kind = .line_end }));
    try testing.expectEqual(@as(usize, 5), runtime.edit_state.cursor);
}

test "undo y redo del composer restauran deltas de edición" {
    const alloc = testing.allocator;
    var runtime: composer.Runtime = .{};
    defer runtime.deinit(alloc);

    try runtime.insertionState().insertSlice(alloc, "draft", .clear);
    try testing.expect(try runtime.undoState().undo(alloc));
    try testing.expectEqualStrings("", runtime.edit_state.input.items);
    try testing.expect(try runtime.undoState().redo(alloc));
    try testing.expectEqualStrings("draft", runtime.edit_state.input.items);
}

test "kill ring mata hasta el inicio de línea y yank lo restaura" {
    const alloc = testing.allocator;
    var runtime: composer.Runtime = .{};
    defer runtime.deinit(alloc);

    try runtime.insertionState().insertSlice(alloc, "hola mundo", .clear);
    try testing.expect(try runtime.killRingState(null).delete(alloc, .line_start));
    try testing.expectEqualStrings("", runtime.edit_state.input.items);

    // '.inserted' cuenta imágenes yankeadas (0 en un yank de texto plano,
    // semántica fx); el texto restaurado llega al buffer del editor.
    const yanked = try runtime.killRingState(null).yank(
        alloc,
        1,
        std.math.maxInt(usize),
    );
    try testing.expectEqual(@as(usize, 0), yanked.inserted);
    try testing.expectEqualStrings("hola mundo", runtime.edit_state.input.items);
    try testing.expectEqual(@as(usize, 10), runtime.edit_state.cursor);
}

test "el historial del composer registra y expone los borradores" {
    const alloc = testing.allocator;
    var runtime: composer.Runtime = .{};
    defer runtime.deinit(alloc);

    try runtime.insertionState().insertSlice(alloc, "uno", .clear);
    try runtime.composer_history.record(alloc, 8, "uno", &.{}, &.{}, &.{}, &.{});
    try testing.expectEqual(@as(usize, 1), runtime.composer_history.count());
    try testing.expectEqualStrings("uno", runtime.composer_history.entryText(0).?);
    try testing.expect(runtime.composer_history.draftText() == null);
}

test "picker y entidades arrancan inertes: sin completado del arnés fx" {
    const alloc = testing.allocator;
    var runtime: composer.Runtime = .{};
    defer runtime.deinit(alloc);

    try testing.expect(!runtime.picker.hasPendingModelPickerSelection());
    try testing.expectEqual(@as(usize, 0), runtime.entities.pasted_blocks.items.len);

    try runtime.insertionState().insertSlice(alloc, "hola", .clear);
    try testing.expect(!runtime.picker.hasPendingModelPickerSelection());
    try testing.expectEqual(@as(usize, 0), runtime.entities.pasted_blocks.items.len);
}

test "los menús del runtime son inertes y cierran sin efecto" {
    const alloc = testing.allocator;
    var runtime: composer.Runtime = .{};
    defer runtime.deinit(alloc);

    runtime.usage_menu.close();
    runtime.usage_menu.close();
    runtime.help_menu = .{};
}

// ---------------------------------------------------------------------------
// Pines de paste framing reubicados: paste_framing.zig vuelve a ser VERBATIM
// puro de fx (los dos tests con debug_trace regresan al archivo); estos tres
// contratos de Thrifty viven aquí, junto al contrato del composer que los
// consume. Su texto procede de la fase v2 del cascarón.
// ---------------------------------------------------------------------------

test "end marker advances byte a byte: partial prefixes keep capturing, completion settles finish" {
    var state: paste_framing.State = .{};
    defer state.deinit(std.testing.allocator);
    state.begin(.composer, std.math.maxInt(usize));

    // Partial prefixes of the marker leave the capture active and the epoch
    // at .none: the incremental matcher remembers its progress across
    // delivery epochs, so a marker split across reads still closes the paste.
    for (paste_end_marker[0 .. paste_end_marker.len - 1]) |byte| {
        try state.consumeByte(std.testing.allocator, byte);
        try testing.expect(state.active());
        try testing.expectEqual(paste_framing.BoundaryState.capturing, state.boundary);
        try testing.expectEqual(paste_framing.Settlement.none, state.settleDeliveryEpoch());
    }

    // The final marker byte completes detection: the marker's printable bytes
    // are truncated from the buffer and the epoch settles .finish.
    try state.consumeByte(
        std.testing.allocator,
        paste_end_marker[paste_end_marker.len - 1],
    );
    try testing.expectEqual(paste_framing.BoundaryState.end_candidate, state.boundary);
    try testing.expectEqual(paste_framing.Settlement.finish, state.settleDeliveryEpoch());
    try testing.expectEqualStrings("", state.buffer.items);
}

test "non-printable bytes inside an active paste are filtered from the buffer" {
    var state: paste_framing.State = .{};
    defer state.deinit(std.testing.allocator);
    state.begin(.composer, std.math.maxInt(usize));

    // Only printable bytes pass the filter (plus \r \n \t for the composer);
    // NUL/SOH/BEL/DEL are dropped and a lone ESC that does not open the end
    // marker resets the matcher without closing the capture.
    for ("a\x00b\x01c\x07d\x1be\x7ff") |byte| {
        try state.consumeByte(std.testing.allocator, byte);
    }
    try testing.expectEqualStrings("abcdef", state.buffer.items);
    try testing.expectEqual(paste_framing.BoundaryState.capturing, state.boundary);
    try testing.expectEqual(paste_framing.Settlement.none, state.settleDeliveryEpoch());

    for (paste_end_marker) |byte| {
        try state.consumeByte(std.testing.allocator, byte);
    }
    try testing.expectEqualStrings("abcdef", state.buffer.items);
    try testing.expectEqual(paste_framing.Settlement.finish, state.settleDeliveryEpoch());
}

test "hosting contract: paste between markers leaves exactly the payload for the line" {
    // Con paste_active=true el decoder verbatim consume ESC[200~ como
    // Action.paste_start (nunca llega a este State) y entrega todo lo demás
    // como paste_byte, incluido el ESC del marcador de cierre; el encuadre
    // trunca el marcador y deja exactamente "hola".
    var state: paste_framing.State = .{};
    defer state.deinit(std.testing.allocator);
    state.begin(.composer, std.math.maxInt(usize));

    for ("hola" ++ paste_end_marker) |byte| {
        try state.consumeByte(std.testing.allocator, byte);
    }

    try testing.expectEqual(paste_framing.BoundaryState.end_candidate, state.boundary);
    try testing.expectEqual(paste_framing.Settlement.finish, state.settleDeliveryEpoch());
    state.beginHandling();
    try testing.expect(!state.active());
    try testing.expectEqualStrings("hola", state.buffer.items);
    state.finishHandled();
    try testing.expectEqualStrings("", state.buffer.items);
}
