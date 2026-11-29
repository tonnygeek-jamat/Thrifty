//! Forma de la salida de Grepy antes de que la vea el modelo.
//!
//! Módulo PURO (las corridas extra las hace el arnés con los comandos que
//! este módulo arma). PLAN_GREPY_INDEXACION fases 3, 5 y 8:
//!
//! - exact: la plantilla del mini.yaml corta a ciegas a los 10 000
//!   caracteres (cabeza 5 000 + cola 5 000, a media línea) y `text_cap`
//!   nunca llegaba a actuar. `budgetLines` deja la salida bajo 9 500 code
//!   points con líneas enteras agrupadas por archivo, descarta primero el
//!   contexto y dice al pie qué quedó fuera, con conteos por archivo.
//! - exact multiline: `rg --json` → una línea `path:line: texto` (≤200
//!   caracteres) por match.
//! - concept con semble ("brg", versus del 2026-10-31): por archivo el mejor
//!   chunk que no sea la cabecera, y la ventana de 15 líneas que cubre más
//!   raíces del query en los 5 mejores archivos.
//! - graph: detectar "no encontró nada" para contrastarlo con exact.
const std = @import("std");
const grepy = @import("grepy.zig");
const grepy_query = @import("grepy_query.zig");

const Allocator = std.mem.Allocator;

/// Bajo los dos cortes: la plantilla (10 000 caracteres) y text_cap (16 KB).
/// Esperas (s) del reintento cuando otro proceso tiene el lock del índice:
/// ~20 s en total, cada una cortable con Esc.
pub const lock_retry_delays_s = [_]u32{ 1, 2, 3, 4, 5, 5 };

/// concept durante el primer build: cuánto se espera a que su índice
/// termine antes de quedarse con el respaldo de texto.
pub const concept_wait_ms: u64 = 20_000;
pub const concept_wait_step_ms: u64 = 500;
/// Primera línea del respaldo de concept (grepy.buildConceptFallback).
pub const concept_fallback_marker = "[Grepy: the semantic index for concept is still being built";

pub fn isConceptFallback(text: []const u8) bool {
    return std.mem.startsWith(u8, std.mem.trimStart(u8, text, " \t\r\n"), concept_fallback_marker);
}

/// #46: en una sesión en subcarpeta, un `path` que no existe desde el cwd
/// pero sí desde la raíz se resuelve desde la raíz y se avisa.
pub const path_from_root_marker = "[Grepy: path resolved from the project root";

pub fn pathFromRootNote(alloc: Allocator, path: []const u8, used: []const u8) ![]const u8 {
    return std.fmt.allocPrint(alloc, "{s}: '{s}' does not exist in the current directory; searched '{s}'. Paths here are relative to the current directory.]", .{ path_from_root_marker, path, used });
}

/// rg con una ruta inexistente: rc 2 y `rg: <path>: No such file or
/// directory (os error 2)` (rg 15). Con `--sort=path`, el mismo texto.
pub fn rgPathMissing(rc: i64, text: []const u8) bool {
    if (rc != 2) return false;
    return std.mem.indexOf(u8, text, "No such file or directory") != null or std.mem.indexOf(u8, text, "IO error for operation on") != null;
}

// ---------------------------------------------------------------------------
// postPlan: qué hace el post-proceso con una salida Grepy (PLAN fase 5).
// Función pura: `finishGrepyOutput` (app.zig) solo ejecuta lo que dice. Se
// llama al principio (reintento, espera) y otra vez tras ellos, porque una
// espera de concept cambia el motor y el código de salida.
// ---------------------------------------------------------------------------

pub const PostInput = struct {
    mode: []const u8,
    engine: []const u8,
    op: []const u8 = "",
    /// Comando que corrió (rg --json → multiline).
    cmd: []const u8 = "",
    rc: i64 = 0,
    text: []const u8 = "",
    /// count/files de exact.
    listing: bool = false,
    has_path: bool = false,
    /// El query del modelo (para decidir el respaldo de concept tras un
    /// exact sin resultados).
    query: []const u8 = "",
    /// concept tiene a semble listo (no construyendo, no el respaldo de
    /// texto): solo entonces vale correrlo tras un exact vacío.
    concept_ready: bool = false,
};

pub const Shape = enum {
    none,
    /// exact multiline: `rg --json` → una línea por match.
    rg_json,
    /// exact count/files: cortes en líneas enteras.
    listing,
    /// exact normal: presupuesto por archivo con pie.
    lines,
    /// concept con semble: brg (rangos por archivo).
    semble_brg,
    /// graph cbm callers/callees/impact: tabla → forma de codegraph.
    cbm_calls,
    /// graph cbm affected: tests aparte, tests propios.
    cbm_affected,
    /// graph cbm node/explore: ambigüedad y rutas relativas.
    cbm_node,
    /// graph node con una ruta: el mapa del archivo (grepy_read), del motor
    /// que sea o nativo si el motor no lo conoce o quedó viejo.
    file_map,
};

pub const Freshness = enum { none, graph, zg };

pub const PostPlan = struct {
    /// Otro proceso tiene el lock del índice: reintentar (lock_retry_delays_s).
    lock_retry: bool = false,
    /// concept cayó al respaldo de texto: esperar el primer build.
    concept_wait: bool = false,
    shape: Shape = .none,
    /// codegraph no conoce el símbolo: preguntarle a cbm (si está listo).
    cbm_fallback: bool = false,
    /// codegraph contestó con definiciones solo de Rust: cbm es más preciso
    /// en Rust (versus en 2 repos, PLAN §9.8); se le pregunta a cbm.
    rust_via_cbm: bool = false,
    /// concept/graph con `path`: avisar si cae fuera de la raíz.
    outside_check: bool = false,
    /// graph callers/impact: si no vio nada, contrastar con exact.
    contrast: bool = false,
    /// graph: todo pasa por el presupuesto en líneas enteras.
    budget_graph: bool = false,
    /// Nota de frescura con lo sucio (grafo o zg; semble se refresca solo).
    freshness: Freshness = .none,
    /// exact sin resultados con una pregunta de varias palabras o una
    /// alternancia de nombres: concept (semble) busca lo mismo por
    /// significado y sus mejores archivos viajan en la misma observación
    /// (PLAN_CONCEPT 2.3; 47 de 372 exact reales volvieron vacíos y nada
    /// pasaba después salvo otra adivinanza).
    concept_after_miss: bool = false,
};

/// ¿Un exact vacío con este query merece el respaldo de concept? Dos o más
/// palabras (una idea, no un nombre exacto) o una alternancia de nombres
/// (el modelo adivina la grafía). Un identificador solo o un regex de un
/// token, no: ahí concept tendría poco que decir.
pub fn conceptWorthMiss(q0: []const u8) bool {
    const q = std.mem.trim(u8, q0, " \t\r\n");
    if (q.len < 3) return false;
    if (grepy_query.guessingIdentifiers(q)) return true;
    const shape = grepy_query.shapeOf(q);
    if (shape == .ident_alternation or shape == .word_guess) return true;
    var words: usize = 0;
    var it = std.mem.tokenizeAny(u8, q, " \t");
    while (it.next()) |_| words += 1;
    return words >= 2 and shape != .regex;
}

fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

pub fn lockBusy(rc: i64, text: []const u8) bool {
    if (rc == 0) return false;
    const head = std.mem.trimStart(u8, text, " \t\r\n");
    const first = head[0..@min(head.len, 200)];
    return std.mem.indexOf(u8, first, "LOCK.BUSY") != null or std.mem.indexOf(u8, first, "locked by another process") != null;
}

/// ¿Todas las definiciones que nombra codegraph son de Rust? Sus
/// encabezados son `function x (rust) — src/a.rs:2 (1):`.
pub fn codegraphRustOnly(text: []const u8) bool {
    var rust = false;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        if (line.len == 0 or line[0] == ' ') continue;
        const dash = std.mem.indexOf(u8, line, ") \u{2014} ") orelse continue;
        const open = std.mem.lastIndexOfScalar(u8, line[0..dash], '(') orelse continue;
        const lang = line[open + 1 .. dash];
        if (std.mem.indexOfScalar(u8, lang, ' ') != null) continue;
        if (!std.mem.eql(u8, lang, "rust")) return false;
        rust = true;
    }
    return rust;
}

pub fn postPlan(in: PostInput) PostPlan {
    var p: PostPlan = .{};
    const graph = eq(in.mode, "graph");
    const concept = eq(in.mode, "concept");
    // El mapa de un archivo: sin contraste, sin cbm de respaldo, sin nota de
    // frescura (el arnés lo verifica contra el contenido actual).
    if (graph and eq(in.op, "map")) {
        p.lock_retry = !eq(in.engine, "native") and lockBusy(in.rc, in.text);
        p.shape = .file_map;
        p.budget_graph = true;
        return p;
    }
    // Una búsqueda exact de "LOCK.BUSY" no es un lock: solo los motores
    // con índice, con error y con el aviso al principio.
    p.lock_retry = (graph or concept) and lockBusy(in.rc, in.text);
    p.concept_wait = concept and isConceptFallback(in.text);
    if (eq(in.mode, "exact")) {
        p.shape = if (std.mem.indexOf(u8, in.cmd, "rg --json") != null) .rg_json else if (in.listing) .listing else .lines;
    } else if (eq(in.mode, "filename") and in.rc == 0) {
        p.shape = .listing;
    } else if (concept and eq(in.engine, "semble") and in.rc == 0 and !p.concept_wait) {
        p.shape = .semble_brg;
    } else if (graph and eq(in.engine, "cbm")) {
        if (eq(in.op, "callers") or eq(in.op, "callees") or eq(in.op, "impact")) {
            p.shape = .cbm_calls;
        } else if (eq(in.op, "affected")) {
            p.shape = .cbm_affected;
        } else p.shape = .cbm_node;
    }
    p.cbm_fallback = graph and eq(in.engine, "codegraph") and codegraphNotFound(in.text);
    p.rust_via_cbm = graph and eq(in.engine, "codegraph") and !p.cbm_fallback and
        (eq(in.op, "callers") or eq(in.op, "callees") or eq(in.op, "impact")) and codegraphRustOnly(in.text);
    p.outside_check = (graph or concept) and in.has_path;
    p.contrast = graph and (eq(in.op, "callers") or eq(in.op, "impact"));
    p.budget_graph = graph;
    if (graph and !eq(in.engine, "none")) {
        p.freshness = .graph;
    } else if (concept and eq(in.engine, "zg")) p.freshness = .zg;
    // Un exact que no encontró nada (rc 1 de rg; rc 2 es un error) y
    // concept listo: el respaldo por significado va en la misma observación.
    p.concept_after_miss = eq(in.mode, "exact") and in.rc == 1 and in.concept_ready and conceptWorthMiss(in.query);
    return p;
}

pub const budget_cp: usize = 9_500;
/// Lo que se reserva para el pie.
const footer_reserve: usize = 700;

fn codepoints(s: []const u8) usize {
    return std.unicode.utf8CountCodepoints(s) catch s.len;
}

pub const Line = struct {
    file: []const u8,
    line: []const u8,
    text: []const u8,
    /// Línea de contexto (`path-N-texto`), no un match.
    context: bool,
};

fn allDigits(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |c| if (!std.ascii.isDigit(c)) return false;
    return true;
}

/// Tope en bytes además de code points: `text_cap` corta en bytes (16 KB) y
/// el texto no ASCII pesa más de un byte por code point.
pub const budget_bytes: usize = 14_500;

/// `path\x00N:texto` (match) o `path\x00N-texto` (contexto) de `rg -n -H
/// --null`: el NUL separa la ruta sin ambigüedad (una ruta con fechas o una
/// línea con `n-1-i` ya no confunden). Sin NUL, `path:N:texto` como antes.
pub fn parseRgLine(l: []const u8) ?Line {
    if (std.mem.indexOfScalar(u8, l, 0)) |nul| {
        const rest = l[nul + 1 ..];
        var j: usize = 0;
        while (j < rest.len and std.ascii.isDigit(rest[j])) j += 1;
        if (j == 0 or j >= rest.len or (rest[j] != ':' and rest[j] != '-')) return null;
        return .{ .file = l[0..nul], .line = rest[0..j], .text = rest[j + 1 ..], .context = rest[j] == '-' };
    }
    var i: usize = 0;
    while (i < l.len) : (i += 1) {
        const c = l[i];
        if (c != ':' and c != '-') continue;
        var j = i + 1;
        while (j < l.len and std.ascii.isDigit(l[j])) j += 1;
        if (j == i + 1 or j >= l.len or l[j] != c) continue;
        if (i == 0) return null;
        return .{ .file = l[0..i], .line = l[i + 1 .. j], .text = l[j + 1 ..], .context = c == '-' };
    }
    return null;
}

/// La forma que ve el modelo: el NUL de `--null` vuelve a ser `:`.
fn denul(alloc: Allocator, text: []const u8) ![]const u8 {
    if (std.mem.indexOfScalar(u8, text, 0) == null) return text;
    const out = try alloc.dupe(u8, text);
    // `-l --null` separa las rutas solo con NUL (sin saltos de línea): ahí
    // cada NUL es un registro. Si no, un NUL antes de un salto o del fin
    // también lo es, y el resto separa la ruta del número de línea.
    const records_only = std.mem.indexOfScalar(u8, text, '\n') == null;
    var i: usize = 0;
    while (i < out.len) : (i += 1) {
        if (out[i] != 0) continue;
        out[i] = if (records_only or i + 1 >= out.len or out[i + 1] == '\n') '\n' else ':';
    }
    return std.mem.replaceOwned(u8, alloc, out, "\n\n", "\n");
}

const Group = struct {
    file: []const u8,
    lines: std.ArrayList(Line) = .empty,
    matches: usize = 0,
    shown: usize = 0,
};

fn fits(used_cp: usize, used_b: usize, add_cp: usize, add_b: usize, limit_cp: usize, limit_b: usize) bool {
    return used_cp + add_cp <= limit_cp and used_b + add_b <= limit_b;
}

/// Recorta una salida de `rg -n` al presupuesto. Bajo el presupuesto no se
/// toca (solo vuelve el NUL a `:`).
pub fn budgetLines(alloc: Allocator, text0: []const u8, budget: usize) ![]const u8 {
    const flat = try denul(alloc, text0);
    if (codepoints(flat) <= budget and flat.len <= budget_bytes) return flat;
    const text = text0;
    var preface: std.ArrayList([]const u8) = .empty;
    var groups: std.ArrayList(Group) = .empty;
    var index: std.StringHashMapUnmanaged(usize) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    var unparsed: usize = 0;
    while (it.next()) |raw| {
        const l = std.mem.trimEnd(u8, raw, "\r");
        if (l.len == 0 or std.mem.eql(u8, l, "--")) continue;
        if (parseRgLine(l)) |pl| {
            const gi = if (index.get(pl.file)) |k| k else blk: {
                try groups.append(alloc, .{ .file = pl.file });
                try index.put(alloc, pl.file, groups.items.len - 1);
                break :blk groups.items.len - 1;
            };
            const g = &groups.items[gi];
            try g.lines.append(alloc, pl);
            if (!pl.context) g.matches += 1;
        } else if (groups.items.len == 0 and preface.items.len < 8) {
            try preface.append(alloc, l);
        } else unparsed += 1;
    }
    // Nada con forma `path:N:` o líneas que no se entienden: corte en líneas
    // enteras (nunca se pierde salida en silencio).
    if (groups.items.len == 0 or unparsed > 0) return budgetPlain(alloc, flat, budget);
    var total_matches: usize = 0;
    for (groups.items) |g| total_matches += g.matches;

    var out: std.ArrayList(u8) = .empty;
    const limit_cp = budget -| footer_reserve;
    const limit_b = budget_bytes -| footer_reserve;
    for (preface.items) |p| {
        const cut = p[0..@min(p.len, 400)];
        try out.print(alloc, "{s}\n", .{cut});
    }
    var used_cp = codepoints(out.items);
    var used_b = out.items.len;
    var shown_total: usize = 0;
    var had_context = false;
    // Primero sin contexto: un match visible vale más que dos líneas
    // alrededor de otro.
    outer: for (groups.items) |*g| {
        const header_cp = codepoints(g.file) + 1;
        var first = true;
        for (g.lines.items) |ln| {
            if (ln.context) {
                had_context = true;
                continue;
            }
            const line_cp = ln.line.len + 2 + codepoints(ln.text) + 1;
            const line_b = ln.line.len + 2 + ln.text.len + 1;
            const add_cp = line_cp + (if (first) header_cp else 0);
            const add_b = line_b + (if (first) g.file.len + 1 else 0);
            if (!fits(used_cp, used_b, add_cp, add_b, limit_cp, limit_b)) break :outer;
            if (first) {
                try out.print(alloc, "{s}\n", .{g.file});
                first = false;
            }
            try out.print(alloc, "{s}: {s}\n", .{ ln.line, ln.text });
            used_cp += add_cp;
            used_b += add_b;
            g.shown += 1;
            shown_total += 1;
        }
    }
    const not_shown = total_matches - shown_total;
    try out.print(alloc, "[Grepy: showing {d} of {d} matches", .{ shown_total, total_matches });
    if (not_shown > 0) {
        var files_left: usize = 0;
        for (groups.items) |g| {
            if (g.matches > g.shown) files_left += 1;
        }
        try out.print(alloc, ". Not shown: {d} in {d} file{s}: ", .{ not_shown, files_left, if (files_left == 1) "" else "s" });
        var listed: usize = 0;
        var foot_used: usize = 0;
        for (groups.items) |g| {
            if (g.matches <= g.shown) continue;
            const item_cost = codepoints(g.file) + 8;
            if (listed > 0 and (listed >= 12 or foot_used + item_cost > footer_reserve - 200)) break;
            if (listed > 0) try out.appendSlice(alloc, ", ");
            try out.print(alloc, "{s} ({d})", .{ g.file, g.matches - g.shown });
            listed += 1;
            foot_used += item_cost;
        }
        if (listed < files_left) try out.print(alloc, ", +{d} more files", .{files_left - listed});
    }
    if (had_context) try out.appendSlice(alloc, ". Context lines were dropped to fit");
    try out.appendSlice(alloc, ". Narrow with path/include, or count:true for per-file counts.]");
    return out.items;
}

/// Salida sin forma `path:N:` (listas de -l, conteos -c): líneas enteras
/// hasta el presupuesto y cuántas quedaron fuera.
pub fn budgetPlain(alloc: Allocator, text0: []const u8, budget: usize) ![]const u8 {
    const text = try denul(alloc, text0);
    if (codepoints(text) <= budget and text.len <= budget_bytes) return text;
    var out: std.ArrayList(u8) = .empty;
    var lines: usize = 0;
    var shown: usize = 0;
    const limit = budget -| 200;
    const limit_b = budget_bytes -| 200;
    var it = std.mem.splitScalar(u8, text, '\n');
    var full = false;
    var out_cp: usize = codepoints(out.items);
    while (it.next()) |l| {
        if (l.len == 0) continue;
        lines += 1;
        if (full) continue;
        const l_cp = codepoints(l);
        if (out_cp + l_cp + 1 > limit or out.items.len + l.len + 1 > limit_b) {
            full = true;
            continue;
        }
        try out.print(alloc, "{s}\n", .{l});
        out_cp += l_cp + 1;
        shown += 1;
    }
    try out.print(alloc, "[Grepy: showing {d} of {d} lines. Narrow with path/include.]", .{ shown, lines });
    return out.items;
}

fn squeeze(alloc: Allocator, s: []const u8, max_cp: usize) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var space = false;
    var cps: usize = 0;
    var i: usize = 0;
    const t = std.mem.trim(u8, s, " \t\r\n");
    while (i < t.len) {
        const c = t[i];
        if (c == ' ' or c == '\t' or c == '\n' or c == '\r') {
            space = true;
            i += 1;
            continue;
        }
        if (space) {
            try out.append(alloc, ' ');
            cps += 1;
            space = false;
        }
        const n = std.unicode.utf8ByteSequenceLength(c) catch 1;
        const end = @min(i + n, t.len);
        if (cps >= max_cp) {
            try out.appendSlice(alloc, "…");
            break;
        }
        try out.appendSlice(alloc, t[i..end]);
        cps += 1;
        i = end;
    }
    return out.items;
}

/// `rg --json` (multiline) → una línea por match. `limit` cuenta matches.
pub fn shapeRgJson(alloc: Allocator, text: []const u8, limit: ?u32) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var matches: usize = 0;
    var shown: usize = 0;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |l| {
        if (l.len == 0 or l[0] != '{') {
            // Líneas que no son JSON (la nota del regex roto) pasan tal cual.
            if (l.len > 0) try out.print(alloc, "{s}\n", .{l});
            continue;
        }
        const v = std.json.parseFromSliceLeaky(std.json.Value, alloc, l, .{}) catch continue;
        if (v != .object) continue;
        const ty = v.object.get("type") orelse continue;
        if (ty != .string or !std.mem.eql(u8, ty.string, "match")) continue;
        const data = v.object.get("data") orelse continue;
        if (data != .object) continue;
        matches += 1;
        if (limit) |n| if (shown >= n) continue;
        const path = jsonText(data.object.get("path")) orelse (jsonBytes(alloc, data.object.get("path")) orelse "?");
        const line_no: ?i64 = if (data.object.get("line_number")) |ln| (if (ln == .integer) ln.integer else null) else null;
        const body = jsonText(data.object.get("lines")) orelse (jsonBytes(alloc, data.object.get("lines")) orelse "");
        if (line_no) |n| {
            try out.print(alloc, "{s}:{d}: {s}\n", .{ path, n, try squeeze(alloc, body, 200) });
        } else {
            try out.print(alloc, "{s}: {s}\n", .{ path, try squeeze(alloc, body, 200) });
        }
        shown += 1;
    }
    if (limit != null and matches > shown) {
        try out.print(alloc, "[Grepy: limit reached: showing {d} of {d} matches.]\n", .{ shown, matches });
    }
    return std.mem.trimEnd(u8, out.items, "\n");
}

/// `{"bytes": "<base64>"}` (rutas o líneas que no son UTF-8).
fn jsonBytes(alloc: Allocator, v: ?std.json.Value) ?[]const u8 {
    const x = v orelse return null;
    if (x != .object) return null;
    const b = x.object.get("bytes") orelse return null;
    if (b != .string) return null;
    const dec = std.base64.standard.Decoder;
    const n = dec.calcSizeForSlice(b.string) catch return null;
    const out = alloc.alloc(u8, n) catch return null;
    dec.decode(out, b.string) catch return null;
    // Lo que no sea UTF-8 se muestra con `?`.
    for (out) |*c| if (c.* >= 0x80) {
        c.* = '?';
    };
    return out;
}

fn jsonText(v: ?std.json.Value) ?[]const u8 {
    const x = v orelse return null;
    if (x != .object) return null;
    const t = x.object.get("text") orelse return null;
    return if (t == .string) t.string else null;
}

// ---------------------------------------------------------------------------
// concept con semble: brg
// ---------------------------------------------------------------------------

pub const Chunk = struct { file: []const u8, start: u32, end: u32 };

pub const BrgFilter = struct {
    /// Prefijo de ruta (relativo a la raíz) o null.
    path: ?[]const u8 = null,
    /// Glob simple `*.ext` o un tipo conocido (`zig`, `ts`…); null = todos.
    file_type: ?[]const u8 = null,
    include: ?[]const u8 = null,
    /// Archivos que se muestran (limit del modelo; por defecto 10).
    max_files: usize = 10,
    /// Carpetas cuyos hits se descartan (PLAN_CONCEPT 1.1): semble honra
    /// `.gitignore` y `.sembleignore` pero no `.git/info/exclude`, donde
    /// viven los worktrees del harness; en este checkout 15 de 30 hits eran
    /// gemelos de `.claude/worktrees/`.
    drop_dirs: []const []const u8 = &noise_dirs,
    /// Raíces del query (PLAN_CONCEPT 1.4): el orden de semble se funde
    /// (RRF, k = 60) con el léxico —cuántas raíces aparecen en la ruta y el
    /// snippet de cada archivo—. Vacío = sin re-rank. Medido offline sobre
    /// las 42 preguntas de Thrifty: fileR@10 0,57 → 0,76, fileR@5 0,48 → 0,64,
    /// fileR@1 0,12 → 0,31.
    stems: []const []const u8 = &.{},
    /// Extensión dominante del proyecto (`.zig`): los archivos de otra
    /// extensión pagan una penalización en la fusión (no una partición: un
    /// `.py` que semble puso primero y tiene todas las raíces sigue entre
    /// los mejores). null o "" = sin penalización. No se aplica cuando el
    /// modelo acotó por `file_type`/`include` ni cuando el query nombra
    /// el lenguaje minoritario (una raíz es `python`, `script`, `py`…).
    dominant_ext: ?[]const u8 = null,
};

/// Fusión rank + léxico: puntuación = 1/(k + rank_semble) + w · (raíces
/// presentes / raíces) / k + wp · (raíces en la ruta / raíces) / k. Con w = 2
/// un archivo con todas las raíces vale como subir ~60 puestos; wp = 0,5
/// premia además las raíces que nombran el propio módulo/archivo (+2,5 pts de
/// MRR y +2,3 pts de R@1/R@10 medidos sobre los 87 casos de thrifty y oxi-gui).
pub const rrf_k: f64 = 60.0;
pub const lex_weight: f64 = 2.0;
pub const path_lex_weight: f64 = 0.5;
pub const brg_window_files: usize = 10;
pub const brg_evidence_files: usize = 5;
/// Penalización de un archivo fuera de la extensión dominante: equivale a
/// bajar ~20 puestos de rank (1/60 - 1/80 ≈ 0,004), menos que una raíz
/// de un query de 4 (2 · 0,25 / 60 ≈ 0,008): el léxico decide, la
/// extensión desempata. Con la partición anterior un `.py` nunca entraba
/// en los 5 mejores de un repo Zig aunque fuera la respuesta.
pub const ext_penalty: f64 = 1.0 / 60.0 - 1.0 / 80.0;

/// Palabras del query que nombran un lenguaje o un tipo de archivo: con
/// ellas la extensión dominante no penaliza (el usuario habla del otro
/// lenguaje a propósito). Minúsculas, comparadas con las raíces.
const language_words = [_][]const u8{
    "python",    "script",   "scripts",  "typescript", "javascript", "rust",       "java",   "kotlin",        "swift", "ruby",
    "golang",    "shell",    "bash",     "yaml",       "json",       "markdown",   "docs",   "readme",        "html",  "css",
    "sql",       "lua",      "dart",     "scala",      "php",        "csharp",     "cpp",    "zig",           "eval",  "harness",
    "benchmark", "notebook", "pipeline", "workflow",   "makefile",   "dockerfile", "config", "configuration",
};

/// ¿Alguna raíz del query nombra un lenguaje o un tipo de archivo?
pub fn mentionsLanguage(stems: []const []const u8) bool {
    for (stems) |st| {
        for (language_words) |w| {
            if (std.mem.eql(u8, st, w) or (w.len > st.len and std.mem.startsWith(u8, w, st) and st.len >= 4)) return true;
        }
    }
    return false;
}

/// Carpetas que nunca son una respuesta de concept: copias del árbol
/// (worktrees) e índices de Grepy. Las mismas van al `.sembleignore`.
pub const noise_dirs = [_][]const u8{
    ".claude/worktrees/", ".worktrees/", ".codegraph/", ".codegraph-shadow/", ".codegraph.corrupt-",
    ".codegraph.old-",    ".zvec-grep/", ".dsh-tmp/",   "node_modules/",      ".git/",
};

/// ¿La ruta cae en una carpeta de ruido (en la raíz o anidada)?
pub fn inNoiseDir(file: []const u8, dirs: []const []const u8) bool {
    const f = if (std.mem.startsWith(u8, file, "./")) file[2..] else file;
    for (dirs) |d| {
        if (std.mem.startsWith(u8, f, d)) return true;
        // Anidada: `pkg/.claude/worktrees/x` también.
        var pos: usize = 0;
        while (std.mem.indexOfPos(u8, f, pos, "/")) |k| {
            if (std.mem.startsWith(u8, f[k + 1 ..], d)) return true;
            pos = k + 1;
        }
    }
    return false;
}

/// Más de un tercio de los hits cayó en ruido: vale pedir más (`-k 60`).
pub fn sembleRetryK(hits: SembleHits) ?u32 {
    if (hits.total_before_filter == 0 or hits.dropped_noise * 3 <= hits.total_before_filter) return null;
    return 60;
}

fn extOfType(t: []const u8) ?[]const []const u8 {
    const map = [_]struct { t: []const u8, exts: []const []const u8 }{
        .{ .t = "zig", .exts = &.{".zig"} },
        .{ .t = "rust", .exts = &.{".rs"} },
        .{ .t = "rs", .exts = &.{".rs"} },
        .{ .t = "ts", .exts = &.{ ".ts", ".tsx", ".mts", ".cts" } },
        .{ .t = "typescript", .exts = &.{ ".ts", ".tsx" } },
        .{ .t = "js", .exts = &.{ ".js", ".jsx", ".mjs", ".cjs" } },
        .{ .t = "vue", .exts = &.{".vue"} },
        .{ .t = "py", .exts = &.{".py"} },
        .{ .t = "python", .exts = &.{".py"} },
        .{ .t = "go", .exts = &.{".go"} },
        .{ .t = "markdown", .exts = &.{ ".md", ".markdown" } },
        .{ .t = "md", .exts = &.{ ".md", ".markdown" } },
        .{ .t = "yaml", .exts = &.{ ".yml", ".yaml" } },
        .{ .t = "yml", .exts = &.{ ".yml", ".yaml" } },
        .{ .t = "kotlin", .exts = &.{ ".kt", ".kts" } },
        .{ .t = "ruby", .exts = &.{".rb"} },
        .{ .t = "java", .exts = &.{".java"} },
        .{ .t = "c", .exts = &.{ ".c", ".h" } },
        .{ .t = "cpp", .exts = &.{ ".cpp", ".cc", ".cxx", ".hpp", ".hh", ".h" } },
        .{ .t = "cs", .exts = &.{".cs"} },
        .{ .t = "php", .exts = &.{".php"} },
        .{ .t = "swift", .exts = &.{".swift"} },
        .{ .t = "html", .exts = &.{ ".html", ".htm" } },
        .{ .t = "css", .exts = &.{".css"} },
        .{ .t = "json", .exts = &.{".json"} },
        .{ .t = "sh", .exts = &.{ ".sh", ".bash" } },
        .{ .t = "sql", .exts = &.{".sql"} },
        .{ .t = "javascript", .exts = &.{ ".js", ".jsx", ".mjs", ".cjs" } },
    };
    for (map) |m| if (std.mem.eql(u8, m.t, t)) return m.exts;
    return null;
}

/// Glob como el de rg: `*`, `?`, `**/` (cero o más carpetas), `[...]` y
/// `{a,b}`.
fn globMatch(pat: []const u8, s: []const u8) bool {
    return globMatchDepth(pat, s, 0);
}

fn globMatchDepth(pat: []const u8, s: []const u8, depth: u8) bool {
    const max_brace_depth: u8 = 8;
    const max_brace_alts: usize = 32;
    if (depth < max_brace_depth) {
        if (std.mem.indexOfScalar(u8, pat, '{')) |open| {
            const close = std.mem.indexOfScalarPos(u8, pat, open, '}') orelse return globSimple(pat, s);
            var buf: [512]u8 = undefined;
            var alts = std.mem.splitScalar(u8, pat[open + 1 .. close], ',');
            var count: usize = 0;
            while (alts.next()) |alt| {
                if (count >= max_brace_alts) break;
                count += 1;
                const total = open + alt.len + (pat.len - close - 1);
                if (total > buf.len) continue;
                @memcpy(buf[0..open], pat[0..open]);
                @memcpy(buf[open .. open + alt.len], alt);
                @memcpy(buf[open + alt.len .. total], pat[close + 1 ..]);
                if (globMatchDepth(buf[0..total], s, depth + 1)) return true;
            }
            return false;
        }
    }
    return globSimple(pat, s);
}

fn matchCharClass(set_raw: []const u8, ch: u8) bool {
    var set = set_raw;
    var negate = false;
    if (set.len > 0 and (set[0] == '!' or set[0] == '^')) {
        negate = true;
        set = set[1..];
    }
    var hit = false;
    var k: usize = 0;
    while (k < set.len) : (k += 1) {
        if (k + 2 < set.len and set[k + 1] == '-') {
            if (ch >= set[k] and ch <= set[k + 2]) hit = true;
            k += 2;
        } else if (set[k] == ch) {
            hit = true;
        }
    }
    return hit != negate;
}

fn globSimple(pat: []const u8, s: []const u8) bool {
    // NFA iterativo sobre estados del patrón: O(pat.len * s.len), sin backtracking exponencial.
    if (pat.len > 512) return false;
    var cur: [513]bool = @splat(false);
    var eating: [513]bool = @splat(false);
    cur[0] = true;
    closeGlobEpsilons(pat, &cur);

    for (s) |ch| {
        var nxt: [513]bool = @splat(false);
        var nxt_eating: [513]bool = @splat(false);
        var p: usize = 0;
        while (p < pat.len) : (p += 1) {
            if (p + 3 <= pat.len and std.mem.startsWith(u8, pat[p..], "**/")) {
                if (cur[p] or eating[p]) {
                    nxt_eating[p] = true;
                    if (ch == '/') nxt[p + 3] = true;
                }
                continue;
            }
            if (!cur[p]) continue;
            if (pat[p] == '*') {
                nxt[p] = true;
            } else if (pat[p] == '[') {
                const close = std.mem.indexOfScalarPos(u8, pat, p + 1, ']') orelse continue;
                if (matchCharClass(pat[p + 1 .. close], ch)) nxt[close + 1] = true;
            } else if (pat[p] == '?' or pat[p] == ch) {
                nxt[p + 1] = true;
            }
        }
        closeGlobEpsilons(pat, &nxt);
        cur = nxt;
        eating = nxt_eating;
    }
    return cur[pat.len];
}

fn closeGlobEpsilons(pat: []const u8, states: *[513]bool) void {
    var p: usize = 0;
    while (p < pat.len) : (p += 1) {
        if (!states[p]) continue;
        if (p + 3 <= pat.len and std.mem.startsWith(u8, pat[p..], "**/")) {
            states[p + 3] = true;
        } else if (pat[p] == '*') {
            states[p + 1] = true;
        }
    }
}

fn baseName(p: []const u8) []const u8 {
    return if (std.mem.lastIndexOfScalar(u8, p, '/')) |k| p[k + 1 ..] else p;
}

fn passesFilter(file: []const u8, f: BrgFilter) bool {
    if (f.path) |p0| {
        const p = std.mem.trimEnd(u8, if (std.mem.startsWith(u8, p0, "./")) p0[2..] else p0, "/");
        if (p.len > 0 and !std.mem.eql(u8, p, ".")) {
            if (!(std.mem.eql(u8, file, p) or (std.mem.startsWith(u8, file, p) and file.len > p.len and file[p.len] == '/'))) return false;
        }
    }
    if (f.file_type) |t0| {
        const t = if (t0.len > 1 and t0[0] == '.') t0[1..] else t0;
        if (std.mem.indexOfAny(u8, t, "*?") != null) {
            if (!globMatch(t, baseName(file)) and !globMatch(t, file)) return false;
        } else if (extOfType(t)) |exts| {
            const ok = for (exts) |e| {
                if (std.mem.endsWith(u8, file, e)) break true;
            } else false;
            if (!ok) return false;
        } else {
            if (file.len < t.len + 1 or file[file.len - t.len - 1] != '.' or !std.mem.endsWith(u8, file, t)) return false;
        }
    }
    if (f.include) |g| {
        if (!globMatch(g, baseName(file)) and !globMatch(g, file)) return false;
    }
    return true;
}

pub const SembleHits = struct {
    /// Archivos en orden de rank con su mejor chunk.
    files: []Chunk,
    /// Hits que había antes de los filtros (para avisar si quedaron pocos).
    total_before_filter: usize,
    /// Hits descartados por caer en una carpeta de ruido (worktrees, índices).
    dropped_noise: usize = 0,
};

/// Lee `semble search --format json`: por archivo (en orden de rank) el
/// mejor chunk que no sea la cabecera (start_line 1), salvo que no tenga
/// otro.
pub fn parseSemble(alloc: Allocator, text: []const u8, f: BrgFilter) !?SembleHits {
    const start = std.mem.indexOfScalar(u8, text, '{') orelse return null;
    const end = std.mem.lastIndexOfScalar(u8, text, '}') orelse return null;
    if (end < start) return null;
    const v = std.json.parseFromSliceLeaky(std.json.Value, alloc, text[start .. end + 1], .{ .ignore_unknown_fields = true }) catch return null;
    if (v != .object) return null;
    const results = v.object.get("results") orelse return null;
    if (results != .array) return null;
    var files: std.ArrayList(Chunk) = .empty;
    defer files.deinit(alloc);
    var header_only: std.ArrayList(bool) = .empty;
    defer header_only.deinit(alloc);
    // Raíces del query presentes en la ruta o el snippet (1.4).
    var lex: std.ArrayList(u32) = .empty;
    defer lex.deinit(alloc);
    var path_lex: std.ArrayList(u32) = .empty;
    defer path_lex.deinit(alloc);
    var dropped: usize = 0;
    for (results.array.items) |r| {
        if (r != .object) continue;
        const fp = r.object.get("file_path") orelse continue;
        if (fp != .string) continue;
        const s: u32 = intOf(r.object.get("start_line"));
        const e: u32 = intOf(r.object.get("end_line"));
        if (inNoiseDir(fp.string, f.drop_dirs)) {
            dropped += 1;
            continue;
        }
        if (!passesFilter(fp.string, f)) continue;
        const content: []const u8 = if (r.object.get("content")) |c| (if (c == .string) c.string else "") else "";
        const idx = for (files.items, 0..) |c, k| {
            if (std.mem.eql(u8, c.file, fp.string)) break k;
        } else null;
        if (idx) |k| {
            // Ya está: solo se cambia una cabecera por un chunk real; las
            // raíces de este chunk también cuentan para el archivo.
            if (header_only.items[k] and s > 1) {
                files.items[k] = .{ .file = fp.string, .start = s, .end = e };
                header_only.items[k] = false;
            }
            lex.items[k] |= try stemHits(alloc, f.stems, "", content);
            continue;
        }
        try files.append(alloc, .{ .file = fp.string, .start = s, .end = e });
        try header_only.append(alloc, s <= 1);
        const pm = try stemHits(alloc, f.stems, fp.string, "");
        const cm = try stemHits(alloc, f.stems, "", content);
        try path_lex.append(alloc, pm);
        try lex.append(alloc, pm | cm);
    }
    const ranked = try rerankFilesWithPath(alloc, files.items, lex.items, path_lex.items, f);
    return .{ .files = ranked[0..@min(ranked.len, f.max_files)], .total_before_filter = results.array.items.len, .dropped_noise = dropped };
}

/// Máscara de las raíces (hasta 32) que aparecen en `path` o `content`
/// (minúsculas). Una máscara, no un contador: la misma raíz en dos chunks
/// del mismo archivo cuenta una vez.
fn stemHits(alloc: Allocator, stems: []const []const u8, path: []const u8, content: []const u8) !u32 {
    if (stems.len == 0) return 0;
    var mask: u32 = 0;
    const lp = try std.ascii.allocLowerString(alloc, path);
    const lc = try std.ascii.allocLowerString(alloc, content);
    for (stems[0..@min(stems.len, 32)], 0..) |st, i| {
        if (st.len == 0) continue;
        if (std.mem.indexOf(u8, lp, st) != null or std.mem.indexOf(u8, lc, st) != null) mask |= @as(u32, 1) << @intCast(i);
    }
    return mask;
}

/// ¿Se penaliza la extensión no dominante en este filtro? No con un
/// `file_type`/`include` del modelo (ya acotó), ni si el query nombra un
/// lenguaje.
pub fn extPenaltyApplies(f: BrgFilter) bool {
    const ext = f.dominant_ext orelse return false;
    if (ext.len == 0) return false;
    if (f.file_type != null or f.include != null) return false;
    return !mentionsLanguage(f.stems);
}

/// Orden final de los archivos de concept (PLAN_CONCEPT 1.4): una
/// puntuación por archivo = 1/(k + rank_semble) + w · (raíces presentes /
/// raíces) + wp · (raíces en la ruta / raíces) − penalización si no es de la
/// extensión dominante; empate = orden de semble. Sin raíces ni extensión
/// devuelve el orden de semble intacto.
pub fn rerankFiles(alloc: Allocator, files: []const Chunk, lex_masks: []const u32, f: BrgFilter) ![]Chunk {
    return rerankFilesWithPath(alloc, files, lex_masks, &.{}, f);
}

pub fn rerankFilesWithPath(
    alloc: Allocator,
    files: []const Chunk,
    lex_masks: []const u32,
    path_masks: []const u32,
    f: BrgFilter,
) ![]Chunk {
    std.debug.assert(lex_masks.len == files.len);
    const n = files.len;
    const order = try alloc.alloc(usize, n);
    defer alloc.free(order);
    for (order, 0..) |*o, i| o.* = i;
    const penalize = extPenaltyApplies(f);
    if ((f.stems.len > 0 or penalize) and n > 1) {
        const total: f64 = @floatFromInt(@max(@min(f.stems.len, 32), 1));
        const score = try alloc.alloc(f64, n);
        defer alloc.free(score);
        for (score, 0..) |*s, i| {
            const frac: f64 = if (f.stems.len > 0) @as(f64, @floatFromInt(@popCount(lex_masks[i]))) / total else 0;
            const pfrac: f64 = if (f.stems.len > 0 and i < path_masks.len) @as(f64, @floatFromInt(@popCount(path_masks[i]))) / total else 0;
            s.* = 1.0 / (rrf_k + @as(f64, @floatFromInt(i + 1))) + (lex_weight * frac + path_lex_weight * pfrac) / rrf_k;
            if (penalize and !std.mem.endsWith(u8, files[i].file, f.dominant_ext.?)) s.* -= ext_penalty;
        }
        const S = struct {
            score: []const f64,
            fn less(ctx: @This(), x: usize, y: usize) bool {
                if (ctx.score[x] != ctx.score[y]) return ctx.score[x] > ctx.score[y];
                return x < y;
            }
        };
        std.mem.sort(usize, order, S{ .score = score }, S.less);
    }
    var out: std.ArrayList(Chunk) = .empty;
    errdefer out.deinit(alloc);
    for (order) |i| try out.append(alloc, files[i]);
    return out.toOwnedSlice(alloc);
}

/// `git check-ignore` de los archivos que quedaron (la red de seguridad
/// detrás de `drop_dirs`: lo que el git del usuario excluye por
/// `info/exclude` o su excludesFile tampoco es una respuesta). Imprime una
/// ruta por línea; rc 1 = ninguna ignorada.
pub fn checkIgnoreCommand(alloc: Allocator, hits: SembleHits, root: []const u8) !?[]const u8 {
    if (hits.files.len == 0) return null;
    var out: std.ArrayList(u8) = .empty;
    if (root.len > 0) try out.print(alloc, "cd {s} && ", .{try shq(alloc, root)});
    // Una raíz que un git de afuera ignora entera (un proyecto dentro de una
    // carpeta ignorada) haría "ignorado" a todo: ahí no se filtra (rc 3).
    try out.appendSlice(alloc, "if git check-ignore -q . 2>/dev/null; then exit 3; fi; printf '%s\\n'");
    for (hits.files) |c| {
        try out.append(alloc, ' ');
        try out.appendSlice(alloc, try shq(alloc, c.file));
    }
    try out.appendSlice(alloc, " | git check-ignore --stdin 2>/dev/null");
    return out.items;
}

/// Quita de los hits las rutas que `git check-ignore` imprimió.
pub fn dropIgnored(alloc: Allocator, hits: SembleHits, check_out: []const u8) !SembleHits {
    if (std.mem.trim(u8, check_out, " \r\n").len == 0) return hits;
    var kept: std.ArrayList(Chunk) = .empty;
    var dropped: usize = hits.dropped_noise;
    for (hits.files) |c| {
        var it = std.mem.splitScalar(u8, check_out, '\n');
        const ignored = while (it.next()) |l| {
            const t = std.mem.trim(u8, l, " \r\t");
            if (t.len > 0 and (std.mem.eql(u8, t, c.file) or (std.mem.startsWith(u8, t, "./") and std.mem.eql(u8, t[2..], c.file)))) break true;
        } else false;
        if (ignored) {
            dropped += 1;
            continue;
        }
        try kept.append(alloc, c);
    }
    return .{ .files = kept.items, .total_before_filter = hits.total_before_filter, .dropped_noise = dropped };
}

fn intOf(v: ?std.json.Value) u32 {
    const x = v orelse return 0;
    return switch (x) {
        .integer => |n| if (n < 0) 0 else @intCast(@min(n, std.math.maxInt(u32))),
        .float => |n| if (n < 0) 0 else @intFromFloat(@min(n, 4e9)),
        else => 0,
    };
}

/// Ventana de rg de las raíces del query en los mejores archivos (hasta 10
/// para precisar el rango de líneas en toda la lista mostrada; la evidencia
/// impresa sigue acotada a los 5 mejores para respetar el presupuesto).
pub fn brgCommand(alloc: Allocator, hits: SembleHits, stems: []const []const u8, root: []const u8) !?[]const u8 {
    if (stems.len == 0 or hits.files.len == 0) return null;
    var out: std.ArrayList(u8) = .empty;
    if (root.len > 0) {
        try out.appendSlice(alloc, "cd ");
        try out.appendSlice(alloc, try shq(alloc, root));
        try out.appendSlice(alloc, " && ");
    }
    try out.appendSlice(alloc, "rg -n -i --no-heading --with-filename --max-columns=400");
    for (stems) |st| {
        try out.appendSlice(alloc, " -e ");
        try out.appendSlice(alloc, try shq(alloc, st));
    }
    try out.appendSlice(alloc, " --");
    for (hits.files[0..@min(brg_window_files, hits.files.len)]) |c| {
        try out.append(alloc, ' ');
        try out.appendSlice(alloc, try shq(alloc, c.file));
    }
    return out.items;
}

fn shq(alloc: Allocator, s: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.append(alloc, '\'');
    for (s) |ch| {
        if (ch == '\'') try out.appendSlice(alloc, "'\\''") else try out.append(alloc, ch);
    }
    try out.append(alloc, '\'');
    return out.items;
}

pub const window_lines: u32 = 15;

/// La línea de evidencia por archivo se recorta a esto (code points): cinco
/// líneas caben en los ≤ 600 caracteres extra del plan (PLAN_CONCEPT 1.2).
pub const evidence_max_cp: usize = 110;

pub const Window = struct {
    start: u32,
    end: u32,
    /// La línea de la ventana con más raíces distintas y su texto.
    best_line: u32,
    best_text: []const u8,
};

/// Por archivo, la ventana de 15 líneas que cubre más raíces distintas, y
/// dentro de ella la línea con más raíces (la evidencia que ve el modelo).
fn bestWindow(alloc: Allocator, file: []const u8, rg_out: []const u8, stems: []const []const u8) !?Window {
    const Hit = struct { line: u32, mask: u32, text: []const u8 };
    var hits: std.ArrayList(Hit) = .empty;
    var it = std.mem.splitScalar(u8, rg_out, '\n');
    while (it.next()) |l| {
        const pl = parseRgLine(l) orelse continue;
        if (pl.context or !std.mem.eql(u8, pl.file, file)) continue;
        const n = std.fmt.parseInt(u32, pl.line, 10) catch continue;
        const lower = try std.ascii.allocLowerString(alloc, pl.text);
        var mask: u32 = 0;
        for (stems, 0..) |st, k| {
            if (k >= 32) break;
            if (std.mem.indexOf(u8, lower, st) != null) mask |= @as(u32, 1) << @intCast(k);
        }
        if (mask != 0) try hits.append(alloc, .{ .line = n, .mask = mask, .text = pl.text });
    }
    if (hits.items.len == 0) return null;
    var best_i: usize = 0;
    var best_count: u32 = 0;
    var best_hits: usize = 0;
    for (hits.items, 0..) |h, i| {
        var mask: u32 = 0;
        var n_hits: usize = 0;
        for (hits.items[i..]) |h2| {
            if (h2.line >= h.line + window_lines) break;
            mask |= h2.mask;
            n_hits += 1;
        }
        const count: u32 = @popCount(mask);
        if (count > best_count or (count == best_count and n_hits > best_hits)) {
            best_count = count;
            best_hits = n_hits;
            best_i = i;
        }
    }
    const start = hits.items[best_i].line;
    // Dentro de la ventana, la línea con más raíces (la primera si empatan).
    var best_line = hits.items[best_i];
    for (hits.items[best_i..]) |h| {
        if (h.line >= start + window_lines) break;
        if (@popCount(h.mask) > @popCount(best_line.mask)) best_line = h;
    }
    return .{ .start = start, .end = start + window_lines - 1, .best_line = best_line.line, .best_text = best_line.text };
}

/// La línea de evidencia como la ve el modelo: sin sangría, recortada a
/// `evidence_max_cp` code points con `…`.
pub fn evidenceText(alloc: Allocator, text: []const u8) ![]const u8 {
    const t = std.mem.trim(u8, text, " \t\r");
    if (codepoints(t) <= evidence_max_cp) return t;
    var cut: usize = 0;
    var cps: usize = 0;
    while (cut < t.len and cps < evidence_max_cp - 1) {
        const n = std.unicode.utf8ByteSequenceLength(t[cut]) catch 1;
        cut += n;
        cps += 1;
    }
    return std.fmt.allocPrint(alloc, "{s}\u{2026}", .{t[0..@min(cut, t.len)]});
}

/// Salida final de concept: `path:WS-WE (chunk CS-CE)` por archivo, en
/// orden de rank, y bajo cada uno de los 5 mejores la línea donde más
/// palabras del query se juntan (exact muestra sus líneas; concept no
/// mostraba ninguna y costaba una segunda llamada). `rg_out` es la salida
/// de `brgCommand` (o "").
pub fn formatBrg(alloc: Allocator, hits: SembleHits, rg_out: []const u8, stems: []const []const u8, f: BrgFilter) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    if (hits.files.len == 0) {
        if (f.path != null or f.file_type != null or f.include != null) {
            try out.appendSlice(alloc, "No concept matches inside the requested path/file_type. Drop the filter, or use exact.");
        } else {
            try out.appendSlice(alloc, "No concept matches. Rephrase in the code's words (in English), or use exact.");
        }
        return out.items;
    }
    try out.appendSlice(alloc, "concept matches, best first (line ranges; the first is where the query's words meet):\n");
    for (hits.files, 0..) |c, k| {
        const win: ?Window = if (k < brg_window_files) try bestWindow(alloc, c.file, rg_out, stems) else null;
        if (win) |w| {
            try out.print(alloc, "{s}:{d}-{d} (chunk {d}-{d})\n", .{ c.file, w.start, w.end, c.start, c.end });
            if (k < brg_evidence_files) {
                try out.print(alloc, "    {d}: {s}\n", .{ w.best_line, try evidenceText(alloc, w.best_text) });
            }
        } else {
            try out.print(alloc, "{s}:{d}-{d}\n", .{ c.file, c.start, c.end });
        }
    }
    if ((f.path != null or f.file_type != null or f.include != null) and hits.files.len < f.max_files and hits.files.len < 10) {
        try out.print(alloc, "[Grepy: only {d} match{s} inside the filter.]\n", .{ hits.files.len, if (hits.files.len == 1) "" else "es" });
    }
    return std.mem.trimEnd(u8, out.items, "\n");
}

/// Tope del respaldo de concept tras un exact vacío (code points).
pub const after_miss_budget_cp: usize = 600;

/// El bloque que se añade a un exact vacío: la cabecera del respaldo, con la
/// nota del motor la primera vez en la sesión, y el cuerpo de `formatBrg`
/// sin su propia cabecera, en líneas enteras bajo `after_miss_budget_cp`.
/// null si brg no trajo archivos.
pub fn formatAfterMiss(alloc: Allocator, brg_text: []const u8, first_in_session: bool) !?[]const u8 {
    return formatConceptBlock(alloc, brg_text, grepy_query.after_miss_header, first_in_session, after_miss_budget_cp);
}

/// El mismo bloque con otra cabecera (cadena de adivinanzas, desborde,
/// orientación del turno) y su propio presupuesto.
pub fn formatConceptBlock(alloc: Allocator, brg_text: []const u8, header: []const u8, first_in_session: bool, budget: usize) !?[]const u8 {
    const nl = std.mem.indexOfScalar(u8, brg_text, '\n') orelse return null;
    if (!std.mem.startsWith(u8, brg_text, "concept matches")) return null;
    const body = brg_text[nl + 1 ..];
    if (std.mem.trim(u8, body, " \n").len == 0) return null;
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(alloc, header);
    if (first_in_session) {
        // La nota va dentro del corchete de la cabecera.
        out.items.len -= 1;
        try out.appendSlice(alloc, grepy_query.after_miss_engine_note);
        try out.append(alloc, ']');
    }
    var used = codepoints(out.items);
    var it = std.mem.splitScalar(u8, body, '\n');
    while (it.next()) |l| {
        if (l.len == 0) continue;
        // El aviso del filtro no aplica al respaldo.
        if (std.mem.startsWith(u8, l, "[Grepy: only ")) continue;
        const cp = codepoints(l) + 1;
        if (used + cp > budget) break;
        try out.append(alloc, '\n');
        try out.appendSlice(alloc, l);
        used += cp;
    }
    return out.items;
}

/// Tope de la orientación del turno (2.4): algo más que el respaldo, es lo
/// único que el modelo tiene antes de su primer paso.
pub const orientation_budget_cp: usize = 900;

/// ¿La salida de exact quedó recortada por el presupuesto (2.6)? El pie
/// del recorte es la ÚLTIMA línea de la salida (una línea de código que
/// cita ese texto, como en Thrifty sobre Thrifty, no cuenta).
pub fn wasCut(final_text: []const u8) bool {
    const t = std.mem.trimEnd(u8, final_text, " \r\n");
    const nl = std.mem.lastIndexOfScalar(u8, t, '\n');
    const last = if (nl) |i| t[i + 1 ..] else t;
    return std.mem.startsWith(u8, last, "[Grepy: showing ");
}

/// Rutas de concept relativas al cwd de la sesión cuando corre en una
/// subcarpeta de la raíz (#46 de la auditoría: semble da rutas desde la
/// raíz y el `sed -n` del modelo fallaba). Solo las líneas que empiezan con
/// una ruta (`a/b.ts:12-30 …`); la evidencia sangrada y las notas no cambian.
pub fn relativizeToCwd(alloc: Allocator, text: []const u8, cwd_rel: []const u8) ![]const u8 {
    if (cwd_rel.len == 0) return text;
    var depth: usize = 0;
    var itd = std.mem.tokenizeScalar(u8, cwd_rel, '/');
    while (itd.next()) |_| depth += 1;
    var out: std.ArrayList(u8) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    var first = true;
    while (it.next()) |l| {
        if (!first) try out.append(alloc, '\n');
        first = false;
        const is_path_line = l.len > 0 and l[0] != ' ' and l[0] != '[' and l[0] != '\t' and
            !std.mem.startsWith(u8, l, "concept matches") and !std.mem.startsWith(u8, l, "No concept") and
            std.mem.indexOfScalar(u8, l, ':') != null;
        if (!is_path_line) {
            try out.appendSlice(alloc, l);
            continue;
        }
        const colon = std.mem.indexOfScalar(u8, l, ':').?;
        const p = l[0..colon];
        if (std.mem.startsWith(u8, p, cwd_rel) and p.len > cwd_rel.len and p[cwd_rel.len] == '/') {
            try out.appendSlice(alloc, l[cwd_rel.len + 1 ..]);
        } else {
            var k: usize = 0;
            while (k < depth) : (k += 1) try out.appendSlice(alloc, "../");
            try out.appendSlice(alloc, l);
        }
    }
    return out.items;
}

// ---------------------------------------------------------------------------
// graph: ¿encontró algo?
// ---------------------------------------------------------------------------

/// codegraph no encontró dependientes (o el símbolo): el caso en que un
/// grafo da un falso "todo despejado" (auto-imports, macros, `dyn`).
/// codegraph dice que no conoce el símbolo: su PRIMERA línea es `ℹ Symbol
/// "x" not found` (el mismo texto dentro del código de un `node` no cuenta).
pub fn codegraphNotFound(text: []const u8) bool {
    const t = std.mem.trimStart(u8, text, " \t\r\n");
    const first = t[0 .. std.mem.indexOfScalar(u8, t, '\n') orelse t.len];
    return std.mem.indexOf(u8, first, "Symbol \"") != null and std.mem.indexOf(u8, first, "not found") != null and first.len < 200;
}

pub fn codegraphFoundNone(op: []const u8, text: []const u8) bool {
    if (codegraphNotFound(text)) return true;
    if (std.mem.eql(u8, op, "impact")) {
        // "… — N affected symbols:" por definición (el propio símbolo
        // cuenta); con varias definiciones, nada si TODAS tienen ≤ 1.
        var any = false;
        var pos: usize = 0;
        while (std.mem.indexOfPos(u8, text, pos, " affected symbol")) |k| {
            pos = k + 1;
            var j = k;
            while (j > 0 and std.ascii.isDigit(text[j - 1])) j -= 1;
            const n = std.fmt.parseInt(u32, text[j..k], 10) catch continue;
            any = true;
            if (n > 1) return false;
        }
        return any;
    }
    if (std.mem.eql(u8, op, "callers") or std.mem.eql(u8, op, "callees")) {
        // Cada definición termina en "(N):"; ninguna con N > 0 = vacío.
        var it = std.mem.splitScalar(u8, text, '\n');
        var defs: usize = 0;
        while (it.next()) |l| {
            const t = std.mem.trimEnd(u8, l, " \r");
            if (!std.mem.endsWith(u8, t, "):")) continue;
            const open = std.mem.lastIndexOfScalar(u8, t, '(') orelse continue;
            const n = std.fmt.parseInt(u32, t[open + 1 .. t.len - 2], 10) catch continue;
            defs += 1;
            if (n > 0) return false;
        }
        return defs > 0 or std.mem.indexOf(u8, text, "(no callers)") != null or std.mem.indexOf(u8, text, "(no callees)") != null;
    }
    return false;
}

/// El nombre que se contrasta con exact: el último segmento de
/// `Type::method` / `Type.method`.
pub fn bareSymbol(q: []const u8) []const u8 {
    const t = std.mem.trim(u8, q, " \t\r\n");
    var k = t.len;
    while (k > 0) : (k -= 1) {
        const c = t[k - 1];
        if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '$')) break;
    }
    return t[k..];
}

/// `rg -c -w` del nombre en el proyecto (sin vendor).
pub fn crossCheckCommand(alloc: Allocator, q: []const u8) !?[]const u8 {
    return crossCheckCommandIn(alloc, q, "");
}

/// Desde la raíz del proyecto (no el cwd de la sesión). 41 líneas para saber
/// si hay "más de 40". Excluye vendor, cachés e índices ocultos y worktrees.
pub fn crossCheckCommandIn(alloc: Allocator, q: []const u8, root: []const u8) !?[]const u8 {
    const name = bareSymbol(q);
    if (name.len < 3) return null;
    const cd = if (root.len > 0) try std.fmt.allocPrint(alloc, "cd {s} && ", .{try shq(alloc, root)}) else "";
    return try std.fmt.allocPrint(
        alloc,
        "{s}rg -c -w -F --hidden --sort=path --glob='!node_modules/**' --glob='!.venv/**' --glob='!venv/**' --glob='!.zig-cache/**' --glob='!zig-out/**' --glob='!.codegraph/**' --glob='!.codegraph-shadow/**' --glob='!.worktrees/**' --glob='!.claude/worktrees/**' --glob='!.git/**' -- {s} | head -n 41",
        .{ cd, try shq(alloc, name) },
    );
}

/// Archivos donde codegraph ubica las definiciones (`— src/x.ts:12 (0):`):
/// esa ocurrencia del nombre es la definición, no un uso.
pub fn codegraphDefinitionFiles(alloc: Allocator, text: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |l| {
        const dash = std.mem.indexOf(u8, l, "\xe2\x80\x94 ") orelse continue;
        const rest = l[dash + 4 ..];
        const colon = std.mem.lastIndexOfScalar(u8, rest[0..(std.mem.indexOfScalar(u8, rest, ' ') orelse rest.len)], ':') orelse continue;
        try out.append(alloc, rest[0..colon]);
    }
    return out.items;
}

/// Nota con el conteo de exact cuando el grafo no vio nada.
pub fn crossCheckNote(alloc: Allocator, q: []const u8, rg_count_out: []const u8) !?[]const u8 {
    return crossCheckNoteMinus(alloc, q, rg_count_out, &.{});
}

/// Como crossCheckNote, descontando una ocurrencia por cada archivo donde
/// está la definición.
pub fn crossCheckNoteMinus(alloc: Allocator, q: []const u8, rg_count_out: []const u8, def_files: []const []const u8) !?[]const u8 {
    var files: usize = 0;
    var total: usize = 0;
    var lines_seen: usize = 0;
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(alloc);
    var it = std.mem.splitScalar(u8, rg_count_out, '\n');
    while (it.next()) |l| {
        const colon = std.mem.lastIndexOfScalar(u8, l, ':') orelse continue;
        var n = std.fmt.parseInt(usize, l[colon + 1 ..], 10) catch continue;
        lines_seen += 1;
        if (lines_seen > 40) break;
        for (def_files) |d| {
            if (pathsSame(l[0..colon], d)) n -|= 1;
        }
        if (n == 0) continue;
        files += 1;
        total += n;
        if (files <= 6) {
            if (files > 1) try list.appendSlice(alloc, ", ");
            try list.print(alloc, "{s} ({d})", .{ l[0..colon], n });
        }
    }
    const name = bareSymbol(q);
    if (files == 0) return try std.fmt.allocPrint(alloc, "[Grepy: exact finds no other text occurrence of '{s}' either.]", .{name});
    const capped = lines_seen > 40;
    const files_txt = if (capped) "40+" else try std.fmt.allocPrint(alloc, "{d}", .{files});
    defer if (!capped) alloc.free(files_txt);
    return try std.fmt.allocPrint(alloc, "[Grepy: the code graph found nothing, but exact finds '{s}' {s}{d} time{s} in {s} file{s}: {s}{s}. Calls through macros, trait objects, interfaces or auto-imports are invisible to the graph: check them with exact.]", .{
        name,       if (capped) "at least " else "",
        total,      if (total == 1) "" else "s",
        files_txt,  if (files == 1 and !capped) "" else "s",
        list.items,
        if (files > 6) ", …" else "",
    });
}

/// Nota de frescura para graph: el índice todavía no tiene estos cambios.
pub fn staleNote(alloc: Allocator, named: []const []const u8, extra: usize, refreshing: bool) !?[]const u8 {
    if (named.len == 0 and extra == 0) return null;
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(alloc, if (refreshing) "[Grepy: the code graph is refreshing; results for recently changed files may be outdated" else "[Grepy: the code graph has not indexed recent changes yet; results for them may be outdated");
    if (named.len > 0) {
        try out.appendSlice(alloc, " (");
        for (named, 0..) |p, k| {
            if (k > 0) try out.appendSlice(alloc, ", ");
            try out.appendSlice(alloc, p);
        }
        if (extra > 0) try out.print(alloc, ", +{d} more", .{extra});
        try out.append(alloc, ')');
    } else {
        try out.print(alloc, " ({d} files)", .{extra});
    }
    try out.appendSlice(alloc, "; exact always reads the current files.]");
    return out.items;
}

/// Como crossCheckNote, para el radio: la propia definición no cuenta (una
/// ocurrencia menos en su archivo) y sin otras ocurrencias no dice nada.
pub fn crossCheckNoteExcluding(alloc: Allocator, q: []const u8, rg_count_out: []const u8, def_path: []const u8) !?[]const u8 {
    var kept: std.ArrayList(u8) = .empty;
    defer kept.deinit(alloc);
    var it = std.mem.splitScalar(u8, rg_count_out, '\n');
    while (it.next()) |l| {
        const colon = std.mem.lastIndexOfScalar(u8, l, ':') orelse continue;
        var n = std.fmt.parseInt(usize, l[colon + 1 ..], 10) catch continue;
        const file = l[0..colon];
        if (pathsSame(file, def_path)) n -|= 1;
        if (n == 0) continue;
        try kept.print(alloc, "{s}:{d}\n", .{ file, n });
    }
    if (kept.items.len == 0) return null;
    const note = (try crossCheckNote(alloc, q, kept.items)) orelse return null;
    defer alloc.free(note);
    return try std.mem.replaceOwned(u8, alloc, note, "the code graph found nothing, but", "the code graph found no callers, but");
}

fn pathsSame(a: []const u8, b: []const u8) bool {
    var x = a;
    var y = b;
    while (std.mem.startsWith(u8, x, "./")) x = x[2..];
    while (std.mem.startsWith(u8, y, "./")) y = y[2..];
    if (x.len == 0 or y.len == 0) return x.len == y.len;
    if (std.mem.eql(u8, x, y)) return true;
    if (x.len > y.len and std.mem.endsWith(u8, x, y) and x[x.len - y.len - 1] == '/') return true;
    if (y.len > x.len and std.mem.endsWith(u8, y, x) and y[y.len - x.len - 1] == '/') return true;
    return false;
}

// ---------------------------------------------------------------------------
// Registro de uso (pendiente #1 de Grepy.md): una línea JSON por llamada,
// local, para medir en sesiones reales qué modos se usan y qué hace el
// arnés con cada salida. Nunca sale de la máquina. `MSWEA_GREPY_USAGE_LOG=0`
// lo apaga.
// ---------------------------------------------------------------------------

pub const UsageRecord = struct {
    ts: f64,
    session: []const u8 = "",
    call_id: []const u8 = "",
    mode: []const u8,
    op: []const u8 = "",
    engine: []const u8 = "",
    rc: i64 = 0,
    /// Lo que devolvió el motor y lo que vio el modelo (caracteres).
    chars_raw: usize = 0,
    chars_out: usize = 0,
    query_chars: usize = 0,
    has_path: bool = false,
    multiline: bool = false,
    /// Lo que hizo el post-proceso (ver `noteKinds`).
    kinds: []const []const u8 = &.{},
    waited_s: f64 = 0,
    /// Forma del query (`grepy_query.Shape`) e idioma (`en`/`es`/`?`):
    /// nunca el texto (PLAN_CONCEPT 0.2).
    shape: []const u8 = "",
    lang: []const u8 = "",
};

/// Tipos de nota/recorte presentes en la salida final, en orden fijo.
pub fn noteKinds(alloc: std.mem.Allocator, final_text: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    const table = [_][2][]const u8{
        .{ "[Grepy: showing ", "cut" },
        .{ "[Grepy: limit reached", "limit" },
        .{ "[Grepy: the code graph found nothing, but exact finds", "contrast" },
        .{ "[Grepy: exact finds no other text occurrence", "contrast_none" },
        .{ "codegraph does not know this symbol; answered by codebase-memory-mcp", "cbm_fallback" },
        .{ "is outside the indexed project", "outside" },
        .{ "[Grepy: the code graph is refreshing", "stale" },
        .{ "[Grepy: the code graph has not indexed recent changes", "stale" },
        .{ "[Grepy: waited ", "concept_wait" },
        .{ concept_fallback_marker, "concept_fallback" },
        .{ "is not a valid regex", "regex_literal" },
        .{ "still being built in the background", "graph_building" },
        .{ "there is no code graph for this project", "no_graph" },
        .{ "Affected test files", "affected_tests" },
        .{ "definitions are named", "ambiguous" },
        // PLAN_CONCEPT 0.1: lo que hacen las pistas y los respaldos de concept.
        .{ "[Grepy: guessing the code's words", "hint_concept" },
        .{ "[Grepy: to read a definition you know by name", "hint_definition" },
        .{ grepy_query.hint_names_prefix, "hint_concept_names" },
        .{ grepy_query.after_miss_header[0 .. grepy_query.after_miss_header.len - 1], "concept_after_miss" },
        .{ grepy_query.after_chain_header[0 .. grepy_query.after_chain_header.len - 1], "concept_after_chain" },
        .{ grepy_query.after_flood_header[0 .. grepy_query.after_flood_header.len - 1], "concept_after_flood" },
        .{ grepy_query.orientation_header[0 .. grepy_query.orientation_header.len - 1], "concept_orientation" },
        .{ "[Grepy: the concept index (search by meaning) is ready", "concept_orientation_note" },
        .{ "[Grepy: concept works in English", "concept_spanish" },
        .{ "[Grepy: only ", "filter_few" },
        .{ path_from_root_marker, "path_from_root" },
        .{ "[Grepy: graph paths are relative to the project root", "graph_root_paths" },
    };
    for (table) |row| {
        // El marcador del respaldo solo cuenta al principio de la salida:
        // una línea de evidencia que cita el código del propio marcador no
        // es un respaldo (pasó al evaluar Thrifty con Thrifty).
        if (std.mem.eql(u8, row[0], concept_fallback_marker)) {
            if (!isConceptFallback(final_text)) continue;
        } else if (std.mem.indexOf(u8, final_text, row[0]) == null) continue;
        const seen = for (out.items) |k| {
            if (std.mem.eql(u8, k, row[1])) break true;
        } else false;
        if (!seen) try out.append(alloc, row[1]);
    }
    return out.items;
}

pub fn usageLine(alloc: std.mem.Allocator, r: UsageRecord) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    try std.json.Stringify.value(r, .{}, &out.writer);
    try out.writer.writeByte('\n');
    return out.written();
}

test "grepy_shape: filename pasa por budgetPlain (.listing) cuando rc == 0" {
    try std.testing.expectEqual(Shape.listing, postPlan(.{ .mode = "filename", .engine = "rg", .rc = 0 }).shape);
    try std.testing.expectEqual(Shape.none, postPlan(.{ .mode = "filename", .engine = "rg", .rc = 1 }).shape);
}

test "grepy_shape: path_lex_weight desempata por ruta y brg localiza ventanas hasta el puesto 10 sin inflar evidencia" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Dos archivos con la misma raíz en snippet, pero el 2º la lleva también en la ruta -> sube al 1º.
    const json_tie =
        \\{"results":[
        \\  {"file_path":"src/misc.zig","start_line":10,"end_line":30,"content":"fn retry() void {}"},
        \\  {"file_path":"src/retry.zig","start_line":10,"end_line":30,"content":"fn retry() void {}"}
        \\]}
    ;
    const stems = &[_][]const u8{"retry"};
    const hits = (try parseSemble(a, json_tie, .{ .stems = stems })).?;
    try std.testing.expectEqualStrings("src/retry.zig", hits.files[0].file);

    // Con 7 archivos, el puesto 6 recibe rango de ventana (chunk ...) pero NO línea de evidencia indentada.
    var seven: [7]Chunk = undefined;
    for (&seven, 0..) |*c, i| {
        c.* = .{ .file = try std.fmt.allocPrint(a, "src/f{d}.zig", .{i}), .start = 1, .end = 100 };
    }
    const sh: SembleHits = .{ .files = &seven, .total_before_filter = 7 };
    const rg_out = "src/f6.zig:55:pub fn retryNow() void {}\n";
    const formatted = try formatBrg(a, sh, rg_out, stems, .{});
    try std.testing.expect(std.mem.indexOf(u8, formatted, "src/f6.zig:55-69 (chunk 1-100)") != null);
    try std.testing.expect(std.mem.indexOf(u8, formatted, "    55:") == null);
}
