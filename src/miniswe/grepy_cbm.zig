//! Grepy graph sobre codebase-memory-mcp (cbm) 0.12.1: el motor de grafo
//! de Zig y Rust (versus del 2026-10-31, PLAN_GREPY_INDEXACION §3.2).
//!
//! Módulo PURO, como grepy.zig: arma el comando de shell de una llamada y
//! formatea la salida de cbm para el modelo con la misma forma que
//! codegraph (`name  file:line`). Todo valor del modelo va dos veces
//! escapado: dentro del literal Cypher (`\` y `'`) y luego citado para sh.
//!
//! - callers / impact (depth 1): `query_graph` con `MATCH (c)-[:CALLS]->(f)`.
//!   Una sola llamada, sin resolver nombres, con archivo y línea.
//! - callees: la misma consulta en sentido contrario.
//! - node / explore: `get_code_snippet --include-neighbors true`.
//! - affected: `query_graph` con `MATCH (c)-[:CALLS*1..3]->(f)` sobre los
//!   archivos pedidos (antes `detect_changes --since HEAD`, que ignoraba
//!   el archivo y respondía con lo que difería de HEAD).
const std = @import("std");
const grepy = @import("grepy.zig");

const Allocator = std.mem.Allocator;

fn quoted(alloc: Allocator, s: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.append(alloc, '\'');
    for (s) |ch| {
        if (ch == '\'') try out.appendSlice(alloc, "'\\''") else try out.append(alloc, ch);
    }
    try out.append(alloc, '\'');
    return out.items;
}

/// Literal Cypher entre comillas simples.
pub fn cypherLiteral(alloc: Allocator, s: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.append(alloc, '\'');
    for (s) |ch| {
        if (ch == '\\' or ch == '\'') try out.append(alloc, '\\');
        try out.append(alloc, ch);
    }
    try out.append(alloc, '\'');
    return out.items;
}

pub const Symbol = struct {
    name: []const u8,
    /// `Type` de `Type::name` / `Type.name`, o null.
    qualifier: ?[]const u8 = null,
};

/// `Type::method`, `Type.method` o `mod::Type::method` → nombre + el
/// segmento anterior.
pub fn splitSymbol(q: []const u8) Symbol {
    const t = std.mem.trim(u8, q, " \t\r\n");
    var last_sep: ?usize = null;
    var sep_len: usize = 0;
    var i: usize = 0;
    while (i < t.len) : (i += 1) {
        if (i + 1 < t.len and t[i] == ':' and t[i + 1] == ':') {
            last_sep = i;
            sep_len = 2;
            i += 1;
        } else if (t[i] == '.') {
            last_sep = i;
            sep_len = 1;
        }
    }
    const at = last_sep orelse return .{ .name = t };
    const name = t[at + sep_len ..];
    const head = t[0..at];
    var start: usize = 0;
    var j: usize = 0;
    while (j < head.len) : (j += 1) {
        if (j + 1 < head.len and head[j] == ':' and head[j + 1] == ':') {
            start = j + 2;
            j += 1;
        } else if (head[j] == '.') start = j + 1;
    }
    const qual = head[start..];
    if (name.len == 0) return .{ .name = t };
    return .{ .name = name, .qualifier = if (qual.len > 0) qual else null };
}

fn prefix(alloc: Allocator, out: *std.ArrayList(u8), opts: grepy.BuildOptions) !void {
    if (opts.cbm.cache_dir.len > 0) {
        try out.appendSlice(alloc, "CBM_CACHE_DIR=");
        try out.appendSlice(alloc, try quoted(alloc, opts.cbm.cache_dir));
        try out.append(alloc, ' ');
    }
    try out.appendSlice(alloc, "DO_NOT_TRACK=1 NO_COLOR=1 ");
    try out.appendSlice(alloc, try quoted(alloc, opts.cbm.bin));
    try out.appendSlice(alloc, " cli --quiet ");
}

/// Consulta Cypher de callers (`inbound`) o callees.
pub fn callQuery(alloc: Allocator, sym: Symbol, path: ?[]const u8, inbound: bool, use_qualifier: bool) ![]const u8 {
    var where: std.ArrayList(u8) = .empty;
    try where.appendSlice(alloc, "f.name = ");
    try where.appendSlice(alloc, try cypherLiteral(alloc, sym.name));
    if (path) |p| {
        try where.appendSlice(alloc, " AND f.file_path = ");
        try where.appendSlice(alloc, try cypherLiteral(alloc, p));
    }
    if (use_qualifier) if (sym.qualifier) |q| {
        try where.appendSlice(alloc, " AND f.qualified_name CONTAINS ");
        try where.appendSlice(alloc, try cypherLiteral(alloc, try std.fmt.allocPrint(alloc, ".{s}.", .{q})));
    };
    const pat = if (inbound) "(c)-[:CALLS]->(f)" else "(f)-[:CALLS]->(c)";
    const defcol = if (path == null) "f.file_path, " else "";
    return std.fmt.allocPrint(
        alloc,
        "MATCH {s} WHERE {s} RETURN DISTINCT {s}c.label, c.name, c.file_path, c.start_line ORDER BY {s}c.file_path, c.start_line",
        .{ pat, where.items, defcol, defcol },
    );
}

fn relPath(alloc: Allocator, p0: []const u8, opts: grepy.BuildOptions) ![]const u8 {
    // cbm guarda `src/x.zig`: `./src/x.zig` daba 0 filas.
    var p = p0;
    while (std.mem.startsWith(u8, p, "./")) p = p[2..];
    if (opts.root.len > 0 and std.mem.startsWith(u8, p, opts.root) and p.len > opts.root.len and p[opts.root.len] == '/') {
        return p[opts.root.len + 1 ..];
    }
    if (opts.cwd_rel.len > 0 and p.len > 0 and p[0] != '/') {
        const clean = if (std.mem.startsWith(u8, p, "./")) p[2..] else p;
        return std.fmt.allocPrint(alloc, "{s}/{s}", .{ opts.cwd_rel, clean });
    }
    return p;
}

/// Mapa de un archivo (Grepy en la lectura): sus símbolos con inicio y fin,
/// en orden de línea. `grepy_read.parseCbmSymbols` lee la tabla.
pub fn buildFileSymbols(alloc: Allocator, out: *std.ArrayList(u8), path: []const u8, opts: grepy.BuildOptions) !void {
    try prefix(alloc, out, opts);
    const rel = try relPath(alloc, path, opts);
    const cy = try std.fmt.allocPrint(alloc, "MATCH (f) WHERE f.file_path = {s} RETURN f.label, f.name, f.start_line, f.end_line ORDER BY f.start_line", .{try cypherLiteral(alloc, rel)});
    try out.appendSlice(alloc, "query_graph --project ");
    try out.appendSlice(alloc, try quoted(alloc, opts.cbm.project));
    try out.appendSlice(alloc, " --query ");
    try out.appendSlice(alloc, try quoted(alloc, cy));
}

pub fn build(alloc: Allocator, out: *std.ArrayList(u8), args: grepy.Args, opts: grepy.BuildOptions) !void {
    const op = args.graph_op orelse grepy.default_graph_op;
    try prefix(alloc, out, opts);
    const project = try quoted(alloc, opts.cbm.project);
    switch (op) {
        .callers, .callees, .impact => {
            const sym = splitSymbol(args.query);
            const path: ?[]const u8 = if (args.path) |p| try relPath(alloc, p, opts) else null;
            const cy = try callQuery(alloc, sym, path, op != .callees, true);
            try out.appendSlice(alloc, "query_graph --project ");
            try out.appendSlice(alloc, project);
            try out.appendSlice(alloc, " --query ");
            try out.appendSlice(alloc, try quoted(alloc, cy));
        },
        .node, .explore => {
            try out.appendSlice(alloc, "get_code_snippet --project ");
            try out.appendSlice(alloc, project);
            try out.appendSlice(alloc, " --qualified-name ");
            try out.appendSlice(alloc, try quoted(alloc, std.mem.trim(u8, args.query, " \t\r\n")));
            try out.appendSlice(alloc, " --include-neighbors true");
        },
        .affected => {
            const files = try affectedFiles(alloc, args, opts);
            try out.appendSlice(alloc, "query_graph --project ");
            try out.appendSlice(alloc, project);
            try out.appendSlice(alloc, " --query ");
            try out.appendSlice(alloc, try quoted(alloc, try affectedQuery(alloc, files)));
        },
    }
}

/// Nombre fijo del proyecto en cbm para una raíz: grepy-<sha1(raiz)[:12]>.
pub fn projectName(alloc: Allocator, root: []const u8) ![]const u8 {
    var digest: [20]u8 = undefined;
    std.crypto.hash.Sha1.hash(root, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    return std.fmt.allocPrint(alloc, "grepy-{s}", .{hex[0..12]});
}

// ---------------------------------------------------------------------------
// Salida para el modelo.
// ---------------------------------------------------------------------------

pub const Row = struct {
    def_file: ?[]const u8 = null,
    label: []const u8 = "",
    name: []const u8 = "",
    file: []const u8 = "",
    line: []const u8 = "",
};

fn unquote(alloc: Allocator, t: []const u8) ![]const u8 {
    if (t.len >= 2 and t[0] == '"' and t[t.len - 1] == '"') {
        var out: std.ArrayList(u8) = .empty;
        var i: usize = 1;
        while (i + 1 < t.len) : (i += 1) {
            if (t[i] == '\\' and i + 2 < t.len) {
                i += 1;
            }
            try out.append(alloc, t[i]);
        }
        return out.items;
    }
    return t;
}

/// Tokens de una fila: palabras sueltas o "cadenas con \"escapes\"".
fn rowTokens(alloc: Allocator, line: []const u8) ![]const []const u8 {
    var toks: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (i < line.len) {
        while (i < line.len and line[i] == ' ') i += 1;
        if (i >= line.len) break;
        const start = i;
        if (line[i] == '"') {
            i += 1;
            while (i < line.len and line[i] != '"') : (i += 1) {
                if (line[i] == '\\') i += 1;
            }
            i = @min(i + 1, line.len);
        } else {
            while (i < line.len and line[i] != ' ') i += 1;
        }
        try toks.append(alloc, line[start..i]);
    }
    return toks.items;
}

/// Lee la tabla de texto de `query_graph`:
///   rows_refs: N  (cols: id prefix)
///     0 "src/tui/"
///   rows: M  (cols: f.file_path c.label c.name c.file_path c.start_line)
///     @0+app.zig Function run @0+app.zig 120
pub fn parseRows(alloc: Allocator, text: []const u8) !?[]Row {
    var refs: std.StringHashMapUnmanaged([]const u8) = .empty;
    var cols: ?[]const []const u8 = null;
    var rows: std.ArrayList(Row) = .empty;
    var in_refs = false;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (std.mem.startsWith(u8, line, "rows_refs:")) {
            in_refs = true;
            continue;
        }
        if (std.mem.startsWith(u8, line, "rows:")) {
            in_refs = false;
            const open = std.mem.indexOf(u8, line, "(cols:") orelse continue;
            const close = std.mem.lastIndexOfScalar(u8, line, ')') orelse continue;
            var cl: std.ArrayList([]const u8) = .empty;
            var ct = std.mem.tokenizeScalar(u8, line[open + "(cols:".len .. close], ' ');
            while (ct.next()) |c| try cl.append(alloc, c);
            cols = cl.items;
            continue;
        }
        if (!std.mem.startsWith(u8, line, "  ")) {
            in_refs = false;
            continue;
        }
        const body = std.mem.trim(u8, line, " ");
        if (in_refs) {
            const sp = std.mem.indexOfScalar(u8, body, ' ') orelse continue;
            try refs.put(alloc, body[0..sp], try unquote(alloc, std.mem.trim(u8, body[sp + 1 ..], " ")));
            continue;
        }
        const c = cols orelse continue;
        var toks = try rowTokens(alloc, body);
        if (toks.len < c.len) continue;
        if (toks.len > c.len) {
            // Un valor sin comillas con espacios (nombres de bloques `test "x"`):
            // el sobrante se pega a la columna del nombre.
            const name_i = for (c, 0..) |col, k| {
                if (std.mem.eql(u8, col, "c.name")) break k;
            } else 0;
            const extra = toks.len - c.len;
            var glued: std.ArrayList([]const u8) = .empty;
            try glued.appendSlice(alloc, toks[0..name_i]);
            try glued.append(alloc, try std.mem.join(alloc, " ", toks[name_i .. name_i + extra + 1]));
            try glued.appendSlice(alloc, toks[name_i + extra + 1 ..]);
            toks = glued.items;
        }
        var row: Row = .{};
        for (c, toks) |col, tok0| {
            var tok = try unquote(alloc, tok0);
            if (tok.len > 1 and tok[0] == '@') {
                if (std.mem.indexOfScalar(u8, tok, '+')) |plus| {
                    if (refs.get(tok[1..plus])) |pre| tok = try std.fmt.allocPrint(alloc, "{s}{s}", .{ pre, tok[plus + 1 ..] });
                }
            }
            if (std.mem.eql(u8, col, "f.file_path")) row.def_file = tok;
            if (std.mem.eql(u8, col, "c.label")) row.label = tok;
            if (std.mem.eql(u8, col, "c.name")) row.name = tok;
            if (std.mem.eql(u8, col, "c.file_path")) row.file = tok;
            if (std.mem.eql(u8, col, "c.start_line")) row.line = tok;
        }
        try rows.append(alloc, row);
    }
    if (cols == null) return null;
    return rows.items;
}

/// Texto para el modelo con la forma de codegraph: una línea por caller,
/// agrupada por archivo; aviso si el nombre está definido en varios archivos.
pub fn formatCalls(alloc: Allocator, rows: []const Row, query: []const u8, inbound: bool) ![]const u8 {
    return formatCallsTotals(alloc, rows, query, inbound, null);
}

pub fn formatCallsTotals(alloc: Allocator, rows: []const Row, query: []const u8, inbound: bool, totals_hint: ?Totals) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    const what = if (inbound) "callers of" else "callees of";
    if (rows.len == 0) {
        try out.print(alloc, "No {s} {s} found in the code graph.", .{ what, query });
        return out.items;
    }
    var defs: std.ArrayList([]const u8) = .empty;
    for (rows) |r| if (r.def_file) |d| {
        const seen = for (defs.items) |x| {
            if (std.mem.eql(u8, x, d)) break true;
        } else false;
        if (!seen) try defs.append(alloc, d);
    };
    try out.print(alloc, "{d} {s} {s}", .{ rows.len, what, query });
    if (totals_hint) |t| if (t.has_more) {
        const tot = t.total orelse rows.len;
        if (tot > rows.len) {
            try out.print(alloc, " (showing {d} of {s}{d}; pass path = the file that defines yours to narrow it)", .{ rows.len, if (t.at_least) "at least " else "", tot });
        } else {
            try out.print(alloc, " (showing {d}; there may be more; pass path = the file that defines yours to narrow it)", .{rows.len});
        }
    };
    if (defs.items.len > 1) {
        try out.print(alloc, " ({d} definitions share this name: ", .{defs.items.len});
        for (defs.items, 0..) |d, k| {
            if (k > 0) try out.appendSlice(alloc, ", ");
            try out.appendSlice(alloc, d);
        }
        try out.appendSlice(alloc, "; pass path = the file that defines yours)");
    }
    try out.appendSlice(alloc, ":\n");
    var last_file: []const u8 = "";
    for (rows) |r| {
        if (!std.mem.eql(u8, r.file, last_file)) {
            try out.print(alloc, "{s}\n", .{r.file});
            last_file = r.file;
        }
        const label = if (std.mem.eql(u8, r.label, "File") or std.mem.eql(u8, r.label, "Module")) "module" else r.label;
        if (label.len > 0) {
            try out.print(alloc, "  {s}:{s}  {s} ({s})\n", .{ r.file, r.line, r.name, label });
        } else {
            try out.print(alloc, "  {s}:{s}  {s}\n", .{ r.file, r.line, r.name });
        }
    }
    return std.mem.trimEnd(u8, out.items, "\n");
}

/// El comando de callers/callees, con o sin el calificador del tipo (los
/// métodos de structs Zig no lo llevan en el nombre calificado de cbm).
pub fn buildCallsCommand(alloc: Allocator, query: []const u8, path: ?[]const u8, inbound: bool, opts: grepy.BuildOptions, use_qualifier: bool) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try prefix(alloc, &out, opts);
    const sym = splitSymbol(query);
    const rel: ?[]const u8 = if (path) |p| try relPath(alloc, p, opts) else null;
    const cy = try callQuery(alloc, sym, rel, inbound, use_qualifier);
    try out.appendSlice(alloc, "query_graph --project ");
    try out.appendSlice(alloc, try quoted(alloc, opts.cbm.project));
    try out.appendSlice(alloc, " --query ");
    try out.appendSlice(alloc, try quoted(alloc, cy));
    return out.items;
}

/// `file_path: /abs/raiz/src/x.zig` → `file_path: src/x.zig` (node).
pub fn relativizePaths(alloc: Allocator, text: []const u8, root: []const u8) ![]const u8 {
    if (root.len == 0) return text;
    const needle = try std.fmt.allocPrint(alloc, "{s}/", .{root});
    return std.mem.replaceOwned(u8, alloc, text, needle, "");
}

pub const Ambiguity = struct {
    /// (qualified_name, file_path) de cada definición candidata.
    names: []const []const u8,
    files: []const []const u8,
};

/// `{"status":"ambiguous", "suggestions":[{qualified_name, file_path}]}` de
/// get_code_snippet; null si la salida no es eso.
pub fn parseAmbiguity(alloc: Allocator, text: []const u8) !?Ambiguity {
    const start = std.mem.indexOfScalar(u8, text, '{') orelse return null;
    const v = std.json.parseFromSliceLeaky(std.json.Value, alloc, text[start .. (std.mem.lastIndexOfScalar(u8, text, '}') orelse text.len - 1) + 1], .{}) catch return null;
    if (v != .object) return null;
    const st = v.object.get("status") orelse return null;
    if (st != .string or !std.mem.eql(u8, st.string, "ambiguous")) return null;
    const sugg = v.object.get("suggestions") orelse return null;
    if (sugg != .array) return null;
    var names: std.ArrayList([]const u8) = .empty;
    var files: std.ArrayList([]const u8) = .empty;
    for (sugg.array.items) |s| {
        if (s != .object) continue;
        const qn = s.object.get("qualified_name") orelse continue;
        const fp = s.object.get("file_path") orelse continue;
        if (qn != .string or fp != .string) continue;
        try names.append(alloc, qn.string);
        try files.append(alloc, fp.string);
    }
    return .{ .names = names.items, .files = files.items };
}

/// La candidata cuyo archivo es el `path` que pidió el modelo (sufijo).
pub fn pickByPath(amb: Ambiguity, path: []const u8) ?[]const u8 {
    var p = path;
    while (std.mem.startsWith(u8, p, "./")) p = p[2..];
    if (p.len == 0) return null;
    for (amb.names, amb.files) |qn, f| {
        if (std.mem.eql(u8, f, p)) return qn;
    }
    // Sufijo, pero solo en un límite de carpeta (`a.zig` no es `data.zig`).
    for (amb.names, amb.files) |qn, f| {
        if (f.len > p.len and std.mem.endsWith(u8, f, p) and f[f.len - p.len - 1] == '/') return qn;
        if (p.len > f.len and std.mem.endsWith(u8, p, f) and p[p.len - f.len - 1] == '/') return qn;
    }
    return null;
}

/// `total:` y `has_more:` de una tabla de `query_graph` (cbm corta las filas).
/// `at_least`: `total_relation: gte` o `truncation_reason: engine_limit`
/// (cbm agotó su presupuesto de recorrido y el total es una cota inferior:
/// con un `CALLS*1..3` devolvía "83 of 83" con has_more).
pub const Totals = struct { total: ?u64 = null, has_more: bool = false, at_least: bool = false };

pub fn parseTotals(text: []const u8) Totals {
    var t: Totals = .{};
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |l| {
        if (std.mem.startsWith(u8, l, "total:")) t.total = std.fmt.parseInt(u64, std.mem.trim(u8, l["total:".len..], " \r"), 10) catch null;
        if (std.mem.startsWith(u8, l, "has_more:")) t.has_more = std.mem.indexOf(u8, l, "true") != null;
        if (std.mem.startsWith(u8, l, "total_relation:") and std.mem.indexOf(u8, l, "gte") != null) t.at_least = true;
        if (std.mem.startsWith(u8, l, "truncation_reason:") and std.mem.indexOf(u8, l, "engine_limit") != null) t.at_least = true;
    }
    return t;
}

/// Lo que ve el modelo en vez del JSON de ambigüedad.
pub fn formatAmbiguity(alloc: Allocator, amb: Ambiguity, query: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.print(alloc, "{d} definitions are named {s}: ", .{ amb.files.len, query });
    for (amb.files, 0..) |f, k| {
        if (k > 0) try out.appendSlice(alloc, ", ");
        try out.appendSlice(alloc, f);
    }
    try out.appendSlice(alloc, ". Call graph node again with path = the file that defines yours.");
    return out.items;
}

/// `get_code_snippet` de un nombre calificado concreto.
pub fn nodeCommand(alloc: Allocator, qualified: []const u8, opts: grepy.BuildOptions) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try prefix(alloc, &out, opts);
    try out.appendSlice(alloc, "get_code_snippet --project ");
    try out.appendSlice(alloc, try quoted(alloc, opts.cbm.project));
    try out.appendSlice(alloc, " --qualified-name ");
    try out.appendSlice(alloc, try quoted(alloc, qualified));
    try out.appendSlice(alloc, " --include-neighbors true");
    return out.items;
}

/// Filas de callers de cbm → el JSON de `codegraph impact --json` que ya
/// resume edit_radius (el radio post-edición de Zig/Rust reutiliza el mismo
/// resumen).
pub fn rowsAsImpactJson(alloc: Allocator, name: []const u8, def_path: []const u8, def_line: u32, rows: []const Row) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var w: std.Io.Writer.Allocating = .fromArrayList(alloc, &out);
    const jw = &w.writer;
    try jw.writeAll("{\"definitions\":[{\"definition\":{\"name\":");
    try std.json.Stringify.value(name, .{}, jw);
    try jw.writeAll(",\"filePath\":");
    try std.json.Stringify.value(def_path, .{}, jw);
    try jw.print(",\"startLine\":{d},\"id\":\"cbm:def\"}},\"affected\":[", .{def_line});
    var first = true;
    for (rows, 0..) |r, k| {
        // Una llamada recursiva no es un dependiente.
        if (std.mem.eql(u8, r.name, name) and std.mem.eql(u8, r.file, def_path)) continue;
        if (!first) try jw.writeAll(",");
        first = false;
        try jw.print("{{\"id\":\"cbm:{d}\",\"name\":", .{k});
        try std.json.Stringify.value(r.name, .{}, jw);
        try jw.writeAll(",\"filePath\":");
        try std.json.Stringify.value(r.file, .{}, jw);
        if (std.mem.eql(u8, r.label, "File") or std.mem.eql(u8, r.label, "Module")) try jw.writeAll(",\"kind\":\"file\"");
        const line = std.fmt.parseInt(i64, r.line, 10) catch 0;
        try jw.print(",\"startLine\":{d}}}", .{line});
    }
    try jw.writeAll("]}]}");
    out = w.toArrayList();
    return out.items;
}

/// Callers de la definición que empieza en `line` (0 = cualquier línea):
/// cbm empareja por nombre y archivo, y un archivo puede tener varios
/// `deinit`.
pub fn buildCallsCommandAt(alloc: Allocator, name: []const u8, path: []const u8, line: u32, opts: grepy.BuildOptions) ![]const u8 {
    return buildCallsCommandDepth(alloc, name, path, line, 1, opts);
}

/// Callers hasta `depth` saltos (`CALLS*1..depth`; 1 = directos).
pub fn buildCallsCommandDepth(alloc: Allocator, name: []const u8, path: []const u8, line: u32, depth: u32, opts: grepy.BuildOptions) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try prefix(alloc, &out, opts);
    const rel = try relPath(alloc, path, opts);
    var where: std.ArrayList(u8) = .empty;
    try where.print(alloc, "f.name = {s} AND f.file_path = {s}", .{ try cypherLiteral(alloc, name), try cypherLiteral(alloc, rel) });
    if (line > 0) try where.print(alloc, " AND f.start_line = {d}", .{line});
    const rel_pat = if (depth <= 1) try alloc.dupe(u8, "[:CALLS]") else try std.fmt.allocPrint(alloc, "[:CALLS*1..{d}]", .{depth});
    const cy = try std.fmt.allocPrint(alloc, "MATCH (c)-{s}->(f) WHERE {s} RETURN DISTINCT c.label, c.name, c.file_path, c.start_line ORDER BY c.file_path, c.start_line", .{ rel_pat, where.items });
    try out.appendSlice(alloc, "query_graph --project ");
    try out.appendSlice(alloc, try quoted(alloc, opts.cbm.project));
    try out.appendSlice(alloc, " --query ");
    try out.appendSlice(alloc, try quoted(alloc, cy));
    return out.items;
}

/// ¿cbm conoce la definición? (sin callers no se distingue de "no existe").
pub fn buildDefinitionCommand(alloc: Allocator, name: []const u8, path: []const u8, opts: grepy.BuildOptions) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try prefix(alloc, &out, opts);
    const rel = try relPath(alloc, path, opts);
    const cy = try std.fmt.allocPrint(alloc, "MATCH (f) WHERE f.name = {s} AND f.file_path = {s} RETURN f.label, f.name, f.file_path, f.start_line", .{ try cypherLiteral(alloc, name), try cypherLiteral(alloc, rel) });
    try out.appendSlice(alloc, "query_graph --project ");
    try out.appendSlice(alloc, try quoted(alloc, opts.cbm.project));
    try out.appendSlice(alloc, " --query ");
    try out.appendSlice(alloc, try quoted(alloc, cy));
    return out.items;
}

// ---------------------------------------------------------------------------
// affected: qué archivos (y qué tests) llegan al archivo pedido.
// ---------------------------------------------------------------------------

/// Saltos de llamada que recorre `affected` (los tests de tests/ llaman a la
/// API pública, que llama al archivo cambiado: 2 o 3 saltos).
pub const affected_depth: u32 = 3;

/// Archivos de un `affected`: el query y, si es otro, el `path`, ambos
/// relativos a la raíz como los guarda cbm.
pub fn affectedFiles(alloc: Allocator, args: grepy.Args, opts: grepy.BuildOptions) ![]const []const u8 {
    var files: std.ArrayList([]const u8) = .empty;
    try files.append(alloc, try relPath(alloc, std.mem.trim(u8, args.query, " \t\r\n"), opts));
    if (args.path) |p| {
        const r = try relPath(alloc, std.mem.trim(u8, p, " \t\r\n"), opts);
        if (!std.mem.eql(u8, r, files.items[0])) try files.append(alloc, r);
    }
    return files.items;
}

/// Cypher de `affected`: los archivos cuyo código llega a alguno de
/// `files` en hasta `affected_depth` llamadas, sin los propios.
pub fn affectedQuery(alloc: Allocator, files: []const []const u8) ![]const u8 {
    var where: std.ArrayList(u8) = .empty;
    if (files.len == 1) {
        try where.print(alloc, "f.file_path = {s}", .{try cypherLiteral(alloc, files[0])});
    } else {
        try where.appendSlice(alloc, "f.file_path IN [");
        for (files, 0..) |f, k| {
            if (k > 0) try where.appendSlice(alloc, ", ");
            try where.appendSlice(alloc, try cypherLiteral(alloc, f));
        }
        try where.appendSlice(alloc, "]");
    }
    for (files) |f| try where.print(alloc, " AND c.file_path <> {s}", .{try cypherLiteral(alloc, f)});
    return std.fmt.allocPrint(
        alloc,
        "MATCH (c)-[:CALLS*1..{d}]->(f) WHERE {s} RETURN DISTINCT c.file_path ORDER BY c.file_path",
        .{ affected_depth, where.items },
    );
}

/// ¿cbm tiene el archivo? (0 filas de affected no distingue "nadie lo usa"
/// de "ese archivo no está en el grafo").
pub fn buildFileKnownCommand(alloc: Allocator, rel: []const u8, opts: grepy.BuildOptions) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try prefix(alloc, &out, opts);
    const cy = try std.fmt.allocPrint(alloc, "MATCH (n) WHERE n.file_path = {s} RETURN n.label, n.file_path LIMIT 1", .{try cypherLiteral(alloc, rel)});
    try out.appendSlice(alloc, "query_graph --project ");
    try out.appendSlice(alloc, try quoted(alloc, opts.cbm.project));
    try out.appendSlice(alloc, " --query ");
    try out.appendSlice(alloc, try quoted(alloc, cy));
    return out.items;
}

/// Ruta de un archivo de tests: carpeta `tests/`, `test/`, `__tests__/`,
/// `spec/`, o nombre `tests.rs`, `*_test.*`, `*.test.*`, `*.spec.*`,
/// `test_*`, `*_spec.*`.
pub fn isTestPath(path: []const u8) bool {
    var it = std.mem.splitScalar(u8, path, '/');
    var base: []const u8 = path;
    while (it.next()) |seg| {
        if (it.peek() == null) {
            base = seg;
            break;
        }
        for ([_][]const u8{ "tests", "test", "__tests__", "spec", "specs" }) |d| {
            if (std.mem.eql(u8, seg, d)) return true;
        }
    }
    const dot = std.mem.indexOfScalar(u8, base, '.') orelse base.len;
    const stem = base[0..dot];
    if (std.mem.eql(u8, stem, "tests") or std.mem.eql(u8, stem, "test")) return true;
    if (std.mem.startsWith(u8, stem, "test_")) return true;
    for ([_][]const u8{ "_test", "_tests", "_spec", "-test", "-spec" }) |suf| {
        if (std.mem.endsWith(u8, stem, suf)) return true;
    }
    return std.mem.indexOf(u8, base, ".test.") != null or std.mem.indexOf(u8, base, ".spec.") != null;
}

/// ¿El archivo trae sus propios tests? Zig: un bloque `test` al inicio de
/// línea; Rust: `#[test]` o `#[cfg(test)]`.
pub fn hasInlineTests(path: []const u8, content: []const u8) bool {
    var it = std.mem.splitScalar(u8, content, '\n');
    const zig = std.mem.endsWith(u8, path, ".zig");
    const rust = std.mem.endsWith(u8, path, ".rs");
    while (it.next()) |raw| {
        const line = std.mem.trimStart(u8, raw, " \t");
        if (zig and std.mem.startsWith(u8, raw, "test ") and std.mem.indexOfScalar(u8, line, '{') != null) return true;
        if (rust and (std.mem.startsWith(u8, line, "#[test]") or std.mem.startsWith(u8, line, "#[cfg(test)]") or std.mem.startsWith(u8, line, "#[tokio::test"))) return true;
    }
    return false;
}

pub const AffectedInfo = struct {
    /// Los archivos pedidos, relativos a la raíz.
    files: []const []const u8,
    /// false si 0 filas y cbm no tiene ninguno de los archivos.
    known: bool = true,
    /// Los pedidos que traen sus propios tests.
    inline_tests: []const []const u8 = &.{},
    totals: ?Totals = null,
};

/// Máximo de archivos que no son tests que se nombran.
pub const affected_other_max: usize = 15;
/// Máximo de archivos de tests que se listan.
pub const affected_tests_max: usize = 60;

/// Texto de `affected` para el modelo, con la forma de codegraph
/// ("Affected test files (N):" y una ruta por línea).
pub fn formatAffected(alloc: Allocator, rows: []const Row, info: AffectedInfo) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    const target = try std.mem.join(alloc, ", ", info.files);
    if (!info.known) {
        try out.print(alloc, "{s} is not in the code graph (codebase-memory-mcp indexes .zig and .rs files; pass the path from the project root).", .{target});
        return out.items;
    }
    var tests: std.ArrayList([]const u8) = .empty;
    var others: std.ArrayList([]const u8) = .empty;
    for (rows) |r| {
        if (r.file.len == 0) continue;
        if (isTestPath(r.file)) try tests.append(alloc, r.file) else try others.append(alloc, r.file);
    }
    if (tests.items.len > 0) {
        try out.print(alloc, "Affected test files ({d}) — their code reaches {s} within {d} calls (codebase-memory-mcp):\n\n", .{ tests.items.len, target, affected_depth });
        for (tests.items[0..@min(tests.items.len, affected_tests_max)]) |t| try out.print(alloc, "  {s}\n", .{t});
        if (tests.items.len > affected_tests_max) try out.print(alloc, "  … and {d} more\n", .{tests.items.len - affected_tests_max});
    } else {
        try out.print(alloc, "No test file reaches {s} within {d} calls in the code graph (codebase-memory-mcp).\n", .{ target, affected_depth });
    }
    if (info.inline_tests.len > 0) {
        try out.print(alloc, "{s} also {s} its own tests inside the file.\n", .{ try std.mem.join(alloc, ", ", info.inline_tests), if (info.inline_tests.len == 1) "has" else "have" });
    }
    if (others.items.len > 0) {
        if (tests.items.len > 0) try out.append(alloc, '\n');
        try out.print(alloc, "{d} other file{s} depend{s} on it: ", .{ others.items.len, if (others.items.len == 1) "" else "s", if (others.items.len == 1) "s" else "" });
        for (others.items[0..@min(others.items.len, affected_other_max)], 0..) |o, k| {
            if (k > 0) try out.appendSlice(alloc, ", ");
            try out.appendSlice(alloc, o);
        }
        if (others.items.len > affected_other_max) try out.print(alloc, " (+{d} more)", .{others.items.len - affected_other_max});
        try out.appendSlice(alloc, ".\n");
    } else if (tests.items.len == 0) {
        try out.appendSlice(alloc, "Nothing else in the code graph calls into it.\n");
    }
    if (info.totals) |t| if (t.has_more) {
        const tot = t.total orelse rows.len;
        if (tot > rows.len and !t.at_least) {
            try out.print(alloc, "(codebase-memory-mcp returned {d} of {d} files.)\n", .{ rows.len, tot });
        } else {
            try out.print(alloc, "(codebase-memory-mcp stopped the {d}-call walk early; there may be more files.)\n", .{affected_depth});
        }
    };
    return std.mem.trimEnd(u8, out.items, "\n");
}
