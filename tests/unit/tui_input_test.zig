//! CONTRATO unit:tui-input — decodificación de entrada del cascarón fx
//! portado VERBATIM: vocabulario de acciones (input_action), atajos de
//! composición (shortcuts), parser de escapes (escape_parser, ejercitado vía
//! el Decoder) y el Decoder público byte→evento (terminal_action_decoder).
//! Sólo funcionalidad estándar del arnés; sin menús ni features de fx-app.
//!
//! Fuentes fx:
//!   - src/core/input/input_action.zig (tipos y union completo).
//!   - src/ui/input/shortcuts.zig (tests in-file :67-169 pineados aquí).
//!   - src/ui/input/escape_parser.zig (kitty CSI u en kittyUnicodeKeyAction
//!     :185-266, paste :625-626, descartes :342-386).
//!   - src/ui/input/terminal_action_decoder.zig (tests in-file :234-345
//!     pineados aquí).
//!
//! Superficie pública plana (PLAN_TUI §2): miniswe.tui.{input_action,
//! escape_parser, shortcuts, terminal_action_decoder}. Estado contract-first:
//! ROJO hasta la fase B.
const std = @import("std");
const miniswe = @import("miniswe");

const tui = miniswe.tui;
const input_action = tui.input_action;
const shortcuts = tui.shortcuts;
const decoder_mod = tui.terminal_action_decoder;

const Action = input_action.Action;
const ShortcutAction = input_action.ShortcutAction;
const Decoder = decoder_mod.Decoder;
const Context = input_action.TerminalDecodeContext;

fn ctx(now_ms: i64, paste_active: bool) Context {
    return .{ .now_ms = now_ms, .paste_active = paste_active, .cancel_pending = false };
}

// ---------- shortcuts: tabla exacta de bytes de control (fx shortcuts.zig:11-29) ----------

test "shortcuts.fromControlByte mapea la tabla estándar completa de fx" {
    const Case = struct { byte: u8, want: ShortcutAction };
    const cases = [_]Case{
        .{ .byte = 1, .want = .{ .move = .{ .kind = .line_start } } },
        .{ .byte = 5, .want = .{ .move = .{ .kind = .line_end } } },
        .{ .byte = 2, .want = .{ .move = .{ .kind = .character_left } } },
        .{ .byte = 6, .want = .{ .move = .{ .kind = .character_right } } },
        .{ .byte = 14, .want = .history_next },
        .{ .byte = 4, .want = .delete_forward },
        .{ .byte = 11, .want = .delete_to_line_end },
        .{ .byte = 21, .want = .delete_to_line_start },
        .{ .byte = 23, .want = .delete_whitespace_word_left },
        .{ .byte = 25, .want = .yank },
        .{ .byte = 31, .want = .undo },
        .{ .byte = 12, .want = .redraw },
        .{ .byte = 127, .want = .delete_backward },
        .{ .byte = 8, .want = .delete_backward },
        .{ .byte = '\n', .want = .insert_newline },
    };
    for (cases) |c| {
        const got = shortcuts.fromControlByte(c.byte) orelse return error.MissingShortcut;
        try std.testing.expect(std.meta.activeTag(got) == std.meta.activeTag(c.want));
        switch (c.want) {
            .move => |intent| {
                try std.testing.expectEqual(intent.kind, got.move.kind);
                try std.testing.expectEqual(intent.extend_selection, got.move.extend_selection);
            },
            else => {},
        }
    }
    // Bytes de control de app/terminal que la tabla excluye (fx:107-121).
    for ([_]u8{ 3, 15, 16, 18, 22, 24, '\r', '\t', 0x1b }) |byte| {
        try std.testing.expect(shortcuts.fromControlByte(byte) == null);
    }
    // Texto plano y NUL tampoco producen atajo.
    try std.testing.expect(shortcuts.fromControlByte('a') == null);
    try std.testing.expect(shortcuts.fromControlByte(0) == null);
}

test "shortcuts.fromFocusedEditorControlByte sólo deja pasar edición de movimiento/borrado (fx:95-105)" {
    const included_bytes = [_]u8{ 1, 5, 2, 6, 11, 21, 23 };
    for (included_bytes) |byte| {
        try std.testing.expectEqual(shortcuts.fromControlByte(byte), shortcuts.fromFocusedEditorControlByte(byte));
    }

    const excluded_bytes = [_]u8{ 3, 4, 8, 10, 12, 14, 16, 25, 31, 127 };
    for (excluded_bytes) |byte| {
        try std.testing.expectEqual(@as(?ShortcutAction, null), shortcuts.fromFocusedEditorControlByte(byte));
    }
}

test "shortcuts.fromEscapeAction traduce acciones de terminal a edición (fx:141-169)" {
    const Case = struct { in: Action, tag: std.meta.Tag(ShortcutAction), kind: ?input_action.MoveKind = null };
    const cases = [_]Case{
        .{ .in = .{ .cursor_up = {} }, .tag = .move, .kind = .visual_up },
        .{ .in = .{ .cursor_down = {} }, .tag = .move, .kind = .visual_down },
        .{ .in = .{ .cursor_left = {} }, .tag = .move, .kind = .character_left },
        .{ .in = .{ .cursor_right = {} }, .tag = .move, .kind = .character_right },
        .{ .in = .{ .word_left = {} }, .tag = .move, .kind = .word_left },
        .{ .in = .{ .word_right = {} }, .tag = .move, .kind = .word_right },
        .{ .in = .{ .home = {} }, .tag = .move, .kind = .line_start },
        .{ .in = .{ .end = {} }, .tag = .move, .kind = .line_end },
        .{ .in = .{ .page_up = {} }, .tag = .move, .kind = .page_up },
        .{ .in = .{ .page_down = {} }, .tag = .move, .kind = .page_down },
        .{ .in = .{ .delete_next = {} }, .tag = .delete_forward },
        .{ .in = .{ .delete_word_left = {} }, .tag = .delete_word_left },
        .{ .in = .{ .delete_word_right = {} }, .tag = .delete_word_right },
        .{ .in = .{ .delete_to_line_start = {} }, .tag = .delete_to_line_start },
        .{ .in = .{ .delete_to_line_end = {} }, .tag = .delete_to_line_end },
        .{ .in = .{ .insert_newline = {} }, .tag = .insert_newline },
        // Bytes re-mapeados por kitty pasan por la tabla de control (fx:163-164).
        .{ .in = .{ .remapped_byte = 2 }, .tag = .move, .kind = .character_left },
        .{ .in = .{ .remapped_byte = 6 }, .tag = .move, .kind = .character_right },
        // Los atajos ya resueltos del compositor pasan intactos (fx:61).
        .{ .in = .{ .composer_shortcut = .{ .move = .{ .kind = .word_right } } }, .tag = .move, .kind = .word_right },
    };
    for (cases) |c| {
        const got = shortcuts.fromEscapeAction(c.in) orelse return error.MissingShortcut;
        try std.testing.expect(std.meta.activeTag(got) == c.tag);
        if (c.kind) |kind| try std.testing.expectEqual(kind, got.move.kind);
    }
}

test "shortcuts.fromEscapeAction excluye acciones de app y de terminal (fx:123-138)" {
    const excluded_actions = [_]Action{
        .escape,
        .paste_start,
        .paste_end,
        .clear_line,
        .toggle_full_transcript,
        .toggle_permission_mode,
        .{ .mouse_wheel = .up },
        .{ .remapped_byte = 3 },
        .{ .remapped_byte = 15 },
        .{ .remapped_byte = 18 },
        .{ .remapped_byte = 24 },
    };
    for (excluded_actions) |action| {
        try std.testing.expectEqual(@as(?ShortcutAction, null), shortcuts.fromEscapeAction(action));
    }
}

// ---------- Decoder: byte → evento tipado ----------

test "Decoder: byte plano produce evento raw con fallback de compositor (fx:234-247)" {
    // Byte con atajo: el evento raw lleva el ShortcutAction sin consumir el
    // ruteo de producto.
    var d: Decoder = .{};
    const ing = d.feed(11, ctx(1000, false));

    try std.testing.expect(ing.event != null);
    switch (ing.event.?) {
        .raw => |raw| {
            try std.testing.expectEqual(@as(u8, 11), raw.byte);
            try std.testing.expectEqual(ShortcutAction.delete_to_line_end, raw.composer_shortcut.?);
        },
        else => return error.UnexpectedEvent,
    }
    try std.testing.expect(ing.interrupts_pending_text);
    try std.testing.expect(ing.has_routing_work());
    try std.testing.expect(!d.hasPending());

    // Byte sin atajo: raw limpio con interrupción de texto pendiente.
    var d2: Decoder = .{};
    const plain = d2.feed('h', ctx(1000, false));
    try std.testing.expect(plain.event != null);
    switch (plain.event.?) {
        .raw => |raw| try std.testing.expectEqual(@as(u8, 'h'), raw.byte),
        else => return error.UnexpectedEvent,
    }
    try std.testing.expect(plain.interrupts_pending_text);
    try std.testing.expect(plain.has_routing_work());
    try std.testing.expect(!d2.hasPending());
}

test "Decoder: con paste activo cada byte entra como paste_byte (fx:281-292)" {
    // Hasta el propio ESC se convierte en paste_byte sin tocar el decoder.
    var d: Decoder = .{};
    const ing = d.feed(0x1b, .{ .now_ms = 1, .paste_active = true, .cancel_pending = true });

    try std.testing.expectEqual(@as(u8, 0x1b), ing.event.?.paste_byte);
    try std.testing.expect(!ing.interrupts_pending_text);
    try std.testing.expect(!d.hasPending());

    // pasteByteIngress es la vía pública equivalente.
    const direct = decoder_mod.pasteByteIngress('y');
    try std.testing.expect(direct.event != null);
    switch (direct.event.?) {
        .paste_byte => |b| try std.testing.expectEqual(@as(u8, 'y'), b),
        else => return error.UnexpectedEvent,
    }
}

test "Decoder: flechas CSI decodifican a las acciones de navegación" {
    const Case = struct { seq: []const u8, want: std.meta.Tag(Action) };
    const cases = [_]Case{
        .{ .seq = "\x1b[A", .want = .cursor_up },
        .{ .seq = "\x1b[B", .want = .cursor_down },
        .{ .seq = "\x1b[C", .want = .cursor_right },
        .{ .seq = "\x1b[D", .want = .cursor_left },
        .{ .seq = "\x1b[H", .want = .home },
        .{ .seq = "\x1b[F", .want = .end },
        .{ .seq = "\x1b[3~", .want = .delete_next },
        .{ .seq = "\x1b[1~", .want = .home },
        .{ .seq = "\x1b[4~", .want = .end },
    };
    for (cases) |c| {
        var d: Decoder = .{};
        var ing: input_action.TerminalInputIngress = .{};
        for (c.seq) |byte| {
            ing = d.feed(byte, ctx(1000, false));
        }
        try std.testing.expect(!d.hasPending());
        try std.testing.expect(ing.event != null);
        switch (ing.event.?) {
            .action => |decoded| try std.testing.expect(std.meta.activeTag(decoded.action) == c.want),
            else => return error.UnexpectedEvent,
        }
    }
}

test "Decoder: flechas SS3 (ESC OA..OD) y home/end SS3 (ESC OH/OF) decodifican como navegación" {
    // fx escape_parser.zig:637-661: el stage 4 (SS3) resuelve por la misma
    // tabla plainNavigationAction que las flechas CSI.
    const Case = struct { seq: []const u8, want: std.meta.Tag(Action) };
    const cases = [_]Case{
        .{ .seq = "\x1bOA", .want = .cursor_up },
        .{ .seq = "\x1bOB", .want = .cursor_down },
        .{ .seq = "\x1bOC", .want = .cursor_right },
        .{ .seq = "\x1bOD", .want = .cursor_left },
        .{ .seq = "\x1bOH", .want = .home },
        .{ .seq = "\x1bOF", .want = .end },
    };
    for (cases) |c| {
        var d: Decoder = .{};
        var ing: input_action.TerminalInputIngress = .{};
        for (c.seq) |byte| {
            ing = d.feed(byte, ctx(1000, false));
        }
        try std.testing.expect(!d.hasPending());
        try std.testing.expect(ing.event != null);
        switch (ing.event.?) {
            .action => |decoded| try std.testing.expect(std.meta.activeTag(decoded.action) == c.want),
            else => return error.UnexpectedEvent,
        }
    }
}

test "Decoder: kitty CSI u — ctrl+c llega como CSI 99;5u y se re-mapea al byte C0 3" {
    // fx escape_parser.zig:185-266 kittyUnicodeKeyAction: keycode 'c' (99)
    // con modificador ctrl (5-1=4) cae en la rama ctrl (fx:255-258) y
    // produce remapped_byte = keycode - 96 = 3, el C0 de Ctrl+C.
    var d: Decoder = .{};
    var ing: input_action.TerminalInputIngress = .{};
    for ("\x1b[99;5u") |byte| {
        ing = d.feed(byte, ctx(1000, false));
    }
    try std.testing.expect(!d.hasPending());
    try std.testing.expect(ing.event != null);
    switch (ing.event.?) {
        .action => |decoded| {
            switch (decoded.action) {
                .remapped_byte => |byte| try std.testing.expectEqual(@as(u8, 3), byte),
                else => return error.UnexpectedAction,
            }
            // Ctrl+C no tiene atajo de compositor (el byte 3 no está en la tabla).
            try std.testing.expect(decoded.composer_shortcut == null);
        },
        else => return error.UnexpectedEvent,
    }
}

test "Decoder: kitty CSI u — la tecla Escape (CSI 27u) produce .escape" {
    // fx escape_parser.zig:188: keycode 27 sin modificadores es .escape.
    var d: Decoder = .{};
    var ing: input_action.TerminalInputIngress = .{};
    for ("\x1b[27u") |byte| {
        ing = d.feed(byte, ctx(1000, false));
    }
    try std.testing.expect(!d.hasPending());
    try std.testing.expect(ing.event != null);
    switch (ing.event.?) {
        .action => |decoded| try std.testing.expect(std.meta.activeTag(decoded.action) == .escape),
        else => return error.UnexpectedEvent,
    }
}

test "Decoder: flechas CSI con modificadores (fx escape_parser.zig:73-109)" {
    // ESC[1;5C = ctrl+derecha → salto de palabra a la derecha.
    {
        var d: Decoder = .{};
        var ing: input_action.TerminalInputIngress = .{};
        for ("\x1b[1;5C") |byte| {
            ing = d.feed(byte, ctx(1000, false));
        }
        try std.testing.expect(!d.hasPending());
        switch (ing.event.?) {
            .action => |decoded| {
                switch (decoded.action) {
                    .composer_shortcut => |shortcut| {
                        try std.testing.expectEqual(input_action.MoveKind.word_right, shortcut.move.kind);
                        try std.testing.expect(!shortcut.move.extend_selection);
                    },
                    else => return error.UnexpectedAction,
                }
                // El atajo del compositor viaja ya resuelto en el evento.
                try std.testing.expectEqual(input_action.MoveKind.word_right, decoded.composer_shortcut.?.move.kind);
            },
            else => return error.UnexpectedEvent,
        }
    }
    // ESC[1;5D = ctrl+izquierda → salto de palabra a la izquierda.
    {
        var d: Decoder = .{};
        var ing: input_action.TerminalInputIngress = .{};
        for ("\x1b[1;5D") |byte| {
            ing = d.feed(byte, ctx(1000, false));
        }
        try std.testing.expect(!d.hasPending());
        switch (ing.event.?) {
            .action => |decoded| switch (decoded.action) {
                .composer_shortcut => |shortcut| try std.testing.expectEqual(
                    input_action.MoveKind.word_left,
                    shortcut.move.kind,
                ),
                else => return error.UnexpectedAction,
            },
            else => return error.UnexpectedEvent,
        }
    }
    // ESC[1;2C = shift+derecha → movimiento de carácter extendiendo selección.
    {
        var d: Decoder = .{};
        var ing: input_action.TerminalInputIngress = .{};
        for ("\x1b[1;2C") |byte| {
            ing = d.feed(byte, ctx(1000, false));
        }
        try std.testing.expect(!d.hasPending());
        switch (ing.event.?) {
            .action => |decoded| switch (decoded.action) {
                .composer_shortcut => |shortcut| {
                    try std.testing.expectEqual(input_action.MoveKind.character_right, shortcut.move.kind);
                    try std.testing.expect(shortcut.move.extend_selection);
                },
                else => return error.UnexpectedAction,
            },
            else => return error.UnexpectedEvent,
        }
    }
}

test "Decoder: marcadores de bracketed paste (ESC[200~ / ESC[201~)" {
    // fx escape_parser.zig:625-626: el ~ con value 200/201 y 3 dígitos.
    const Case = struct { seq: []const u8, want: std.meta.Tag(Action) };
    const cases = [_]Case{
        .{ .seq = "\x1b[200~", .want = .paste_start },
        .{ .seq = "\x1b[201~", .want = .paste_end },
    };
    for (cases) |c| {
        var d: Decoder = .{};
        var ing: input_action.TerminalInputIngress = .{};
        for (c.seq) |byte| {
            ing = d.feed(byte, ctx(1000, false));
        }
        try std.testing.expect(!d.hasPending());
        try std.testing.expect(ing.event != null);
        switch (ing.event.?) {
            .action => |decoded| try std.testing.expect(std.meta.activeTag(decoded.action) == c.want),
            else => return error.UnexpectedEvent,
        }
    }
}

test "Decoder: CSI desconocido queda pendiente hasta su byte final y resuelve a ignore (fx:312-330)" {
    var d: Decoder = .{};
    const context: Context = .{ .now_ms = 1, .paste_active = false, .cancel_pending = true };

    _ = d.feed(0x1b, context);
    for ("[>0") |byte| {
        const ing = d.feed(byte, context);
        try std.testing.expect(ing.event == null);
        try std.testing.expect(d.hasPending());
    }
    const ing = d.feed('q', context);
    switch (ing.event.?) {
        .action => |decoded| {
            try std.testing.expect(std.meta.activeTag(decoded.action) == .ignore);
            // El cancel_pending del ESC inicial se preserva hasta el evento.
            try std.testing.expect(decoded.cancel_pending);
        },
        else => return error.UnexpectedEvent,
    }
    try std.testing.expect(!d.hasPending());
}

test "Decoder: escape desconocido resuelve a ignore, no a escape (fx:294-310)" {
    var d: Decoder = .{};
    _ = d.feed(0x1b, .{ .now_ms = 1, .paste_active = false, .cancel_pending = true });
    const ing = d.feed('x', .{ .now_ms = 2, .paste_active = false, .cancel_pending = false });

    switch (ing.event.?) {
        .action => |decoded| {
            try std.testing.expect(std.meta.activeTag(decoded.action) == .ignore);
            try std.testing.expect(decoded.cancel_pending);
        },
        else => return error.UnexpectedEvent,
    }
    try std.testing.expect(!d.hasPending());
}

test "Decoder: byte de control tras escape desnudo preserva el orden con replay (fx:249-265)" {
    var d: Decoder = .{};
    _ = d.feed(0x1b, .{ .now_ms = 1, .paste_active = false, .cancel_pending = true });
    const ing = d.feed(3, .{ .now_ms = 2, .paste_active = false, .cancel_pending = true });

    switch (ing.event.?) {
        .action => |decoded| {
            try std.testing.expectEqual(Action.escape, decoded.action);
            try std.testing.expect(decoded.cancel_pending);
        },
        else => return error.UnexpectedEvent,
    }
    // El byte 3 se re-juega tras rutear el escape (ESC ESC-prefix Ctrl+C).
    try std.testing.expectEqual(@as(?u8, 3), ing.replay_byte_after_routing);
}

test "Decoder: ESC suelto queda pendiente y expira como escape (fx:267-279)" {
    var d: Decoder = .{};
    const first = d.feed(0x1b, ctx(1000, false));

    // El ESC no emite evento: la secuencia queda pendiente.
    try std.testing.expect(first.event == null);
    try std.testing.expect(d.hasPending());

    // Antes del timeout no emite nada.
    const early = d.flush(1020, 50, false);
    try std.testing.expect(early.event == null);
    try std.testing.expect(d.hasPending());

    // Tras el timeout en etapa de escape desnudo se resuelve como .escape.
    const expired = d.flush(1100, 50, false);
    try std.testing.expect(expired.event != null);
    switch (expired.event.?) {
        .action => |decoded| try std.testing.expect(std.meta.activeTag(decoded.action) == .escape),
        else => return error.UnexpectedEvent,
    }
    try std.testing.expect(!d.hasPending());
}

test "Decoder: flush deja vencer un CSI incompleto en silencio (fx:332-345)" {
    var d: Decoder = .{};
    const context: Context = .{ .now_ms = 1, .paste_active = false, .cancel_pending = true };

    _ = d.feed(0x1b, context);
    _ = d.feed('[', context);
    const ing = d.flush(31, 30, false);

    // El vencimiento de una secuencia atascada a medias no produce .escape
    // ni ningún otro evento: se descarta y listo.
    try std.testing.expect(ing.event == null);
    try std.testing.expect(!d.hasPending());

    // Tras el vencimiento, un byte plano vuelve a ser texto.
    const after = d.feed('z', ctx(32, false));
    switch (after.event.?) {
        .raw => |raw| try std.testing.expectEqual(@as(u8, 'z'), raw.byte),
        else => return error.UnexpectedEvent,
    }
}

test "Decoder: flush con paste activo resetea la secuencia atascada sin emitir evento" {
    var d: Decoder = .{};
    _ = d.feed(0x1b, ctx(1, false));
    _ = d.feed('[', ctx(1, false));
    _ = d.feed('1', ctx(1, false));
    _ = d.feed(';', ctx(1, false));
    try std.testing.expect(d.hasPending());

    const ing = d.flush(1000, 50, true);

    try std.testing.expect(ing.event == null);
    try std.testing.expect(!d.hasPending());

    // Tras el reset, un byte plano vuelve a ser texto.
    const after = d.feed('z', ctx(1001, false));
    switch (after.event.?) {
        .raw => |raw| try std.testing.expectEqual(@as(u8, 'z'), raw.byte),
        else => return error.UnexpectedEvent,
    }
}

test "Decoder: reset descarta cualquier secuencia a medias" {
    var d: Decoder = .{};
    _ = d.feed(0x1b, ctx(1000, false));
    _ = d.feed('[', ctx(1000, false));
    try std.testing.expect(d.hasPending());

    d.reset();
    try std.testing.expect(!d.hasPending());
    // Tras reset, un byte plano vuelve a ser texto.
    const ing = d.feed('z', ctx(1000, false));
    try std.testing.expect(ing.event != null);
    switch (ing.event.?) {
        .raw => |raw| try std.testing.expectEqual(@as(u8, 'z'), raw.byte),
        else => return error.UnexpectedEvent,
    }
}

// ---------- referencia de módulos del arnés (colección de tests: ver reporte) ----------
// OJO (verificado empíricamente en Zig 0.17): este bloque referencia los
// módulos del arnés en la superficie plana (falla si no existen), pero NO
// colecciona sus tests in-file (fx shortcuts.zig:67-169,
// terminal_action_decoder.zig:234-345, input_action.zig:159-170) — Zig no
// cruza la frontera del módulo `miniswe` para test discovery. Para correrlos
// hace falta en fase B un paso de test propio con root en el árbol del arnés.

test {
    _ = miniswe.tui.input_action;
    _ = miniswe.tui.escape_parser;
    _ = miniswe.tui.shortcuts;
    _ = miniswe.tui.terminal_action_decoder;
}
