//! CONTRATO unit:aider-edit-check — AIDER F1 + F5: revisión de sintaxis del
//! archivo editado (2026-11-01).
//!
//! Con la bandera AIDER (MSWEA_AIDER) encendida, después de que un comando
//! bash edita archivos el arnés revisa la sintaxis de cada archivo Zig,
//! Python, JS o JSON editado y anexa a la observación de ESE comando solo los
//! errores NUEVOS respecto del contenido de antes (aider hace lo mismo con su
//! linter tras cada edición). Módulo `aider.edit_check`:
//! - `langFor`: qué archivos se revisan (.zig, .py, .js/.mjs/.cjs, .json); no
//!   .ts/.tsx/.jsonc ni los JSON con comentarios conocidos (tsconfig, .vscode);
//! - parsers PUROS sobre salidas REALES capturadas en esta máquina
//!   (zig 0.17.0 ast-check, python 3.14 ast.parse, node v26.7.0 --check);
//! - el filtro de ruido de AstGen: lo que produce una edición a medias
//!   (unused …, pointless discard of …, local variable is never mutated) no
//!   viaja; los errores de parseo y el resto (identificador no declarado,
//!   sombra, duplicados) sí;
//! - `newIssues`: multiconjunto de mensajes sin línea/columna (un error que
//!   solo se movió de línea no es nuevo; dos iguales donde había uno, sí);
//! - `checkJson` en proceso con std.json (línea y columna del scanner);
//! - `renderNote`: un bloque compacto en inglés por archivo, a lo sumo 5
//!   errores, con la línea de código recortada; sin etiquetas (las pone el
//!   que llama);
//! - `runCheck`/`checkEdit` de punta a punta con los binarios reales (se
//!   saltan si faltan): null si no hay binario, si vence el plazo, si la
//!   salida no se entiende o si el contenido pasa de 1 MiB; nunca escriben en
//!   el proyecto ni dejan .zig-cache, __pycache__ o temporales;
//! - F5: `contentKey` + `Ledger`: a lo sumo 3 notas por turno (max_reflections
//!   de aider) y nunca dos veces la misma nota para el mismo archivo+contenido.
const std = @import("std");
const miniswe = @import("miniswe");
const ec = miniswe.aider.edit_check;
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

fn expectIssue(issue: ec.Issue, line: u32, col: u32, message: []const u8) !void {
    try testing.expectEqual(line, issue.line);
    try testing.expectEqual(col, issue.col);
    try testing.expectEqualStrings(message, issue.message);
}

fn requireChecker(a: std.mem.Allocator, lang: ec.Lang) !void {
    if (!ec.checkerAvailable(a, lang)) return error.SkipZigTest;
}

/// Entorno mínimo (terminado en null) con el PATH dado.
fn envWithPath(a: std.mem.Allocator, path: []const u8) ![]const ?[*:0]const u8 {
    const entry = try std.fmt.allocPrintSentinel(a, "PATH={s}", .{path}, 0);
    const env = try a.alloc(?[*:0]const u8, 2);
    env[0] = entry.ptr;
    env[1] = null;
    return env;
}

fn countTmpLeftovers() !usize {
    var dir = std.Io.Dir.cwd().openDir(testing.io, "/tmp", .{ .iterate = true }) catch return 0;
    defer dir.close(testing.io);
    var it = dir.iterate();
    var n: usize = 0;
    while (try it.next(testing.io)) |entry| {
        if (std.mem.startsWith(u8, entry.name, ec.temp_prefix)) n += 1;
    }
    return n;
}

fn repeated(a: std.mem.Allocator, c: u8, n: usize) ![]const u8 {
    const s = try a.alloc(u8, n);
    @memset(s, c);
    return s;
}

fn elapsedMs(start: f64) f64 {
    return (miniswe.fsutil.nowF64() - start) * 1000.0;
}

// ---------------------------------------------------------------- fixtures
// Salidas REALES capturadas el 2026-11-01 (zig 0.17.0, Python 3.14.7,
// node v26.7.0) con `zig ast-check --color off < f`, el one-liner de
// `ec.python_check_code` y `node --check --input-type=… < f` (2>&1).

/// `const x = 1` sin punto y coma (parse error).
const zig_parse_out =
    \\<stdin>:4:16: error: expected ';' after statement
    \\    const x = 1
    \\               ^
    \\
;

/// Bloque sin cerrar: el error cae en el EOF y la línea fuente es vacía.
const zig_eof_out =
    \\<stdin>:4:1: error: expected statement, found 'EOF'
    \\
    \\^
    \\
;

/// Un archivo con todo el ruido de AstGen y un solo error real (24:12),
/// con notas con y sin línea fuente.
const zig_mix_out =
    \\<stdin>:4:9: error: pointless discard of function parameter
    \\    _ = p;
    \\        ^
    \\<stdin>:5:12: note: used here
    \\    return p;
    \\           ^
    \\<stdin>:8:6: error: unused function parameter
    \\fn b(q: u32) void {}
    \\     ^
    \\<stdin>:11:9: error: local variable is never mutated
    \\    var m: u32 = 1;
    \\        ^
    \\<stdin>:11:9: note: consider using 'const'
    \\<stdin>:16:11: error: unused local constant
    \\    const k = 2;
    \\          ^
    \\<stdin>:20:22: error: unused capture
    \\    for ([_]u32{1}) |it| {}
    \\                     ^~
    \\<stdin>:24:12: error: use of undeclared identifier 'missing_name'
    \\    return missing_name;
    \\           ^~~~~~~~~~~~
    \\<stdin>:28:5: error: unused block label
    \\    blk: {
    \\    ^~~
    \\
;

/// Sombra de una declaración + duplicado: errores reales, se conservan.
const zig_real_out =
    \\<stdin>:3:11: error: local constant shadows declaration of 'x'
    \\    const x = 2;
    \\          ^
    \\<stdin>:1:1: note: declared here
    \\const x = 1;
    \\^~~~~~~~~~~
    \\<stdin>:1:4: error: duplicate struct member name 'f'
    \\fn f() void {}
    \\   ^
    \\<stdin>:2:4: note: duplicate name here
    \\fn f() void {}
    \\   ^
    \\
;

const node_cjs_bad_out =
    \\[stdin]:2
    \\  return x +;
    \\            ^
    \\
    \\SyntaxError: Unexpected token ';'
    \\    at wrapSafe (node:internal/modules/cjs/loader:1866:18)
    \\    at checkSyntax (node:internal/main/check_syntax:76:3)
    \\    at node:internal/main/check_syntax:45:5
    \\    at ReadStream.<anonymous> (node:internal/process/execution:237:5)
    \\    at ReadStream.emit (node:events:514:20)
    \\    at endReadableNT (node:internal/streams/readable:1772:12)
    \\    at process.processTicksAndRejections (node:internal/process/task_queues:90:21)
    \\
    \\Node.js v26.7.0
    \\
;

/// Un módulo ES revisado como CommonJS: el aviso de node va antes.
const node_esm_as_cjs_out =
    \\(node:98441) Warning: Failed to load the ES module: [stdin]. Make sure to set "type": "module" in the nearest package.json file or use the .mjs extension.
    \\(Use `node --trace-warnings ...` to show where the warning was created)
    \\[stdin]:1
    \\import fs from "fs";
    \\^^^^^^
    \\
    \\SyntaxError: Cannot use import statement outside a module
    \\    at wrapSafe (node:internal/modules/cjs/loader:1866:18)
    \\    at checkSyntax (node:internal/main/check_syntax:76:3)
    \\    at node:internal/main/check_syntax:45:5
    \\    at ReadStream.<anonymous> (node:internal/process/execution:237:5)
    \\    at ReadStream.emit (node:events:514:20)
    \\    at endReadableNT (node:internal/streams/readable:1772:12)
    \\    at process.processTicksAndRejections (node:internal/process/task_queues:90:21)
    \\
    \\Node.js v26.7.0
    \\
;

const node_esm_bad_out =
    \\[stdin]:2
    \\export const a = 1 +;
    \\                    ^
    \\
    \\SyntaxError: Unexpected token ';'
    \\    at checkSyntax (node:internal/main/check_syntax:72:5)
    \\    at node:internal/main/check_syntax:45:5
    \\    at ReadStream.<anonymous> (node:internal/process/execution:237:5)
    \\    at ReadStream.emit (node:events:514:20)
    \\    at endReadableNT (node:internal/streams/readable:1772:12)
    \\    at process.processTicksAndRejections (node:internal/process/task_queues:90:21)
    \\
    \\Node.js v26.7.0
    \\
;

/// Objeto sin cerrar al final del archivo: sin línea fuente ni caret.
const node_eof_out =
    \\[stdin]:3
    \\
    \\
    \\
    \\SyntaxError: Unexpected end of input
    \\    at wrapSafe (node:internal/modules/cjs/loader:1866:18)
    \\    at checkSyntax (node:internal/main/check_syntax:76:3)
    \\
    \\Node.js v26.7.0
    \\
;

// ---------------------------------------------------------------- langFor

test "langFor: .zig, .py, .js/.mjs/.cjs y .json; ni TypeScript ni JSONC" {
    try testing.expectEqual(@as(?ec.Lang, .zig), ec.langFor("src/miniswe/aider/edit_check.zig"));
    try testing.expectEqual(@as(?ec.Lang, .python), ec.langFor("tools/a.py"));
    try testing.expectEqual(@as(?ec.Lang, .javascript), ec.langFor("web/app.js"));
    try testing.expectEqual(@as(?ec.Lang, .javascript), ec.langFor("web/app.mjs"));
    try testing.expectEqual(@as(?ec.Lang, .javascript), ec.langFor("web/app.cjs"));
    try testing.expectEqual(@as(?ec.Lang, .json), ec.langFor("package.json"));
    try testing.expectEqual(@as(?ec.Lang, .json), ec.langFor("/abs/data/Config.JSON"));
    try testing.expectEqual(@as(?ec.Lang, null), ec.langFor("web/app.ts"));
    try testing.expectEqual(@as(?ec.Lang, null), ec.langFor("web/app.tsx"));
    try testing.expectEqual(@as(?ec.Lang, null), ec.langFor("web/app.jsx"));
    try testing.expectEqual(@as(?ec.Lang, null), ec.langFor("settings.jsonc"));
    try testing.expectEqual(@as(?ec.Lang, null), ec.langFor("build.zig.zon"));
    try testing.expectEqual(@as(?ec.Lang, null), ec.langFor("README.md"));
    try testing.expectEqual(@as(?ec.Lang, null), ec.langFor("Makefile"));
    try testing.expectEqual(@as(?ec.Lang, null), ec.langFor(".py"));
    // JSON con comentarios por convención: un error de "comentario" sería ruido.
    try testing.expectEqual(@as(?ec.Lang, null), ec.langFor("tsconfig.json"));
    try testing.expectEqual(@as(?ec.Lang, null), ec.langFor("web/tsconfig.app.json"));
    try testing.expectEqual(@as(?ec.Lang, null), ec.langFor("jsconfig.json"));
    try testing.expectEqual(@as(?ec.Lang, null), ec.langFor(".vscode/settings.json"));
    try testing.expectEqual(@as(?ec.Lang, null), ec.langFor("a/.devcontainer/devcontainer.json"));
}

// ---------------------------------------------------------------- parsers

test "parseZigAstCheck: error de parseo real, con y sin línea fuente" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const one = try ec.parseZigAstCheck(a, zig_parse_out);
    try testing.expectEqual(@as(usize, 1), one.len);
    try expectIssue(one[0], 4, 16, "expected ';' after statement");

    const eof = try ec.parseZigAstCheck(a, zig_eof_out);
    try testing.expectEqual(@as(usize, 1), eof.len);
    try expectIssue(eof[0], 4, 1, "expected statement, found 'EOF'");

    try testing.expectEqual(@as(usize, 0), (try ec.parseZigAstCheck(a, "")).len);
}

test "parseZigAstCheck: descarta el ruido de AstGen, las notas y las líneas fuente" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const mix = try ec.parseZigAstCheck(a, zig_mix_out);
    try testing.expectEqual(@as(usize, 1), mix.len);
    try expectIssue(mix[0], 24, 12, "use of undeclared identifier 'missing_name'");

    const real = try ec.parseZigAstCheck(a, zig_real_out);
    try testing.expectEqual(@as(usize, 2), real.len);
    try expectIssue(real[0], 3, 11, "local constant shadows declaration of 'x'");
    try expectIssue(real[1], 1, 4, "duplicate struct member name 'f'");

    // Una línea fuente que se parece a un encabezado no cuenta: va detrás
    // de un encabezado y antes de su caret.
    const tricky =
        \\<stdin>:2:12: error: use of undeclared identifier 'y'
        \\x:1:1: error: fake
        \\           ^
        \\
    ;
    const t = try ec.parseZigAstCheck(a, tricky);
    try testing.expectEqual(@as(usize, 1), t.len);
    try expectIssue(t[0], 2, 12, "use of undeclared identifier 'y'");
}

test "isZigNoise: lo que deja una edición a medias, nada más" {
    const noise = [_][]const u8{
        "unused local constant",
        "unused local variable",
        "unused function parameter",
        "unused capture",
        "unused block label",
        "unused while loop label",
        "local variable is never mutated",
        "pointless discard of function parameter",
        "pointless discard of local constant",
    };
    for (noise) |m| try testing.expect(ec.isZigNoise(m));
    const real = [_][]const u8{
        "expected ';' after statement",
        "use of undeclared identifier 'unused'",
        "local constant shadows declaration of 'x'",
        "unnecessary discard",
        "duplicate struct member name 'f'",
    };
    for (real) |m| try testing.expect(!ec.isZigNoise(m));
}

test "parsePythonCheck: la salida del one-liner (línea:col:mensaje)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const colon = try ec.parsePythonCheck(a, "1:9:expected ':'\n");
    try testing.expectEqual(@as(usize, 1), colon.len);
    try expectIssue(colon[0], 1, 9, "expected ':'");

    const indent = try ec.parsePythonCheck(a, "2:1:expected an indented block after function definition on line 1\n");
    try expectIssue(indent[0], 2, 1, "expected an indented block after function definition on line 1");

    const never = try ec.parsePythonCheck(a, "1:5:'[' was never closed\n");
    try expectIssue(never[0], 1, 5, "'[' was never closed");

    const nul = try ec.parsePythonCheck(a, "0:0:source code string cannot contain null bytes\n");
    try expectIssue(nul[0], 0, 0, "source code string cannot contain null bytes");

    try testing.expectEqual(@as(usize, 0), (try ec.parsePythonCheck(a, "")).len);
    try testing.expectEqual(@as(usize, 0), (try ec.parsePythonCheck(a, "Traceback (most recent call last):\n  File x\nRecursionError: deep\n")).len);
    // El one-liner no compila: solo ast.parse, sin __pycache__.
    try expectHas(ec.python_check_code, "ast.parse");
    try expectLacks(ec.python_check_code, "compile(");
    try expectLacks(ec.python_check_code, "'");
}

test "parseNodeCheck: ubicación [stdin]:N, columna del caret y mensaje" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bad = try ec.parseNodeCheck(a, node_cjs_bad_out);
    try testing.expectEqual(@as(usize, 1), bad.len);
    try expectIssue(bad[0], 2, 13, "Unexpected token ';'");

    const esm = try ec.parseNodeCheck(a, node_esm_as_cjs_out);
    try testing.expectEqual(@as(usize, 1), esm.len);
    try expectIssue(esm[0], 1, 1, "Cannot use import statement outside a module");
    try testing.expect(ec.isEsmOnlyError(esm[0].message));
    try testing.expect(!ec.isEsmOnlyError(bad[0].message));
    try testing.expect(ec.isEsmOnlyError("Unexpected token 'export'"));
    try testing.expect(ec.isEsmOnlyError("Cannot use 'import.meta' outside a module"));
    try testing.expect(ec.isEsmOnlyError("await is only valid in async functions and the top level bodies of modules"));

    const mod = try ec.parseNodeCheck(a, node_esm_bad_out);
    try expectIssue(mod[0], 2, 21, "Unexpected token ';'");

    const eof = try ec.parseNodeCheck(a, node_eof_out);
    try testing.expectEqual(@as(usize, 1), eof.len);
    try expectIssue(eof[0], 3, 0, "Unexpected end of input");

    try testing.expectEqual(@as(usize, 0), (try ec.parseNodeCheck(a, "")).len);
    try testing.expectEqual(@as(usize, 0), (try ec.parseNodeCheck(a, "node: bad option: --nope\n")).len);
}

// ---------------------------------------------------------------- newIssues

test "newIssues: multiconjunto de mensajes sin línea ni columna" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const before = [_]ec.Issue{
        .{ .line = 2, .col = 12, .message = "use of undeclared identifier 'foo'" },
        .{ .line = 9, .col = 1, .message = "use of undeclared identifier 'foo'" },
        .{ .line = 30, .col = 5, .message = "use of undeclared identifier 'bar'" },
    };
    const after = [_]ec.Issue{
        // las mismas dos 'foo', movidas de línea: no son nuevas…
        .{ .line = 4, .col = 12, .message = "use of undeclared identifier 'foo'" },
        .{ .line = 11, .col = 1, .message = "use of undeclared identifier 'foo'" },
        // …una tercera sí…
        .{ .line = 20, .col = 3, .message = "use of undeclared identifier 'foo'" },
        // …y un mensaje que no estaba.
        .{ .line = 21, .col = 1, .message = "expected ';' after statement" },
    };
    const fresh = try ec.newIssues(a, &before, &after);
    try testing.expectEqual(@as(usize, 2), fresh.len);
    try expectIssue(fresh[0], 20, 3, "use of undeclared identifier 'foo'");
    try expectIssue(fresh[1], 21, 1, "expected ';' after statement");

    // Sin línea base (archivo nuevo): todo es nuevo.
    try testing.expectEqual(@as(usize, 4), (try ec.newIssues(a, &.{}, &after)).len);
    // Sin errores después: nada.
    try testing.expectEqual(@as(usize, 0), (try ec.newIssues(a, &before, &.{})).len);

    // Un número de línea DENTRO del mensaje (Python) tampoco hace nuevo un
    // error que solo se movió.
    const py_before = [_]ec.Issue{.{ .line = 2, .col = 1, .message = "expected an indented block after function definition on line 1" }};
    const py_after = [_]ec.Issue{.{ .line = 8, .col = 1, .message = "expected an indented block after function definition on line 7" }};
    try testing.expectEqual(@as(usize, 0), (try ec.newIssues(a, &py_before, &py_after)).len);
    // Pero los dígitos de un identificador sí distinguen.
    const id_before = [_]ec.Issue{.{ .line = 1, .col = 1, .message = "use of undeclared identifier 'x1'" }};
    const id_after = [_]ec.Issue{.{ .line = 1, .col = 1, .message = "use of undeclared identifier 'x2'" }};
    try testing.expectEqual(@as(usize, 1), (try ec.newIssues(a, &id_before, &id_after)).len);
}

// ---------------------------------------------------------------- JSON

test "checkJson: en proceso, con línea y columna del scanner" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqual(@as(usize, 0), (try ec.checkJson(a, "{\n  \"a\": [1, 2, {\"b\": null}],\n  \"c\": \"x\"\n}\n")).len);

    const trailing = try ec.checkJson(a, "{\n  \"a\": 1,\n  \"b\": 2,\n}\n");
    try testing.expectEqual(@as(usize, 1), trailing.len);
    try expectIssue(trailing[0], 4, 1, "trailing comma before '}'");

    const missing = try ec.checkJson(a, "{\n  \"a\": 1\n  \"b\": 2\n}\n");
    try expectIssue(missing[0], 3, 3, "missing comma before '\"'");

    const cut = try ec.checkJson(a, "{\n  \"a\": [1, 2\n");
    try testing.expectEqual(@as(usize, 1), cut.len);
    try testing.expectEqual(@as(u32, 3), cut[0].line);
    try testing.expectEqualStrings("unexpected end of input", cut[0].message);

    const comment = try ec.checkJson(a, "// c\n{}");
    try expectIssue(comment[0], 1, 1, "comments are not allowed in JSON");

    const word = try ec.checkJson(a, "{\"a\": tru}");
    try expectIssue(word[0], 1, 10, "unexpected character '}'");

    const extra = try ec.checkJson(a, "{\"a\": 1} x");
    try expectIssue(extra[0], 1, 10, "unexpected character 'x'");

    const byte = try ec.checkJson(a, "{\"a\": \"\xff\"}");
    try expectIssue(byte[0], 1, 8, "unexpected byte 0xff");

    // Vacío o solo espacios: un archivo a medio crear no es un error que avisar.
    try testing.expectEqual(@as(usize, 0), (try ec.checkJson(a, "")).len);
    try testing.expectEqual(@as(usize, 0), (try ec.checkJson(a, "  \n\t\n")).len);
}

// ---------------------------------------------------------------- renderNote

test "renderNote: bloque compacto en inglés con la línea de código" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const after = "const std = @import(\"std\");\n\npub fn main() void {\n    const x = 1\n    _ = x;\n}\n";
    const one = [_]ec.Issue{.{ .line = 4, .col = 16, .message = "expected ';' after statement" }};
    const note = try ec.renderNote(a, "src/a.zig", &one, after);
    try testing.expectEqualStrings(
        "src/a.zig: 1 new syntax error after this edit (zig ast-check):\n" ++
            "  4:16 expected ';' after statement\n" ++
            "     | const x = 1\n",
        note,
    );
    try expectLacks(note, "<edit_check>");

    const two = [_]ec.Issue{
        .{ .line = 1, .col = 9, .message = "expected ':'" },
        .{ .line = 0, .col = 0, .message = "source code string cannot contain null bytes" },
    };
    const py = try ec.renderNote(a, "tools/x.py", &two, "def f(x)\r\n    return x\r\n");
    try testing.expectEqualStrings(
        "tools/x.py: 2 new syntax errors after this edit (python3 ast.parse):\n" ++
            "  1:9 expected ':'\n" ++
            "     | def f(x)\n" ++
            "  source code string cannot contain null bytes\n",
        py,
    );

    // Línea sin columna (EOF de node) y línea que no existe: sin fuente.
    const eof = [_]ec.Issue{.{ .line = 3, .col = 0, .message = "Unexpected end of input" }};
    try testing.expectEqualStrings(
        "web/a.js: 1 new syntax error after this edit (node --check):\n" ++
            "  3 Unexpected end of input\n",
        try ec.renderNote(a, "web/a.js", &eof, "const a = {\n  b: 1,\n"),
    );
    const json = [_]ec.Issue{.{ .line = 4, .col = 1, .message = "trailing comma before '}'" }};
    try expectHas(try ec.renderNote(a, "package.json", &json, "{\n  \"a\": 1,\n  \"b\": 2,\n}\n"), "(JSON parser):\n  4:1 trailing comma before '}'\n     | }\n");
}

test "renderNote: a lo sumo 5 errores por archivo y línea recortada a ~120" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var issues: [7]ec.Issue = undefined;
    for (&issues, 0..) |*it, i| it.* = .{ .line = @intCast(i + 1), .col = 1, .message = try std.fmt.allocPrint(a, "use of undeclared identifier 'v{d}'", .{i}) };
    const after = "a\nb\nc\nd\ne\nf\ng\n";
    const note = try ec.renderNote(a, "src/m.zig", &issues, after);
    try expectHas(note, "src/m.zig: 7 new syntax errors after this edit (zig ast-check):\n");
    try expectHas(note, "'v4'");
    try expectLacks(note, "'v5'");
    try expectHas(note, "  (+2 more)\n");
    try testing.expect(std.mem.endsWith(u8, note, "\n"));
    try testing.expectEqual(@as(usize, ec.max_issues_per_file), std.mem.count(u8, note, "     | "));

    const long_line = try std.fmt.allocPrint(a, "    {s}\n", .{try repeated(a, 'x', 300)});
    const long = [_]ec.Issue{.{ .line = 1, .col = 5, .message = "unused" }};
    const cut = try ec.renderNote(a, "src/l.zig", &long, long_line);
    try expectHas(cut, try std.fmt.allocPrint(a, "     | {s}…\n", .{try repeated(a, 'x', ec.max_source_bytes)}));
    try expectLacks(cut, try repeated(a, 'x', ec.max_source_bytes + 1));

    // Bytes inválidos en la línea: la nota sigue siendo UTF-8 válido.
    const bad = [_]ec.Issue{.{ .line = 1, .col = 1, .message = "expected type expression, found 'invalid token'" }};
    const raw = try ec.renderNote(a, "src/b.zig", &bad, "\xff\xfe bad\n");
    try testing.expect(std.unicode.utf8ValidateSlice(raw));
}

// ---------------------------------------------------------------- F5

test "contentKey + Ledger: 3 notas por turno, nunca la misma nota dos veces" {
    const k1 = ec.contentKey("src/a.zig", "const a = 1\n");
    try testing.expectEqual(k1, ec.contentKey("src/a.zig", "const a = 1\n"));
    try testing.expect(k1 != ec.contentKey("src/a.zig", "const a = 2\n"));
    try testing.expect(k1 != ec.contentKey("src/b.zig", "const a = 1\n"));
    // El separador evita que ruta+contenido choquen al concatenarse.
    try testing.expect(ec.contentKey("ab", "c") != ec.contentKey("a", "bc"));
    try testing.expectEqual(@as(u32, 3), ec.max_notes_per_turn);

    var ledger: ec.Ledger = .{};
    defer ledger.deinit(testing.allocator);
    ledger.startTurn();
    try testing.expect(try ledger.admit(testing.allocator, k1));
    // misma ruta y mismo contenido: no se repite (ni en este turno ni después)
    try testing.expect(!try ledger.admit(testing.allocator, k1));
    try testing.expect(try ledger.admit(testing.allocator, ec.contentKey("b.py", "x")));
    try testing.expect(!ledger.exhausted());
    try testing.expect(try ledger.admit(testing.allocator, ec.contentKey("c.py", "x")));
    try testing.expect(ledger.exhausted());
    // tope del turno: la cuarta no entra y tampoco queda marcada como vista
    const k4 = ec.contentKey("d.py", "x");
    try testing.expect(!try ledger.admit(testing.allocator, k4));

    ledger.startTurn();
    try testing.expect(!ledger.exhausted());
    try testing.expect(!try ledger.admit(testing.allocator, k1));
    try testing.expect(try ledger.admit(testing.allocator, k4));
}

// ---------------------------------------------------------------- runner

const zig_broken = "const std = @import(\"std\");\n\npub fn main() void {\n    const x = 1\n    std.debug.print(\"{d}\\n\", .{x});\n}\n";
const zig_ok = "const std = @import(\"std\");\npub fn main() void {\n    std.debug.print(\"hi\\n\", .{});\n}\n";

test "runCheck zig: ast-check real por stdin, sin .zig-cache" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try requireChecker(a, .zig);
    const leftovers = try countTmpLeftovers();

    const broken = (try ec.runCheck(a, .zig, zig_broken, ec.default_timeout_ms)).?;
    try testing.expectEqual(@as(usize, 1), broken.len);
    try expectIssue(broken[0], 4, 16, "expected ';' after statement");
    try testing.expectEqual(@as(usize, 0), (try ec.runCheck(a, .zig, zig_ok, ec.default_timeout_ms)).?.len);
    // Solo ruido de AstGen: lista vacía (no null).
    const noisy = "fn f() void {\n    const unused = 5;\n}\n";
    try testing.expectEqual(@as(usize, 0), (try ec.runCheck(a, .zig, noisy, ec.default_timeout_ms)).?.len);
    try testing.expectEqual(leftovers, try countTmpLeftovers());

    // En un directorio de trabajo dado: después queda vacío (ni la entrada,
    // ni .zig-cache).
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const work = try tmp.dir.realPathFileAlloc(testing.io, ".", a);
    _ = (try ec.runCheckWith(a, .zig, zig_broken, .{ .work_dir = work })).?;
    var it = tmp.dir.iterate();
    if (try it.next(testing.io)) |entry| {
        std.debug.print("\n--- quedó en el directorio de trabajo: {s}\n", .{entry.name});
        return error.TestUnexpectedLeftover;
    }
}

test "runCheck python: ast.parse por stdin, sin __pycache__" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try requireChecker(a, .python);
    const broken = (try ec.runCheck(a, .python, "def f(x)\n    return x\n", ec.default_timeout_ms)).?;
    try testing.expectEqual(@as(usize, 1), broken.len);
    try expectIssue(broken[0], 1, 9, "expected ':'");
    try testing.expectEqual(@as(usize, 0), (try ec.runCheck(a, .python, "import os\n\ndef f(x):\n    return os.path.join(x, undefined_name)\n", ec.default_timeout_ms)).?.len);
    const euro = (try ec.runCheck(a, .python, "x = 1 \xe2\x82\xac 2\n", ec.default_timeout_ms)).?;
    try expectIssue(euro[0], 1, 7, "invalid character '\xe2\x82\xac' (U+20AC)");

    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const work = try tmp.dir.realPathFileAlloc(testing.io, ".", a);
    _ = (try ec.runCheckWith(a, .python, "import json\nx = json.dumps(\n", .{ .work_dir = work })).?;
    var it = tmp.dir.iterate();
    if (try it.next(testing.io)) |entry| {
        std.debug.print("\n--- quedó en el directorio de trabajo: {s}\n", .{entry.name});
        return error.TestUnexpectedLeftover;
    }
}

test "runCheck javascript: CommonJS primero, módulo ES si el error lo pide" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try requireChecker(a, .javascript);
    const t = ec.default_timeout_ms;
    const cjs_bad = (try ec.runCheck(a, .javascript, "function f(x) {\n  return x +;\n}\n", t)).?;
    try testing.expectEqual(@as(usize, 1), cjs_bad.len);
    try expectIssue(cjs_bad[0], 2, 13, "Unexpected token ';'");
    // CommonJS válido (return en el nivel superior incluido).
    try testing.expectEqual(@as(usize, 0), (try ec.runCheck(a, .javascript, "const fs = require(\"fs\");\nmodule.exports = { a: 1 };\nreturn;\n", t)).?.len);
    // Módulos ES válidos: import/export y await en el nivel superior.
    try testing.expectEqual(@as(usize, 0), (try ec.runCheck(a, .javascript, "import fs from \"fs\";\nexport const a = 1;\nconsole.log(fs, a);\n", t)).?.len);
    try testing.expectEqual(@as(usize, 0), (try ec.runCheck(a, .javascript, "const x = await Promise.resolve(1);\n", t)).?.len);
    // Módulo ES roto: el error real, no "Cannot use import statement".
    const esm_bad = (try ec.runCheck(a, .javascript, "import fs from \"fs\";\nexport const a = 1 +;\n", t)).?;
    try testing.expectEqual(@as(usize, 1), esm_bad.len);
    try expectIssue(esm_bad[0], 2, 21, "Unexpected token ';'");
}

test "runCheck json: en proceso, sin binarios" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bad = (try ec.runCheck(a, .json, "{\"a\": 1,}", ec.default_timeout_ms)).?;
    try expectIssue(bad[0], 1, 9, "trailing comma before '}'");
    // Sin binarios en el PATH sigue funcionando.
    const env = try envWithPath(a, "/nonexistent-thrifty-path");
    try testing.expectEqual(@as(usize, 1), (try ec.runCheckWith(a, .json, "[1,]", .{ .envp = env })).?.len);
}

test "runCheck: null si el contenido pasa de max_check_bytes" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqual(@as(usize, 1 << 20), ec.max_check_bytes);
    const big = try a.alloc(u8, ec.max_check_bytes + 1);
    @memset(big, ' ');
    big[0] = '[';
    big[big.len - 1] = ']';
    for ([_]ec.Lang{ .zig, .python, .javascript, .json }) |lang| {
        try testing.expectEqual(@as(?[]ec.Issue, null), try ec.runCheck(a, lang, big, ec.default_timeout_ms));
    }
    // Justo en el tope todavía se revisa.
    const edge = big[0..ec.max_check_bytes];
    edge[edge.len - 1] = ']';
    const at_cap = (try ec.runCheck(a, .json, edge, ec.default_timeout_ms)) orelse return error.TestUnexpectedNull;
    try testing.expectEqual(@as(usize, 0), at_cap.len);
}

test "runCheck: null si falta el binario o la salida no se entiende" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const env = try envWithPath(a, "/nonexistent-thrifty-path");
    for ([_]ec.Lang{ .zig, .python, .javascript }) |lang| {
        try testing.expectEqual(@as(?[]ec.Issue, null), try ec.runCheckWith(a, lang, "x\n", .{ .envp = env }));
        try testing.expect(!ec.checkerAvailableWith(a, lang, env));
    }
    try testing.expect(ec.checkerAvailableWith(a, .json, env));

    // Un "zig" que falla sin encabezados de error: no se inventa nada.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "zig", .data = "#!/bin/sh\necho garbage\nexit 1\n", .flags = .{ .permissions = .fromMode(0o755) } });
    const bin = try tmp.dir.realPathFileAlloc(testing.io, ".", a);
    const fake_env = try envWithPath(a, try std.fmt.allocPrint(a, "{s}:/bin:/usr/bin", .{bin}));
    try testing.expectEqual(@as(?[]ec.Issue, null), try ec.runCheckWith(a, .zig, zig_broken, .{ .envp = fake_env }));
}

test "runCheck: null si el revisor no termina en el plazo" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "zig", .data = "#!/bin/sh\nsleep 30\n", .flags = .{ .permissions = .fromMode(0o755) } });
    const bin = try tmp.dir.realPathFileAlloc(testing.io, ".", a);
    const env = try envWithPath(a, try std.fmt.allocPrint(a, "{s}:/bin:/usr/bin", .{bin}));
    const leftovers = try countTmpLeftovers();
    const start = miniswe.fsutil.nowF64();
    try testing.expectEqual(@as(?[]ec.Issue, null), try ec.runCheckWith(a, .zig, zig_ok, .{ .envp = env, .timeout_ms = 1000 }));
    const ms = elapsedMs(start);
    try testing.expect(ms >= 900);
    try testing.expect(ms < 5000);
    try testing.expectEqual(leftovers, try countTmpLeftovers());
}

// ---------------------------------------------------------------- checkEdit

test "checkEdit: solo los errores nuevos respecto de antes" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const t = ec.default_timeout_ms;
    // JSON (en proceso).
    const fresh_json = (try ec.checkEdit(a, "package.json", "{\"a\": 1}\n", "{\"a\": 1,}\n", t)).?;
    try testing.expectEqual(@as(usize, 1), fresh_json.len);
    // Un archivo que ya estaba roto igual no es noticia.
    try testing.expectEqual(@as(usize, 0), (try ec.checkEdit(a, "data/x.json", "{\"a\": 1,}\n", "\n{\"a\": 2,}\n", t)).?.len);
    // Archivo nuevo (sin antes): todo lo que tenga es nuevo.
    try testing.expectEqual(@as(usize, 1), (try ec.checkEdit(a, "new.json", null, "[1,]", t)).?.len);
    // Sin soporte: null.
    try testing.expectEqual(@as(?[]ec.Issue, null), try ec.checkEdit(a, "web/a.ts", null, "const x: = 1", t));

    // Antes solo se revisa si después tiene errores: un antes que no se
    // puede revisar (más de 1 MiB) no importa si después está sano…
    const huge = try a.alloc(u8, ec.max_check_bytes + 10);
    @memset(huge, ' ');
    try testing.expectEqual(@as(usize, 0), (try ec.checkEdit(a, "a.json", huge, "{}", t)).?.len);
    // …y si después está roto, sin línea base no se avisa nada (null).
    try testing.expectEqual(@as(?[]ec.Issue, null), try ec.checkEdit(a, "a.json", huge, "[1,]", t));
}

test "checkEdit zig y python: un error que solo se movió no es nuevo" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const t = ec.default_timeout_ms;
    try requireChecker(a, .zig);
    const before = "fn f() u32 {\n    return foo;\n}\n";
    const moved = "// header\n\nfn f() u32 {\n    return foo;\n}\n";
    try testing.expectEqual(@as(usize, 0), (try ec.checkEdit(a, "src/f.zig", before, moved, t)).?.len);
    // Un parse error nuevo tapa los errores de AstGen: sale solo él.
    const parse = (try ec.checkEdit(a, "src/f.zig", before, "fn f() u32 {\n    return foo;\n}\nconst x = 1\n", t)).?;
    try testing.expectEqual(@as(usize, 1), parse.len);
    try expectIssue(parse[0], 4, 12, "expected ';' after declaration");
    // Edición a medias (constante sin usar): ruido, nada que avisar.
    try testing.expectEqual(@as(usize, 0), (try ec.checkEdit(a, "src/g.zig", "fn g() void {}\n", "fn g() void {\n    const tmp = 1;\n}\n", t)).?.len);

    if (ec.checkerAvailable(a, .python)) {
        const py_before = "def f(x)\n    return x\n";
        const py_moved = "import os\n\n\ndef f(x)\n    return x\n";
        try testing.expectEqual(@as(usize, 0), (try ec.checkEdit(a, "t.py", py_before, py_moved, t)).?.len);
        const py_new = (try ec.checkEdit(a, "t.py", "def f(x):\n    return x\n", py_before, t)).?;
        try expectIssue(py_new[0], 1, 9, "expected ':'");
    }
}

test "sin fugas con un allocator que las cuenta (freeIssues)" {
    const a = testing.allocator;
    const t = ec.default_timeout_ms;
    ec.freeIssues(a, try ec.parseZigAstCheck(a, zig_mix_out));
    ec.freeIssues(a, try ec.parseZigAstCheck(a, ""));
    ec.freeIssues(a, try ec.parseNodeCheck(a, node_esm_as_cjs_out));
    ec.freeIssues(a, try ec.parsePythonCheck(a, "1:9:expected ':'\n"));
    ec.freeIssues(a, try ec.checkJson(a, "{\n  \"a\": 1,\n}\n"));
    ec.freeIssues(a, try ec.checkJson(a, "{}"));
    const before = [_]ec.Issue{.{ .line = 1, .col = 1, .message = "use of undeclared identifier 'a'" }};
    const after = [_]ec.Issue{
        .{ .line = 2, .col = 1, .message = "use of undeclared identifier 'a'" },
        .{ .line = 3, .col = 1, .message = "use of undeclared identifier 'a'" },
        .{ .line = 4, .col = 1, .message = "expected an indented block after function definition on line 3" },
    };
    ec.freeIssues(a, try ec.newIssues(a, &before, &after));
    a.free(try ec.renderNote(a, "a.zig", &after, "x\ny\nz\n"));
    if (try ec.checkEdit(a, "a.json", "{}", "[1,]", t)) |r| ec.freeIssues(a, r);
    if (try ec.checkEdit(a, "a.json", "[1,]", "\n[1,]", t)) |r| ec.freeIssues(a, r);
    if (ec.checkerAvailable(a, .zig)) {
        // AstGen da un error por cuerpo de función: 'bar' va en otra.
        const r = (try ec.checkEdit(a, "f.zig", "fn f() u32 {\n    return foo;\n}\n", "fn f() u32 {\n    return foo;\n}\nfn g() u32 {\n    return bar;\n}\n", t)).?;
        defer ec.freeIssues(a, r);
        try testing.expectEqual(@as(usize, 1), r.len);
        try testing.expectEqualStrings("use of undeclared identifier 'bar'", r[0].message);
    }
    if (ec.checkerAvailable(a, .javascript)) {
        if (try ec.runCheck(a, .javascript, "import x from \"y\";\nexport const a = 1 +;\n", t)) |r| ec.freeIssues(a, r);
    }
    var ledger: ec.Ledger = .{};
    defer ledger.deinit(a);
    _ = try ledger.admit(a, ec.contentKey("a", "b"));
}

test "latencia por revisión (zig, python, node, json)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_]struct { lang: ec.Lang, content: []const u8 }{
        .{ .lang = .zig, .content = zig_broken },
        .{ .lang = .python, .content = "def f(x)\n    return x\n" },
        .{ .lang = .javascript, .content = "function f(x) {\n  return x +;\n}\n" },
        .{ .lang = .json, .content = "{\"a\": 1,}" },
    };
    const runs = 5;
    var report: std.ArrayList(u8) = .empty;
    for (cases) |c| {
        if (!ec.checkerAvailable(a, c.lang)) continue;
        const start = miniswe.fsutil.nowF64();
        var i: usize = 0;
        while (i < runs) : (i += 1) {
            const issues = (try ec.runCheck(a, c.lang, c.content, ec.default_timeout_ms)).?;
            try testing.expectEqual(@as(usize, 1), issues.len);
        }
        const avg = elapsedMs(start) / runs;
        try report.print(a, " {s}={d:.1}ms", .{ @tagName(c.lang), avg });
        // Holgado para no ser frágil en una máquina cargada.
        try testing.expect(avg < 1500);
    }
    // Solo a pedido: `zig build` marca como "failed command" cualquier
    // salida por stderr de un test que pasa.
    if (std.c.getenv("THRIFTY_AIDER_LATENCY") != null) {
        std.debug.print("\naider edit_check latencia media por revisión:{s}\n", .{report.items});
    }
}

// ---------------------------------------------------------------- revisión 2026-11-01
// Hallazgos F1-jsx-flow-in-js, F1-masked-preexisting-reported-new y
// F1-jsonc-bom-false-positive: falsos "errores nuevos" que gastaban el tope
// del turno. Mejor callar que inventar.

test "javascript: JSX y Flow en un .js no son errores (node no los entiende)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try requireChecker(a, .javascript);
    const t = ec.default_timeout_ms;
    const jsx_new =
        \\import React from 'react';
        \\export default function Button() {
        \\  return <button>Hi</button>;
        \\}
        \\
    ;
    try testing.expectEqual(@as(?[]ec.Issue, null), try ec.checkEdit(a, "src/Button.js", null, jsx_new, t));
    // El primer JSX en un .js que ya existía (antes sin JSX).
    const before = "import React from 'react';\nexport const x = 1;\n";
    const after = "import React from 'react';\nexport const x = 1;\nexport const App = () => <div>{x}</div>;\n";
    try testing.expectEqual(@as(?[]ec.Issue, null), try ec.checkEdit(a, "src/App.js", before, after, t));
    // JSX en CommonJS, en varias líneas.
    const jsx_cjs = "const App = () => (\n  <div className=\"x\">\n    hello\n  </div>\n);\nmodule.exports = App;\n";
    try testing.expectEqual(@as(?[]ec.Issue, null), try ec.checkEdit(a, "src/App2.js", null, jsx_cjs, t));
    // Flow (`// @flow`): las anotaciones de tipo no son errores.
    const flow = "// @flow\nfunction f(x: number): number { return x; }\nmodule.exports = f;\n";
    try testing.expectEqual(@as(?[]ec.Issue, null), try ec.checkEdit(a, "src/flow.js", null, flow, t));
    // Un error de verdad en un .js sin JSX se sigue avisando.
    const bad = (try ec.checkEdit(a, "src/bad.js", null, "function f(x) {\n  return x +;\n}\n", t)).?;
    try testing.expectEqual(@as(usize, 1), bad.len);
    // Y un marcador de conflicto de merge (`<<<<<<<`) también.
    const merge = (try ec.checkEdit(a, "src/m.js", "const a = 1;\n", "<<<<<<< HEAD\nconst a = 1;\n=======\nconst a = 2;\n>>>>>>> b\n", t)).?;
    try testing.expectEqual(@as(usize, 1), merge.len);
}

test "checkEdit: un error que ya estaba, escondido por otro, no es nuevo" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const t = ec.default_timeout_ms;
    try requireChecker(a, .zig);
    // Antes: el parse error de la línea 3 tapaba el duplicado (AstGen no
    // corre si no parsea). La edición arregla el ';' y el duplicado aparece
    // en líneas que la edición no tocó: ya estaba.
    const zig_before =
        \\const std = @import("std");
        \\pub fn main() void {
        \\    const x = 1
        \\}
        \\fn dup() void {}
        \\fn dup() void {}
        \\
    ;
    const zig_after =
        \\const std = @import("std");
        \\pub fn main() void {
        \\    const x = 1;
        \\    _ = x;
        \\}
        \\fn dup() void {}
        \\fn dup() void {}
        \\
    ;
    try testing.expectEqual(@as(usize, 0), (try ec.checkEdit(a, "b.zig", zig_before, zig_after, t)).?.len);
    // Pero un error nuevo en lo que la edición SÍ tocó se avisa aunque el
    // archivo ya tuviera otro.
    const fresh = (try ec.checkEdit(a, "c.zig", "const a = 1;\npub fn main() void {\n    const x = 1\n}\n", "const a = 1\npub fn main() void {\n    const x = 1\n}\n", t)).?;
    try testing.expectEqual(@as(usize, 1), fresh.len);
    try expectIssue(fresh[0], 1, 12, "expected ';' after declaration");
    // Sin errores antes, un error en una línea que no cambió SÍ es nuevo
    // (p. ej. se borró la declaración que usaba).
    const removed = (try ec.checkEdit(a, "d.zig", "const foo = 1;\nfn f() u32 {\n    return foo;\n}\n", "fn f() u32 {\n    return foo;\n}\n", t)).?;
    try testing.expectEqual(@as(usize, 1), removed.len);

    if (ec.checkerAvailable(a, .python)) {
        // Python solo da el primer error: arreglar el de f() destapa el de g().
        const py_before = "def f(:\n    pass\nx = 1\ndef g(:\n    pass\n";
        const py_after = "def f():\n    pass\nx = 1\ndef g(:\n    pass\n";
        try testing.expectEqual(@as(usize, 0), (try ec.checkEdit(a, "a.py", py_before, py_after, t)).?.len);
    }
}

test "JSON: JSONC por convención, comentarios fuera de los JSON estrictos y BOM" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const t = ec.default_timeout_ms;
    // Más JSON con comentarios por convención: no se revisan.
    const jsonc = [_][]const u8{ "turbo.json", "deno.json", "biome.json", ".babelrc.json", "babel.config.json", "tslint.json", "cspell.json", "angular.json", "nx.json", "apps/web/project.json", "wrangler.json", "renovate.json", "typedoc.json", ".zed/settings.json" };
    for (jsonc) |p| {
        testing.expectEqual(@as(?ec.Lang, null), ec.langFor(p)) catch |err| {
            std.debug.print("\nlangFor({s}) debería ser null\n", .{p});
            return err;
        };
    }
    const commented = "{\n  // pipeline\n  \"tasks\": {}\n}\n";
    try testing.expectEqual(@as(?[]ec.Issue, null), try ec.checkEdit(a, "turbo.json", null, commented, t));
    // Un JSON cualquiera con comentarios: puede ser JSONC; no se avisa.
    try testing.expectEqual(@as(?[]ec.Issue, null), try ec.checkEdit(a, "config/app.json", null, commented, t));
    // package.json (y compañía) son JSON estricto: el comentario sí rompe.
    const pkg = (try ec.checkEdit(a, "package.json", null, commented, t)).?;
    try testing.expectEqual(@as(usize, 1), pkg.len);
    try testing.expectEqualStrings("comments are not allowed in JSON", pkg[0].message);
    // BOM UTF-8 al inicio: los lectores de JSON lo toleran; no es un error.
    try testing.expectEqual(@as(usize, 0), (try ec.checkJson(a, "\xEF\xBB\xBF{\"a\": 1}\n")).len);
    try testing.expectEqual(@as(usize, 0), (try ec.checkEdit(a, "data.json", null, "\xEF\xBB\xBF{\"a\": 1}\n", t)).?.len);
    // Con BOM y un error real, el error sigue.
    const bom_bad = try ec.checkJson(a, "\xEF\xBB\xBF{\"a\": 1,}\n");
    try testing.expectEqual(@as(usize, 1), bom_bad.len);
    try testing.expectEqualStrings("trailing comma before '}'", bom_bad[0].message);
}

test "RunOptions.abort: un revisor colgado se corta al levantar la bandera" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "zig", .data = "#!/bin/sh\nsleep 30\n", .flags = .{ .permissions = .fromMode(0o755) } });
    const bin = try tmp.dir.realPathFileAlloc(testing.io, ".", a);
    const env = try envWithPath(a, try std.fmt.allocPrint(a, "{s}:/bin:/usr/bin", .{bin}));
    var flag = std.atomic.Value(bool).init(true);
    const start = miniswe.fsutil.nowF64();
    try testing.expectEqual(@as(?[]ec.Issue, null), try ec.runCheckWith(a, .zig, zig_ok, .{ .envp = env, .timeout_ms = 5000, .abort = &flag }));
    // Con la bandera arriba no espera el plazo de 5 s.
    try testing.expect(elapsedMs(start) < 2500);
}
