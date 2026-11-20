//! CONTRATO unit:approval-card — la tarjeta con la que se pide aprobar un
//! comando.
//!
//! Antes el aviso era «Approve command?» pegado al comando crudo: el terminal
//! lo cortaba a media palabra, un heredoc quedaba sin separar del resto y todo
//! salía en un solo color (el tema de fx es monocromo). La tarjeta lo enmarca,
//! lo resalta como shell, parte las líneas largas con una marca de
//! continuación y nunca pasa del ancho de la terminal.
const std = @import("std");
const testing = std.testing;
const tui = @import("miniswe").tui;
const card = tui.approval_card;
const display_width = tui.display_width;

/// El comando de la captura del 2026-11-11 (curl + python con heredoc).
const screenshot_command =
    "cd /tmp/rvfx && (curl -sS -m 20 -L -A 'Mozilla/5.0' 'https://support.google.com/youtube/answer/1722171?hl=en' -o yt_enc.html -w 'http=%{http_code} bytes=%{size_download}\\n' 2>&1 | tail -1) && python3 - <<'EOF'\n" ++
    "import re,html\n" ++
    "try:\n" ++
    "    t=open('yt_enc.html',encoding='utf-8',errors='ignore').read()\n" ++
    "except Exception as e:\n" ++
    "    print('sin archivo',e); raise SystemExit\n" ++
    "t=re.sub(r'<script.*?</script>|<style.*?</style>','',t,flags=re.S)\n" ++
    "for kw in ['Recommended video bitrates for SDR uploads','Recommended audio bitrates','Frame rate','Color space','BT.709','Resolution and aspect ratio','closed GOP','Chroma subsampling']:\n" ++
    "    i=t.find(kw)\n" ++
    "EOF";

/// `text` sin secuencias de escape.
fn plain(alloc: std.mem.Allocator, text: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] == 0x1b) {
            i = @max(display_width.ansiSequenceEnd(text, i), i + 1);
            continue;
        }
        try out.append(alloc, text[i]);
        i += 1;
    }
    return out.items;
}

fn rowsOf(alloc: std.mem.Allocator, text: []const u8) ![]const []const u8 {
    var rows: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, text, "\n"), '\n');
    while (it.next()) |row| try rows.append(alloc, row);
    return rows.items;
}

/// Todo lo que no es espacio, en orden: para comparar el comando con lo que
/// la tarjeta muestra sin depender de dónde cayeron los cortes.
fn squeezed(alloc: std.mem.Allocator, text: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    for (text) |b| {
        if (b != ' ' and b != '\n') try out.append(alloc, b);
    }
    return out.items;
}

/// El código que muestra la tarjeta: sus filas de riel sin el riel ni la
/// marca de continuación.
fn shownCode(alloc: std.mem.Allocator, rendered: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    for (try rowsOf(alloc, try plain(alloc, rendered))) |row| {
        if (!std.mem.startsWith(u8, row, "│")) continue;
        var body = row["│".len..];
        if (std.mem.startsWith(u8, body, " ")) body = body[1..];
        if (std.mem.startsWith(u8, body, card.continuation_mark)) body = body[card.continuation_mark.len..];
        try out.appendSlice(alloc, body);
        try out.append(alloc, '\n');
    }
    return out.items;
}

test "tarjeta: marco con el título, el comando en su riel y las opciones debajo" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const rendered = try card.render(a, "rm -rf build", 100, false);
    // Los textos que ya fijan los contratos del flujo siguen enteros (sin
    // escapes en medio): se esperan tal cual en los bytes del terminal.
    try testing.expect(std.mem.indexOf(u8, rendered, "Approve command?") != null);
    try testing.expect(std.mem.indexOf(u8, rendered, "[Enter/y] Yes") != null);
    try testing.expect(std.mem.indexOf(u8, rendered, "[Esc/n] No") != null);

    const rows = try rowsOf(a, try plain(a, rendered));
    try testing.expectEqual(@as(usize, 4), rows.len);
    try testing.expect(std.mem.startsWith(u8, rows[0], "╭─ Approve command? ─"));
    try testing.expectEqualStrings("│ rm -rf build", rows[1]);
    try testing.expect(std.mem.startsWith(u8, rows[2], "╰─"));
    try testing.expect(std.mem.indexOf(u8, rows[3], "[Enter/y] Yes") != null);
    try testing.expect(std.mem.indexOf(u8, rows[3], "[Esc/n] No") != null);
    // El marco cierra a la misma altura que abre.
    try testing.expectEqual(display_width.visibleWidth(rows[0]), display_width.visibleWidth(rows[2]));
    // Y con un comando corto no es más angosto que la fila de opciones.
    try testing.expect(display_width.visibleWidth(rows[2]) >= display_width.visibleWidth(rows[3]));
    // Termina en salto de línea: lo que siga en el transcript no se le pega.
    try testing.expect(rendered[rendered.len - 1] == '\n');
}

test "tarjeta: ninguna fila pasa del ancho de la terminal" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    for ([_]u16{ 200, 160, 120, 100, 80, 60, 40, 24, 16, 10, 4 }) |cols| {
        const rendered = try card.render(a, screenshot_command, cols, false);
        for (try rowsOf(a, rendered)) |row| {
            const width = display_width.visibleWidthIgnoringAnsi(row);
            if (width > cols) {
                std.debug.print("\n--- {d} columnas, fila de {d}: {s}\n", .{ cols, width, try plain(a, row) });
                return error.RowWiderThanTerminal;
            }
        }
    }
}

test "tarjeta: una línea larga se parte con marca de continuación y no pierde nada" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const rendered = try card.render(a, screenshot_command, 100, false);
    const rows = try rowsOf(a, try plain(a, rendered));
    // La primera línea (curl … python3 - <<'EOF') no cabe en 100 columnas:
    // sigue en filas marcadas, dentro del riel.
    try testing.expect(std.mem.startsWith(u8, rows[1], "│ cd /tmp/rvfx && (curl"));
    try testing.expect(std.mem.startsWith(u8, rows[2], "│ " ++ card.continuation_mark));
    // El texto del comando está completo y en orden.
    try testing.expectEqualStrings(
        try squeezed(a, screenshot_command),
        try squeezed(a, try shownCode(a, rendered)),
    );
}

test "tarjeta: los cortes caen en espacios, no a media palabra" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // A 96 columnas la URL no cabe en lo que queda de la primera fila: pasa
    // ENTERA a la siguiente (antes se partía en «…/youtube/answ» + «er/17…»).
    const rendered = try card.render(a, screenshot_command, 96, false);
    const shown = try plain(a, rendered);
    try testing.expect(std.mem.indexOf(u8, shown, "'https://support.google.com/youtube/answer/1722171?hl=en'") != null);
    for (try rowsOf(a, shown)) |row| {
        if (!std.mem.startsWith(u8, row, "│ " ++ card.continuation_mark)) continue;
        // Una fila de continuación no arranca con espacios sobrantes.
        try testing.expect(!std.mem.startsWith(u8, row, "│ " ++ card.continuation_mark ++ " "));
    }
    // Nada se pierde ni se agrega al cortar.
    try testing.expectEqualStrings(
        try squeezed(a, screenshot_command),
        try squeezed(a, try shownCode(a, rendered)),
    );

    // Una palabra más larga que la fila se parte después de un separador.
    const long_word = "cat /una/ruta/larguisima/que/no/trae/ningun/espacio/donde/cortar/y/sigue/y/sigue/archivo.txt";
    const narrow = try plain(a, try card.render(a, long_word, 44, false));
    const narrow_rows = try rowsOf(a, narrow);
    try testing.expect(std.mem.endsWith(u8, narrow_rows[2], "/"));
    try testing.expectEqualStrings(
        try squeezed(a, long_word),
        try squeezed(a, try shownCode(a, try card.render(a, long_word, 44, false))),
    );
}

test "tarjeta: cada línea del comando va en su fila, con su sangría" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const rendered = try card.render(a, screenshot_command, 240, false);
    const shown = try shownCode(a, rendered);
    // A 240 columnas no hay cortes: lo mostrado es el comando, línea a línea.
    try testing.expectEqualStrings(screenshot_command ++ "\n", shown);
    try testing.expect(std.mem.indexOf(u8, try plain(a, rendered), "│     t=open('yt_enc.html'") != null);
    try testing.expect(std.mem.indexOf(u8, try plain(a, rendered), "│ EOF\n") != null);
}

test "tarjeta: las líneas en blanco de dentro se conservan y las del final no" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const rendered = try card.render(a, "echo uno\n\necho dos\n\n\n", 80, false);
    try testing.expectEqualStrings("echo uno\n\necho dos\n", try shownCode(a, rendered));
}

test "tarjeta: el comando va resaltado como shell y con colores propios" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const rendered = try card.render(a, "cd /tmp && echo \"hola\" | tail -1", 100, false);
    const rows = try rowsOf(a, rendered);
    // El cuerpo de la fila (después del riel) trae sus propios colores de
    // sintaxis, no solo el del marco.
    const body = rows[1][std.mem.indexOf(u8, rows[1], "│").? + "│".len ..];
    try testing.expect(std.mem.indexOf(u8, body, "\x1b[38;5;") != null);
    try testing.expectEqualStrings("│ cd /tmp && echo \"hola\" | tail -1", try plain(a, rows[1]));
    // Aprobar y rechazar no comparten color.
    const approve_at = std.mem.indexOf(u8, rows[3], "[Enter/y] Yes").?;
    const reject_at = std.mem.indexOf(u8, rows[3], "[Esc/n] No").?;
    try testing.expect(std.mem.endsWith(u8, rows[3][0..approve_at], card.dark.approve));
    try testing.expect(std.mem.endsWith(u8, rows[3][0..reject_at], card.dark.reject));
    try testing.expect(!std.mem.eql(u8, card.dark.approve, card.dark.reject));
}

test "heredoc: el cuerpo se resalta con el lenguaje de quien lo recibe" {
    const Case = struct { line: []const u8, label: ?[]const u8 };
    const cases = [_]Case{
        .{ .line = "cd /tmp && python3 - <<'EOF'", .label = "python" },
        .{ .line = "/usr/bin/python3.12 <<EOF", .label = "python" },
        .{ .line = "node --input-type=module <<'JS'", .label = "ts" },
        .{ .line = "psql \"$DATABASE_URL\" <<SQL", .label = "sql" },
        .{ .line = "bash -s <<-'FIN'", .label = "sh" },
        .{ .line = "cat > config/app.json <<EOF", .label = "json" },
        .{ .line = "cat >>notas.yml <<'EOF'", .label = "yaml" },
        // Sin intérprete ni archivo con extensión conocida: sin resaltar.
        .{ .line = "cat <<EOF", .label = null },
        .{ .line = "cat > salida.desconocido <<EOF", .label = null },
        // El intérprete es el del comando que recibe el heredoc, no otro de la línea.
        .{ .line = "python3 prep.py && cat <<EOF", .label = null },
        // Un here-string o una línea sin heredoc no abren nada.
        .{ .line = "python3 - <<<'print(1)'", .label = null },
        .{ .line = "echo hola", .label = null },
        // `shellcheck` empieza por «sh» pero no es un shell.
        .{ .line = "shellcheck - <<EOF", .label = null },
    };
    for (cases) |case| {
        const got = card.heredocLanguageLabel(case.line);
        if (case.label) |expected| {
            try testing.expectEqualStrings(expected, got orelse {
                std.debug.print("\n--- sin lenguaje para: {s}\n", .{case.line});
                return error.MissingHeredocLanguage;
            });
        } else if (got) |unexpected| {
            std.debug.print("\n--- {s} dio «{s}»\n", .{ case.line, unexpected });
            return error.UnexpectedHeredocLanguage;
        }
    }
}

test "heredoc: el cuerpo no se pinta como si fueran comandos de shell" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Como línea de shell, `valor` es la palabra de comando y toma su color.
    const as_shell = try rowsOf(a, try card.render(a, "valor = 3", 80, false));
    // Dentro del heredoc de Python es un nombre cualquiera.
    const in_python = try rowsOf(a, try card.render(a, "python3 - <<'EOF'\nvalor = 3\nEOF", 80, false));
    try testing.expectEqualStrings("│ valor = 3", try plain(a, as_shell[1]));
    try testing.expectEqualStrings("│ valor = 3", try plain(a, in_python[2]));
    try testing.expect(!std.mem.eql(u8, as_shell[1], in_python[2]));
    // El delimitador de cierre va llano: es una marca, no un comando.
    try testing.expectEqualStrings("│ EOF", try plain(a, in_python[3]));
    const eof_body = in_python[3][std.mem.indexOf(u8, in_python[3], "│").? + "│".len ..];
    try testing.expect(std.mem.indexOf(u8, eof_body, "\x1b[38;5;") == null);
    // Sin lenguaje conocido el cuerpo también va llano.
    const unknown = try rowsOf(a, try card.render(a, "cat <<EOF\nvalor = 3\nEOF", 80, false));
    const unknown_body = unknown[2][std.mem.indexOf(u8, unknown[2], "│").? + "│".len ..];
    try testing.expect(std.mem.indexOf(u8, unknown_body, "\x1b[38;5;") == null);
    // Un `<<` sin línea de cierre no cambia nada: sigue siendo shell.
    const unterminated = try rowsOf(a, try card.render(a, "echo \"a << b\"\nvalor = 3", 80, false));
    try testing.expectEqualStrings(as_shell[1], unterminated[2]);
}

test "tarjeta: los bytes de control del comando no llegan crudos a la terminal" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Un comando que intenta borrar la pantalla y esconder lo que sigue.
    const hostile = "echo ok\x1b[2J\x1b[H\x07; rm -rf /tmp/x\r\x08\x08\tfin";
    const rendered = try card.render(a, hostile, 100, false);
    try testing.expect(std.mem.indexOf(u8, rendered, "\x1b[2J") == null);
    try testing.expect(std.mem.indexOf(u8, rendered, "\x1b[H") == null);
    for ([_]u8{ 0x07, 0x08, '\r', '\t' }) |byte| {
        try testing.expect(std.mem.indexOfScalar(u8, rendered, byte) == null);
    }
    const shown = try plain(a, rendered);
    // El escape se ve como texto y el resto del comando sigue a la vista.
    try testing.expect(std.mem.indexOf(u8, shown, "\\x1b[2J") != null);
    try testing.expect(std.mem.indexOf(u8, shown, "rm -rf /tmp/x") != null);
    try testing.expect(std.mem.indexOf(u8, shown, "fin") != null);
}

test "tarjeta: el tema claro usa su propia paleta" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const dark = try card.render(a, "rm -rf build", 80, false);
    const light = try card.render(a, "rm -rf build", 80, true);
    try testing.expect(!std.mem.eql(u8, dark, light));
    try testing.expectEqualStrings(try plain(a, dark), try plain(a, light));
    try testing.expect(std.mem.indexOf(u8, dark, card.dark.frame) != null);
    try testing.expect(std.mem.indexOf(u8, light, card.light.frame) != null);
}

test "tarjeta: en una terminal angostísima cae a un formato sin marco, completo" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const rendered = try card.render(a, "rm -rf build && echo listo", 10, false);
    const shown = try plain(a, rendered);
    try testing.expect(std.mem.indexOf(u8, shown, "╭") == null);
    try testing.expectEqualStrings(
        "rm-rfbuild&&echolisto",
        try squeezed(a, try shownCode(a, rendered)),
    );
    for (try rowsOf(a, rendered)) |row| {
        try testing.expect(display_width.visibleWidthIgnoringAnsi(row) <= 10);
    }
}

test "resultado: aprobado en verde, rechazado en rojo, con el texto de siempre" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const yes = try card.renderOutcome(a, true, false);
    const no = try card.renderOutcome(a, false, false);
    try testing.expectEqualStrings("✔ Approved\n", try plain(a, yes));
    try testing.expectEqualStrings("✖ Rejected by user\n", try plain(a, no));
    try testing.expect(std.mem.startsWith(u8, yes, card.dark.approve));
    try testing.expect(std.mem.startsWith(u8, no, card.dark.reject));
    // Contiguo, como lo esperan los contratos del flujo.
    try testing.expect(std.mem.indexOf(u8, no, "✖ Rejected by user") != null);
}

// ---------- Tarjeta de pregunta (la oferta de compactar al volver de una pausa) ----------

const offer: card.Question = .{
    .title = "¿Compactar antes de enviar?",
    .lines = &.{
        "El cache del proveedor venció: pasaron 4h42m desde la última llamada.",
        "Este request reescribe ~579k tokens. Compactado quedan ~20k más el resumen.",
    },
    .options = &.{
        .{ .keys = "[Enter/y]", .label = "Compactar", .tone = .approve },
        .{ .keys = "[n]", .label = "Enviar tal cual", .tone = .muted },
        .{ .keys = "[Esc]", .label = "Cancelar", .tone = .reject },
    },
};

test "pregunta: mismo marco que la aprobación, el texto en su riel y las opciones debajo" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const rendered = try card.renderQuestion(a, offer, 120, false);
    const rows = try rowsOf(a, try plain(a, rendered));
    try testing.expectEqual(@as(usize, 5), rows.len);
    try testing.expect(std.mem.startsWith(u8, rows[0], "╭─ ¿Compactar antes de enviar? ─"));
    try testing.expectEqualStrings("│ El cache del proveedor venció: pasaron 4h42m desde la última llamada.", rows[1]);
    try testing.expectEqualStrings("│ Este request reescribe ~579k tokens. Compactado quedan ~20k más el resumen.", rows[2]);
    try testing.expect(std.mem.startsWith(u8, rows[3], "╰─"));
    try testing.expectEqualStrings("  [Enter/y] Compactar   [n] Enviar tal cual   [Esc] Cancelar", rows[4]);
    try testing.expectEqual(display_width.visibleWidth(rows[0]), display_width.visibleWidth(rows[3]));
    // Cada opción con su color: aceptar, neutra y cancelar.
    const options_row = (try rowsOf(a, rendered))[4];
    try testing.expect(std.mem.indexOf(u8, options_row, card.dark.approve ++ "[Enter/y] Compactar") != null);
    try testing.expect(std.mem.indexOf(u8, options_row, card.dark.reject ++ "[Esc] Cancelar") != null);
    try testing.expect(std.mem.indexOf(u8, options_row, "[n] Enviar tal cual") != null);
}

test "pregunta: el texto se parte por palabras, sin marca de continuación, y nada pasa del ancho" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    for ([_]u16{ 160, 80, 60, 44, 30, 20, 10 }) |cols| {
        const rendered = try card.renderQuestion(a, offer, cols, false);
        for (try rowsOf(a, rendered)) |row| {
            const width = display_width.visibleWidthIgnoringAnsi(row);
            if (width > cols) {
                std.debug.print("\n--- {d} columnas, fila de {d}: {s}\n", .{ cols, width, try plain(a, row) });
                return error.RowWiderThanTerminal;
            }
        }
        const shown = try plain(a, rendered);
        // Es prosa, no un comando: sin la marca de continuación.
        try testing.expect(std.mem.indexOf(u8, shown, card.continuation_mark) == null);
        // Todo el texto sigue ahí, en orden.
        var want: std.ArrayList(u8) = .empty;
        for (offer.lines) |line| try want.appendSlice(a, line);
        try testing.expectEqualStrings(try squeezed(a, want.items), try squeezed(a, try shownCode(a, rendered)));
    }
    // A 60 columnas las tres opciones no caben en una fila: una por renglón.
    const narrow = try rowsOf(a, try plain(a, try card.renderQuestion(a, offer, 44, false)));
    try testing.expectEqualStrings("  [Enter/y] Compactar", narrow[narrow.len - 3]);
    try testing.expectEqualStrings("  [n] Enviar tal cual", narrow[narrow.len - 2]);
    try testing.expectEqualStrings("  [Esc] Cancelar", narrow[narrow.len - 1]);
}
