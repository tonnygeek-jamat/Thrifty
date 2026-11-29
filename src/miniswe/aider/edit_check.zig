//! AIDER F1 + F5: revisión de sintaxis del archivo editado (2026-11-01).
//!
//! Después de que un comando bash edita archivos, el arnés revisa la
//! sintaxis de cada archivo Zig, Python, JS o JSON editado y anexa a la
//! observación de ESE comando solo los errores NUEVOS respecto del contenido
//! de antes (aider corre su linter tras cada edición y le devuelve al modelo
//! lo que rompió). Un error que ya estaba, o que solo se movió de línea, no
//! es noticia.
//!
//! - Zig: `zig ast-check --color off` (parseo + AstGen; no compila ni crea
//!   .zig-cache, verificado con zig 0.17.0). Se descarta el ruido que deja
//!   una edición a medias (unused …, pointless discard of …, never mutated).
//! - Python: `python3 -I -B -W ignore` con un one-liner que solo hace
//!   `ast.parse` (nunca compila a __pycache__) y escribe `línea:col:mensaje`.
//! - JavaScript: `node --check` por stdin, primero como CommonJS y, si el
//!   error dice que el archivo es un módulo ES, otra vez como módulo. El modo
//!   archivo (`node --check f.js`) devuelve 0 con un módulo ES roto (probado
//!   en node v26.7.0): por eso stdin y el tipo explícito.
//! - JSON: en proceso con std.json (línea y columna del scanner).
//!
//! Los revisores leen el contenido por stdin desde un temporal privado
//! (0600) en un directorio propio (0700) bajo /tmp que se borra entero al
//! terminar: procrun deja stdin en /dev/null, así que el shell lo redirige.
//! Nunca se escribe en el proyecto. Sin binario, con el plazo vencido, con
//! una salida que no se entiende o con más de `max_check_bytes`, el
//! resultado es null: no se avisa nada (mejor callar que inventar).
//!
//! Revisión 2026-11-01 (falsos "errores nuevos" que gastaban el tope):
//! - JSX en un .js (`Unexpected token '<'`) y Flow (`@flow`): null.
//! - Un error enmascarado no es nuevo: si `before` ya tenía errores, uno
//!   "nuevo" en una línea que la edición no tocó (fuera del tramo entre el
//!   prefijo y el sufijo comunes) ya estaba (arreglar el primero lo destapó).
//! - JSON: más JSONC por convención (turbo, deno, biome, babel, nx…); un
//!   comentario fuera de los JSON estrictos (package.json…) da null; un BOM
//!   UTF-8 al inicio se salta.
//! - `RunOptions.abort`: Esc mata el revisor en curso (procrun).
//!
//! F5: `contentKey` + `Ledger` limitan las notas a `max_notes_per_turn` por
//! turno (max_reflections = 3 de aider) y nunca repiten la nota de un mismo
//! archivo+contenido.
//!
//! Lo que lee el MODELO (renderNote) va en inglés, corto y preciso; las
//! etiquetas `<edit_check>` las pone el que llama.
const std = @import("std");
const procrun = @import("../procrun.zig");
const fsutil = @import("../fsutil.zig");
const utf8safe = @import("../utf8safe.zig");

const Allocator = std.mem.Allocator;

pub const Lang = enum { zig, python, javascript, json, shell, go };

pub const Issue = struct {
    /// 1-based; 0 si el revisor no da línea (p. ej. bytes nulos en Python).
    line: u32,
    /// 1-based; 0 si no se sabe (EOF de node).
    col: u32,
    message: []const u8,
};

/// Contenido más grande que esto no se revisa (null).
pub const max_check_bytes: usize = 1 << 20;
/// Plazo por revisión. procrun cuenta en segundos: se redondea hacia arriba.
pub const default_timeout_ms: u32 = 5000;
/// Errores listados por archivo en la nota; el resto se cuenta.
pub const max_issues_per_file: usize = 5;
/// Notas de edit_check por turno del usuario (max_reflections de aider).
pub const max_notes_per_turn: u32 = 3;
/// Bytes de la línea de código citada en la nota (se corta con "…").
pub const max_source_bytes: usize = 120;
/// Tope de un mensaje del revisor (un mensaje desbocado no llena la nota).
const max_message_bytes: usize = 240;
/// Prefijo de los directorios temporales bajo /tmp (los contratos los
/// cuentan para ver que no quede ninguno).
pub const temp_prefix = "thrifty-edit-check-";
const input_name = "input";

/// One-liner de Python: solo `ast.parse` del stdin (bytes, respeta el
/// coding cookie); en SyntaxError/ValueError escribe `línea:col:mensaje` en
/// UTF-8 y sale con 1. Sin comillas simples: va entre comillas simples en el
/// shell. Cualquier otra falla (RecursionError…) sale con traceback y sin esa
/// línea: el runner la toma como "no se sabe" (null).
pub const python_check_code =
    \\import ast,sys
    \\try: ast.parse(sys.stdin.buffer.read())
    \\except (SyntaxError,ValueError) as e: sys.stdout.buffer.write(("%d:%d:%s\n" % (getattr(e,"lineno",0) or 0,getattr(e,"offset",0) or 0," ".join(str(getattr(e,"msg",None) or e).split()))).encode("utf-8","replace")); sys.exit(1)
;

// ---------------------------------------------------------------- langFor

/// Lenguaje que se revisa según la extensión: .zig; .py; .js/.mjs/.cjs;
/// .json. No .ts/.tsx/.jsx/.jsonc/.zon, ni los JSON que por convención
/// llevan comentarios (tsconfig*.json, jsconfig*.json, devcontainer.json,
/// .eslintrc.json, turbo.json, deno.json, biome.json, babel, nx, angular…,
/// todo lo de .vscode/ y .zed/): ahí un "comments are not allowed" sería
/// ruido.
pub fn langFor(path: []const u8) ?Lang {
    const base = std.fs.path.basename(path);
    const ext = std.fs.path.extension(base);
    if (ext.len == 0) return null;
    if (std.ascii.eqlIgnoreCase(ext, ".zig")) return .zig;
    if (std.ascii.eqlIgnoreCase(ext, ".py")) return .python;
    if (std.ascii.eqlIgnoreCase(ext, ".js") or std.ascii.eqlIgnoreCase(ext, ".mjs") or std.ascii.eqlIgnoreCase(ext, ".cjs")) return .javascript;
    if (std.ascii.eqlIgnoreCase(ext, ".json")) return if (isJsoncByConvention(path, base)) null else .json;
    if (std.ascii.eqlIgnoreCase(ext, ".sh") or std.ascii.eqlIgnoreCase(ext, ".bash")) return .shell;
    if (std.ascii.eqlIgnoreCase(ext, ".go")) return .go;
    return null;
}

fn isJsoncByConvention(path: []const u8, base: []const u8) bool {
    if (std.ascii.startsWithIgnoreCase(base, "tsconfig") or std.ascii.startsWithIgnoreCase(base, "jsconfig")) return true;
    const named = [_][]const u8{
        "devcontainer.json", ".devcontainer.json", ".eslintrc.json",    "turbo.json",         "deno.json",
        "biome.json",        ".babelrc.json",      "babel.config.json", "tslint.json",        "cspell.json",
        ".cspell.json",      "angular.json",       "nx.json",           "project.json",       "wrangler.json",
        "renovate.json",     ".renovaterc.json",   "typedoc.json",      "api-extractor.json", ".markdownlint.json",
        "jsr.json",          "rome.json",          ".swcrc.json",       "dprint.json",        ".dprint.json",
    };
    for (named) |n| if (std.ascii.eqlIgnoreCase(base, n)) return true;
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part, ".vscode") or std.mem.eql(u8, part, ".zed")) return true;
    }
    return false;
}

/// JSON estricto conocido: ahí un comentario SÍ rompe (npm, composer). En
/// cualquier otro .json un comentario puede ser JSONC del lector: no se
/// avisa (revisión 2026-11-01).
fn isStrictJson(path: []const u8) bool {
    const base = std.fs.path.basename(path);
    const strict = [_][]const u8{ "package.json", "package-lock.json", "composer.json", "composer.lock", "manifest.json", ".prettierrc.json", "lerna.json" };
    for (strict) |n| if (std.ascii.eqlIgnoreCase(base, n)) return true;
    return false;
}

const json_comment_message = "comments are not allowed in JSON";

/// Nombre del revisor en la nota.
pub fn checkerLabel(lang: Lang) []const u8 {
    return switch (lang) {
        .zig => "zig ast-check",
        .python => "python3 ast.parse",
        .javascript => "node --check",
        .json => "JSON parser",
        .shell => "sh -n",
        .go => "gofmt -e",
    };
}

// ---------------------------------------------------------------- utilidades

fn splitLines(a: Allocator, text: []const u8) ![]const []const u8 {
    var lines: std.ArrayList([]const u8) = .empty;
    errdefer lines.deinit(a);
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |raw| try lines.append(a, std.mem.trimEnd(u8, raw, "\r"));
    return lines.toOwnedSlice(a);
}

/// Copia saneada (UTF-8 válido) y acotada de un mensaje del revisor.
fn cleanMessage(a: Allocator, msg: []const u8) ![]const u8 {
    const trimmed = std.mem.trim(u8, msg, " \t\r\n");
    const clean = try utf8safe.sanitizeDupe(a, trimmed);
    if (clean.len <= max_message_bytes) return clean;
    const cut = utf8safe.backwardBoundary(clean, max_message_bytes);
    defer a.free(clean);
    return a.dupe(u8, clean[0..cut]);
}

fn single(a: Allocator, line: u64, col: u64, message: []const u8) ![]Issue {
    const out = try a.alloc(Issue, 1);
    errdefer a.free(out);
    out[0] = .{
        .line = std.math.cast(u32, line) orelse std.math.maxInt(u32),
        .col = std.math.cast(u32, col) orelse std.math.maxInt(u32),
        .message = try cleanMessage(a, message),
    };
    return out;
}

/// Libera lo que devuelven los parsers, newIssues, runCheck y checkEdit
/// (con un arena no hace falta).
pub fn freeIssues(a: Allocator, issues: []const Issue) void {
    for (issues) |it| a.free(it.message);
    a.free(issues);
}

fn dupeIssues(a: Allocator, issues: []const Issue) ![]Issue {
    const out = try a.alloc(Issue, issues.len);
    var done: usize = 0;
    errdefer {
        for (out[0..done]) |it| a.free(it.message);
        a.free(out);
    }
    for (issues, 0..) |it, i| {
        out[i] = .{ .line = it.line, .col = it.col, .message = try a.dupe(u8, it.message) };
        done += 1;
    }
    return out;
}

/// Línea con solo espacios y marcas `^`/`~` (al menos un `^`).
fn isCaretLine(l: []const u8) bool {
    var caret = false;
    for (l) |c| switch (c) {
        ' ', '\t' => {},
        '^' => caret = true,
        '~' => {},
        else => return false,
    };
    return caret;
}

// ---------------------------------------------------------------- Zig

/// Ruido de AstGen que deja una edición a medias: no impide seguir
/// editando ni dice nada que el modelo no sepa.
pub fn isZigNoise(message: []const u8) bool {
    return std.mem.startsWith(u8, message, "unused ") or
        std.mem.startsWith(u8, message, "pointless discard of ") or
        std.mem.eql(u8, message, "local variable is never mutated");
}

const ZigHeader = struct { line: u32, col: u32, is_error: bool, message: []const u8 };

/// `<archivo>:<línea>:<col>: error: <msg>` (o `note:`).
fn zigHeader(l: []const u8) ?ZigHeader {
    const tags = [_]struct { tag: []const u8, is_error: bool }{
        .{ .tag = ": error: ", .is_error = true },
        .{ .tag = ": note: ", .is_error = false },
    };
    for (tags) |t| {
        const at = std.mem.indexOf(u8, l, t.tag) orelse continue;
        const loc = l[0..at];
        const c2 = std.mem.lastIndexOfScalar(u8, loc, ':') orelse continue;
        const c1 = std.mem.lastIndexOfScalar(u8, loc[0..c2], ':') orelse continue;
        if (c1 == 0) continue;
        const line = std.fmt.parseInt(u32, loc[c1 + 1 .. c2], 10) catch continue;
        const col = std.fmt.parseInt(u32, loc[c2 + 1 ..], 10) catch continue;
        return .{ .line = line, .col = col, .is_error = t.is_error, .message = l[at + t.tag.len ..] };
    }
    return null;
}

const ZigParse = struct {
    issues: []Issue,
    /// Encabezados `error:` vistos, ruido incluido: con returncode 1 y cero
    /// encabezados la salida no se entiende (null).
    errors: usize,
};

fn parseZigFull(a: Allocator, output: []const u8) !ZigParse {
    const lines = try splitLines(a, output);
    defer a.free(lines);
    var list: std.ArrayList(Issue) = .empty;
    errdefer {
        for (list.items) |it| a.free(it.message);
        list.deinit(a);
    }
    var errors: usize = 0;
    var i: usize = 0;
    while (i < lines.len) {
        const h = zigHeader(lines[i]) orelse {
            i += 1;
            continue;
        };
        if (h.is_error) {
            errors += 1;
            if (!isZigNoise(h.message)) {
                const msg = try cleanMessage(a, h.message);
                errdefer a.free(msg);
                try list.append(a, .{ .line = h.line, .col = h.col, .message = msg });
            }
        }
        // Tras el encabezado vienen la línea fuente y el caret (las notas
        // como "consider using 'const'" no los traen): la línea fuente nunca
        // se lee como encabezado.
        i += if (i + 2 < lines.len and isCaretLine(lines[i + 2])) 3 else 1;
    }
    return .{ .issues = try list.toOwnedSlice(a), .errors = errors };
}

/// Errores de `zig ast-check --color off` (stderr), sin notas, líneas fuente
/// ni carets, y sin el ruido de `isZigNoise`.
pub fn parseZigAstCheck(a: Allocator, output: []const u8) ![]Issue {
    return (try parseZigFull(a, output)).issues;
}

// ---------------------------------------------------------------- Python

/// Salida del one-liner `python_check_code`: la primera línea
/// `línea:col:mensaje` (ast.parse solo da el primer error).
pub fn parsePythonCheck(a: Allocator, output: []const u8) ![]Issue {
    var it = std.mem.splitScalar(u8, output, '\n');
    while (it.next()) |raw| {
        const l = std.mem.trimEnd(u8, raw, "\r");
        const c1 = std.mem.indexOfScalar(u8, l, ':') orelse continue;
        const c2 = std.mem.indexOfScalarPos(u8, l, c1 + 1, ':') orelse continue;
        const line = std.fmt.parseInt(u32, l[0..c1], 10) catch continue;
        const col = std.fmt.parseInt(u32, l[c1 + 1 .. c2], 10) catch continue;
        const msg = l[c2 + 1 ..];
        if (std.mem.trim(u8, msg, " ").len == 0) continue;
        return single(a, line, col, msg);
    }
    return &.{};
}

// ---------------------------------------------------------------- Shell & Go

fn shellUsesZsh(content: []const u8) bool {
    const first_nl = std.mem.indexOfScalar(u8, content, '\n') orelse content.len;
    const line1 = content[0..first_nl];
    if (!std.mem.startsWith(u8, line1, "#!")) return false;
    return std.mem.indexOf(u8, line1, "zsh") != null or std.mem.indexOf(u8, line1, "fish") != null;
}

fn shellWantsBash(content: []const u8) bool {
    const first_nl = std.mem.indexOfScalar(u8, content, '\n') orelse content.len;
    const line1 = content[0..first_nl];
    if (std.mem.startsWith(u8, line1, "#!") and std.mem.indexOf(u8, line1, "bash") != null) return true;
    return std.mem.indexOf(u8, content, "[[") != null or std.mem.indexOf(u8, content, "declare ") != null or std.mem.indexOf(u8, content, "local -a") != null;
}

/// Salida de `sh -n` / `bash -n`: `<sh>: line N: <msg>` o `<sh>: N: <msg>`.
pub fn parseShellCheck(a: Allocator, output: []const u8) ![]Issue {
    var it = std.mem.splitScalar(u8, output, '\n');
    while (it.next()) |raw| {
        const l = std.mem.trim(u8, raw, " \t\r");
        if (l.len == 0) continue;
        if (std.mem.indexOf(u8, l, ": line ")) |at| {
            const rest = l[at + ": line ".len ..];
            const colon = std.mem.indexOfScalar(u8, rest, ':') orelse continue;
            const line = std.fmt.parseInt(u32, rest[0..colon], 10) catch continue;
            const msg = std.mem.trim(u8, rest[colon + 1 ..], " \t");
            if (msg.len > 0) return single(a, line, 0, msg);
        }
        // dash / BSD sh: `sh: 4: Syntax error: ...`
        const c1 = std.mem.indexOfScalar(u8, l, ':') orelse continue;
        const after1 = std.mem.trimStart(u8, l[c1 + 1 ..], " ");
        const c2 = std.mem.indexOfScalar(u8, after1, ':') orelse continue;
        const line = std.fmt.parseInt(u32, after1[0..c2], 10) catch continue;
        const msg = std.mem.trim(u8, after1[c2 + 1 ..], " \t");
        if (msg.len > 0) return single(a, line, 0, msg);
    }
    return &.{};
}

/// Salida de `gofmt -e` por stdin: `<standard input>:L:C: mensaje`.
pub fn parseGofmtCheck(a: Allocator, output: []const u8) ![]Issue {
    var out: std.ArrayList(Issue) = .empty;
    errdefer {
        freeIssues(a, out.items);
        out.deinit(a);
    }
    const prefix = "<standard input>:";
    var it = std.mem.splitScalar(u8, output, '\n');
    while (it.next()) |raw| {
        const l = std.mem.trimEnd(u8, raw, "\r");
        if (!std.mem.startsWith(u8, l, prefix)) continue;
        const rest = l[prefix.len..];
        const c1 = std.mem.indexOfScalar(u8, rest, ':') orelse continue;
        const c2 = std.mem.indexOfScalarPos(u8, rest, c1 + 1, ':') orelse continue;
        const line = std.fmt.parseInt(u32, rest[0..c1], 10) catch continue;
        const col = std.fmt.parseInt(u32, rest[c1 + 1 .. c2], 10) catch continue;
        const msg = try cleanMessage(a, rest[c2 + 1 ..]);
        if (msg.len == 0) {
            a.free(msg);
            continue;
        }
        try out.append(a, .{ .line = line, .col = col, .message = msg });
    }
    return out.toOwnedSlice(a);
}

// ---------------------------------------------------------------- JavaScript

/// `[stdin]:N` (o `<archivo>:N`): sin espacios, termina en `:dígitos`.
fn nodeLocation(l: []const u8) ?u32 {
    if (l.len == 0 or std.mem.indexOfAny(u8, l, " \t") != null) return null;
    const c = std.mem.lastIndexOfScalar(u8, l, ':') orelse return null;
    if (c == 0) return null;
    return std.fmt.parseInt(u32, l[c + 1 ..], 10) catch null;
}

/// `SyntaxError: msg` (cualquier `<Nombre>Error: `) al inicio de la línea.
fn nodeErrorMessage(l: []const u8) ?[]const u8 {
    const sep = std.mem.indexOf(u8, l, ": ") orelse return null;
    const name = l[0..sep];
    if (name.len == 0 or !std.mem.endsWith(u8, name, "Error")) return null;
    for (name) |c| if (!std.ascii.isAlphanumeric(c)) return null;
    return l[sep + 2 ..];
}

/// Salida de `node --check` (stderr): ubicación `[stdin]:N`, línea fuente,
/// caret (de él sale la columna; 0 si no hay) y `SyntaxError: …`. Node solo
/// da el primer error. Los avisos (`(node:…) Warning`) y la pila se ignoran.
pub fn parseNodeCheck(a: Allocator, output: []const u8) ![]Issue {
    const lines = try splitLines(a, output);
    defer a.free(lines);
    var line: u32 = 0;
    var col: u32 = 0;
    var have_loc = false;
    var i: usize = 0;
    while (i < lines.len) {
        if (!have_loc) {
            if (nodeLocation(lines[i])) |n| {
                line = n;
                have_loc = true;
                if (i + 2 < lines.len and isCaretLine(lines[i + 2])) {
                    const caret = std.mem.indexOfScalar(u8, lines[i + 2], '^').?;
                    col = std.math.cast(u32, caret + 1) orelse 0;
                }
                // La línea fuente (y el caret) nunca se leen como mensaje.
                i += 3;
                continue;
            }
        }
        if (nodeErrorMessage(lines[i])) |msg| return single(a, line, col, msg);
        i += 1;
    }
    return &.{};
}

/// Errores que solo dicen "esto es un módulo ES": con ellos se revisa otra
/// vez con `--input-type=module`.
pub fn isEsmOnlyError(message: []const u8) bool {
    const markers = [_][]const u8{
        "Cannot use import statement outside a module",
        "Unexpected token 'export'",
        "Cannot use 'import.meta' outside a module",
        "await is only valid in async functions and the top level bodies of modules",
    };
    for (markers) |m| if (std.mem.eql(u8, message, m)) return true;
    return false;
}

// ---------------------------------------------------------------- JSON

fn jsonEndsValue(c: u8) bool {
    return std.ascii.isDigit(c) or c == '"' or c == '}' or c == ']' or c == 'e' or c == 'l';
}

fn jsonStartsValue(c: u8) bool {
    return std.ascii.isDigit(c) or c == '"' or c == '{' or c == '[' or c == '-' or c == 't' or c == 'f' or c == 'n';
}

fn jsonMessage(a: Allocator, content: []const u8, offset: u64) ![]const u8 {
    if (offset >= content.len) return a.dupe(u8, "unexpected end of input");
    const off: usize = @intCast(offset);
    const c = content[off];
    if (c == '/') return a.dupe(u8, json_comment_message);
    var p = off;
    const prev: ?u8 = while (p > 0) {
        p -= 1;
        switch (content[p]) {
            ' ', '\t', '\r', '\n' => {},
            else => break content[p],
        }
    } else null;
    if ((c == '}' or c == ']') and prev == ',') return std.fmt.allocPrint(a, "trailing comma before '{c}'", .{c});
    if (prev) |pc| {
        if (jsonEndsValue(pc) and jsonStartsValue(c)) return std.fmt.allocPrint(a, "missing comma before '{c}'", .{c});
    }
    if (c >= 0x20 and c < 0x7f) return std.fmt.allocPrint(a, "unexpected character '{c}'", .{c});
    return std.fmt.allocPrint(a, "unexpected byte 0x{x:0>2}", .{c});
}

/// JSON en proceso (std.json.Scanner con diagnóstico). Vacío o solo
/// espacios no se avisa: es un archivo a medio crear, no un error útil.
pub fn checkJson(a: Allocator, content_in: []const u8) ![]Issue {
    // Un BOM UTF-8 al inicio lo toleran los lectores de JSON (npm, require,
    // los editores); std.json no. Se salta (las columnas de la línea 1 se
    // cuentan desde después del BOM, como las muestra un editor).
    const content = if (std.mem.startsWith(u8, content_in, "\xEF\xBB\xBF")) content_in[3..] else content_in;
    if (std.mem.trim(u8, content, " \t\r\n").len == 0) return &.{};
    var scanner = std.json.Scanner.initCompleteInput(a, content);
    defer scanner.deinit();
    var diag: std.json.Diagnostics = .{};
    scanner.enableDiagnostics(&diag);
    while (true) {
        const tok = scanner.next() catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.SyntaxError, error.UnexpectedEndOfInput => {
                const msg = if (err == error.UnexpectedEndOfInput)
                    try a.dupe(u8, "unexpected end of input")
                else
                    try jsonMessage(a, content, diag.getByteOffset());
                defer a.free(msg);
                return single(a, diag.getLine(), diag.getColumn(), msg);
            },
            error.BufferUnderrun => unreachable,
        };
        if (tok == .end_of_document) return &.{};
    }
}

// ---------------------------------------------------------------- newIssues

/// Mensaje sin números de línea dentro ("… on line 7" → "… on line #"): un
/// error que solo se movió no es nuevo. Los dígitos de un identificador
/// ('x1') se quedan.
fn normalizeMessage(a: Allocator, msg: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var i: usize = 0;
    while (i < msg.len) {
        const boundary = i == 0 or !std.ascii.isAlphanumeric(msg[i - 1]);
        if (boundary and std.mem.startsWith(u8, msg[i..], "line ") and i + 5 < msg.len and std.ascii.isDigit(msg[i + 5])) {
            try out.appendSlice(a, "line #");
            i += 5;
            while (i < msg.len and std.ascii.isDigit(msg[i])) i += 1;
            continue;
        }
        try out.append(a, msg[i]);
        i += 1;
    }
    return out.toOwnedSlice(a);
}

/// Errores de `after` cuyo mensaje normalizado (sin línea/columna) no está
/// en `before`, como multiconjunto: dos iguales donde había uno → uno es
/// nuevo. Devuelve copias propias (freeIssues).
pub fn newIssues(a: Allocator, before: []const Issue, after: []const Issue) ![]Issue {
    var counts: std.StringHashMapUnmanaged(u32) = .empty;
    defer {
        var keys = counts.keyIterator();
        while (keys.next()) |k| a.free(k.*);
        counts.deinit(a);
    }
    for (before) |b| {
        const key = try normalizeMessage(a, b.message);
        const gop = counts.getOrPut(a, key) catch |err| {
            a.free(key);
            return err;
        };
        if (gop.found_existing) {
            a.free(key);
            gop.value_ptr.* += 1;
        } else {
            gop.value_ptr.* = 1;
        }
    }
    var fresh: std.ArrayList(Issue) = .empty;
    defer fresh.deinit(a);
    for (after) |it| {
        const key = try normalizeMessage(a, it.message);
        defer a.free(key);
        if (counts.getPtr(key)) |n| {
            if (n.* > 0) {
                n.* -= 1;
                continue;
            }
        }
        try fresh.append(a, it);
    }
    return dupeIssues(a, fresh.items);
}

// ---------------------------------------------------------------- renderNote

fn sourceLine(text: []const u8, line: u32) ?[]const u8 {
    if (line == 0) return null;
    var it = std.mem.splitScalar(u8, text, '\n');
    var n: u32 = 1;
    while (it.next()) |raw| : (n += 1) {
        if (n == line) return std.mem.trimEnd(u8, raw, "\r");
    }
    return null;
}

fn appendClean(out: *std.ArrayList(u8), a: Allocator, text: []const u8, cap: usize) !void {
    const clean = try utf8safe.sanitizeDupe(a, text);
    defer a.free(clean);
    if (clean.len <= cap) return out.appendSlice(a, clean);
    try out.appendSlice(a, clean[0..utf8safe.backwardBoundary(clean, cap)]);
    try out.appendSlice(a, "…");
}

/// Bloque de un archivo para la observación (inglés, sin etiquetas; termina
/// en '\n'). A lo sumo `max_issues_per_file` errores, cada uno con su línea
/// de código recortada:
///
///     src/a.zig: 1 new syntax error after this edit (zig ast-check):
///       12:5 expected ';' after statement
///          | const x = 1
pub fn renderNote(a: Allocator, rel_path: []const u8, issues: []const Issue, after: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    const label = if (langFor(rel_path)) |l| checkerLabel(l) else "syntax check";
    try appendClean(&out, a, rel_path, 4096);
    try out.print(a, ": {d} new syntax error{s} after this edit ({s}):\n", .{ issues.len, if (issues.len == 1) "" else "s", label });
    const shown = @min(issues.len, max_issues_per_file);
    for (issues[0..shown]) |it| {
        try out.appendSlice(a, "  ");
        if (it.line > 0 and it.col > 0) {
            try out.print(a, "{d}:{d} ", .{ it.line, it.col });
        } else if (it.line > 0) {
            try out.print(a, "{d} ", .{it.line});
        }
        try appendClean(&out, a, it.message, max_message_bytes);
        try out.append(a, '\n');
        const src = std.mem.trim(u8, sourceLine(after, it.line) orelse "", " \t");
        if (src.len > 0) {
            try out.appendSlice(a, "     | ");
            try appendClean(&out, a, src, max_source_bytes);
            try out.append(a, '\n');
        }
    }
    if (issues.len > shown) try out.print(a, "  (+{d} more)\n", .{issues.len - shown});
    return out.toOwnedSlice(a);
}

// ---------------------------------------------------------------- F5

/// Llave de "esta nota ya se dio": ruta + contenido de después.
pub fn contentKey(path: []const u8, content: []const u8) u64 {
    var h = std.hash.Wyhash.init(0x6169_6465_725f_6563);
    h.update(path);
    h.update("\x00");
    h.update(content);
    return h.final();
}

/// Cuenta de notas del arnés: `max_notes_per_turn` por turno del usuario y
/// nunca la misma (archivo+contenido) dos veces en la sesión.
pub const Ledger = struct {
    seen: std.AutoHashMapUnmanaged(u64, void) = .empty,
    turn_notes: u32 = 0,

    pub fn deinit(self: *Ledger, a: Allocator) void {
        self.seen.deinit(a);
        self.* = undefined;
    }

    /// Nuevo turno del usuario: el tope vuelve a cero; lo visto se queda.
    pub fn startTurn(self: *Ledger) void {
        self.turn_notes = 0;
    }

    /// Ya no entran notas en este turno (el que llama puede ni revisar).
    pub fn exhausted(self: *const Ledger) bool {
        return self.turn_notes >= max_notes_per_turn;
    }

    /// true = dar la nota (y queda anotada). false = ya se dio para ese
    /// archivo+contenido, o el turno llegó al tope (entonces NO se anota: si
    /// el mismo contenido vuelve en otro turno, se puede dar).
    pub fn admit(self: *Ledger, a: Allocator, key: u64) !bool {
        if (self.seen.contains(key)) return false;
        if (self.exhausted()) return false;
        try self.seen.put(a, key, {});
        self.turn_notes += 1;
        return true;
    }
};

// ---------------------------------------------------------------- runner

pub const RunOptions = struct {
    /// 0 = default_timeout_ms. Se redondea hacia arriba a segundos (procrun).
    timeout_ms: u32 = default_timeout_ms,
    /// Entorno del revisor (terminado en null); null = el del proceso sin
    /// NODE_OPTIONS y con NO_COLOR=1.
    envp: ?[]const ?[*:0]const u8 = null,
    /// Directorio de trabajo del revisor (absoluto). null = uno privado
    /// nuevo bajo /tmp que se borra entero; si se da, solo se borra la
    /// entrada (los contratos miran que quede vacío: sin .zig-cache ni
    /// __pycache__).
    work_dir: ?[]const u8 = null,
    /// Bandera de Esc: al levantarse, el revisor en curso se mata (procrun)
    /// y el resultado es null.
    abort: ?*const std.atomic.Value(bool) = null,
};

fn timeoutSeconds(ms: u32) u32 {
    const eff = if (ms == 0) default_timeout_ms else ms;
    return @max(1, (eff + 999) / 1000);
}

/// environ del proceso sin NODE_OPTIONS (un --require del usuario correría
/// código al revisar) y con NO_COLOR=1.
fn checkerEnv(a: Allocator) ![]const ?[*:0]const u8 {
    var list: std.ArrayList(?[*:0]const u8) = .empty;
    errdefer list.deinit(a);
    var i: usize = 0;
    while (std.c.environ[i]) |e| : (i += 1) {
        const entry = std.mem.span(e);
        const eq = std.mem.indexOfScalar(u8, entry, '=') orelse entry.len;
        const name = entry[0..eq];
        if (std.mem.eql(u8, name, "NODE_OPTIONS") or std.mem.eql(u8, name, "NO_COLOR")) continue;
        try list.append(a, e);
    }
    try list.append(a, "NO_COLOR=1");
    // procrun castea el slice a [*:null]: el centinela es obligatorio.
    try list.append(a, null);
    return list.toOwnedSlice(a);
}

const TempInput = struct {
    dir: []const u8,
    path: []const u8,
    owns_dir: bool,

    /// null si no se pudo crear (disco lleno, /tmp sin permiso): no se revisa.
    fn create(a: Allocator, work_dir: ?[]const u8, content: []const u8) !?TempInput {
        var threaded = std.Io.Threaded.init(a, .{});
        defer threaded.deinit();
        const io = threaded.io();
        const cwd = std.Io.Dir.cwd();
        var owns = false;
        const dir = if (work_dir) |w| w else blk: {
            var rnd: [8]u8 = undefined;
            fsutil.randomBytes(&rnd);
            const d = try std.fmt.allocPrint(a, "/tmp/" ++ temp_prefix ++ "{x}", .{&rnd});
            cwd.createDir(io, d, .fromMode(0o700)) catch return null;
            owns = true;
            break :blk d;
        };
        const path = try std.fmt.allocPrint(a, "{s}/" ++ input_name, .{dir});
        const file = cwd.createFile(io, path, .{ .exclusive = true, .permissions = .fromMode(0o600) }) catch {
            if (owns) cwd.deleteDir(io, dir) catch {};
            return null;
        };
        defer file.close(io);
        file.writePositionalAll(io, content, 0) catch {
            cwd.deleteFile(io, path) catch {};
            if (owns) cwd.deleteDir(io, dir) catch {};
            return null;
        };
        return .{ .dir = dir, .path = path, .owns_dir = owns };
    }

    fn destroy(self: TempInput, a: Allocator) void {
        var threaded = std.Io.Threaded.init(a, .{});
        defer threaded.deinit();
        const io = threaded.io();
        const cwd = std.Io.Dir.cwd();
        cwd.deleteFile(io, self.path) catch {};
        // Entero: si un revisor dejara algo (cache), tampoco queda.
        if (self.owns_dir) cwd.deleteTree(io, self.dir) catch {};
    }
};

/// Corre `exec <cmd> < input` en el directorio del temporal. null si el
/// revisor no está (126/127), lo mató una señal o venció el plazo.
fn runChecker(a: Allocator, envp: []const ?[*:0]const u8, input: TempInput, cmd: []const u8, merge_stderr: bool, timeout_ms: u32, abort: ?*const std.atomic.Value(bool)) !?procrun.SessionResult {
    if (abort) |flag| if (flag.load(.acquire)) return null;
    const script = try std.fmt.allocPrint(a, "exec {s} < " ++ input_name, .{cmd});
    const res = procrun.runSessionAbortableOpts(a, &[_][]const u8{ "/bin/sh", "-c", script }, input.dir, envp, timeoutSeconds(timeout_ms), merge_stderr, .{
        .abort = abort,
        .role = .background,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (res.timed_out or res.aborted or res.returncode < 0 or res.returncode == 126 or res.returncode == 127) return null;
    return res;
}

const JsMode = enum { commonjs, module };

/// `zig ast-check` y `python3` con salida: 0 → sin errores; 1 con errores
/// entendidos → esos; otra cosa → null.
fn checkWithProcess(
    a: Allocator,
    lang: Lang,
    envp: []const ?[*:0]const u8,
    input: TempInput,
    content: []const u8,
    opts: RunOptions,
    preferred_js: ?JsMode,
    detected_js: ?*?JsMode,
) !?[]Issue {
    const timeout_ms = opts.timeout_ms;
    const abort = opts.abort;
    switch (lang) {
        .zig => {
            const res = (try runChecker(a, envp, input, "zig ast-check --color off", true, timeout_ms, abort)) orelse return null;
            if (res.returncode == 0) return &.{};
            if (res.returncode != 1) return null;
            const parsed = try parseZigFull(a, res.output);
            if (parsed.errors == 0) return null;
            return parsed.issues;
        },
        .python => {
            const cmd = "python3 -I -B -W ignore -c '" ++ python_check_code ++ "'";
            const res = (try runChecker(a, envp, input, cmd, false, timeout_ms, abort)) orelse return null;
            if (res.returncode == 0) return &.{};
            if (res.returncode != 1) return null;
            const issues = try parsePythonCheck(a, res.output);
            if (issues.len == 0) return null;
            return issues;
        },
        .javascript => {
            // Flow (`// @flow`): node no entiende las anotaciones de tipo.
            if (hasFlowPragma(content)) return null;
            if (preferred_js == .module) {
                if (detected_js) |slot| slot.* = .module;
                return notJsxError((try nodeCheck(a, envp, input, "module", timeout_ms, abort)) orelse return null);
            }
            const cjs = (try nodeCheck(a, envp, input, "commonjs", timeout_ms, abort)) orelse return null;
            if (cjs.len == 0 or !isEsmOnlyError(cjs[0].message)) {
                if (detected_js) |slot| slot.* = .commonjs;
                return notJsxError(cjs);
            }
            if (detected_js) |slot| slot.* = .module;
            return notJsxError((try nodeCheck(a, envp, input, "module", timeout_ms, abort)) orelse return null);
        },
        .shell => {
            if (shellUsesZsh(content)) return null;
            const cmd = if (shellWantsBash(content)) "bash -n" else "sh -n";
            const res = (try runChecker(a, envp, input, cmd, true, timeout_ms, abort)) orelse return null;
            if (res.returncode == 0) return &.{};
            const issues = try parseShellCheck(a, res.output);
            if (issues.len == 0) return null;
            return issues;
        },
        .go => {
            const res = (try runChecker(a, envp, input, "gofmt -e", true, timeout_ms, abort)) orelse return null;
            if (res.returncode == 0) return &.{};
            if (res.returncode != 2) return null;
            const issues = try parseGofmtCheck(a, res.output);
            if (issues.len == 0) return null;
            return issues;
        },
        .json => unreachable,
    }
}

/// `Unexpected token '<'` es casi siempre JSX (React con .js, Next.js):
/// node no lo entiende y no se puede saber si es un error (null). Un
/// marcador de conflicto (`<<<<<<<`) da `'<<'` y sí se avisa.
fn notJsxError(issues: []Issue) ?[]Issue {
    if (issues.len > 0 and std.mem.eql(u8, issues[0].message, "Unexpected token '<'")) return null;
    return issues;
}

/// `@flow` / `@noflow` en un comentario del principio del archivo.
fn hasFlowPragma(content: []const u8) bool {
    const head = content[0..@min(content.len, 1024)];
    return std.mem.indexOf(u8, head, "@flow") != null or std.mem.indexOf(u8, head, "@noflow") != null;
}

fn nodeCheck(a: Allocator, envp: []const ?[*:0]const u8, input: TempInput, input_type: []const u8, timeout_ms: u32, abort: ?*const std.atomic.Value(bool)) !?[]Issue {
    const cmd = try std.fmt.allocPrint(a, "node --check --input-type={s}", .{input_type});
    const res = (try runChecker(a, envp, input, cmd, true, timeout_ms, abort)) orelse return null;
    if (res.returncode == 0) return &.{};
    if (res.returncode != 1) return null;
    const issues = try parseNodeCheck(a, res.output);
    if (issues.len == 0) return null;
    return issues;
}

/// `runCheckWith` con las opciones por defecto y el plazo dado.
pub fn runCheck(a: Allocator, lang: Lang, content: []const u8, timeout_ms: u32) !?[]Issue {
    return runCheckWith(a, lang, content, .{ .timeout_ms = timeout_ms });
}

/// Errores de sintaxis de `content`, o null si no se puede saber: revisor
/// ausente, plazo vencido, salida que no se entiende o contenido de más de
/// `max_check_bytes`. JSON corre en proceso. Lo devuelto vive en `a`
/// (freeIssues); lo de procrun va en un arena interno.
pub fn runCheckWith(a: Allocator, lang: Lang, content: []const u8, opts: RunOptions) !?[]Issue {
    return runCheckInternal(a, lang, content, opts, null, null);
}

fn runCheckInternal(
    a: Allocator,
    lang: Lang,
    content: []const u8,
    opts: RunOptions,
    preferred_js: ?JsMode,
    detected_js: ?*?JsMode,
) !?[]Issue {
    if (content.len > max_check_bytes) return null;
    if (lang == .json) return try checkJson(a, content);
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const envp = opts.envp orelse try checkerEnv(arena);
    const input = (try TempInput.create(arena, opts.work_dir, content)) orelse return null;
    defer input.destroy(arena);
    const issues = (try checkWithProcess(arena, lang, envp, input, content, opts, preferred_js, detected_js)) orelse return null;
    return try dupeIssues(a, issues);
}

/// ¿Está el revisor de `lang` en el PATH? (JSON siempre.)
pub fn checkerAvailable(a: Allocator, lang: Lang) bool {
    return checkerAvailableWith(a, lang, null);
}

pub fn checkerAvailableWith(a: Allocator, lang: Lang, envp_opt: ?[]const ?[*:0]const u8) bool {
    const bin = switch (lang) {
        .zig => "zig",
        .python => "python3",
        .javascript => "node",
        .shell => "sh",
        .go => "gofmt",
        .json => return true,
    };
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const envp = envp_opt orelse (checkerEnv(arena) catch return false);
    const script = std.fmt.allocPrint(arena, "command -v {s} >/dev/null 2>&1", .{bin}) catch return false;
    const res = procrun.runSession(arena, &[_][]const u8{ "/bin/sh", "-c", script }, "", envp, 10, true) catch return false;
    return !res.timed_out and res.returncode == 0;
}

// ---------------------------------------------------------------- checkEdit

/// Errores NUEVOS de una edición de `path`: revisa `after`; solo si tiene
/// errores revisa `before` (null = archivo nuevo, sin línea base) y deja los
/// que no estaban. null si el archivo no se revisa o no se puede revisar
/// (incluido un `before` que no se pudo revisar: sin línea base no se avisa).
pub fn checkEdit(a: Allocator, path: []const u8, before: ?[]const u8, after: []const u8, timeout_ms: u32) !?[]Issue {
    return checkEditWith(a, path, before, after, .{ .timeout_ms = timeout_ms });
}

pub fn checkEditWith(a: Allocator, path: []const u8, before: ?[]const u8, after: []const u8, opts: RunOptions) !?[]Issue {
    const lang = langFor(path) orelse return null;
    if (before) |base| {
        if (std.mem.eql(u8, base, after)) return try a.alloc(Issue, 0);
    }
    var detected_js: ?JsMode = null;
    const after_issues = (try runCheckInternal(a, lang, after, opts, null, &detected_js)) orelse return null;
    if (after_issues.len == 0) return after_issues;
    // Un comentario en un .json que no es JSON estricto (package.json…)
    // puede ser JSONC de su lector: no se sabe (null).
    if (lang == .json and !isStrictJson(path) and std.mem.eql(u8, after_issues[0].message, json_comment_message)) {
        freeIssues(a, after_issues);
        return null;
    }
    const base = before orelse return after_issues;
    defer freeIssues(a, after_issues);
    const before_issues = (try runCheckInternal(a, lang, base, opts, detected_js, null)) orelse return null;
    defer freeIssues(a, before_issues);
    const fresh = try newIssues(a, before_issues, after_issues);
    if (before_issues.len == 0) return fresh;
    // Error enmascarado (revisión 2026-11-01): con errores en `before`, los
    // revisores callan otros (Python, node y JSON paran en el primero; Zig
    // no corre AstGen si no parsea). Un error "nuevo" en una línea que la
    // edición no tocó ya estaba: arreglar el primero solo lo destapó.
    defer freeIssues(a, fresh);
    const span = changedSpan(base, after);
    var kept: std.ArrayList(Issue) = .empty;
    defer kept.deinit(a);
    for (fresh) |it| {
        if (it.line == 0 or (it.line >= span.first and it.line <= span.last)) try kept.append(a, it);
    }
    return try dupeIssues(a, kept.items);
}

/// Líneas de `after` (1-based, inclusivas) entre el prefijo y el sufijo que
/// comparte con `before`: lo que la edición tocó. Si no tocó ninguna línea
/// entera (solo borró), `first > last`.
const Span = struct { first: u32, last: u32 };

fn changedSpan(before: []const u8, after: []const u8) Span {
    var bl: std.ArrayList([]const u8) = .empty;
    var al: std.ArrayList([]const u8) = .empty;
    const page = std.heap.page_allocator;
    defer bl.deinit(page);
    defer al.deinit(page);
    var bit = std.mem.splitScalar(u8, before, '\n');
    while (bit.next()) |l| bl.append(page, l) catch return .{ .first = 1, .last = std.math.maxInt(u32) };
    var ait = std.mem.splitScalar(u8, after, '\n');
    while (ait.next()) |l| al.append(page, l) catch return .{ .first = 1, .last = std.math.maxInt(u32) };
    var pre: usize = 0;
    while (pre < bl.items.len and pre < al.items.len and std.mem.eql(u8, bl.items[pre], al.items[pre])) pre += 1;
    var suf: usize = 0;
    while (suf < bl.items.len - pre and suf < al.items.len - pre and
        std.mem.eql(u8, bl.items[bl.items.len - 1 - suf], al.items[al.items.len - 1 - suf])) suf += 1;
    const first = pre + 1;
    const last = al.items.len - suf;
    return .{
        .first = std.math.cast(u32, first) orelse std.math.maxInt(u32),
        .last = std.math.cast(u32, last) orelse std.math.maxInt(u32),
    };
}

test "edit_check: revisa Shell (.sh/.bash) con sh/bash -n y parsea gofmt -e (.go)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try std.testing.expectEqual(@as(?Lang, .shell), langFor("scripts/deploy.sh"));
    try std.testing.expectEqual(@as(?Lang, .shell), langFor("scripts/env.bash"));
    try std.testing.expectEqual(@as(?Lang, .go), langFor("cmd/server/main.go"));

    const go_issues = try parseGofmtCheck(a, "<standard input>:7:14: expected ';', found '}'\n");
    try std.testing.expectEqual(@as(usize, 1), go_issues.len);
    try std.testing.expectEqual(@as(u32, 7), go_issues[0].line);
    try std.testing.expectEqual(@as(u32, 14), go_issues[0].col);

    if (checkerAvailable(a, .shell)) {
        const ok = (try runCheck(a, .shell, "#!/bin/sh\nx=1\necho \"$x\"\n", default_timeout_ms)).?;
        try std.testing.expectEqual(@as(usize, 0), ok.len);
        const bad = (try runCheck(a, .shell, "#!/bin/sh\nif [ 1 -eq 1 ]; then\n  echo hi\n", default_timeout_ms)).?;
        try std.testing.expect(bad.len >= 1);
    }
}
