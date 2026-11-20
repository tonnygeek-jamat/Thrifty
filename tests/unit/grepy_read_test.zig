//! CONTRATO unit:grepy-read — Grepy en la lectura de código (2026-11-01).
//!
//! La sesión real de TonnyShop (Opus) gastó en lecturas con bash el 58 % de
//! la salida de herramientas; el 11 % de las líneas de código entró dos
//! veces al contexto y la forma de cada archivo se descubría leyéndolo.
//! Módulo puro `grepy_read`:
//! - reconoce lecturas puras y reconstruye su salida byte a byte (si no
//!   coincide, no se toca nada);
//! - no repite bloques de ≥12 líneas que ya están en el contexto sin cambios;
//! - corta en líneas enteras bajo el límite de la plantilla y dice qué quedó
//!   fuera, con su mapa;
//! - adjunta una vez el mapa de lo que falta leer de un archivo largo;
//! - lee los mapas de codegraph 1.6.x y cbm 0.12.1 (salidas reales) y arma
//!   el nativo;
//! - pistas de exact: definición conocida → graph node; palabras adivinadas
//!   → concept.
const std = @import("std");
const miniswe = @import("miniswe");
const gr = miniswe.grepy_read;
const testing = std.testing;

fn has(h: []const u8, n: []const u8) bool {
    return std.mem.indexOf(u8, h, n) != null;
}

fn expectHas(h: []const u8, n: []const u8) !void {
    if (!has(h, n)) {
        std.debug.print("\n--- falta: {s}\n--- en:\n{s}\n", .{ n, h });
        return error.TestExpectedSubstring;
    }
}

fn expectLacks(h: []const u8, n: []const u8) !void {
    if (has(h, n)) {
        std.debug.print("\n--- sobra: {s}\n--- en:\n{s}\n", .{ n, h });
        return error.TestUnexpectedSubstring;
    }
}

fn numberedFile(a: std.mem.Allocator, n: usize) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 1;
    while (i <= n) : (i += 1) try out.print(a, "line {d} of the file\n", .{i});
    return out.items;
}

// ---------------------------------------------------------------- parse

test "lectura pura: sed -n con uno o varios rangos, con cd y separadores echo" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const one = (try gr.parseReadCommand(a, "sed -n '120,180p' src/a.rs")).?;
    try testing.expectEqual(@as(usize, 1), one.pieces.len);
    try testing.expectEqualStrings("src/a.rs", one.pieces[0].file.path);
    try testing.expectEqual(@as(u32, 120), one.pieces[0].file.read.sed[0].first);
    try testing.expectEqual(@as(?u32, 180), one.pieces[0].file.read.sed[0].last);

    const multi = (try gr.parseReadCommand(a, "cd desktop && sed -n '1,30p;40,60p' src/x.tsx; echo ----; sed -n '5,$p' b.ts")).?;
    try testing.expectEqualStrings("desktop", multi.dir);
    try testing.expectEqual(@as(usize, 3), multi.pieces.len);
    try testing.expectEqual(@as(usize, 2), multi.pieces[0].file.read.sed.len);
    try testing.expectEqualStrings("----\n", multi.pieces[1].text);
    try testing.expectEqual(@as(?u32, null), multi.pieces[2].file.read.sed[0].last);
    try testing.expectEqual(@as(usize, 2), multi.fileCount());
}

test "lectura pura: head, tail, cat, nl -ba, cat -n | sed y awk NR" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqual(@as(u32, 40), (try gr.parseReadCommand(a, "head -n 40 a.zig")).?.pieces[0].file.read.head);
    try testing.expectEqual(@as(u32, 25), (try gr.parseReadCommand(a, "head -25 a.zig")).?.pieces[0].file.read.head);
    try testing.expectEqual(@as(u32, 10), (try gr.parseReadCommand(a, "head a.zig")).?.pieces[0].file.read.head);
    try testing.expectEqual(@as(u32, 30), (try gr.parseReadCommand(a, "tail -n 30 a.zig")).?.pieces[0].file.read.tail);
    try testing.expectEqual(@as(u32, 100), (try gr.parseReadCommand(a, "tail -n +100 a.zig")).?.pieces[0].file.read.tail_from);
    const cats = (try gr.parseReadCommand(a, "cat a.md b.md 2>/dev/null")).?;
    try testing.expectEqual(@as(usize, 2), cats.pieces.len);
    try testing.expect((try gr.parseReadCommand(a, "nl -ba src/x.py")).?.pieces[0].file.numbered);
    const piped = (try gr.parseReadCommand(a, "cat -n src/x.py | sed -n '10,20p'")).?;
    try testing.expect(piped.pieces[0].file.numbered);
    try testing.expectEqual(@as(u32, 10), piped.pieces[0].file.read.sed[0].first);
    const awk = (try gr.parseReadCommand(a, "awk 'NR>=2740 && NR<=2900' desktop/src-tauri/src/commands.rs")).?;
    try testing.expectEqual(@as(u32, 2740), awk.pieces[0].file.read.sed[0].first);
    try testing.expectEqual(@as(?u32, 2900), awk.pieces[0].file.read.sed[0].last);
}

test "no es lectura pura: pipes a otros comandos, redirecciones, globs, sed -i, variables" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{
        "sed -n '1,40p' a.rs | grep foo",
        "sed -n '1,40p' a.rs > /tmp/out",
        "sed -n '1,40p' src/*.rs",
        "sed -i 's/a/b/' a.rs",
        "sed -n '/fn main/,/^}/p' a.rs",
        "cat $FILE",
        "echo $HOME; cat a.rs",
        "ls; cat a.rs",
        "cargo test 2>&1 | tail -5",
        "awk '/enqueue_work/' a.rs",
        "echo hola",
        "head -n 5 a.rs b.rs",
    }) |cmd| {
        if (try gr.parseReadCommand(a, cmd)) |_| {
            std.debug.print("\n--- se tomó como lectura pura: {s}\n", .{cmd});
            return error.TestUnexpectedRead;
        }
    }
}

// ---------------------------------------------------------- reconstruct

test "la salida reconstruida es la del shell (sed, head, tail, numeradas, sin \\n final)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const content = "uno\ndos\ntres\ncuatro\ncinco\n";
    const fl = try gr.splitFileLines(a, content);
    try testing.expectEqual(@as(usize, 5), fl.lines.len);

    const cases = [_]struct { cmd: []const u8, want: []const u8 }{
        .{ .cmd = "sed -n '2,3p' f.txt", .want = "dos\ntres\n" },
        .{ .cmd = "sed -n '4,99p' f.txt", .want = "cuatro\ncinco\n" },
        .{ .cmd = "sed -n '3,1p' f.txt", .want = "tres\n" },
        .{ .cmd = "sed -n '4,5p;1p' f.txt", .want = "uno\ncuatro\ncinco\n" },
        .{ .cmd = "sed -n '1,2p;2,3p' f.txt", .want = "uno\ndos\ndos\ntres\n" },
        .{ .cmd = "head -n 2 f.txt", .want = "uno\ndos\n" },
        .{ .cmd = "tail -n 2 f.txt", .want = "cuatro\ncinco\n" },
        .{ .cmd = "tail -n +4 f.txt", .want = "cuatro\ncinco\n" },
        .{ .cmd = "nl -ba f.txt", .want = "     1\tuno\n     2\tdos\n     3\ttres\n     4\tcuatro\n     5\tcinco\n" },
        .{ .cmd = "sed -n '2,3p' f.txt; echo ---; head -n 1 f.txt", .want = "dos\ntres\n---\nuno\n" },
    };
    for (cases) |c| {
        const rc = (try gr.parseReadCommand(a, c.cmd)).?;
        var files = try a.alloc(?gr.FileLines, rc.pieces.len);
        for (rc.pieces, 0..) |p, i| files[i] = if (p == .file) fl else null;
        const rec = (try gr.reconstruct(a, rc, files)).?;
        try testing.expectEqualStrings(c.want, rec.text);
        try testing.expect(gr.sameOutput(std.mem.trimEnd(u8, c.want, "\n"), rec.text));
    }
    // Última línea sin `\n` seguida de más salida: no se reconstruye.
    const open = try gr.splitFileLines(a, "a\nb");
    const rc = (try gr.parseReadCommand(a, "cat f.txt; echo ---")).?;
    const files = [_]?gr.FileLines{ open, null };
    try testing.expect((try gr.reconstruct(a, rc, &files)) == null);
}

// ------------------------------------------------------------- ledger

test "ledger: una línea vista con el mismo texto y su llamada vigente" {
    var ledger: gr.Ledger = .{};
    defer ledger.deinit(testing.allocator);
    const c0 = try ledger.callIndex(testing.allocator, "call_a");
    try ledger.record(testing.allocator, "/r/src/a.rs", 10, "fn main() {", c0);
    try testing.expect(ledger.seen("/r/src/a.rs", 10, "fn main() {", &.{true}));
    try testing.expect(!ledger.seen("/r/src/a.rs", 10, "fn main(x: u8) {", &.{true}));
    try testing.expect(!ledger.seen("/r/src/a.rs", 10, "fn main() {", &.{false}));
    try testing.expect(!ledger.seen("/r/src/b.rs", 10, "fn main() {", &.{true}));
    try testing.expectEqual(c0, try ledger.callIndex(testing.allocator, "call_a"));
    try ledger.recordMap(testing.allocator, "/r/src/a.rs", c0);
    try testing.expect(ledger.mapSeen("/r/src/a.rs", &.{true}));
    try testing.expect(!ledger.mapSeen("/r/src/a.rs", &.{false}));
    ledger.clear(testing.allocator);
    try testing.expect(!ledger.seen("/r/src/a.rs", 10, "fn main() {", &.{true}));
}

fn planFor(a: std.mem.Allocator, cmd: []const u8, content: []const u8, ledger: *const gr.Ledger, valid: []const bool, map: ?gr.FileMap) !gr.Plan {
    const rc = (try gr.parseReadCommand(a, cmd)).?;
    const fl = try gr.splitFileLines(a, content);
    var files = try a.alloc(?gr.FileLines, rc.pieces.len);
    var infos = try a.alloc(?gr.FileInfo, rc.pieces.len);
    for (rc.pieces, 0..) |p, i| {
        files[i] = if (p == .file) fl else null;
        infos[i] = if (p == .file) .{ .key = "/r/src/view.tsx", .shown_path = p.file.path, .lines = fl.lines, .map = map } else null;
    }
    const rec = (try gr.reconstruct(a, rc, files)).?;
    return gr.plan(a, .{ .rc = rc, .rec = rec, .files = infos, .ledger = ledger, .valid = valid });
}

test "plan: un bloque de 12+ líneas ya visto y sin cambios no se repite" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const content = try numberedFile(a, 100);
    const fl = try gr.splitFileLines(a, content);
    var ledger: gr.Ledger = .{};
    const c0 = try ledger.callIndex(a, "call_1");
    var ln: u32 = 10;
    while (ln <= 40) : (ln += 1) try ledger.record(a, "/r/src/view.tsx", ln, fl.lines[ln - 1], c0);
    const p = try planFor(a, "sed -n '1,60p' src/view.tsx", content, &ledger, &.{true}, null);
    const text = p.text.?;
    try expectHas(text, "line 9 of the file\n[lines 10-40 of src/view.tsx unchanged since you read them above; not repeated]\nline 41 of the file");
    try expectLacks(text, "line 25 of the file");
    try testing.expectEqual(@as(u32, 31), p.deduped_lines);
    try testing.expectEqualStrings("dedupe", p.kinds[0]);
    // Lo que se muestra entra al ledger; lo omitido ya estaba.
    try testing.expectEqual(@as(usize, 29), p.shown.len);
    // Con la llamada fuera del contexto (compactación, rewind) se repite todo.
    const again = try planFor(a, "sed -n '1,60p' src/view.tsx", content, &ledger, &.{false}, null);
    try testing.expect(again.text == null);
    try testing.expectEqual(@as(usize, 60), again.shown.len);
}

test "plan: menos de 12 líneas repetidas o con el texto cambiado se muestran" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const content = try numberedFile(a, 50);
    const fl = try gr.splitFileLines(a, content);
    var ledger: gr.Ledger = .{};
    const c0 = try ledger.callIndex(a, "call_1");
    var ln: u32 = 5;
    while (ln <= 15) : (ln += 1) try ledger.record(a, "/r/src/view.tsx", ln, fl.lines[ln - 1], c0);
    ln = 20;
    while (ln <= 45) : (ln += 1) try ledger.record(a, "/r/src/view.tsx", ln, "old text", c0);
    const p = try planFor(a, "sed -n '1,50p' src/view.tsx", content, &ledger, &.{true}, null);
    try testing.expect(p.text == null);
    try testing.expectEqual(@as(u32, 0), p.deduped_lines);
}

test "plan: lo que no cabe se corta en líneas enteras, con el rango y el mapa de lo omitido" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var content: std.ArrayList(u8) = .empty;
    var i: usize = 1;
    while (i <= 400) : (i += 1) try content.print(a, "    const value_{d} = compute_something_long(argument_{d}, other_{d});\n", .{ i, i, i });
    const syms = [_]gr.Symbol{
        .{ .line = 3, .kind = "fn", .name = "early" },
        .{ .line = 250, .kind = "fn", .name = "renderRow", .sig = "(row: Row)" },
        .{ .line = 330, .kind = "fn", .name = "handleSave" },
    };
    const map: gr.FileMap = .{ .symbols = &syms, .source = .codegraph };
    var ledger: gr.Ledger = .{};
    const p = try planFor(a, "sed -n '1,400p' src/view.tsx", content.items, &ledger, &.{}, map);
    const text = p.text.?;
    try testing.expect(std.unicode.utf8CountCodepoints(text) catch 0 < 10_000);
    try expectHas(text, "[Grepy: output cut here to stay under the 10,000-character limit. Not shown: src/view.tsx lines ");
    try expectHas(text, "-400. Read the part you need with sed -n.]");
    try expectHas(text, "250 fn renderRow(row: Row)");
    try expectHas(text, "330 fn handleSave");
    try expectLacks(text, "fn early");
    // Ninguna línea cortada a la mitad.
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |l| {
        if (std.mem.startsWith(u8, l, "    const value_")) try testing.expect(std.mem.endsWith(u8, l, ");"));
    }
    try testing.expect(p.cut_lines > 0);
    try testing.expect(has(p.kinds[0], "cut"));
}

test "plan: mapa de lo que falta leer en un archivo largo, una sola vez" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const content = try numberedFile(a, 1200);
    var syms: std.ArrayList(gr.Symbol) = .empty;
    var s: u32 = 10;
    while (s < 1200) : (s += 90) try syms.append(a, .{ .line = s, .kind = "fn", .name = try std.fmt.allocPrint(a, "part{d}", .{s}) });
    const map: gr.FileMap = .{ .symbols = syms.items, .source = .codegraph };
    var ledger: gr.Ledger = .{};
    const p = try planFor(a, "sed -n '1,121p' src/view.tsx", content, &ledger, &.{}, map);
    const text = p.text.?;
    try expectHas(text, "line 121 of the file\n[Grepy map of src/view.tsx (1200 lines), the parts you have not read yet:]");
    try expectHas(text, "fn part190");
    try expectLacks(text, "fn part100\n"); // empieza dentro de lo leído
    try expectHas(text, "[Read only the parts you need: sed -n 'A,Bp' src/view.tsx (A = a line above).]");
    try testing.expectEqual(@as(usize, 1), p.maps.len);
    // Con el mapa ya en el contexto no se vuelve a adjuntar.
    const c0 = try ledger.callIndex(a, "call_1");
    try ledger.recordMap(a, "/r/src/view.tsx", c0);
    const again = try planFor(a, "sed -n '122,240p' src/view.tsx", content, &ledger, &.{true}, map);
    try testing.expect(again.text == null);
    // Archivo corto: nunca.
    const small = try numberedFile(a, 120);
    const ps = try planFor(a, "sed -n '1,40p' src/view.tsx", small, &ledger, &.{}, map);
    try testing.expect(ps.text == null);
}

// --------------------------------------------------------------- mapas

const codegraph_symbols_sample =
    \\**src/app/demo_recording.rs** — 38 symbols, used by 1 file: src/main.rs
    \\
    \\**Symbols**
    \\- `FPS` (variable) — :26
    \\- `record_demo` (function) () — :85
    \\- `run_demo` (function) (out: Option<PathBuf>, stills: Option<PathBuf>) — :100
    \\- `Recorder` (struct) — :691
    \\- `app` (method) (&mut self) -> &mut OxiApp — :703
    \\- `measure` (method) ( &mut self, label: &str, frames: usize, mut events: impl FnMut(usize, &mut OxiApp) -> Vec<Event>, ) — :744
    \\- `serde` (import) — :3
    \\
    \\> Drop `symbolsOnly` (or pass `offset`/`limit`) to read the source, like Read.
;

test "mapa de codegraph 1.6.x (salida real de node --file --symbols-only)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const map = (try gr.parseCodegraphSymbols(a, codegraph_symbols_sample)).?;
    try testing.expectEqual(gr.MapSource.codegraph, map.source);
    try testing.expectEqual(@as(usize, 6), map.symbols.len); // el import no cuenta
    try testing.expectEqualStrings("used by 1 file: src/main.rs", map.used_by);
    try testing.expectEqual(@as(u32, 26), map.symbols[0].line);
    try testing.expectEqualStrings("var", map.symbols[0].kind);
    try testing.expectEqualStrings("run_demo", map.symbols[2].name);
    try testing.expectEqualStrings("(out: Option<PathBuf>, stills: Option<PathBuf>)", map.symbols[2].sig);
    try testing.expectEqualStrings("( &mut self, label: &str, frames: usize, mut events: impl FnMut(usize, &mut OxiApp) -> Vec<Event>, )", map.symbols[5].sig);
    const full = try gr.formatFullMap(a, "src/app/demo_recording.rs", 1284, map);
    try expectHas(full, "src/app/demo_recording.rs — 1284 lines, 6 symbols, used by 1 file: src/main.rs\n");
    try expectHas(full, "  100 fn run_demo(out: Option<PathBuf>, stills: Option<PathBuf>)\n");
    try expectHas(full, "  691 struct Recorder\n");
    try expectHas(full, "Read a part: sed -n 'A,Bp' src/app/demo_recording.rs");
    try expectLacks(full, "symbolsOnly");
    try testing.expect((try gr.parseCodegraphSymbols(a, "Symbol not found: x")) == null);
}

const cbm_rows_sample =
    \\rows: 6  (cols: f.label f.name f.start_line f.end_line)
    \\  File grepy.zig "0" "0"
    \\  Variable Args "22" "38"
    \\  Function parseMode "40" "47"
    \\  Function buildCommand "119" "235"
    \\  Function bashSearchViolation "625" "803"
    \\  Variable std "12" "12"
    \\returned: 6
    \\total: 6
    \\has_more: false
;

test "mapa de cbm 0.12.1 (tabla real de query_graph con inicio y fin)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const map = (try gr.parseCbmSymbols(a, cbm_rows_sample)).?;
    try testing.expectEqual(@as(usize, 5), map.symbols.len); // sin la fila File
    try testing.expectEqual(@as(u32, 12), map.symbols[0].line);
    try testing.expectEqualStrings("parseMode", map.symbols[2].name);
    try testing.expectEqual(@as(u32, 47), map.symbols[2].end);
    const full = try gr.formatFullMap(a, "src/miniswe/grepy.zig", 803, map);
    try expectHas(full, "  119-235 fn buildCommand\n");
    try testing.expect((try gr.parseCbmSymbols(a, "Symbol not found")) == null);
}

test "mapa nativo (sin índice): Zig, Rust, TS, Python, Markdown, YAML y TOML" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Case = struct { path: []const u8, src: []const u8, want: []const []const u8 };
    const cases = [_]Case{
        .{ .path = "a.zig", .src = "const std = @import(\"std\");\npub const Args = struct {\n    x: u8,\n};\npub fn parse(a: []const u8) !Args {\n    return .{};\n}\nfn helper() void {}\n", .want = &.{ "struct Args", "fn parse", "fn helper" } },
        .{ .path = "a.rs", .src = "pub struct Recorder {\n}\nimpl Recorder {\n    pub fn shot(&mut self) {\n    }\n}\npub(crate) async fn run() {}\n", .want = &.{ "struct Recorder", "impl Recorder", "fn shot", "fn run" } },
        .{ .path = "a.tsx", .src = "export interface Props { a: string }\nexport default function MissingTab(props: Props) {\n  const onSave = async (row: Row) => {\n  };\n}\nexport class Store {}\ntype Row = { id: string };\n", .want = &.{ "interface Props", "fn MissingTab", "fn onSave", "class Store", "type Row" } },
        .{ .path = "a.py", .src = "class Queue:\n    def push(self, x):\n        pass\nasync def drain():\n    pass\n", .want = &.{ "class Queue", "fn push", "fn drain" } },
        .{ .path = "README.md", .src = "# Título\ntexto\n```\n# no es título\n```\n## Uso\n", .want = &.{ "# Título", "## Uso" } },
        .{ .path = "ci.yml", .src = "name: CI\non:\n  push:\njobs:\n  test:\n", .want = &.{ "key name", "key on", "key jobs" } },
        .{ .path = "Cargo.toml", .src = "[package]\nname = \"x\"\n[dependencies]\n", .want = &.{ "section [package]", "section [dependencies]" } },
    };
    for (cases) |c| {
        const fl = try gr.splitFileLines(a, c.src);
        const map = try gr.nativeSymbols(a, c.path, fl.lines);
        try testing.expectEqual(gr.MapSource.native, map.source);
        const full = try gr.formatFullMap(a, c.path, @intCast(fl.lines.len), map);
        for (c.want) |w| try expectHas(full, w);
    }
    // `# no es título` dentro de un bloque de código no cuenta.
    const fl = try gr.splitFileLines(a, cases[4].src);
    const md = try gr.nativeSymbols(a, "README.md", fl.lines);
    try testing.expectEqual(@as(usize, 2), md.symbols.len);
    try expectHas(try gr.formatFullMap(a, "x.rs", 3, md), "no code graph for this file");
}

// ------------------------------------------------------ salidas de Grepy

test "lo que muestran exact (matches y contexto) y codegraph node, para el ledger" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const exact =
        \\src/sync-core.rs-118-    let pending = load();
        \\src/sync-core.rs:119:    replay_op(&pending)?;
        \\src/sync-core.rs-120-    Ok(())
        \\--
        \\src/a.ts:7:const x = 1;
        \\[Grepy: showing 2 of 2 matches]
    ;
    const lines = try gr.exactShownLines(a, exact);
    try testing.expectEqual(@as(usize, 4), lines.len);
    try testing.expectEqualStrings("src/sync-core.rs", lines[0].path);
    try testing.expectEqual(@as(u32, 118), lines[0].line);
    try testing.expectEqualStrings("    let pending = load();", lines[0].text);
    try testing.expectEqual(@as(u32, 119), lines[1].line);
    try testing.expectEqualStrings("    replay_op(&pending)?;", lines[1].text);
    try testing.expectEqualStrings("src/a.ts", lines[3].path);

    const node = "**record_demo** (function)\n\n**Location:** src/app/demo_recording.rs:85\n**Signature:** `()`\n\n" ++
        "```rust\n85\tfn record_demo() {\n86\t    let out = PathBuf::from(\"x\");\n87\t}\n```\n" ++
        "**Calls →** run_demo (src/app/demo_recording.rs:100)";
    const nl = try gr.nodeShownLines(a, node);
    try testing.expectEqual(@as(usize, 3), nl.len);
    try testing.expectEqualStrings("src/app/demo_recording.rs", nl[0].path);
    try testing.expectEqual(@as(u32, 86), nl[1].line);
    try testing.expectEqualStrings("    let out = PathBuf::from(\"x\");", nl[1].text);
}

// --------------------------------------------------------------- pistas

test "pista de exact: buscar una definición conocida → graph node" {
    try testing.expectEqualStrings("validate_missing_status", gr.definitionSearchName("fn validate_missing_status").?);
    try testing.expectEqualStrings("update_missing", gr.definitionSearchName("fn (update_missing|remove_missing)").?);
    try testing.expectEqualStrings("drain", gr.definitionSearchName("(fn|def) drain").?);
    try testing.expectEqualStrings("drain", gr.definitionSearchName("(pub )?fn drain").?);
    try testing.expectEqualStrings("MissingTab", gr.definitionSearchName("function MissingTab").?);
    try testing.expectEqualStrings("Recorder", gr.definitionSearchName("struct\\s+Recorder").?);
    try testing.expect(gr.definitionSearchName("validate_missing_status") == null);
    try testing.expect(gr.definitionSearchName("tempId|temp_id|remap") == null);
    try testing.expect(gr.definitionSearchName("fn") == null);
    try testing.expect(gr.definitionSearchName("function () {") == null);
}

test "pista de exact: palabras adivinadas o 0 resultados en prosa → concept" {
    try testing.expect(gr.guessingWords("retry|backoff|reintento"));
    try testing.expect(gr.guessingWords("(rollback|revert|undo)"));
    try testing.expect(!gr.guessingWords("tempId|temp_id|remap"));
    try testing.expect(!gr.guessingWords("update_missing|remove_missing|add_missing"));
    try testing.expect(!gr.guessingWords("retry|backoff"));
    try testing.expect(gr.plainPhrase("límite de uso"));
    try testing.expect(gr.plainPhrase("rate limit exceeded"));
    try testing.expect(!gr.plainPhrase("rate_limit"));
    try testing.expect(!gr.plainPhrase("Could not read credits configuration."));
    try testing.expect(!gr.plainPhrase("retry"));
}

test "graph node con una ruta: reconoce archivos y no símbolos" {
    for ([_][]const u8{ "src/app/demo_recording.rs", "main.zig", "desktop/src/components/Stock.tsx", "README.md", "ci.yml", "./src/x.py" }) |q| {
        if (!gr.looksLikeFilePath(q)) {
            std.debug.print("\n--- no se reconoció como archivo: {s}\n", .{q});
            return error.TestExpectedFile;
        }
    }
    for ([_][]const u8{ "Recorder::shot", "Recorder.shot", "run_demo", "fn main", "src/*.rs", "-rf", "a b.rs", "MissingTab" }) |q| {
        if (gr.looksLikeFilePath(q)) {
            std.debug.print("\n--- se tomó como archivo: {s}\n", .{q});
            return error.TestUnexpectedFile;
        }
    }
}

// ------------------------------------------- graph node con una ruta

const grepy = miniswe.grepy;
const shape = miniswe.grepy_shape;

test "graph node con una ruta arma el mapa con el motor que conoce el archivo" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const node_rs: grepy.Args = .{ .query = "src/app/demo_recording.rs", .mode = .graph, .graph_op = .node };
    try testing.expect(grepy.isFileMap(node_rs));
    try testing.expectEqualStrings("codegraph node --file 'src/app/demo_recording.rs' --symbols-only", try grepy.buildCommandWith(a, node_rs, .{ .codegraph_ready = true }));
    // Sin op también es el mapa (la op por omisión, impact, no aplica a un archivo).
    const no_op: grepy.Args = .{ .query = "src/app/demo_recording.rs", .mode = .graph };
    try testing.expect(grepy.isFileMap(no_op));
    // Zig: cbm, con inicio y fin.
    const zig: grepy.Args = .{ .query = "src/miniswe/grepy.zig", .mode = .graph, .graph_op = .node };
    const cbm_cmd = try grepy.buildCommandWith(a, zig, .{ .codegraph_ready = true, .cbm_ready = true, .cbm = .{ .bin = "cbm", .project = "grepy-abc" } });
    try expectHas(cbm_cmd, "query_graph --project 'grepy-abc' --query ");
    try expectHas(cbm_cmd, "f.file_path = '\\''src/miniswe/grepy.zig'\\''");
    try expectHas(cbm_cmd, "f.start_line, f.end_line");
    // Sin índice: el arnés arma el mapa del contenido.
    try testing.expectEqualStrings("cat -- 'src/miniswe/grepy.zig'", try grepy.buildCommandWith(a, zig, .{ .codegraph_ready = false, .cbm_ready = false }));
    try testing.expectEqualStrings("cat -- 'docs/PLAN.md'", try grepy.buildCommandWith(a, .{ .query = "docs/PLAN.md", .mode = .graph, .graph_op = .node }, .{ .codegraph_ready = true }));
    try testing.expectEqualStrings("graph map 'src/app/demo_recording.rs'", try grepy.displayLabel(a, node_rs));
    // Un símbolo sigue siendo un símbolo; affected sigue recibiendo su ruta.
    try testing.expect(!grepy.isFileMap(.{ .query = "Recorder::shot", .mode = .graph, .graph_op = .node }));
    try testing.expect(!grepy.isFileMap(.{ .query = "src/a.rs", .mode = .graph, .graph_op = .affected }));
    try testing.expect(!grepy.isFileMap(.{ .query = "src/a.rs", .mode = .exact }));
}

test "postPlan del mapa: su forma propia, sin contraste ni cbm de respaldo ni frescura" {
    const p = shape.postPlan(.{ .mode = "graph", .engine = "codegraph", .op = "map", .text = "Symbol not found" });
    try testing.expectEqual(shape.Shape.file_map, p.shape);
    try testing.expect(!p.contrast and !p.cbm_fallback and !p.rust_via_cbm and !p.outside_check);
    try testing.expectEqual(shape.Freshness.none, p.freshness);
    try testing.expect(p.budget_graph);
}

test "el mapa del motor solo vale si describe el contenido actual" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src = "fn a() {}\nfn b() {}\nfn c() {}\nfn d() {}\nfn e() {}\n";
    const fl = try gr.splitFileLines(a, src);
    const good = [_]gr.Symbol{ .{ .line = 1, .kind = "fn", .name = "a" }, .{ .line = 3, .kind = "fn", .name = "c" } };
    try testing.expect(gr.mapMatchesContent(.{ .symbols = &good, .source = .codegraph }, fl.lines));
    // Índice de antes de una edición: los símbolos ya no están en su línea.
    const stale = [_]gr.Symbol{ .{ .line = 2, .kind = "fn", .name = "a" }, .{ .line = 4, .kind = "fn", .name = "c" } };
    try testing.expect(!gr.mapMatchesContent(.{ .symbols = &stale, .source = .codegraph }, fl.lines));
    const map = try gr.fileMapFor(a, "codegraph", "**x.rs** — 2 symbols\n- `a` (function) () — :2\n- `c` (function) () — :4\n", "x.rs", fl.lines);
    try testing.expectEqual(gr.MapSource.native, map.source);
    try testing.expectEqual(@as(usize, 5), map.symbols.len);
}

// ---------------------------------------------------- veto (hallazgo 4)

test "veto: sed/awk/perl con un patrón sobre varios archivos o un glob es buscar" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = "/r/proj";
    const vetoed = [_][2][]const u8{
        .{ "sed -n '/tests JS\\|test:/p' .github/workflows/*.yml", "sed" },
        .{ "awk '/enqueue_work/' src/a.rs src/b.rs", "awk" },
        .{ "perl -ne 'print if /tempId/' src/a.ts src/b.ts", "perl" },
        .{ "cd desktop && sed -n '/invoke(/p' src/*.ts", "sed" },
    };
    for (vetoed) |c| {
        const got = (try grepy.bashSearchViolationIn(a, c[0], root)) orelse {
            std.debug.print("\n--- no se vetó: {s}\n", .{c[0]});
            return error.TestExpectedVeto;
        };
        try testing.expectEqualStrings(c[1], got);
    }
    const allowed = [_][]const u8{
        "sed -n '/^\\[features\\]/,/^\\[/p' Cargo.toml",
        "awk '/#\\[cfg\\(test\\)\\]/{f=1} f' src/routes.rs",
        "sed -n '1,40p' src/a.rs",
        "sed -i '/debug/d' src/*.rs",
        "perl -pi -e 's/a/b/' src/*.rs",
        "sed 's/a/b/' a.txt b.txt",
        "cat a.log | sed -n '/ERROR/p'",
        "awk '{print $1}' a.txt b.txt",
        "sed -n '/ERROR/p' /tmp/logs/*.log",
    };
    for (allowed) |cmd| {
        if (try grepy.bashSearchViolationIn(a, cmd, root)) |bin| {
            std.debug.print("\n--- se vetó ({s}): {s}\n", .{ bin, cmd });
            return error.TestUnexpectedVeto;
        }
    }
}

test "graph node con un código ya leído y sin cambios: el bloque no se repite, la traza sí" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var node: std.ArrayList(u8) = .empty;
    try node.appendSlice(a, "**run** (function)\n\n**Location:** src/run.rs:10\n**Signature:** `()`\n\n```rust\n");
    var ln: u32 = 10;
    while (ln < 30) : (ln += 1) try node.print(a, "{d}\t    step_{d}();\n", .{ ln, ln });
    try node.appendSlice(a, "```\n**Trail — codegraph_node any of these to follow it (no Read needed)**\n**Calls →** step_10 (src/run.rs:40)\n");
    var ledger: gr.Ledger = .{};
    const c0 = try ledger.callIndex(a, "read_1");
    ln = 10;
    while (ln < 30) : (ln += 1) try ledger.record(a, "/root/src/run.rs", ln, try std.fmt.allocPrint(a, "    step_{d}();", .{ln}), c0);
    const out = (try gr.dedupeNodeSource(a, node.items, "/root", &ledger, &.{true})).?;
    try expectHas(out, "**Location:** src/run.rs:10\n");
    try expectHas(out, "[source lines 10-29 of src/run.rs unchanged since you read them above; not repeated]\n");
    try expectHas(out, "**Calls →** step_10 (src/run.rs:40)");
    try expectLacks(out, "step_15();");
    // Una línea cambiada (o la llamada fuera del contexto): el bloque va entero.
    try ledger.record(a, "/root/src/run.rs", 15, "    old();", c0);
    try testing.expect((try gr.dedupeNodeSource(a, node.items, "/root", &ledger, &.{true})) == null);
    try testing.expect((try gr.dedupeNodeSource(a, node.items, "/root", &ledger, &.{false})) == null);
}

test "reparaciones Grepy read: Dockerfile/Makefile como rutas, Module de archivo fuera del mapa y dedupe de cbm node" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Archivos conocidos sin extensión y extensiones de config comunes.
    for ([_][]const u8{ "Makefile", "Dockerfile", "docker/Containerfile", "Justfile", "config/app.conf", ".env", "flake.nix", "notes.txt" }) |q| {
        if (!gr.looksLikeFilePath(q)) {
            std.debug.print("\n--- debió reconocerse como archivo: {s}\n", .{q});
            return error.TestExpectedFile;
        }
    }
    try testing.expect(!gr.looksLikeFilePath("Recorder::shot"));
    try testing.expect(!gr.looksLikeFilePath("run_demo"));

    // parseCbmSymbols descarta el nodo `Module` del propio archivo pero conserva `mod tests`.
    const cbm_with_mod =
        \\rows: 4  (cols: f.label f.name f.start_line f.end_line)
        \\  File comfyui.rs "0" "0"
        \\  Module src/api/handlers/comfyui.rs "1" "82"
        \\  Module tests "40" "80"
        \\  Function run "10" "35"
        \\returned: 4
    ;
    const mmap = (try gr.parseCbmSymbols(a, cbm_with_mod)).?;
    try testing.expectEqual(@as(usize, 2), mmap.symbols.len);
    try testing.expectEqualStrings("run", mmap.symbols[0].name);
    try testing.expectEqualStrings("tests", mmap.symbols[1].name);

    // nodeShownLines y dedupeNodeSource entienden bloques YAML `source: |` de cbm
    // (numerados o sin numerar) y omiten bloques `source_mode: outline`.
    const cbm_node = "name: long_fn\nfile_path: src/a.rs\nstart_line: 10\nend_line: 24\nsource_mode: full\nsource: |\n" ++
        "  10\tfn long_fn() {\n" ++
        "  11\t    let a = 1;\n  12\t    let b = 2;\n  13\t    let c = 3;\n  14\t    let d = 4;\n" ++
        "  15\t    let e = 5;\n  16\t    let f = 6;\n  17\t    let g = 7;\n  18\t    let h = 8;\n" ++
        "  19\t    let i = 9;\n  20\t    let j = 10;\n  21\t}\nmatch_method: suffix\ncallers: 1\n";
    const clines = try gr.nodeShownLines(a, cbm_node);
    try testing.expectEqual(@as(usize, 12), clines.len);
    try testing.expectEqualStrings("src/a.rs", clines[0].path);
    try testing.expectEqual(@as(u32, 10), clines[0].line);
    try testing.expectEqualStrings("fn long_fn() {", clines[0].text);

    var cledger: gr.Ledger = .{};
    const cid = try cledger.callIndex(a, "c_read");
    for (clines) |cl| try cledger.record(a, "/root/src/a.rs", cl.line, cl.text, cid);
    const ded = (try gr.dedupeNodeSource(a, cbm_node, "/root", &cledger, &.{true})).?;
    try expectHas(ded, "file_path: src/a.rs\n");
    try expectHas(ded, "  [source lines 10-21 of src/a.rs unchanged since you read them above; not repeated]\n");
    try expectHas(ded, "callers: 1\n");
    try expectLacks(ded, "let e = 5;");

    const cbm_outline = "file_path: src/a.rs\nstart_line: 1\nsource_mode: outline\nsource: |\n  fn a()\n";
    try testing.expectEqual(@as(usize, 0), (try gr.nodeShownLines(a, cbm_outline)).len);
}
