//! CONTRATO unit:answer-render — cómo se ven las tablas de la respuesta del
//! asistente en la TUI.
//!
//! Lo que fija este contrato (tui/assistant/table_layout.zig):
//! - La tabla va en una caja redondeada (╭─┬─╮ │ ├─┼─┤ ╰─┴─╯) y NINGÚN
//!   renglón pasa del ancho pedido: todos miden lo mismo, así que el
//!   envoltorio de la respuesta nunca parte una fila (antes: columnas
//!   rellenas hasta su celda más larga, filas cortadas a media celda).
//! - Las columnas largas se encogen (primero la más ancha) y su texto se
//!   envuelve DENTRO de la celda, sin partir palabras que caben; no se
//!   pierde texto. `<br>` parte la celda en renglones.
//! - Los estilos en línea (negritas, código, enlaces OSC 8) se cierran al
//!   final de cada renglón y se reabren en el siguiente: nada se desborda a
//!   los bordes ni a la celda vecina.
//! - La alineación de la columna (`---:`, `:---:`) se respeta.
//! - Si ni encogiendo caben todas las columnas —o solo caben partiendo las
//!   palabras a pedazos de 6—, cada fila se muestra como una ficha de dos
//!   columnas (encabezado │ valor); si ni eso cabe, no se escribe nada y
//!   quien llama usa el renderer de fx.
//!
//! Y en la respuesta completa (answer_reflow.renderAnswerRows):
//! - Tablas y bloques de código salen ya ajustados al ancho y no pasan por
//!   el envoltorio: ningún renglón pasa de `cols`, todos llevan el gutter y
//!   una tabla dentro de una lista conserva su sangría.
//! - El código va en un marco con la etiqueta del lenguaje; las líneas
//!   largas se cortan dentro del marco.
//! - Encabezados con un color por nivel; viñetas y números con color por
//!   profundidad sin perder la sangría colgante; barra de cita con color
//!   (también en las continuaciones); con tema claro, la paleta clara.
//! - La marca ⏺ del modo detallado no desborda una respuesta que empieza
//!   con una tabla.
//! - Una fila de tabla con espacios al final no parte la tabla, y `>>` es
//!   una cita anidada.
//!
//! Y en el normalizado previo (block_spacing.normalize), que decide qué es
//! código con las mismas reglas y el mismo orden que el presentador (nota al
//! pie, código sangrado, filas con `|`, fences):
//! - nada de lo que el presentador pinta como código se reescribe (`<br>`,
//!   `>>`, blancos): ningún byte 0x1f llega a un marco ni a su etiqueta;
//! - un blanco insertado nunca cambia el bloque de la línea siguiente: un
//!   fence sangrado dentro de una lista sale como código con su lenguaje,
//!   una fila sin bordes sigue la tabla, lo sangrado de una nota es de la
//!   nota; el código sangrado conserva sus líneas en blanco;
//! - es idempotente, y `>>` al inicio de una fila con `|` queda `>>`.
//! - Las fichas no repiten un encabezado enorme en cada fila (entero en la
//!   primera, hasta 3 renglones con «…» en las demás) y una cuadrícula
//!   apretada solo cede a las fichas si estas no son mucho más altas.
//! - `<br>` se marca celda por celda (un backtick suelto no se empareja con
//!   el de la celda vecina) y un enlace con paréntesis sigue siendo enlace.
//! - Los OSC 8 se saltan enteros al colorear la prosa (tiempo lineal).
const std = @import("std");
const miniswe = @import("miniswe");
const table_layout = miniswe.tui.table_layout;
const testing = std.testing;

/// Texto visible de `bytes` sin CSI ni OSC.
fn strip(alloc: std.mem.Allocator, bytes: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < bytes.len) {
        if (bytes[i] == 0x1b and i + 1 < bytes.len and bytes[i + 1] == '[') {
            i += 2;
            while (i < bytes.len and !(bytes[i] >= 0x40 and bytes[i] <= 0x7e)) i += 1;
            i += 1;
            continue;
        }
        if (bytes[i] == 0x1b and i + 1 < bytes.len and bytes[i + 1] == ']') {
            i += 2;
            while (i < bytes.len) : (i += 1) {
                if (bytes[i] == 0x07) {
                    i += 1;
                    break;
                }
                if (bytes[i] == 0x1b and i + 1 < bytes.len and bytes[i + 1] == '\\') {
                    i += 2;
                    break;
                }
            }
            continue;
        }
        try out.append(alloc, bytes[i]);
        i += 1;
    }
    return out.items;
}

fn lines(alloc: std.mem.Allocator, text: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, text, "\n"), '\n');
    while (it.next()) |line| try out.append(alloc, line);
    return out.items;
}

/// Dibuja la tabla markdown `md` a `width` y devuelve (layout, bytes).
fn draw(alloc: std.mem.Allocator, md: []const u8, width: usize) !struct { layout: ?table_layout.Layout, bytes: []const u8 } {
    var table = try table_layout.parseMarkdown(alloc, md);
    defer table.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    const layout = try table_layout.render(alloc, table, width, .{}, &out);
    return .{ .layout = layout, .bytes = out.items };
}

/// Todos los renglones miden exactamente lo mismo y no pasan de `width`.
fn expectBoxed(alloc: std.mem.Allocator, bytes: []const u8, width: usize) !void {
    const visible = try lines(alloc, try strip(alloc, bytes));
    try testing.expect(visible.len >= 3);
    const first = miniswe.tui.display_width.visibleWidth(visible[0]);
    for (visible) |line| {
        const w = miniswe.tui.display_width.visibleWidth(line);
        if (w != first or w > width) {
            std.debug.print("\nrenglón de {d} (primero {d}, máx {d}): «{s}»\n", .{ w, first, width, line });
            return error.TestUnexpectedResult;
        }
    }
    try testing.expect(std.mem.startsWith(u8, visible[0], "╭"));
    try testing.expect(std.mem.endsWith(u8, visible[0], "╮"));
    try testing.expect(std.mem.startsWith(u8, visible[visible.len - 1], "╰"));
    try testing.expect(std.mem.endsWith(u8, visible[visible.len - 1], "╯"));
}

/// Palabras visibles dentro de la caja, en orden (sin bordes).
fn words(alloc: std.mem.Allocator, bytes: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    const visible = try strip(alloc, bytes);
    var it = std.mem.tokenizeAny(u8, visible, " \n│╭╮╰╯├┤┬┴┼─");
    while (it.next()) |w| try out.append(alloc, w);
    return out.items;
}

const simple =
    \\| Tarea | fx | Thrifty |
    \\|---|---|---|
    \\| tres | 34.3 s | 29.4 s |
    \\| seis | 40.9 s | 28.2 s |
;

const wide =
    \\| Archivo | Función | Qué hace | Riesgo |
    \\|---|---|---|---|
    \\| src/miniswe/httpclient.zig | pooledPost | Reusa la conexión ociosa del pool si sigue viva, es del mismo origen y no pasó el TTL de 30 segundos | medio |
    \\| src/miniswe/tui/app.zig | runQueryThread | Corre el query del modelo en su propio hilo y despierta al loop con un futex cuando termina | bajo |
;

test "una tabla que cabe se dibuja en una caja con sus anchos naturales" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const r = try draw(alloc, simple, 80);
    try testing.expectEqual(table_layout.Layout.grid, (r.layout orelse return error.TestExpectedLayout));
    try expectBoxed(alloc, r.bytes, 80);
    const visible = try lines(alloc, try strip(alloc, r.bytes));
    // caja, encabezado, separador, 2 filas, cierre
    try testing.expectEqual(@as(usize, 6), visible.len);
    try testing.expectEqualStrings("╭───────┬────────┬─────────╮", visible[0]);
    try testing.expectEqualStrings("│ Tarea │ fx     │ Thrifty │", visible[1]);
    try testing.expectEqualStrings("├───────┼────────┼─────────┤", visible[2]);
    try testing.expectEqualStrings("│ tres  │ 34.3 s │ 29.4 s  │", visible[3]);
    try testing.expectEqualStrings("╰───────┴────────┴─────────╯", visible[5]);
}

test "una tabla más ancha que la terminal se encoge sin pasar del ancho ni perder texto" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var table = try table_layout.parseMarkdown(alloc, wide);
    defer table.deinit(alloc);
    var expected: std.ArrayList([]const u8) = .empty;
    for (table.rows) |row| for (row.cells) |cell| {
        var it = std.mem.tokenizeScalar(u8, cell, ' ');
        while (it.next()) |w| try expected.append(alloc, w);
    };
    var expected_chars: usize = 0;
    for (expected.items) |w| expected_chars += try std.unicode.utf8CountCodepoints(w);
    for ([_]usize{ 98, 80, 60, 48 }) |width| {
        const r = try draw(alloc, wide, width);
        try testing.expectEqual(table_layout.Layout.grid, (r.layout orelse return error.TestExpectedLayout));
        try expectBoxed(alloc, r.bytes, width);
        const got = try words(alloc, r.bytes);
        // Ningún carácter se pierde, a ningún ancho.
        var got_chars: usize = 0;
        for (got) |w| got_chars += try std.unicode.utf8CountCodepoints(w);
        try testing.expectEqual(expected_chars, got_chars);
        // Mientras cada columna quepa con su palabra más larga (aquí, desde
        // 80), ninguna palabra se parte: mismas palabras, como multiconjunto
        // (el orden cambia porque las celdas se leen renglón a renglón).
        if (width < 80) continue;
        try testing.expectEqual(expected.items.len, got.len);
        for (expected.items) |w| {
            var want: usize = 0;
            var have: usize = 0;
            for (expected.items) |x| if (std.mem.eql(u8, x, w)) {
                want += 1;
            };
            for (got) |x| if (std.mem.eql(u8, x, w)) {
                have += 1;
            };
            try testing.expectEqual(want, have);
        }
    }
}

test "el texto se envuelve dentro de la celda por palabras y la más ancha cede primero" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const r = try draw(alloc, wide, 80);
    const visible = try lines(alloc, try strip(alloc, r.bytes));
    // Columnas cortas intactas: «medio», «bajo», «pooledPost» y
    // «runQueryThread» siguen en un renglón cada una.
    var saw_pooled = false;
    for (visible) |line| {
        if (std.mem.indexOf(u8, line, "pooledPost") != null) saw_pooled = true;
        // Sin palabras partidas: «conexión» y «despierta» aparecen enteras.
        try testing.expect(std.mem.indexOf(u8, line, "conexi │") == null);
    }
    try testing.expect(saw_pooled);
    const all = try strip(alloc, r.bytes);
    try testing.expect(std.mem.indexOf(u8, all, "conexión") != null);
    try testing.expect(std.mem.indexOf(u8, all, "despierta") != null);
    try testing.expect(std.mem.indexOf(u8, all, "runQueryThread") != null);
    // Con filas de varios renglones, un separador entre filas.
    var separators: usize = 0;
    for (visible) |line| if (std.mem.startsWith(u8, line, "├")) {
        separators += 1;
    };
    try testing.expectEqual(@as(usize, 2), separators);
}

test "<br> parte la celda en renglones" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const r = try draw(alloc,
        \\| Opción | Descripción |
        \\|---|---|
        \\| --yolo | Ejecuta todo.<br>Úsalo con cuidado.<BR/>Fin |
    , 80);
    try expectBoxed(alloc, r.bytes, 80);
    const all = try strip(alloc, r.bytes);
    try testing.expect(std.mem.indexOf(u8, all, "<br>") == null);
    try testing.expect(std.mem.indexOf(u8, all, "<BR/>") == null);
    try testing.expect(std.mem.indexOf(u8, all, "│ --yolo │ Ejecuta todo.      │") != null);
    try testing.expect(std.mem.indexOf(u8, all, "│        │ Úsalo con cuidado. │") != null);
    try testing.expect(std.mem.indexOf(u8, all, "│        │ Fin                │") != null);
}

test "la alineación de la columna se respeta en encabezado y filas" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const r = try draw(alloc,
        \\| Modelo | ms | Costo |
        \\|:--|--:|:-:|
        \\| glm | 820 | $0.10 |
        \\| deepseek | 41 | $7 |
    , 80);
    const all = try strip(alloc, r.bytes);
    try testing.expect(std.mem.indexOf(u8, all, "│ Modelo   │  ms │ Costo │") != null);
    try testing.expect(std.mem.indexOf(u8, all, "│ glm      │ 820 │ $0.10 │") != null);
    try testing.expect(std.mem.indexOf(u8, all, "│ deepseek │  41 │  $7   │") != null);
}

test "los estilos en línea se cierran en cada renglón y se reabren en el siguiente" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const r = try draw(alloc,
        \\| Clave | Valor |
        \\|---|---|
        \\| a | **uno dos tres cuatro cinco seis siete ocho nueve diez once doce** |
    , 30);
    try expectBoxed(alloc, r.bytes, 30);
    const raw = try lines(alloc, r.bytes);
    var bold_rows: usize = 0;
    for (raw) |line| {
        const visible = try strip(alloc, line);
        if (std.mem.indexOf(u8, visible, "uno") == null and std.mem.indexOf(u8, visible, "doce") == null and
            std.mem.indexOf(u8, visible, "seis") == null) continue;
        // Cada renglón con texto en negrita abre la negrita antes del texto
        // y la cierra antes del borde derecho.
        const open = std.mem.indexOf(u8, line, "\x1b[1m") orelse return error.TestUnexpectedResult;
        const last_border = std.mem.lastIndexOf(u8, line, "│").?;
        try testing.expect(open < last_border);
        try testing.expect(std.mem.lastIndexOf(u8, line[0..last_border], "\x1b[0m") != null);
        bold_rows += 1;
    }
    try testing.expect(bold_rows >= 3);
}

test "un enlace que se envuelve se cierra y se reabre por renglón" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const r = try draw(alloc,
        \\| Ref | Enlace |
        \\|---|---|
        \\| zig | [la documentación oficial completa de zig](https://ziglang.org/documentation/master/) |
    , 34);
    try expectBoxed(alloc, r.bytes, 34);
    for (try lines(alloc, r.bytes)) |line| {
        const opens = std.mem.count(u8, line, "\x1b]8;id=");
        const closes = std.mem.count(u8, line, "\x1b]8;;\x1b\\");
        try testing.expectEqual(opens, closes);
    }
    try testing.expect(std.mem.count(u8, r.bytes, "\x1b]8;id=") >= 2);
}

test "demasiadas columnas para el ancho: cada fila es una ficha encabezado │ valor" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const md =
        \\| ID | Nombre | Tipo | Estado | Prioridad | Dueño | Creado | Actualizado | Etiquetas |
        \\|----|--------|------|--------|-----------|-------|--------|-------------|-----------|
        \\| 1 | Pool keep-alive | feat | done | alta | tonny | 2026-10-30 | 2026-10-31 | http, perf |
        \\| 2 | Tablas boxed | feat | wip | alta | tonny | 2026-10-31 | 2026-10-31 | tui, render |
    ;
    // A 100 columnas cabe como cuadrícula…
    try testing.expectEqual(table_layout.Layout.grid, ((try draw(alloc, md, 100)).layout orelse return error.TestExpectedLayout));
    // …a 44 ya no: fichas.
    const r = try draw(alloc, md, 44);
    try testing.expectEqual(table_layout.Layout.records, (r.layout orelse return error.TestExpectedLayout));
    try expectBoxed(alloc, r.bytes, 44);
    const all = try strip(alloc, r.bytes);
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, all, "│ Prioridad   │ alta"));
    try testing.expect(std.mem.indexOf(u8, all, "│ Nombre      │ Pool keep-alive") != null);
    try testing.expect(std.mem.indexOf(u8, all, "│ Etiquetas   │ tui, render") != null);
    // Un separador entre las dos fichas.
    var separators: usize = 0;
    for (try lines(alloc, all)) |line| if (std.mem.startsWith(u8, line, "├")) {
        separators += 1;
    };
    try testing.expectEqual(@as(usize, 1), separators);
}

test "si ni en fichas cabe, no escribe nada" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const r = try draw(alloc, wide, 14);
    try testing.expect(r.layout == null);
    try testing.expectEqual(@as(usize, 0), r.bytes.len);
}

test "anchos dobles (CJK, emoji) mantienen la cuadrícula" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const r = try draw(alloc,
        \\| Estado | Descripción |
        \\|---|---|
        \\| ✅ Listo | Implementación terminada |
        \\| 中文 | 宽字符测试 宽字符测试 宽字符测试 宽字符测试 |
    , 32);
    try expectBoxed(alloc, r.bytes, 32);
}

test "bordes y encabezado llevan el estilo pedido y cierran con reset" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var table = try table_layout.parseMarkdown(alloc, simple);
    defer table.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    _ = try table_layout.render(alloc, table, 80, .{ .border = "\x1b[38;5;99m", .header = "\x1b[1;38;5;81m" }, &out);
    const raw = try lines(alloc, out.items);
    try testing.expect(std.mem.startsWith(u8, raw[0], "\x1b[38;5;99m╭"));
    try testing.expect(std.mem.indexOf(u8, raw[1], "\x1b[1;38;5;81mTarea") != null);
    for (raw) |line| try testing.expect(std.mem.endsWith(u8, line, "\x1b[0m"));
}

// ---------------------------------------------------------------------------
// Respuesta completa: answer_reflow.renderAnswerRows
// ---------------------------------------------------------------------------

const answer_reflow = miniswe.tui.answer_reflow;
const palette = miniswe.tui.answer_palette;
const display_width = miniswe.tui.display_width;

/// Con el tema de Thrifty activo (el que activa la app), y de vuelta al de
/// fx al terminar.
fn useThriftyTheme(light: bool) void {
    miniswe.tui.render.applyTheme(miniswe.tui.thrifty_theme.builtin(light), null);
}

fn restoreFxTheme() void {
    miniswe.tui.render.initTheme(false, null);
}

/// El color de texto (`ESC[38;…m`) de una apertura de la paleta: el
/// envoltorio reabre negrita, subrayado y color en su propio orden, así que
/// la apertura completa no siempre aparece tal cual.
fn fgOf(open: []const u8) []const u8 {
    const at = std.mem.indexOf(u8, open, "\x1b[38;") orelse return open;
    return open[at..];
}

/// Renglones de la respuesta, crudos (con escapes).
fn answer(alloc: std.mem.Allocator, md: []const u8, cols: u16, detailed: bool) ![]const []const u8 {
    const rows = try answer_reflow.renderAnswerRows(alloc, md, cols, detailed);
    return lines(alloc, rows);
}

/// Cada renglón visible cabe en `cols` y, si tiene algo, empieza con el
/// gutter de 2; ninguno es solo espacios.
fn expectFitsWithGutter(alloc: std.mem.Allocator, rows: []const []const u8, cols: u16) !void {
    for (rows) |row| {
        const visible = try strip(alloc, row);
        if (visible.len == 0) continue;
        const w = display_width.visibleWidth(visible);
        if (w > cols or !std.mem.startsWith(u8, visible, "  ") or std.mem.trim(u8, visible, " ").len == 0) {
            std.debug.print("\nrenglón inválido ({d} > {d}?): «{s}»\n", .{ w, cols, visible });
            return error.TestUnexpectedResult;
        }
    }
}

const mixed_answer =
    \\## Resultados
    \\
    \\| Archivo | Función | Qué hace | Riesgo |
    \\|---|---|---|---|
    \\| src/miniswe/httpclient.zig | pooledPost | Reusa la conexión ociosa del pool si sigue viva, es del mismo origen y no pasó el TTL de 30 segundos | medio |
    \\| src/miniswe/tui/app.zig | runQueryThread | Corre el query del modelo en su propio hilo y despierta al loop con un futex cuando termina | bajo |
    \\
    \\Listo.
;

test "una respuesta con tabla nunca pasa del ancho ni parte filas" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    useThriftyTheme(false);
    defer restoreFxTheme();
    for ([_]u16{ 120, 100, 72, 50, 36 }) |cols| {
        const rows = try answer(alloc, mixed_answer, cols, false);
        try expectFitsWithGutter(alloc, rows, cols);
        // La caja está entera: una sola apertura y un solo cierre, y todos
        // sus renglones miden lo mismo.
        var box_width: ?usize = null;
        var opens: usize = 0;
        var closes: usize = 0;
        for (rows) |row| {
            const visible = try strip(alloc, row);
            const body = std.mem.trimStart(u8, visible, " ");
            if (body.len == 0) continue;
            const is_box = std.mem.startsWith(u8, body, "╭") or std.mem.startsWith(u8, body, "│") or
                std.mem.startsWith(u8, body, "├") or std.mem.startsWith(u8, body, "╰");
            if (!is_box) continue;
            if (std.mem.startsWith(u8, body, "╭")) opens += 1;
            if (std.mem.startsWith(u8, body, "╰")) closes += 1;
            const w = display_width.visibleWidth(visible);
            if (box_width) |bw| try testing.expectEqual(bw, w) else box_width = w;
        }
        try testing.expectEqual(@as(usize, 1), opens);
        try testing.expectEqual(@as(usize, 1), closes);
        const all = try strip(alloc, try answer_reflow.renderAnswerRows(alloc, mixed_answer, cols, false));
        try testing.expect(std.mem.indexOf(u8, all, "Listo.") != null);
        try testing.expect(std.mem.indexOf(u8, all, "|---|") == null);
    }
}

test "una tabla dentro de una lista conserva la sangría de la lista" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    useThriftyTheme(false);
    defer restoreFxTheme();
    const rows = try answer(alloc,
        \\- Primero mira esta tabla:
        \\
        \\  | a | b |
        \\  |---|---|
        \\  | 1 | 2 |
        \\
        \\- Y luego esto.
    , 80, false);
    try expectFitsWithGutter(alloc, rows, 80);
    var saw_box = false;
    for (rows) |row| {
        const visible = try strip(alloc, row);
        if (std.mem.indexOf(u8, visible, "╭") != null) {
            try testing.expect(std.mem.startsWith(u8, visible, "    ╭"));
            saw_box = true;
        }
        if (std.mem.indexOf(u8, visible, "│ 1 │") != null) try testing.expect(std.mem.startsWith(u8, visible, "    │ 1 │ 2 │"));
    }
    try testing.expect(saw_box);
}

test "cada nivel de encabezado tiene su color y la negrita de un párrafo no lo toma" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    useThriftyTheme(false);
    defer restoreFxTheme();
    const rows = try answer(alloc, "# Uno\n\n## Dos\n\n### Tres\n\n#### Cuatro\n\n**negrita suelta**\n", 80, false);
    const dark = palette.dark;
    var found = [_]bool{ false, false, false, false };
    for (rows) |row| {
        const visible = try strip(alloc, row);
        for ([_][]const u8{ "Uno", "Dos", "Tres", "Cuatro" }, 0..) |word, level| {
            if (std.mem.eql(u8, std.mem.trim(u8, visible, " "), word)) {
                try testing.expect(std.mem.indexOf(u8, row, fgOf(dark.heading[level])) != null);
                try testing.expect(std.mem.indexOf(u8, row, "\x1b[1m") != null);
                found[level] = true;
            }
        }
        if (std.mem.indexOf(u8, visible, "negrita suelta") != null) {
            for (dark.heading) |open| try testing.expect(std.mem.indexOf(u8, row, fgOf(open)) == null);
            try testing.expect(std.mem.indexOf(u8, row, "\x1b[1m") != null);
        }
    }
    for (found) |f| try testing.expect(f);
    // Cuatro colores distintos.
    for (dark.heading[0..4], 0..) |a, i| for (dark.heading[0..4], 0..) |b, j| {
        if (i != j) try testing.expect(!std.mem.eql(u8, a, b));
    };
}

test "un código en línea dentro de un encabezado no le quita el color al resto" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    useThriftyTheme(false);
    defer restoreFxTheme();
    const rows = try answer(alloc, "## Archivo `app.zig` revisado\n", 80, false);
    const row = for (rows) |r| {
        if (std.mem.indexOf(u8, r, "revisado") != null) break r;
    } else return error.TestUnexpectedResult;
    // Después del cierre del código (39m) se reabre el color del H2 antes
    // de « revisado».
    const after_code = std.mem.indexOf(u8, row, "app.zig").?;
    const tail = row[after_code..];
    const reopen = std.mem.indexOf(u8, tail, palette.dark.heading[1]) orelse return error.TestUnexpectedResult;
    try testing.expect(reopen < std.mem.indexOf(u8, tail, " revisado").?);
}

test "viñetas y números llevan color por profundidad sin perder la sangría colgante" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    useThriftyTheme(false);
    defer restoreFxTheme();
    const rows = try answer(alloc,
        \\- primer punto con un texto bastante largo que obliga a envolver la línea
        \\  - anidado
        \\
        \\1. paso uno
    , 40, false);
    try expectFitsWithGutter(alloc, rows, 40);
    const dark = palette.dark;
    try testing.expect(std.mem.startsWith(u8, rows[0], "  " ++ "\x1b[38;5;81m" ++ "•"));
    try testing.expect(std.mem.indexOf(u8, rows[0], dark.marker[0]) != null);
    // La continuación del primer punto queda bajo el texto, no bajo la viñeta.
    const second = try strip(alloc, rows[1]);
    try testing.expect(std.mem.startsWith(u8, second, "    "));
    try testing.expect(second[4] != ' ');
    var nested = false;
    var ordered = false;
    for (rows) |row| {
        if (std.mem.indexOf(u8, row, "anidado") != null) {
            try testing.expect(std.mem.indexOf(u8, row, dark.marker[1]) != null);
            nested = true;
        }
        if (std.mem.indexOf(u8, row, "paso uno") != null) {
            try testing.expect(std.mem.indexOf(u8, row, dark.marker[0] ++ "1.") != null);
            ordered = true;
        }
        // Ningún marcador queda con los bytes atenuados de fx.
        try testing.expect(std.mem.indexOf(u8, row, "\x1b[2m• \x1b[22m") == null);
    }
    try testing.expect(nested and ordered);
}

test "las citas llevan su barra de color también en las continuaciones" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    useThriftyTheme(false);
    defer restoreFxTheme();
    const rows = try answer(alloc, "> una cita bastante larga que tiene que envolver en varias líneas de la terminal\n", 36, false);
    try expectFitsWithGutter(alloc, rows, 36);
    var quoted: usize = 0;
    for (rows) |row| {
        if ((try strip(alloc, row)).len == 0) continue;
        try testing.expect(std.mem.indexOf(u8, row, palette.dark.quote_bar ++ "│") != null);
        try testing.expect(std.mem.indexOf(u8, row, "\x1b[2m│ \x1b[22m") == null);
        quoted += 1;
    }
    try testing.expect(quoted >= 2);
}

test "`>>` es una cita anidada" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const all = try strip(alloc, try answer_reflow.renderAnswerRows(alloc, "> uno\n>> dos\n", 80, false));
    try testing.expect(std.mem.indexOf(u8, all, ">>") == null);
    try testing.expect(std.mem.indexOf(u8, all, "│ │ dos") != null);
}

test "el bloque de código va en un marco con su etiqueta y no pasa del ancho" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    useThriftyTheme(false);
    defer restoreFxTheme();
    const rows = try answer(alloc, "```zig\nconst x = 42; // una línea de código bastante larga para obligar a cortar el renglón\n\treturn x;\n```\n", 50, false);
    try expectFitsWithGutter(alloc, rows, 50);
    var visible: std.ArrayList([]const u8) = .empty;
    for (rows) |row| {
        const v = try strip(alloc, row);
        if (v.len > 0) try visible.append(alloc, v);
    }
    try testing.expect(std.mem.startsWith(u8, visible.items[0], "  ╭─ zig ─"));
    try testing.expect(std.mem.startsWith(u8, visible.items[visible.items.len - 1], "  ╰─"));
    // La línea larga se cortó dentro del marco: más de un renglón «│ ».
    var body: usize = 0;
    for (visible.items[1 .. visible.items.len - 1]) |v| {
        try testing.expect(std.mem.startsWith(u8, v, "  │ "));
        body += 1;
    }
    try testing.expect(body >= 3);
    // El tab se expandió (fuera del envoltorio el terminal lo movería).
    for (rows) |row| try testing.expect(std.mem.indexOfScalar(u8, row, '\t') == null);
    // Resaltado con la paleta de sintaxis del tema de Thrifty.
    const all = try answer_reflow.renderAnswerRows(alloc, "```zig\nconst x = 42;\n```\n", 50, false);
    try testing.expect(std.mem.indexOf(u8, all, miniswe.tui.thrifty_theme.thrifty_dark.syntax.keyword_style ++ "const") != null);
    try testing.expect(std.mem.indexOf(u8, all, palette.dark.code_label ++ "zig") != null);
}

test "la marca ⏺ del modo detallado abre la respuesta sin desbordar, aunque empiece con tabla o código" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    useThriftyTheme(false);
    defer restoreFxTheme();
    // Empieza con tabla o con código: la marca va en el gutter de la caja o
    // del marco (sus 2 columnas), sin cambiar el ancho.
    for ([_][]const u8{ "| a | b |\n|---|---|\n| 1 | 2 |\n\nfin\n", "```zig\nconst x = 1;\n```\n\nfin\n" }) |md| {
        const rows = try answer(alloc, md, 40, true);
        const first = try strip(alloc, rows[0]);
        try testing.expect(std.mem.startsWith(u8, first, "⏺ ╭"));
        try testing.expectEqual(@as(usize, 1), std.mem.count(u8, try strip(alloc, try answer_reflow.renderAnswerRows(alloc, md, 40, true)), "⏺"));
        for (rows) |row| try testing.expect(display_width.visibleWidth(try strip(alloc, row)) <= 40);
    }
    // Con prosa al principio la marca sigue igual que antes…
    const plain = try answer(alloc, "hola\n", 40, true);
    try testing.expect(std.mem.indexOf(u8, try strip(alloc, plain[0]), "  ⏺ hola") != null);
    // …salvo que el primer renglón ya llene el ancho: entonces va en el
    // gutter y el renglón no pasa de `cols`.
    const full = try answer(alloc, "aaaaaaaaaaaaaaaaaa bbb\n", 20, true);
    try testing.expect(std.mem.startsWith(u8, try strip(alloc, full[0]), "⏺ aaaaaaaaaaaaaaaaaa"));
    for (full) |row| try testing.expect(display_width.visibleWidth(try strip(alloc, row)) <= 20);
}

test "con tema claro la respuesta usa la paleta clara" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    useThriftyTheme(true);
    defer restoreFxTheme();
    const all = try answer_reflow.renderAnswerRows(alloc, "# Título\n\n| a | b |\n|---|---|\n| 1 | 2 |\n\n- punto con `código`\n", 60, false);
    const light = palette.light;
    try testing.expect(std.mem.indexOf(u8, all, comptime fgOf(light.heading[0]) ++ "Título") != null);
    try testing.expect(std.mem.indexOf(u8, all, light.table.border ++ "╭") != null);
    try testing.expect(std.mem.indexOf(u8, all, light.marker[0] ++ "•") != null);
    try testing.expect(std.mem.indexOf(u8, all, miniswe.tui.thrifty_theme.thrifty_light.inline_code_open ++ "código") != null);
    try testing.expect(std.mem.indexOf(u8, all, palette.dark.table.border ++ "╭") == null);
}

test "una fila de tabla con espacios al final no parte la tabla" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const all = try strip(alloc, try answer_reflow.renderAnswerRows(alloc, "| t | u |  \n|---|---|  \n| 5 | 6 |  \n", 60, false));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, all, "╭"));
    try testing.expect(std.mem.indexOf(u8, all, "|---|") == null);
    try testing.expect(std.mem.indexOf(u8, all, "│ 5 │ 6 │") != null);
}

test "la prosa simple sale igual que con el renderer de fx" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    useThriftyTheme(false);
    defer restoreFxTheme();
    const rows = try answer_reflow.renderAnswerRows(alloc, "Primer párrafo con **negrita** y *cursiva*.\n\nSegundo párrafo.\n", 80, false);
    try testing.expectEqualStrings("  Primer párrafo con \x1b[1mnegrita\x1b[22m y \x1b[3mcursiva\x1b[23m.\n\n  Segundo párrafo.\n", rows);
}

// ---------------------------------------------------------------------------
// Hallazgos de la revisión adversarial (2026-10-31)
// ---------------------------------------------------------------------------

// Bytes de un renglón largo con estilos: lineales en la entrada (antes cada
// renglón envuelto reabría TODA la historia de SGR: 57 KB → 77 MB).
test "una línea larga con estilos se envuelve sin crecer cuadrático (código y celdas)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    useThriftyTheme(false);
    defer restoreFxTheme();
    var json: std.ArrayList(u8) = .empty;
    try json.appendSlice(alloc, "```json\n[");
    for (0..400) |i| {
        if (i > 0) try json.append(alloc, ',');
        try json.print(alloc, "{{\"id\":{d},\"ok\":true,\"name\":\"n{d}\"}}", .{ i, i });
    }
    try json.appendSlice(alloc, "]\n```\n");
    const code = try answer_reflow.renderAnswerRows(alloc, json.items, 80, false);
    try testing.expect(code.len < json.items.len * 12);
    for (try lines(alloc, code)) |row| try testing.expect(row.len < 4096);

    var cell: std.ArrayList(u8) = .empty;
    try cell.appendSlice(alloc, "| Módulo | Archivos tocados |\n|---|---|\n| tui | ");
    for (0..300) |i| try cell.print(alloc, "`f{d}.zig`, ", .{i});
    try cell.appendSlice(alloc, "fin |\n");
    const table = try answer_reflow.renderAnswerRows(alloc, cell.items, 100, false);
    try testing.expect(table.len < cell.items.len * 12);
}

test "el código sangrado y los fences dentro de citas no se tocan (>>> queda igual)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const repl = try strip(alloc, try answer_reflow.renderAnswerRows(alloc, "En el intérprete:\n\n    >>> print(1)\n    1\n", 60, false));
    try testing.expect(std.mem.indexOf(u8, repl, ">>> print(1)") != null);
    const merge = try strip(alloc, try answer_reflow.renderAnswerRows(alloc, "Conflicto:\n\n    <<<<<<< HEAD\n    a\n    >>>>>>> feature\n", 60, false));
    try testing.expect(std.mem.indexOf(u8, merge, ">>>>>>> feature") != null);
    const quoted = try strip(alloc, try answer_reflow.renderAnswerRows(alloc, "> ```python\n> >>> x = 1\n> ```\n", 60, false));
    try testing.expect(std.mem.indexOf(u8, quoted, ">>> x = 1") != null);
    const tabbed = try strip(alloc, try answer_reflow.renderAnswerRows(alloc, "Código:\n\n\t>> con tab\n", 60, false));
    try testing.expect(std.mem.indexOf(u8, tabbed, ">> con tab") != null);
}

test "normalize sigue siendo idempotente con citas anidadas y tablas" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    for ([_][]const u8{ ">>  >> x\n", ">>\t>> x\n", "> >> x\n", ">>> a\n>> b\n", "| a | b |  \n|---|---|\n| 1<br>2 | `<br>` |\n" }) |md| {
        const once = try miniswe.tui.block_spacing.normalize(alloc, md);
        const twice = try miniswe.tui.block_spacing.normalize(alloc, once);
        try testing.expectEqualStrings(once, twice);
    }
    // `>>  >> x` son cuatro niveles.
    const deep = try strip(alloc, try answer_reflow.renderAnswerRows(alloc, ">>  >> x\n", 60, false));
    try testing.expect(std.mem.indexOf(u8, deep, "│ │ │ │ x") != null);
}

test "el marco de código nunca pasa del ancho: etiqueta larga o terminal angosta" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    useThriftyTheme(false);
    defer restoreFxTheme();
    const labels = [_][]const u8{ "zig", "python", "typescript:src/components/dashboard/widgets/RevenueChartWidget.tsx", "中文标签很长很长很长很长" };
    for (labels) |label| {
        const md = try std.fmt.allocPrint(alloc, "```{s}\nconst x = 1; // comentario de prueba\nprint('hola mundo desde un bloque')\n```\n", .{label});
        var cols: u16 = 6;
        while (cols <= 120) : (cols += 1) {
            for (try answer(alloc, md, cols, false)) |row| {
                const w = display_width.visibleWidth(try strip(alloc, row));
                if (w > cols) {
                    std.debug.print("\n{s} @ {d}: renglón de {d}: «{s}»\n", .{ label, cols, w, try strip(alloc, row) });
                    return error.TestUnexpectedResult;
                }
            }
        }
    }
    // Etiqueta recortada con «…».
    const cut = try strip(alloc, try answer_reflow.renderAnswerRows(alloc, "```typescript:src/components/dashboard/widgets/RevenueChartWidget.tsx\nx\n```\n", 40, false));
    try testing.expect(std.mem.indexOf(u8, cut, "…") != null);
}

test "la profundidad del color de lista sigue el anidamiento, no los espacios" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    useThriftyTheme(false);
    defer restoreFxTheme();
    const dark = palette.dark;
    const nested = try answer(alloc, "- a\n    - b\n        - c\n", 60, false);
    try testing.expect(std.mem.indexOf(u8, nested[0], dark.marker[0] ++ "•") != null);
    try testing.expect(std.mem.indexOf(u8, nested[1], dark.marker[1] ++ "•") != null);
    try testing.expect(std.mem.indexOf(u8, nested[2], dark.marker[2] ++ "•") != null);
    const under_ten = try answer(alloc, "10. diez\n    - anidado\n", 60, false);
    try testing.expect(std.mem.indexOf(u8, under_ten[1], dark.marker[1] ++ "•") != null);
}

test "una viñeta dentro de una cita lleva color aunque su primera palabra no quepa" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    useThriftyTheme(false);
    defer restoreFxTheme();
    const all = try answer_reflow.renderAnswerRows(alloc, "> - ok corto\n> - https://github.com/example-organization/repo/blob/main/src/x.zig\n", 40, false);
    try testing.expect(std.mem.indexOf(u8, all, "\x1b[2m•") == null);
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, all, palette.dark.marker[0] ++ "•"));
}

test "los tabs del código avanzan a la siguiente parada y conservan la alineación" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const rows = try answer(alloc, "```\nname\tsize\tdate\nfoo.txt\t12\t2026-10-31\n```\n", 80, false);
    var body: std.ArrayList([]const u8) = .empty;
    for (rows) |row| {
        try testing.expect(std.mem.indexOfScalar(u8, row, '\t') == null);
        const v = try strip(alloc, row);
        if (std.mem.startsWith(u8, v, "  │ ")) try body.append(alloc, v["  │ ".len..]);
    }
    try testing.expectEqual(@as(usize, 2), body.items.len);
    // Paradas de 8 desde el inicio del código: «size» y «12» en la misma
    // columna, y «date» y «2026-10-31» también.
    const col = struct {
        fn of(line: []const u8, needle: []const u8) usize {
            return display_width.visibleWidth(line[0..std.mem.indexOf(u8, line, needle).?]);
        }
    }.of;
    try testing.expectEqual(@as(usize, 8), col(body.items[0], "size"));
    try testing.expectEqual(@as(usize, 8), col(body.items[1], "12"));
    try testing.expectEqual(@as(usize, 16), col(body.items[0], "date"));
    try testing.expectEqual(@as(usize, 16), col(body.items[1], "2026-10-31"));
}

test "<br> solo parte la celda fuera de código, escapes y URLs" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    useThriftyTheme(false);
    defer restoreFxTheme();
    const code = try strip(alloc, try answer_reflow.renderAnswerRows(alloc, "| Etiqueta | Uso |\n|---|---|\n| `<br>` | salto de línea |\n| `<p>` | párrafo |\n", 80, false));
    try testing.expect(std.mem.indexOf(u8, code, "│ <br>") != null);
    const escaped = try strip(alloc, try answer_reflow.renderAnswerRows(alloc, "| a | b |\n|---|---|\n| \\<br> literal | x |\n", 80, false));
    try testing.expect(std.mem.indexOf(u8, escaped, "<br> literal") != null);
    // Un <br> dentro de la URL de un enlace no parte el escape OSC 8.
    const link = try answer_reflow.renderAnswerRows(alloc, "| a | b |\n|---|---|\n| [doc](https://a.b/x?q=<br>) | z |\n", 60, false);
    for (try lines(alloc, link)) |row| {
        try testing.expectEqual(std.mem.count(u8, row, "\x1b]8;id="), std.mem.count(u8, row, "\x1b]8;;\x1b\\"));
    }
    // Un <br> que no quedó en una tabla vuelve a ser texto.
    const prose = try strip(alloc, try answer_reflow.renderAnswerRows(alloc, "uno | dos<br>tres\n", 80, false));
    try testing.expect(std.mem.indexOf(u8, prose, "dos<br>tres") != null);
}

test "los estilos siguen después de un <br> dentro de la celda" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    useThriftyTheme(false);
    defer restoreFxTheme();
    const raw = try lines(alloc, try answer_reflow.renderAnswerRows(alloc, "| a | b |\n|---|---|\n| **uno<br>dos** | x |\n", 60, false));
    const row = for (raw) |r| {
        if (std.mem.indexOf(u8, r, "dos") != null) break r;
    } else return error.TestUnexpectedResult;
    const at = std.mem.indexOf(u8, row, "dos").?;
    try testing.expect(std.mem.lastIndexOf(u8, row[0..at], "\x1b[1m") != null);
}

test "un tab en una celda no corre la caja" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const rows = try answer(alloc, "| Campo | Valor |\n|---|---|\n| ruta\tlarga | uno dos tres cuatro cinco seis siete ocho nueve diez once doce trece catorce |\n", 40, false);
    try expectFitsWithGutter(alloc, rows, 40);
    var width: ?usize = null;
    for (rows) |row| {
        try testing.expect(std.mem.indexOfScalar(u8, row, '\t') == null);
        const w = display_width.visibleWidth(try strip(alloc, row));
        if (width) |bw| try testing.expectEqual(bw, w) else width = w;
    }
}

test "una celda que empieza con espacio dentro de un código no deja renglón vacío" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const r = try draw(alloc, "| k | v |\n|---|---|\n| x | ` --una-opcion-muy-larga` |\n", 24);
    const visible = try lines(alloc, try strip(alloc, r.bytes));
    // caja, encabezado, separador y la primera fila ya con texto
    try testing.expect(std.mem.indexOf(u8, visible[3], "--una") != null);
}

test "una respuesta con CRLF se pinta igual que con LF (sin \\x0d literal)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const safe = try miniswe.tui.app.ThriftyApp.sanitizeAssistantTerminalTextForTesting(alloc, "| a | b |\r\n|---|---|\r\n| 1 | 2 |\r\nfin\r\n");
    try testing.expect(std.mem.indexOf(u8, safe, "\\x0d") == null);
    const all = try strip(alloc, try answer_reflow.renderAnswerRows(alloc, safe, 40, false));
    try testing.expect(std.mem.indexOf(u8, all, "╭") != null);
    // Un \r suelto (sin \n detrás) se sigue escapando.
    const lone = try miniswe.tui.app.ThriftyApp.sanitizeAssistantTerminalTextForTesting(alloc, "a\rb");
    try testing.expect(std.mem.indexOf(u8, lone, "\\x0d") != null);
}

test "una celda de 30 KB se envuelve en tiempo lineal" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var md: std.ArrayList(u8) = .empty;
    try md.appendSlice(alloc, "| k | v |\n|---|---|\n| id | ");
    for (0..3000) |i| try md.print(alloc, "palabra{d} ", .{i});
    try md.appendSlice(alloc, "|\n");
    var t = std.Io.Threaded.init(alloc, .{});
    defer t.deinit();
    const started = std.Io.Clock.awake.now(t.io()).nanoseconds;
    _ = try answer_reflow.renderAnswerRows(alloc, md.items, 40, false);
    const ms = @divTrunc(std.Io.Clock.awake.now(t.io()).nanoseconds - started, std.time.ns_per_ms);
    if (ms >= 1500) std.debug.print("\ncelda de 30 KB: {d} ms\n", .{ms});
    try testing.expect(ms < 1500);
}

// ---------------------------------------------------------------------------
// Ronda 2 de revisión adversarial: normalize decide qué es código como el
// presentador, fichas acotadas, marcas de <br> por celda, OSC 8 entero.
// ---------------------------------------------------------------------------

/// Renglones del primer marco de código de `visible` (sin gutter ni riel,
/// sin los espacios del relleno).
fn frameBody(alloc: std.mem.Allocator, visible: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var inside = false;
    for (try lines(alloc, visible)) |row| {
        const body = std.mem.trimStart(u8, row, " ");
        if (!inside) {
            if (std.mem.startsWith(u8, body, "╭─ ")) inside = true;
            continue;
        }
        if (std.mem.startsWith(u8, body, "╰")) break;
        const content = if (std.mem.startsWith(u8, body, "│ ")) body["│ ".len..] else if (std.mem.eql(u8, body, "│")) "" else body;
        try out.append(alloc, std.mem.trimEnd(u8, content, " "));
    }
    return out.items;
}

test "normalize decide qué es código como el presentador: sus marcas nunca caen en un marco" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const Case = struct { md: []const u8, keep: []const []const u8 };
    const cases = [_]Case{
        // Fence sangrado tras un blanco (código sangrado para fx) y otro al ras.
        .{ .md = "1. Instala:\n\n    ```bash\n    npm install\n```\n\n| Paso | Nota |\n|---|---|\n| 2 | uno<br>dos |\n", .keep = &.{"| 2 | uno<br>dos |"} },
        // Un fence con `|` en la etiqueta es una fila de tabla para fx.
        .{ .md = "```sh|x\n```\na | b<br>c\n>> d\n```\n", .keep = &.{ "a | b<br>c", ">> d" } },
        // Fence con tab.
        .{ .md = "Para\n\t```\n\tx\n```\na | b<br>c\n", .keep = &.{"a | b<br>c"} },
        // `\|` escapado: es un fence y su etiqueta sale tal cual.
        .{ .md = "```sh\\|zsh<br>\necho hi\n```\n", .keep = &.{"sh\\|zsh<br>"} },
        // Fence de una lista cerrado con menos sangría.
        .{ .md = "- Paso 1:\n    ```bash\n    echo hola\n  ```\n- Paso 2: `a | b`<br>c\n>> nota\n| x | y<br>z |\n", .keep = &.{"╭─ bash"} },
        // Lo sangrado bajo una nota al pie es texto de la nota, no un fence.
        .{ .md = "[^1]: nota\n    ~~~\n~~~\n>> nota\n| x | y<br>z |\n", .keep = &.{ ">> nota", "| x | y<br>z |" } },
    };
    useThriftyTheme(false);
    defer restoreFxTheme();
    for (cases) |case| for ([_]u16{ 40, 60, 100 }) |cols| for ([_]bool{ false, true }) |detailed| {
        const rows = try answer_reflow.renderAnswerRows(alloc, case.md, cols, detailed);
        if (std.mem.indexOfScalar(u8, rows, table_layout.break_mark) != null) {
            std.debug.print("\n0x1f en la salida ({d} cols) de «{s}»:\n{s}\n", .{ cols, case.md, rows });
            return error.TestUnexpectedResult;
        }
        const visible = try strip(alloc, rows);
        for (case.keep) |text| if (std.mem.indexOf(u8, visible, text) == null) {
            std.debug.print("\nfalta «{s}» ({d} cols) en:\n{s}\n", .{ text, cols, visible });
            return error.TestUnexpectedResult;
        };
        const once = try miniswe.tui.block_spacing.normalize(alloc, case.md);
        try testing.expectEqualStrings(once, try miniswe.tui.block_spacing.normalize(alloc, once));
    };
}

test "un fence sangrado 4 espacios dentro de una lista sale como código con su lenguaje" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const md = "1. Instala:\n    ```bash\n    npm install\n    ```\n2. Listo\n";
    for ([_]u16{ 40, 60, 100 }) |cols| {
        const visible = try strip(alloc, try answer_reflow.renderAnswerRows(alloc, md, cols, false));
        try testing.expect(std.mem.indexOf(u8, visible, "╭─ bash") != null);
        try testing.expect(std.mem.indexOf(u8, visible, "```") == null);
        const body = try frameBody(alloc, visible);
        try testing.expectEqual(@as(usize, 1), body.len);
        try testing.expectEqualStrings("npm install", body[0]);
        try testing.expect(std.mem.indexOf(u8, visible, "2. Listo") != null);
    }
}

test "el código sangrado conserva sus líneas en blanco y no gana separadores" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const md = "Ejemplo:\n\n    a = 1\n\n\n\n    b = 2\n    # comentario\n    - item\n    | x | y<br>z |\n    c = 3\n\nfin\n";
    const visible = try strip(alloc, try answer_reflow.renderAnswerRows(alloc, md, 60, false));
    const body = try frameBody(alloc, visible);
    const expected = [_][]const u8{ "a = 1", "", "", "", "b = 2", "# comentario", "- item", "| x | y<br>z |", "c = 3" };
    if (body.len != expected.len) {
        std.debug.print("\nmarco:\n{s}\n", .{visible});
        return error.TestUnexpectedResult;
    }
    for (expected, body) |want, got| try testing.expectEqualStrings(want, got);
    try testing.expect(std.mem.indexOf(u8, visible, "fin") != null);
    const once = try miniswe.tui.block_spacing.normalize(alloc, md);
    try testing.expectEqualStrings(once, try miniswe.tui.block_spacing.normalize(alloc, once));
}

const questionnaire_header =
    "| ¿Usa a diario las funcionalidades avanzadas del producto en su trabajo? " ++
    "| ¿Lo recomendaría internacionalmente a colegas de otras empresas del sector? " ++
    "| ¿Tuvo incidencias de infraestructura graves en los últimos tres meses? " ++
    "| ¿Renovará la suscripción considerando sus responsabilidades presupuestarias? " ++
    "| ¿Participaría en una entrevista de seguimiento sobre interoperabilidad? |\n" ++
    "|---|---|---|---|---|\n";

test "encabezados largos con respuestas cortas van en cuadrícula: las fichas no los repiten por fila" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var md: std.ArrayList(u8) = .empty;
    try md.appendSlice(alloc, questionnaire_header);
    for (0..50) |i| try md.appendSlice(alloc, if (i % 2 == 0) "| Sí | No | Sí | Sí | No |\n" else "| No | Sí | No | Sí | Sí |\n");
    const r = try draw(alloc, md.items, 78);
    try testing.expectEqual(table_layout.Layout.grid, r.layout orelse return error.TestExpectedLayout);
    try expectBoxed(alloc, r.bytes, 78);
    const rows = try lines(alloc, r.bytes);
    if (rows.len > 100) {
        std.debug.print("\n{d} renglones para 50 filas de Sí/No\n", .{rows.len});
        return error.TestUnexpectedResult;
    }
    // El encabezado sale una sola vez y entero (las palabras que caben en su
    // columna no se parten).
    const all = try strip(alloc, r.bytes);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, all, "¿Usa"));
    for ([_][]const u8{ "¿Usa", "trabajo?", "sector?", "meses?", "seguimiento" }) |w| {
        try testing.expect(std.mem.indexOf(u8, all, w) != null);
    }
}

/// Tabla de `columns` columnas con encabezados de `header_words` palabras y
/// `rows` filas de una letra.
fn longHeaderTable(alloc: std.mem.Allocator, columns: usize, header_words: usize, rows: usize) ![]const u8 {
    var md: std.ArrayList(u8) = .empty;
    for (0..columns) |c| {
        try md.appendSlice(alloc, "|");
        for (0..header_words) |w| try md.print(alloc, " h{d}w{d}", .{ c, w });
        try md.appendSlice(alloc, " ");
    }
    try md.appendSlice(alloc, "|\n");
    for (0..columns) |_| try md.appendSlice(alloc, "|---");
    try md.appendSlice(alloc, "|\n");
    for (0..rows) |_| {
        for (0..columns) |c| try md.print(alloc, "|{c}", .{@as(u8, 'a') + @as(u8, @intCast(c % 26))});
        try md.appendSlice(alloc, "|\n");
    }
    return md.items;
}

test "las fichas crecen con las filas, no con filas × encabezado, y muestran el encabezado entero una vez" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const short = try draw(alloc, try longHeaderTable(alloc, 9, 20, 200), 38);
    const long = try draw(alloc, try longHeaderTable(alloc, 9, 200, 200), 38);
    try testing.expectEqual(table_layout.Layout.records, long.layout orelse return error.TestExpectedLayout);
    try expectBoxed(alloc, long.bytes, 38);
    if (long.bytes.len > short.bytes.len * 2) {
        std.debug.print("\nfichas: {d} B con encabezados de 200 palabras contra {d} B con 20\n", .{ long.bytes.len, short.bytes.len });
        return error.TestUnexpectedResult;
    }
    // La primera ficha lleva cada encabezado completo: no se pierde texto.
    const all = try strip(alloc, long.bytes);
    for ([_][]const u8{ "h0w199", "h4w199", "h8w199" }) |w| try testing.expect(std.mem.indexOf(u8, all, w) != null);
    try testing.expect(std.mem.indexOf(u8, all, "…") != null);
}

test "una tabla de 30 KB con encabezados enormes se pinta en tiempo lineal" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const md = try longHeaderTable(alloc, 9, 200, 1000);
    var t = std.Io.Threaded.init(alloc, .{});
    defer t.deinit();
    const started = std.Io.Clock.awake.now(t.io()).nanoseconds;
    const rows = try answer_reflow.renderAnswerRows(alloc, md, 40, false);
    const ms = @divTrunc(std.Io.Clock.awake.now(t.io()).nanoseconds - started, std.time.ns_per_ms);
    if (ms >= 1500 or rows.len > md.len * 150) std.debug.print("\ntabla de {d} B: {d} B en {d} ms\n", .{ md.len, rows.len, ms });
    try testing.expect(ms < 1500);
    try testing.expect(rows.len <= md.len * 150);
}

test "<br> dentro del código de otra celda no se pierde y un enlace con paréntesis sigue siendo enlace" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const code = try strip(alloc, try answer_reflow.renderAnswerRows(alloc, "| h1 | h2 |\n|---|---|\n| ` (backtick) | `<br>` (salto) |\n", 60, false));
    try testing.expect(std.mem.indexOf(u8, code, "<br> (salto)") != null);
    try testing.expect(std.mem.indexOf(u8, code, "` (backtick)") != null);
    const link_md = "| h1 | h2 |\n|---|---|\n| [doc](https://x.com/f(1)<br>) | b |\n| [api](https://x.com/a_(b)) | c |\n";
    const raw = try answer_reflow.renderAnswerRows(alloc, link_md, 100, false);
    const link = try strip(alloc, raw);
    try testing.expect(std.mem.indexOf(u8, link, "doc (https://x.com/f(1)<br>)") != null);
    try testing.expect(std.mem.indexOf(u8, link, "[doc]") == null);
    try testing.expect(std.mem.indexOf(u8, raw, "https://x.com/f(1)<br>\x1b\\") != null);
    try testing.expect(std.mem.indexOf(u8, link, "api (https://x.com/a_(b))") != null);
}

test "normalize es idempotente con >> pegado, | y <br> en la misma línea; en una tabla sin bordes >> queda >>" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    for ([_][]const u8{ ">>a|b<br>c\n", ">> | uno | dos<br>tres |\n", "> >> x | y <br> z\n", ">>|<br>", ">><BR>|", "a | b\n--|--\n>> x<br>y | z\n" }) |md| {
        const once = try miniswe.tui.block_spacing.normalize(alloc, md);
        const twice = try miniswe.tui.block_spacing.normalize(alloc, once);
        try testing.expectEqualStrings(once, twice);
    }
    const md = "Operador | Efecto\n---|---\n> | Redirige la salida<br>(sobrescribe)\n>> | Redirige la salida<br>(añade al final)\n";
    const visible = try strip(alloc, try answer_reflow.renderAnswerRows(alloc, md, 60, false));
    try testing.expect(std.mem.indexOf(u8, visible, "<br>") == null);
    try testing.expect(std.mem.indexOf(u8, visible, "> >") == null);
    try testing.expect(std.mem.indexOf(u8, visible, "│ >>") != null);
    try testing.expect(std.mem.indexOf(u8, visible, "(añade al final)") != null);
}

test "un enlace con URL larga no hace lento el color de la prosa (el OSC 8 se salta entero)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var md: std.ArrayList(u8) = .empty;
    try md.append(alloc, '[');
    try md.appendNTimes(alloc, 'x', 6000);
    try md.appendSlice(alloc, "](https://example.com/");
    try md.appendNTimes(alloc, 'u', 1980);
    try md.appendSlice(alloc, ")\n");
    var t = std.Io.Threaded.init(alloc, .{});
    defer t.deinit();
    const started = std.Io.Clock.awake.now(t.io()).nanoseconds;
    _ = try answer_reflow.renderAnswerRows(alloc, md.items, 3, false);
    const ms = @divTrunc(std.Io.Clock.awake.now(t.io()).nanoseconds - started, std.time.ns_per_ms);
    if (ms >= 1500) std.debug.print("\nenlace de {d} B a 3 columnas: {d} ms\n", .{ md.items.len, ms });
    try testing.expect(ms < 1500);
}

test "una corrida enorme de > pegados no multiplica la salida" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var md: std.ArrayList(u8) = .empty;
    try md.appendNTimes(alloc, '>', 198);
    try md.append(alloc, ' ');
    for (0..7500) |_| try md.appendSlice(alloc, "x ");
    try md.append(alloc, '\n');
    const rows = try answer_reflow.renderAnswerRows(alloc, md.items, 400, false);
    if (rows.len > md.items.len * 40) std.debug.print("\n{d} B de entrada, {d} B de salida\n", .{ md.items.len, rows.len });
    try testing.expect(rows.len <= md.items.len * 40);
    // Las citas anidadas de verdad siguen anidándose.
    const nested = try strip(alloc, try answer_reflow.renderAnswerRows(alloc, ">>>> x\n", 60, false));
    try testing.expect(std.mem.indexOf(u8, nested, "│ │ │ │ x") != null);
}

test "un blanco insertado nunca cambia el bloque: fila sin bordes tras la tabla, nota al pie y línea sangrada" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    // Una fila sin bordes que sigue a la tabla es otra fila de la tabla.
    const table = try strip(alloc, try answer_reflow.renderAnswerRows(alloc, "| a | b |\n|---|---|\n| 1 | 2 |\nx | y\n", 60, false));
    try testing.expect(std.mem.indexOf(u8, table, "│ x │ y │") != null);
    try testing.expect(std.mem.indexOf(u8, table, "x | y") == null);
    // Lo sangrado bajo una nota al pie es texto de la nota: ni fence ni lista.
    const note = try strip(alloc, try answer_reflow.renderAnswerRows(alloc, "Nota[^1].\n\n[^1]: primera línea\n  ```\n  - segunda línea\n", 60, false));
    try testing.expect(std.mem.indexOf(u8, note, "╭─") == null);
    try testing.expect(std.mem.indexOf(u8, note, "- segunda línea") != null);
    // Una línea sangrada bajo un título sigue siendo la del modelo: el blanco
    // de separación no la convierte en código.
    const indented = try strip(alloc, try answer_reflow.renderAnswerRows(alloc, "## Título\n    texto sangrado\n", 60, false));
    try testing.expect(std.mem.indexOf(u8, indented, "╭─") == null);
    try testing.expect(std.mem.indexOf(u8, indented, "texto sangrado") != null);
    for ([_][]const u8{ "| a | b |\n|---|---|\n| 1 | 2 |\nx | y\n", "Nota[^1].\n\n[^1]: primera línea\n  ```\n  - segunda línea\n", "## Título\n    texto sangrado\n" }) |md| {
        const once = try miniswe.tui.block_spacing.normalize(alloc, md);
        try testing.expectEqualStrings(once, try miniswe.tui.block_spacing.normalize(alloc, once));
    }
}
