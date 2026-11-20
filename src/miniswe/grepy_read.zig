//! Grepy en la lectura de código (2026-11-01).
//!
//! En una sesión real (TonnyShop, Opus) las lecturas con bash fueron el
//! 58 % de toda la salida de herramientas: 150 k caracteres contra 96 k de
//! Grepy. El 11 % de las líneas de código entró dos veces al contexto, y la
//! forma de un archivo se descubría leyéndolo por pedazos de 100–230 líneas.
//!
//! Módulo PURO: el arnés (app.zig) le pasa el comando bash, su salida y el
//! contenido de los archivos que nombra. Aquí se decide:
//! - si el comando es una lectura pura (`sed -n 'A,Bp' f`, `head`, `tail`,
//!   `cat`, `nl -ba`, `awk 'NR>=A && NR<=B'`, separadores `echo`), y qué
//!   línea de qué archivo es cada línea de la salida (se reconstruye la
//!   salida esperada y solo se toca si coincide byte a byte);
//! - qué bloques ya están en el contexto sin cambios (no se repiten);
//! - dónde cortar, en líneas enteras, antes del límite de 10 000 caracteres
//!   de la plantilla (que corta a ciegas a media línea), y qué quedó fuera;
//! - cuándo adjuntar el mapa de lo que falta leer de un archivo largo.
//! También lee los mapas de símbolos de codegraph y cbm, arma el nativo (sin
//! índice) y da forma al mapa que pide `graph node` con una ruta.
const std = @import("std");
const shell_lex = @import("tui/execution/shell_lex.zig");
const edit_radius = @import("tui/execution/edit_radius.zig");
const utf8safe = @import("utf8safe.zig");

const Allocator = std.mem.Allocator;

/// Presupuesto de una lectura: bajo el corte de 10 000 caracteres de la
/// plantilla, con lugar para la nota y el mapa de lo que quedó fuera.
pub const read_budget_cp: usize = 9_000;
pub const read_budget_bytes: usize = 14_000;
/// Lo que se reserva para la nota del corte (y su mapa).
const cut_reserve: usize = 1_400;
/// Un bloque repetido se omite desde este largo (líneas consecutivas).
pub const min_dedupe_lines: u32 = 12;
/// El mapa del resto se adjunta a archivos de al menos estas líneas…
pub const map_min_lines: u32 = 250;
/// …cuando lo ya visto cubre menos de esta fracción (por mil)…
pub const map_max_seen_permille: u32 = 700;
/// …y quedan al menos estos símbolos sin ver.
pub const map_min_symbols: usize = 4;
/// Entradas de un mapa adjunto (el resto se cuenta).
pub const map_max_entries: usize = 40;
/// Entradas del mapa que pide el modelo (`graph node <ruta>`).
pub const full_map_max_entries: usize = 220;
/// Archivos más grandes no se reconstruyen (la lectura sigue tal cual).
pub const max_file_bytes: usize = 4 * 1024 * 1024;

// ---------------------------------------------------------------------------
// 1. ¿Es una lectura pura?
// ---------------------------------------------------------------------------

/// Rango de líneas de `sed -n` (1-based). `last` null = `$` (hasta el final).
pub const Range = struct { first: u32, last: ?u32 };

pub const FileRead = union(enum) {
    /// `sed -n 'A,Bp;Cp'`: los comandos en el orden del script.
    sed: []const Range,
    /// `head -n N`
    head: u32,
    /// `tail -n N`
    tail: u32,
    /// `tail -n +K`
    tail_from: u32,
    /// `cat f`, `nl -ba f`
    whole,
};

pub const Piece = union(enum) {
    /// Lo que imprime un `echo` (con su salto de línea).
    text: []const u8,
    file: struct {
        /// Tal como aparece en el comando (relativa al directorio de la lectura).
        path: []const u8,
        read: FileRead,
        /// `nl -ba` / `cat -n`: cada línea con su número (`%6d\t`).
        numbered: bool = false,
    },
};

pub const ReadCommand = struct {
    /// Directorio del `cd` inicial ("" = el cwd de la sesión).
    dir: []const u8 = "",
    pieces: []const Piece,

    pub fn fileCount(self: ReadCommand) usize {
        var n: usize = 0;
        for (self.pieces) |p| {
            if (p == .file) n += 1;
        }
        return n;
    }
};

fn isDigits(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |c| if (!std.ascii.isDigit(c)) return false;
    return true;
}

fn parseU32(s: []const u8) ?u32 {
    if (!isDigits(s)) return null;
    return std.fmt.parseInt(u32, s, 10) catch null;
}

/// Script de `sed -n` hecho solo de rangos que imprimen: `1,30p`, `40p`,
/// `5,$p`, varios separados por `;`.
pub fn parseSedScript(alloc: Allocator, script: []const u8) !?[]const Range {
    var out: std.ArrayList(Range) = .empty;
    var it = std.mem.splitScalar(u8, script, ';');
    while (it.next()) |raw| {
        const part = std.mem.trim(u8, raw, " \t\n");
        if (part.len == 0) continue;
        if (part.len < 2 or part[part.len - 1] != 'p') return null;
        const addr = std.mem.trim(u8, part[0 .. part.len - 1], " \t");
        if (std.mem.indexOfScalar(u8, addr, ',')) |comma| {
            const a = parseU32(std.mem.trim(u8, addr[0..comma], " ")) orelse return null;
            const b_s = std.mem.trim(u8, addr[comma + 1 ..], " ");
            if (a == 0) return null;
            if (std.mem.eql(u8, b_s, "$")) {
                try out.append(alloc, .{ .first = a, .last = null });
            } else {
                const b = parseU32(b_s) orelse return null;
                try out.append(alloc, .{ .first = a, .last = b });
            }
        } else {
            const a = parseU32(addr) orelse return null;
            if (a == 0) return null;
            try out.append(alloc, .{ .first = a, .last = a });
        }
    }
    if (out.items.len == 0) return null;
    return out.items;
}

/// `NR>=A && NR<=B` (con o sin espacios, con `{print}` opcional) o
/// `NR==A,NR==B`.
fn parseAwkRange(script0: []const u8) ?Range {
    var buf: [256]u8 = undefined;
    if (script0.len > buf.len) return null;
    var n: usize = 0;
    for (script0) |c| {
        if (c == ' ' or c == '\t') continue;
        buf[n] = c;
        n += 1;
    }
    var s: []const u8 = buf[0..n];
    for ([_][]const u8{ "{print}", "{print$0}" }) |suffix| {
        if (std.mem.endsWith(u8, s, suffix)) s = s[0 .. s.len - suffix.len];
    }
    if (std.mem.startsWith(u8, s, "NR>=")) {
        const amp = std.mem.indexOf(u8, s, "&&NR<=") orelse return null;
        const a = parseU32(s[4..amp]) orelse return null;
        const b = parseU32(s[amp + 6 ..]) orelse return null;
        if (a == 0) return null;
        return .{ .first = a, .last = b };
    }
    if (std.mem.startsWith(u8, s, "NR==")) {
        const comma = std.mem.indexOf(u8, s, ",NR==") orelse return null;
        const a = parseU32(s[4..comma]) orelse return null;
        const b = parseU32(s[comma + 5 ..]) orelse return null;
        if (a == 0) return null;
        return .{ .first = a, .last = b };
    }
    return null;
}

/// Una ruta de archivo plausible como operando (no una opción ni un glob).
fn plainPath(w: shell_lex.Word) bool {
    const t = w.text;
    if (t.len == 0 or t[0] == '-') return false;
    if (std.mem.indexOfAny(u8, t, "*?[]{}$`~") != null and !w.quoted) return false;
    if (std.mem.indexOfAny(u8, t, "$`") != null) return false;
    return true;
}

fn wordsText(ws: []const shell_lex.Word, i: usize) []const u8 {
    return if (i < ws.len) ws[i].text else "";
}

/// head/tail: `-n N`, `-nN`, `-N`, `-n +K` (tail). null = sin opción (10).
const CountOpt = struct { count: u32, from: bool = false, consumed: usize };

fn parseCountOpt(ws: []const shell_lex.Word, i: usize) ?CountOpt {
    const w = wordsText(ws, i);
    if (std.mem.eql(u8, w, "-n")) {
        const v = wordsText(ws, i + 1);
        if (v.len > 1 and v[0] == '+') return .{ .count = parseU32(v[1..]) orelse return null, .from = true, .consumed = 2 };
        return .{ .count = parseU32(v) orelse return null, .consumed = 2 };
    }
    if (std.mem.startsWith(u8, w, "-n") and w.len > 2) {
        const v = w[2..];
        if (v[0] == '+') return .{ .count = parseU32(v[1..]) orelse return null, .from = true, .consumed = 1 };
        return .{ .count = parseU32(v) orelse return null, .consumed = 1 };
    }
    if (w.len > 1 and w[0] == '-' and isDigits(w[1..])) return .{ .count = parseU32(w[1..]) orelse return null, .consumed = 1 };
    return null;
}

fn onlyStderrToNull(simple: shell_lex.Simple) bool {
    for (simple.redirects) |r| {
        if (!(std.mem.eql(u8, r.op, ">") and r.fd != null and r.fd.? == 2 and std.mem.eql(u8, r.target, "/dev/null"))) return false;
    }
    return true;
}

fn isEchoOption(w: []const u8) bool {
    if (w.len < 2 or w[0] != '-') return false;
    for (w[1..]) |c| if (c != 'n' and c != 'e' and c != 'E') return false;
    return true;
}

/// Una lectura de un solo comando simple (sin el `|` de `nl -ba f | sed`).
fn simplePiece(alloc: Allocator, ws: []const shell_lex.Word, out: *std.ArrayList(Piece)) !bool {
    if (ws.len == 0) return false;
    const cmd = ws[0].text;
    if (std.mem.eql(u8, cmd, "echo")) {
        // `echo -n`/`-e` cambian la salida: no es una lectura conocida
        // (`echo ----` sí imprime los guiones).
        if (ws.len > 1 and !ws[1].quoted and isEchoOption(ws[1].text)) return false;
        var text: std.ArrayList(u8) = .empty;
        for (ws[1..], 0..) |w, k| {
            if (k > 0) try text.append(alloc, ' ');
            if (std.mem.indexOfAny(u8, w.text, "$`\\") != null) return false;
            try text.appendSlice(alloc, w.text);
        }
        try text.append(alloc, '\n');
        try out.append(alloc, .{ .text = text.items });
        return true;
    }
    if (std.mem.eql(u8, cmd, "sed")) {
        if (ws.len != 4 or !std.mem.eql(u8, ws[1].text, "-n") or !plainPath(ws[3])) return false;
        const ranges = (try parseSedScript(alloc, ws[2].text)) orelse return false;
        try out.append(alloc, .{ .file = .{ .path = ws[3].text, .read = .{ .sed = ranges } } });
        return true;
    }
    if (std.mem.eql(u8, cmd, "awk")) {
        if (ws.len != 3 or !plainPath(ws[2])) return false;
        const r = parseAwkRange(ws[1].text) orelse return false;
        const one = try alloc.alloc(Range, 1);
        one[0] = r;
        try out.append(alloc, .{ .file = .{ .path = ws[2].text, .read = .{ .sed = one } } });
        return true;
    }
    if (std.mem.eql(u8, cmd, "head") or std.mem.eql(u8, cmd, "tail")) {
        var i: usize = 1;
        var count: u32 = 10;
        var from = false;
        if (parseCountOpt(ws, 1)) |o| {
            count = o.count;
            from = o.from;
            i += o.consumed;
        }
        if (ws.len != i + 1 or !plainPath(ws[i])) return false;
        const is_head = std.mem.eql(u8, cmd, "head");
        if (is_head and from) return false;
        const read: FileRead = if (is_head) .{ .head = count } else if (from) .{ .tail_from = @max(count, 1) } else .{ .tail = count };
        try out.append(alloc, .{ .file = .{ .path = ws[i].text, .read = read } });
        return true;
    }
    if (std.mem.eql(u8, cmd, "cat")) {
        if (ws.len < 2) return false;
        if (std.mem.eql(u8, ws[1].text, "-n")) {
            if (ws.len != 3 or !plainPath(ws[2])) return false;
            try out.append(alloc, .{ .file = .{ .path = ws[2].text, .read = .whole, .numbered = true } });
            return true;
        }
        for (ws[1..]) |w| if (!plainPath(w)) return false;
        for (ws[1..]) |w| try out.append(alloc, .{ .file = .{ .path = w.text, .read = .whole } });
        return true;
    }
    if (std.mem.eql(u8, cmd, "nl")) {
        if (ws.len != 3 or !std.mem.eql(u8, ws[1].text, "-ba") or !plainPath(ws[2])) return false;
        try out.append(alloc, .{ .file = .{ .path = ws[2].text, .read = .whole, .numbered = true } });
        return true;
    }
    return false;
}

/// `nl -ba f | sed -n 'A,Bp'` o `cat -n f | sed -n 'A,Bp'`.
fn numberedPipe(alloc: Allocator, left: []const shell_lex.Word, right: []const shell_lex.Word) !?Piece {
    if (left.len != 3 or !plainPath(left[2])) return null;
    const numbering = (std.mem.eql(u8, left[0].text, "nl") and std.mem.eql(u8, left[1].text, "-ba")) or
        (std.mem.eql(u8, left[0].text, "cat") and std.mem.eql(u8, left[1].text, "-n"));
    if (!numbering) return null;
    if (right.len != 3 or !std.mem.eql(u8, right[0].text, "sed") or !std.mem.eql(u8, right[1].text, "-n")) return null;
    const ranges = (try parseSedScript(alloc, right[2].text)) orelse return null;
    return .{ .file = .{ .path = left[2].text, .read = .{ .sed = ranges }, .numbered = true } };
}

/// El comando entero es una lectura pura de archivos (con `cd dir &&` al
/// principio y `echo` como separadores), o null. Cualquier otra cosa
/// (pipes a otros comandos, redirecciones que no sean `2>/dev/null`,
/// globs, sustituciones) deja el comando sin tocar.
pub fn parseReadCommand(alloc: Allocator, cmd: []const u8) !?ReadCommand {
    const parsed = (try shell_lex.parse(alloc, cmd)) orelse return null;
    if (parsed.simples.len == 0) return null;
    var pieces: std.ArrayList(Piece) = .empty;
    var dir: []const u8 = "";
    var k: usize = 0;
    var any_file = false;
    while (k < parsed.simples.len) : (k += 1) {
        const simple = parsed.simples[k];
        if (!onlyStderrToNull(simple)) return null;
        const ws = simple.words;
        if (k > 0) switch (parsed.ops[k - 1]) {
            .seq, .and_if => {},
            else => return null,
        };
        if (k == 0 and ws.len == 2 and std.mem.eql(u8, ws[0].text, "cd")) {
            if (parsed.simples.len < 2 or parsed.ops[0] != .and_if and parsed.ops[0] != .seq) return null;
            if (!plainPath(ws[1])) return null;
            dir = ws[1].text;
            continue;
        }
        if (k + 1 < parsed.simples.len and parsed.ops[k] == .pipe) {
            const next = parsed.simples[k + 1];
            if (!onlyStderrToNull(next)) return null;
            const piece = (try numberedPipe(alloc, ws, next.words)) orelse return null;
            try pieces.append(alloc, piece);
            any_file = true;
            k += 1;
            continue;
        }
        const before = pieces.items.len;
        if (!try simplePiece(alloc, ws, &pieces)) return null;
        for (pieces.items[before..]) |p| {
            if (p == .file) any_file = true;
        }
    }
    if (!any_file) return null;
    return .{ .dir = dir, .pieces = pieces.items };
}

// ---------------------------------------------------------------------------
// 2. La salida esperada y su mapeo línea → archivo.
// ---------------------------------------------------------------------------

/// Una línea de la salida: de qué pieza viene y, si es de un archivo, qué
/// línea (1-based) es.
pub const OutLine = struct {
    piece: u32,
    /// 0 = texto de un `echo`.
    line: u32,
    /// Bytes de la línea en la salida (sin el `\n`).
    start: usize,
    end: usize,
};

pub const Reconstructed = struct {
    text: []const u8,
    lines: []const OutLine,
};

/// Líneas de un archivo (sin `\n`). `trailing_newline` = la última termina
/// en `\n`.
pub const FileLines = struct {
    lines: []const []const u8,
    trailing_newline: bool,
};

pub fn splitFileLines(alloc: Allocator, content: []const u8) !FileLines {
    var list: std.ArrayList([]const u8) = .empty;
    if (content.len == 0) return .{ .lines = &.{}, .trailing_newline = true };
    var it = std.mem.splitScalar(u8, content, '\n');
    while (it.next()) |l| try list.append(alloc, l);
    const trailing = content[content.len - 1] == '\n';
    if (trailing) _ = list.pop();
    return .{ .lines = list.items, .trailing_newline = trailing };
}

fn sedSelects(ranges: []const Range, i: u32, total: u32, buf: *[16]u32) []const u32 {
    // Cuántas veces imprime `sed -n` la línea `i` (una por cada comando
    // cuyo rango la incluye). Devuelve los índices (irrelevantes: solo
    // importa la cantidad).
    var n: usize = 0;
    for (ranges, 0..) |r, idx| {
        const last = r.last orelse total;
        const hit = if (last < r.first) i == r.first else (i >= r.first and i <= last);
        if (hit and n < buf.len) {
            buf[n] = @intCast(idx);
            n += 1;
        }
    }
    return buf[0..n];
}

/// Lo que el shell debió imprimir. `files[i]` son las líneas de la pieza
/// `i` (null para piezas de texto). null si no se puede reconstruir con
/// certeza (una última línea sin `\n` seguida de más salida).
pub fn reconstruct(alloc: Allocator, rc: ReadCommand, files: []const ?FileLines) !?Reconstructed {
    var text: std.ArrayList(u8) = .empty;
    var lines: std.ArrayList(OutLine) = .empty;
    var open_line = false; // la salida terminó sin `\n`
    for (rc.pieces, 0..) |p, pi| {
        if (open_line) return null;
        switch (p) {
            .text => |t| {
                var it = std.mem.splitScalar(u8, t[0 .. t.len - 1], '\n');
                while (it.next()) |l| {
                    const s = text.items.len;
                    try text.appendSlice(alloc, l);
                    try lines.append(alloc, .{ .piece = @intCast(pi), .line = 0, .start = s, .end = text.items.len });
                    try text.append(alloc, '\n');
                }
            },
            .file => |f| {
                const fl = files[pi] orelse return null;
                const total: u32 = @intCast(fl.lines.len);
                var emit_buf: [16]u32 = undefined;
                var i: u32 = 1;
                while (i <= total) : (i += 1) {
                    const times: usize = switch (f.read) {
                        .whole => 1,
                        .head => |n| if (i <= n) 1 else 0,
                        .tail => |n| if (total < n or i > total - n) 1 else 0,
                        .tail_from => |k| if (i >= k) 1 else 0,
                        .sed => |ranges| sedSelects(ranges, i, total, &emit_buf).len,
                    };
                    var t: usize = 0;
                    while (t < times) : (t += 1) {
                        if (open_line) return null;
                        const s = text.items.len;
                        if (f.numbered) try text.print(alloc, "{d: >6}\t", .{i});
                        try text.appendSlice(alloc, fl.lines[i - 1]);
                        try lines.append(alloc, .{ .piece = @intCast(pi), .line = i, .start = s, .end = text.items.len });
                        if (i == total and !fl.trailing_newline) {
                            open_line = true;
                        } else {
                            try text.append(alloc, '\n');
                        }
                    }
                }
            },
        }
    }
    return .{ .text = text.items, .lines = lines.items };
}

/// ¿La salida real es la reconstruida? (Se ignora un `\n` final.)
pub fn sameOutput(actual: []const u8, expected: []const u8) bool {
    const a = std.mem.trimEnd(u8, actual, "\n");
    const e = std.mem.trimEnd(u8, expected, "\n");
    return std.mem.eql(u8, a, e);
}

// ---------------------------------------------------------------------------
// 3. Lo que ya está en el contexto.
// ---------------------------------------------------------------------------

pub fn lineHash(text: []const u8) u64 {
    return std.hash.Wyhash.hash(0x9e3779b97f4a7c15, text);
}

/// Líneas de archivo que el modelo ya vio, con el texto (hash) con que las
/// vio y la llamada en cuya observación están. El arnés valida cada
/// llamada contra el historial (una compactación o un rewind la sacan del
/// contexto) antes de omitir nada.
pub const Ledger = struct {
    pub const max_files: usize = 512;
    pub const max_lines_per_file: usize = 4_096;
    pub const max_calls: usize = 2_048;

    const Entry = struct { hash: u64, call: u32 };
    const PerFile = std.AutoHashMapUnmanaged(u32, Entry);
    files: std.StringHashMapUnmanaged(PerFile) = .empty,
    /// Mapas ya mostrados: ruta → llamada.
    maps: std.StringHashMapUnmanaged(u32) = .empty,
    /// tool_call_id de cada llamada registrada (índice = `call`).
    calls: std.ArrayList([]const u8) = .empty,

    pub fn deinit(self: *Ledger, alloc: Allocator) void {
        var it = self.files.iterator();
        while (it.next()) |e| {
            alloc.free(e.key_ptr.*);
            e.value_ptr.deinit(alloc);
        }
        self.files.deinit(alloc);
        var mit = self.maps.iterator();
        while (mit.next()) |e| alloc.free(e.key_ptr.*);
        self.maps.deinit(alloc);
        for (self.calls.items) |c| alloc.free(c);
        self.calls.deinit(alloc);
        self.* = .{};
    }

    pub fn clear(self: *Ledger, alloc: Allocator) void {
        self.deinit(alloc);
    }

    /// Índice de la llamada (la registra si es nueva). Si supera `max_calls`
    /// devuelve el centinela `maxInt(u32)` para dejar de deduplicar sin crecer sin límite.
    pub fn callIndex(self: *Ledger, alloc: Allocator, call_id: []const u8) !u32 {
        for (self.calls.items, 0..) |c, i| {
            if (std.mem.eql(u8, c, call_id)) return @intCast(i);
        }
        if (self.calls.items.len >= max_calls) return std.math.maxInt(u32);
        const duped = try alloc.dupe(u8, call_id);
        errdefer alloc.free(duped);
        try self.calls.append(alloc, duped);
        return @intCast(self.calls.items.len - 1);
    }

    pub fn record(self: *Ledger, alloc: Allocator, path: []const u8, line: u32, text: []const u8, call: u32) !void {
        if (call == std.math.maxInt(u32)) return;
        if (self.files.getPtr(path)) |per| {
            if (per.count() >= max_lines_per_file and !per.contains(line)) return;
            try per.put(alloc, line, .{ .hash = lineHash(text), .call = call });
            return;
        }
        if (self.files.count() >= max_files) return;
        const key = try alloc.dupe(u8, path);
        errdefer alloc.free(key);
        var per: PerFile = .empty;
        errdefer per.deinit(alloc);
        try per.put(alloc, line, .{ .hash = lineHash(text), .call = call });
        try self.files.put(alloc, key, per);
    }

    pub fn recordMap(self: *Ledger, alloc: Allocator, path: []const u8, call: u32) !void {
        if (call == std.math.maxInt(u32)) return;
        if (self.maps.getPtr(path)) |slot| {
            slot.* = call;
            return;
        }
        if (self.maps.count() >= max_files) return;
        const key = try alloc.dupe(u8, path);
        errdefer alloc.free(key);
        try self.maps.put(alloc, key, call);
    }

    /// La línea está en el contexto con ESTE texto (y su llamada sigue ahí).
    pub fn seen(self: *const Ledger, path: []const u8, line: u32, text: []const u8, valid: []const bool) bool {
        const per = self.files.get(path) orelse return false;
        const e = per.get(line) orelse return false;
        if (e.call >= valid.len or !valid[e.call]) return false;
        return e.hash == lineHash(text);
    }

    pub fn mapSeen(self: *const Ledger, path: []const u8, valid: []const bool) bool {
        const c = self.maps.get(path) orelse return false;
        return c < valid.len and valid[c];
    }

    /// Cuántas líneas de `path` están en el contexto (con su texto actual).
    pub fn seenCount(self: *const Ledger, path: []const u8, lines: []const []const u8, valid: []const bool) u32 {
        const per = self.files.get(path) orelse return 0;
        var n: u32 = 0;
        var it = per.iterator();
        while (it.next()) |e| {
            const ln = e.key_ptr.*;
            if (ln == 0 or ln > lines.len) continue;
            if (e.value_ptr.call >= valid.len or !valid[e.value_ptr.call]) continue;
            if (e.value_ptr.hash == lineHash(lines[ln - 1])) n += 1;
        }
        return n;
    }
};

// ---------------------------------------------------------------------------
// 4. Mapas de símbolos.
// ---------------------------------------------------------------------------

pub const Symbol = struct {
    line: u32,
    /// 0 = no se sabe.
    end: u32 = 0,
    kind: []const u8,
    name: []const u8,
    /// Parámetros o la línea de la definición (puede ir vacía).
    sig: []const u8 = "",
};

pub const MapSource = enum { codegraph, cbm, native };

pub const FileMap = struct {
    symbols: []const Symbol,
    /// "used by 2 files: a.ts, b.ts" (codegraph), o "".
    used_by: []const u8 = "",
    source: MapSource,
};

fn shortKind(kind: []const u8) ?[]const u8 {
    const table = [_][2][]const u8{
        .{ "function", "fn" },         .{ "method", "method" },       .{ "class", "class" },
        .{ "struct", "struct" },       .{ "enum", "enum" },           .{ "interface", "interface" },
        .{ "trait", "trait" },         .{ "type_alias", "type" },     .{ "variable", "var" },
        .{ "constant", "const" },      .{ "namespace", "namespace" }, .{ "module", "mod" },
        .{ "protocol", "protocol" },   .{ "component", "component" }, .{ "impl", "impl" },
        .{ "extension", "extension" }, .{ "object", "object" },       .{ "union", "union" },
        .{ "test", "test" },
    };
    for (table) |row| {
        if (std.ascii.eqlIgnoreCase(kind, row[0])) return row[1];
    }
    // Ruido para un mapa: importaciones, campos, propiedades, miembros.
    for ([_][]const u8{ "import", "field", "property", "enum_member", "parameter", "file", "export" }) |skip| {
        if (std.ascii.eqlIgnoreCase(kind, skip)) return null;
    }
    return kind;
}

const em_dash_line = " \xe2\x80\x94 :";

/// `codegraph node --file f --symbols-only` (1.6.x):
///   **f** — 38 symbols, used by 1 file: src/main.rs
///   - `run_demo` (function) (out: Option<PathBuf>) — :100
/// null si la salida no tiene esa forma.
pub fn parseCodegraphSymbols(alloc: Allocator, text: []const u8) !?FileMap {
    var syms: std.ArrayList(Symbol) = .empty;
    var used_by: []const u8 = "";
    var saw_header = false;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |raw| {
        const l = std.mem.trimEnd(u8, raw, "\r");
        if (!saw_header and std.mem.startsWith(u8, l, "**") and std.mem.indexOf(u8, l, " symbols") != null) {
            saw_header = true;
            if (std.mem.indexOf(u8, l, "used by ")) |u| used_by = std.mem.trim(u8, l[u..], " ");
            continue;
        }
        if (!std.mem.startsWith(u8, l, "- `")) continue;
        const rest = l[3..];
        const close = std.mem.indexOfScalar(u8, rest, '`') orelse continue;
        const name = rest[0..close];
        var after = rest[close + 1 ..];
        const dash = std.mem.lastIndexOf(u8, after, em_dash_line) orelse continue;
        const line = parseU32(std.mem.trim(u8, after[dash + em_dash_line.len ..], " ")) orelse continue;
        after = std.mem.trim(u8, after[0..dash], " ");
        var kind: []const u8 = "";
        if (after.len > 0 and after[0] == '(') {
            const kc = std.mem.indexOfScalar(u8, after, ')') orelse continue;
            kind = after[1..kc];
            after = std.mem.trim(u8, after[kc + 1 ..], " ");
        }
        const k = shortKind(kind) orelse continue;
        try syms.append(alloc, .{ .line = line, .kind = k, .name = name, .sig = try collapseSpaces(alloc, after) });
    }
    if (!saw_header) return null;
    std.mem.sort(Symbol, syms.items, {}, byLine);
    return .{ .symbols = syms.items, .used_by = used_by, .source = .codegraph };
}

fn byLine(_: void, a: Symbol, b: Symbol) bool {
    return a.line < b.line;
}

fn collapseSpaces(alloc: Allocator, s: []const u8) ![]const u8 {
    if (std.mem.indexOf(u8, s, "  ") == null and std.mem.indexOfAny(u8, s, "\t\n") == null) return s;
    var out: std.ArrayList(u8) = .empty;
    var prev_space = false;
    for (s) |c| {
        const sp = c == ' ' or c == '\t' or c == '\n';
        if (sp) {
            if (!prev_space) try out.append(alloc, ' ');
        } else try out.append(alloc, c);
        prev_space = sp;
    }
    return out.items;
}

/// Tabla de `query_graph` de cbm con columnas label, name, start, end:
///   rows: 48  (cols: f.label f.name f.start_line f.end_line)
///     Function parseMode "40" "47"
pub fn parseCbmSymbols(alloc: Allocator, text: []const u8) !?FileMap {
    if (std.mem.indexOf(u8, text, "rows:") == null) return null;
    var syms: std.ArrayList(Symbol) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    var in_rows = false;
    while (it.next()) |raw| {
        const l = std.mem.trimEnd(u8, raw, "\r");
        if (std.mem.startsWith(u8, l, "rows:")) {
            in_rows = true;
            continue;
        }
        if (!in_rows) continue;
        if (l.len < 2 or l[0] != ' ') {
            if (std.mem.startsWith(u8, l, "returned:")) break;
            continue;
        }
        const t = std.mem.trim(u8, l, " ");
        // Los dos últimos campos son números entre comillas.
        const q4 = std.mem.lastIndexOfScalar(u8, t, '"') orelse continue;
        const q3 = std.mem.lastIndexOfScalar(u8, t[0..q4], '"') orelse continue;
        const q2 = std.mem.lastIndexOfScalar(u8, t[0..q3], '"') orelse continue;
        const q1 = std.mem.lastIndexOfScalar(u8, t[0..q2], '"') orelse continue;
        const start = parseU32(t[q1 + 1 .. q2]) orelse continue;
        const end = parseU32(t[q3 + 1 .. q4]) orelse continue;
        const head = std.mem.trim(u8, t[0..q1], " ");
        const sp = std.mem.indexOfScalar(u8, head, ' ') orelse continue;
        const label = head[0..sp];
        const name = std.mem.trim(u8, head[sp + 1 ..], " \"");
        if (std.mem.eql(u8, label, "File") or start == 0) continue;
        // cbm incluye un nodo `Module` para el propio archivo (p. ej. `src/a.rs`);
        // solo aportan los módulos internos (`mod tests`).
        if (std.mem.eql(u8, label, "Module") and std.mem.indexOfAny(u8, name, "/\\.") != null) continue;
        const k = shortKind(label) orelse continue;
        try syms.append(alloc, .{ .line = start, .end = end, .kind = k, .name = name });
    }
    std.mem.sort(Symbol, syms.items, {}, byLine);
    return .{ .symbols = syms.items, .source = .cbm };
}

const type_keywords = [_][]const u8{ "struct", "class", "enum", "interface", "trait", "protocol", "extension", "union", "object", "impl", "type", "module", "mod", "namespace" };
const type_modifiers = [_][]const u8{ "pub", "export", "default", "public", "private", "protected", "internal", "open", "final", "abstract", "sealed", "data", "declare", "static", "partial", "inline", "fileprivate", "indirect", "pub(crate)", "pub(super)", "unsafe" };

fn identAt(s: []const u8) []const u8 {
    var n: usize = 0;
    while (n < s.len and (std.ascii.isAlphanumeric(s[n]) or s[n] == '_' or s[n] == '$')) n += 1;
    return s[0..n];
}

fn inWords(list: []const []const u8, w: []const u8) bool {
    for (list) |x| if (std.mem.eql(u8, x, w)) return true;
    return false;
}

/// `struct Foo`, `export class Foo`, `pub const Foo = struct`, `impl Foo`…
fn typeDefinition(line: []const u8) ?struct { kind: []const u8, name: []const u8 } {
    var rest = std.mem.trimStart(u8, line, " \t");
    // Zig: `pub const Name = struct {` / `enum` / `union` / `opaque`.
    var zig = rest;
    if (std.mem.startsWith(u8, zig, "pub ")) zig = zig[4..];
    if (std.mem.startsWith(u8, zig, "const ")) {
        const name = identAt(zig[6..]);
        if (name.len > 0) {
            const after = std.mem.trimStart(u8, zig[6 + name.len ..], " ");
            if (after.len > 0 and after[0] == '=') {
                var v = std.mem.trimStart(u8, after[1..], " ");
                for ([_][]const u8{ "packed ", "extern " }) |pfx| {
                    if (std.mem.startsWith(u8, v, pfx)) v = v[pfx.len..];
                }
                for ([_][]const u8{ "struct", "enum", "union", "opaque" }) |kw| {
                    if (std.mem.startsWith(u8, v, kw) and (v.len == kw.len or !std.ascii.isAlphanumeric(v[kw.len]))) {
                        return .{ .kind = kw, .name = name };
                    }
                }
            }
        }
    }
    var guard: usize = 0;
    while (guard < 6) : (guard += 1) {
        const w = identAt(rest);
        var word = w;
        if (std.mem.startsWith(u8, rest, "pub(")) {
            const close = std.mem.indexOfScalar(u8, rest, ')') orelse return null;
            word = rest[0 .. close + 1];
        }
        if (word.len == 0) return null;
        if (inWords(&type_modifiers, word)) {
            rest = std.mem.trimStart(u8, rest[word.len..], " \t");
            continue;
        }
        if (inWords(&type_keywords, word)) {
            var after = std.mem.trimStart(u8, rest[word.len..], " \t");
            // `impl<T> Foo for Bar`, `impl Foo`: el nombre tras los genéricos.
            if (after.len > 0 and after[0] == '<') {
                var depth: usize = 0;
                var j: usize = 0;
                while (j < after.len) : (j += 1) {
                    if (after[j] == '<') depth += 1;
                    if (after[j] == '>') {
                        depth -= 1;
                        if (depth == 0) break;
                    }
                }
                after = std.mem.trimStart(u8, after[@min(j + 1, after.len)..], " ");
            }
            const name = identAt(after);
            if (name.len == 0) return null;
            // `type` solo cuando le sigue `=` o `<` (TS) — no `type: string`.
            if (std.mem.eql(u8, word, "type")) {
                const t = std.mem.trimStart(u8, after[name.len..], " ");
                if (t.len == 0 or (t[0] != '=' and t[0] != '<')) return null;
            }
            return .{ .kind = word, .name = name };
        }
        return null;
    }
    return null;
}

fn signatureOf(line: []const u8) []const u8 {
    var t = std.mem.trim(u8, line, " \t\r");
    if (std.mem.lastIndexOfScalar(u8, t, '{')) |b| t = std.mem.trimEnd(u8, t[0..b], " ");
    if (t.len > 110) t = t[0..utf8safe.backwardBoundary(t, 110)];
    return t;
}

fn extOf(path: []const u8) []const u8 {
    return std.fs.path.extension(path);
}

fn isMarkdown(path: []const u8) bool {
    const e = extOf(path);
    return std.mem.eql(u8, e, ".md") or std.mem.eql(u8, e, ".mdx") or std.mem.eql(u8, e, ".markdown");
}

/// Mapa sin índice: definiciones por línea (los detectores del radio),
/// tipos, títulos de Markdown, claves de primer nivel de YAML y secciones
/// de TOML. Aproximado, pero siempre del contenido actual.
pub fn nativeSymbols(alloc: Allocator, path: []const u8, lines: []const []const u8) !FileMap {
    var syms: std.ArrayList(Symbol) = .empty;
    const ext = extOf(path);
    const yaml = std.mem.eql(u8, ext, ".yml") or std.mem.eql(u8, ext, ".yaml");
    const toml = std.mem.eql(u8, ext, ".toml");
    const md = isMarkdown(path);
    const lang = edit_radius.langOf(path);
    var in_fence = false;
    for (lines, 0..) |l, i| {
        if (syms.items.len >= 600) break;
        const ln: u32 = @intCast(i + 1);
        if (md) {
            const t = std.mem.trimStart(u8, l, " ");
            if (std.mem.startsWith(u8, t, "```")) in_fence = !in_fence;
            if (in_fence or t.len < 2 or t[0] != '#') continue;
            var lvl: usize = 0;
            while (lvl < t.len and t[lvl] == '#') lvl += 1;
            if (lvl > 6 or lvl >= t.len or t[lvl] != ' ') continue;
            try syms.append(alloc, .{ .line = ln, .kind = t[0..lvl], .name = std.mem.trim(u8, t[lvl..], " #\r") });
            continue;
        }
        if (yaml) {
            if (l.len == 0 or l[0] == ' ' or l[0] == '#' or l[0] == '-') continue;
            const colon = std.mem.indexOfScalar(u8, l, ':') orelse continue;
            const key = std.mem.trim(u8, l[0..colon], " \"'");
            if (key.len == 0 or std.mem.indexOfScalar(u8, key, ' ') != null) continue;
            try syms.append(alloc, .{ .line = ln, .kind = "key", .name = key });
            continue;
        }
        if (toml) {
            const t = std.mem.trim(u8, l, " \r");
            if (t.len > 2 and t[0] == '[' and t[t.len - 1] == ']') try syms.append(alloc, .{ .line = ln, .kind = "section", .name = t });
            continue;
        }
        if (typeDefinition(l)) |td| {
            try syms.append(alloc, .{ .line = ln, .kind = td.kind, .name = td.name });
            continue;
        }
        if (edit_radius.definitionNameFor(l, lang)) |name| {
            try syms.append(alloc, .{ .line = ln, .kind = "fn", .name = name, .sig = signatureOf(l) });
        }
    }
    return .{ .symbols = syms.items, .source = .native };
}

/// ¿El mapa del motor describe el contenido ACTUAL? Cada símbolo tiene que
/// nombrarse en su línea: codegraph y cbm leen su índice, que puede ser de
/// antes de una edición. Con más de 1 de cada 5 fuera de lugar, no.
pub fn mapMatchesContent(map: FileMap, lines: []const []const u8) bool {
    if (map.symbols.len == 0) return lines.len < 40;
    var bad: usize = 0;
    for (map.symbols) |s| {
        if (s.line == 0 or s.line > lines.len or std.mem.indexOf(u8, lines[s.line - 1], s.name) == null) bad += 1;
    }
    return bad * 5 <= map.symbols.len;
}

/// El mapa de `graph node <ruta>`: el del motor si describe el contenido
/// actual; si no lo conoce o quedó viejo, el nativo.
pub fn fileMapFor(alloc: Allocator, engine: []const u8, engine_text: []const u8, path: []const u8, lines: []const []const u8) !FileMap {
    const parsed: ?FileMap = if (std.mem.eql(u8, engine, "codegraph"))
        try parseCodegraphSymbols(alloc, engine_text)
    else if (std.mem.eql(u8, engine, "cbm"))
        try parseCbmSymbols(alloc, engine_text)
    else
        null;
    if (parsed) |m| {
        if (mapMatchesContent(m, lines)) return m;
    }
    return nativeSymbols(alloc, path, lines);
}

/// ¿Hay mapa nativo útil para este archivo? (código conocido o docs).
pub fn nativeMapSupported(path: []const u8) bool {
    const e = extOf(path);
    const known = [_][]const u8{
        ".zig",   ".rs",   ".go",   ".py", ".ts",    ".tsx", ".js",   ".jsx",  ".mjs", ".cjs", ".mts", ".cts", ".vue", ".svelte",
        ".kt",    ".kts",  ".java", ".cs", ".swift", ".rb",  ".c",    ".h",    ".cc",  ".cpp", ".hpp", ".m",   ".mm",  ".php",
        ".scala", ".dart", ".lua",  ".md", ".mdx",   ".yml", ".yaml", ".toml",
    };
    for (known) |k| if (std.mem.eql(u8, e, k)) return true;
    return false;
}

// ---------------------------------------------------------------------------
// 5. Formato de mapas.
// ---------------------------------------------------------------------------

fn digits(n: u32) usize {
    var d: usize = 1;
    var v = n;
    while (v >= 10) : (v /= 10) d += 1;
    return d;
}

fn entryLine(alloc: Allocator, out: *std.ArrayList(u8), s: Symbol, width: usize) !void {
    var num_buf: [24]u8 = undefined;
    const num = if (s.end > s.line)
        try std.fmt.bufPrint(&num_buf, "{d}-{d}", .{ s.line, s.end })
    else
        try std.fmt.bufPrint(&num_buf, "{d}", .{s.line});
    try out.appendNTimes(alloc, ' ', 2 + (width -| num.len));
    try out.appendSlice(alloc, num);
    try out.append(alloc, ' ');
    try out.appendSlice(alloc, s.kind);
    try out.append(alloc, ' ');
    try out.appendSlice(alloc, s.name);
    if (s.sig.len > 0) {
        // codegraph da `(params) -> T`; el nativo, la línea entera.
        if (s.sig[0] == '(' or s.sig[0] == '<') {
            try out.appendSlice(alloc, s.sig);
        } else if (std.mem.indexOf(u8, s.sig, s.name)) |at| {
            const tail = s.sig[at + s.name.len ..];
            if (tail.len > 0) try out.appendSlice(alloc, tail);
        }
    }
    try out.append(alloc, '\n');
}

fn widthFor(syms: []const Symbol) usize {
    var w: usize = 1;
    for (syms) |s| {
        const n = digits(s.line) + if (s.end > s.line) 1 + digits(s.end) else 0;
        w = @max(w, n);
    }
    return w;
}

/// Mapa que pide el modelo: `graph node <ruta>`.
pub fn formatFullMap(alloc: Allocator, path: []const u8, total_lines: u32, map: FileMap) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.print(alloc, "{s} — {d} lines, {d} symbols", .{ path, total_lines, map.symbols.len });
    if (map.used_by.len > 0) try out.print(alloc, ", {s}", .{map.used_by});
    if (map.source == .native) try out.appendSlice(alloc, " (no code graph for this file: definitions found by pattern)");
    try out.append(alloc, '\n');
    const shown = map.symbols[0..@min(map.symbols.len, full_map_max_entries)];
    const w = widthFor(shown);
    for (shown) |s| try entryLine(alloc, &out, s, w);
    if (map.symbols.len > shown.len) try out.print(alloc, "  … {d} more symbols after line {d}\n", .{ map.symbols.len - shown.len, shown[shown.len - 1].line });
    if (map.symbols.len == 0) try out.appendSlice(alloc, "  (no symbols found)\n");
    try out.print(alloc, "Read a part: sed -n 'A,Bp' {s} (A = a line above), or graph node <name> with path for one symbol and its callers.", .{path});
    return out.items;
}

/// Entradas del mapa cuyas líneas de inicio caen fuera de `shown` (líneas
/// que el modelo ya tiene). Para el adjunto y para la nota del corte.
pub fn outsideSymbols(alloc: Allocator, map: FileMap, shown: *const std.AutoHashMapUnmanaged(u32, void)) ![]const Symbol {
    var out: std.ArrayList(Symbol) = .empty;
    for (map.symbols) |s| {
        if (shown.contains(s.line)) continue;
        try out.append(alloc, s);
    }
    return out.items;
}

fn formatEntries(alloc: Allocator, out: *std.ArrayList(u8), syms: []const Symbol, max: usize, path: []const u8) !void {
    const shown = syms[0..@min(syms.len, max)];
    const w = widthFor(shown);
    for (shown) |s| try entryLine(alloc, out, s, w);
    if (syms.len > shown.len) try out.print(alloc, "  … {d} more; graph node '{s}' lists the whole map\n", .{ syms.len - shown.len, path });
}

// ---------------------------------------------------------------------------
// 6. El plan de una lectura.
// ---------------------------------------------------------------------------

pub const FileInfo = struct {
    /// Clave del ledger (ruta absoluta normalizada).
    key: []const u8,
    /// Como aparece en el comando (para las notas).
    shown_path: []const u8,
    lines: []const []const u8,
    /// Mapa disponible (si el arnés lo pidió).
    map: ?FileMap = null,
};

pub const PlanInput = struct {
    rc: ReadCommand,
    rec: Reconstructed,
    /// Una por pieza (null para texto).
    files: []const ?FileInfo,
    ledger: *const Ledger,
    valid: []const bool,
    budget_cp: usize = read_budget_cp,
    budget_bytes: usize = read_budget_bytes,
};

pub const Shown = struct { key: []const u8, line: u32, text: []const u8 };

pub const Plan = struct {
    /// null = la salida queda como estaba.
    text: ?[]const u8,
    /// Líneas que el modelo verá (para el ledger).
    shown: []const Shown,
    /// Mapas adjuntados (claves).
    maps: []const []const u8,
    deduped_lines: u32 = 0,
    cut_lines: u32 = 0,
    /// Para el registro de uso: "dedupe", "cut", "map".
    kinds: []const []const u8 = &.{},
};

fn codepoints(s: []const u8) usize {
    return std.unicode.utf8CountCodepoints(s) catch s.len;
}

/// ¿Para qué archivos pediría el plan un mapa? (El arnés lo consigue antes
/// de planear: codegraph, cbm o nativo.) Archivos largos que no se han
/// visto casi y cuyo mapa no está en el contexto, o cualquiera si la
/// salida no cabe (la nota del corte lleva el mapa de lo que quedó fuera).
pub fn wantsMap(info: FileInfo, rec_len: usize, ledger: *const Ledger, valid: []const bool) bool {
    if (!nativeMapSupported(info.key)) return false;
    if (rec_len > read_budget_cp) return true;
    if (info.lines.len < map_min_lines) return false;
    if (ledger.mapSeen(info.key, valid)) return false;
    return true;
}

const Run = struct { piece: u32, first_out: usize, last_out: usize, first_line: u32, last_line: u32 };

pub fn plan(alloc: Allocator, in: PlanInput) !Plan {
    const rec = in.rec;
    const n = rec.lines.len;
    // a) qué líneas de la salida ya están en el contexto
    const dup = try alloc.alloc(bool, n);
    @memset(dup, false);
    for (rec.lines, 0..) |ol, i| {
        if (ol.line == 0) continue;
        const info = in.files[ol.piece] orelse continue;
        if (in.ledger.seen(info.key, ol.line, info.lines[ol.line - 1], in.valid)) dup[i] = true;
    }
    // b) corridas de líneas consecutivas de la misma pieza, todas vistas
    var runs: std.ArrayList(Run) = .empty;
    var i: usize = 0;
    while (i < n) {
        if (!dup[i]) {
            i += 1;
            continue;
        }
        var j = i;
        while (j + 1 < n and dup[j + 1] and rec.lines[j + 1].piece == rec.lines[i].piece and rec.lines[j + 1].line == rec.lines[j].line + 1) j += 1;
        if (j - i + 1 >= min_dedupe_lines) {
            try runs.append(alloc, .{ .piece = rec.lines[i].piece, .first_out = i, .last_out = j, .first_line = rec.lines[i].line, .last_line = rec.lines[j].line });
        }
        i = j + 1;
    }
    // c) lo que se mostraría: líneas y marcas de las corridas omitidas
    const Item = struct { first_out: usize, run: ?usize, text: []const u8 };
    var items: std.ArrayList(Item) = .empty;
    var run_k: usize = 0;
    i = 0;
    while (i < n) {
        if (run_k < runs.items.len and runs.items[run_k].first_out == i) {
            const r = runs.items[run_k];
            const info = in.files[r.piece].?;
            const marker = try std.fmt.allocPrint(alloc, "[lines {d}-{d} of {s} unchanged since you read them above; not repeated]", .{ r.first_line, r.last_line, info.shown_path });
            try items.append(alloc, .{ .first_out = i, .run = run_k, .text = marker });
            i = r.last_out + 1;
            run_k += 1;
            continue;
        }
        const ol = rec.lines[i];
        try items.append(alloc, .{ .first_out = i, .run = null, .text = rec.text[ol.start..ol.end] });
        i += 1;
    }
    var full_cp: usize = 0;
    var full_b: usize = 0;
    for (items.items) |it| {
        full_cp += codepoints(it.text) + 1;
        full_b += it.text.len + 1;
    }
    // d) el presupuesto: solo se corta si no cabe, y entonces con reserva
    //    para la nota y el mapa de lo que quedó fuera.
    const must_cut = full_cp > in.budget_cp or full_b > in.budget_bytes;
    const limit_cp = if (must_cut) in.budget_cp -| cut_reserve else std.math.maxInt(usize);
    const limit_b = if (must_cut) in.budget_bytes -| cut_reserve else std.math.maxInt(usize);
    var out: std.ArrayList(u8) = .empty;
    var shown: std.ArrayList(Shown) = .empty;
    var deduped: u32 = 0;
    var cut_at: ?usize = null; // primera línea de salida que no cupo
    var used_cp: usize = 0;
    for (items.items) |it| {
        const cp = codepoints(it.text) + 1;
        if (used_cp + cp > limit_cp or out.items.len + it.text.len + 1 > limit_b) {
            cut_at = it.first_out;
            break;
        }
        used_cp += cp;
        try out.appendSlice(alloc, it.text);
        try out.append(alloc, '\n');
        if (it.run) |rk| {
            const r = runs.items[rk];
            deduped += r.last_line - r.first_line + 1;
        } else {
            const ol = rec.lines[it.first_out];
            if (ol.line > 0) {
                const info = in.files[ol.piece].?;
                try shown.append(alloc, .{ .key = info.key, .line = ol.line, .text = info.lines[ol.line - 1] });
            }
        }
    }
    var kinds: std.ArrayList([]const u8) = .empty;
    var maps: std.ArrayList([]const u8) = .empty;
    var cut_lines: u32 = 0;
    if (deduped > 0) try kinds.append(alloc, "dedupe");
    // Si nada cambia y no hace falta cortar ni mapa, se deja la salida.
    if (cut_at) |c| {
        // d) la nota del corte: por pieza, qué rango no se mostró y su mapa.
        try kinds.append(alloc, "cut");
        try out.appendSlice(alloc, "[Grepy: output cut here to stay under the 10,000-character limit. Not shown:");
        var k = c;
        var first_piece = true;
        while (k < n) {
            const ol = rec.lines[k];
            var e = k;
            while (e + 1 < n and rec.lines[e + 1].piece == ol.piece) e += 1;
            if (ol.line > 0) {
                const info = in.files[ol.piece].?;
                const first = ol.line;
                const last = rec.lines[e].line;
                cut_lines += @intCast(e - k + 1);
                try out.print(alloc, "{s} {s} lines {d}-{d}", .{ if (first_piece) "" else ";", info.shown_path, first, last });
                first_piece = false;
            }
            k = e + 1;
        }
        try out.appendSlice(alloc, ". Read the part you need with sed -n.]\n");
        // El mapa de lo que quedó fuera (del primer archivo cortado con mapa).
        k = c;
        while (k < n) : (k += 1) {
            const ol = rec.lines[k];
            if (ol.line == 0) continue;
            const info = in.files[ol.piece].?;
            const map = info.map orelse continue;
            var e = k;
            while (e + 1 < n and rec.lines[e + 1].piece == ol.piece) e += 1;
            const lo = ol.line;
            const hi = rec.lines[e].line;
            var inside: std.ArrayList(Symbol) = .empty;
            for (map.symbols) |s| {
                if (s.line >= lo and s.line <= hi) try inside.append(alloc, s);
            }
            if (inside.items.len > 0) {
                try out.print(alloc, "[Grepy map of the part not shown ({s} {d}-{d}):]\n", .{ info.shown_path, lo, hi });
                try formatEntries(alloc, &out, inside.items, map_max_entries, info.shown_path);
                try maps.append(alloc, info.key);
            }
            break;
        }
    }
    // e) el mapa de lo que falta leer de un archivo largo (una vez).
    if (cut_at == null) {
        var done: std.ArrayList([]const u8) = .empty;
        for (in.files) |maybe| {
            const info = maybe orelse continue;
            const map = info.map orelse continue;
            if (info.lines.len < map_min_lines) continue;
            if (in.ledger.mapSeen(info.key, in.valid)) continue;
            var already = false;
            for (done.items) |d| {
                if (std.mem.eql(u8, d, info.key)) already = true;
            }
            if (already) continue;
            // Líneas de este archivo que el modelo tendrá: ya vistas + esta lectura.
            var have: std.AutoHashMapUnmanaged(u32, void) = .empty;
            for (shown.items) |s| {
                if (std.mem.eql(u8, s.key, info.key)) try have.put(alloc, s.line, {});
            }
            for (info.lines, 0..) |l, li| {
                const ln: u32 = @intCast(li + 1);
                if (in.ledger.seen(info.key, ln, l, in.valid)) try have.put(alloc, ln, {});
            }
            if (have.count() * 1000 >= info.lines.len * map_max_seen_permille) continue;
            const outside = try outsideSymbols(alloc, map, &have);
            // Solo los símbolos que empiezan fuera de lo leído en ESTA
            // lectura y de lo ya visto.
            if (outside.len < map_min_symbols) continue;
            try out.print(alloc, "[Grepy map of {s} ({d} lines), the parts you have not read yet:]\n", .{ info.shown_path, info.lines.len });
            try formatEntries(alloc, &out, outside, map_max_entries, info.shown_path);
            try out.print(alloc, "[Read only the parts you need: sed -n 'A,Bp' {s} (A = a line above).]\n", .{info.shown_path});
            try maps.append(alloc, info.key);
            try done.append(alloc, info.key);
            if (maps.items.len >= 2) break;
        }
        if (maps.items.len > 0) try kinds.append(alloc, "map");
    }
    const changed = deduped > 0 or cut_at != null or maps.items.len > 0;
    return .{
        .text = if (changed) std.mem.trimEnd(u8, out.items, "\n") else null,
        .shown = shown.items,
        .maps = maps.items,
        .deduped_lines = deduped,
        .cut_lines = cut_lines,
        .kinds = kinds.items,
    };
}

// ---------------------------------------------------------------------------
// 7. Lo que muestran las salidas de Grepy (para el ledger).
// ---------------------------------------------------------------------------

pub const GrepyLine = struct { path: []const u8, line: u32, text: []const u8 };

fn looksLikeFile(p: []const u8) bool {
    if (p.len == 0 or p.len > 400) return false;
    const base = std.fs.path.basename(p);
    return std.mem.indexOfScalar(u8, base, '.') != null and std.mem.indexOfScalar(u8, p, ' ') == null;
}

/// Líneas `ruta:N:texto` (matches) y `ruta-N-texto` (contexto) de rg, y la
/// forma agrupada del corte de exact (`ruta` y debajo `N: texto`).
pub fn exactShownLines(alloc: Allocator, text: []const u8) ![]const GrepyLine {
    var out: std.ArrayList(GrepyLine) = .empty;
    var group: []const u8 = "";
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |l| {
        if (l.len == 0 or l[0] == '[') continue;
        // Forma agrupada: `N: texto` bajo la cabecera de su archivo.
        if (group.len > 0) {
            if (std.mem.indexOf(u8, l, ": ")) |c| {
                if (parseU32(l[0..c])) |ln| {
                    try out.append(alloc, .{ .path = group, .line = ln, .text = l[c + 2 ..] });
                    continue;
                }
            }
        }
        if (looksLikeFile(l) and std.mem.indexOfScalar(u8, l, ':') == null) {
            group = l;
            continue;
        }
        group = "";
        // `ruta:N:` (match)
        if (std.mem.indexOfScalar(u8, l, ':')) |c1| {
            if (c1 > 0 and looksLikeFile(l[0..c1])) {
                if (std.mem.indexOfScalarPos(u8, l, c1 + 1, ':')) |c2| {
                    if (parseU32(l[c1 + 1 .. c2])) |ln| {
                        try out.append(alloc, .{ .path = l[0..c1], .line = ln, .text = l[c2 + 1 ..] });
                        continue;
                    }
                }
            }
        }
        // `ruta-N-` (contexto): el primer `-N-` tras algo con forma de archivo.
        var k: usize = 0;
        while (std.mem.indexOfScalarPos(u8, l, k, '-')) |d1| {
            k = d1 + 1;
            if (d1 == 0 or !looksLikeFile(l[0..d1])) continue;
            const d2 = std.mem.indexOfScalarPos(u8, l, d1 + 1, '-') orelse break;
            if (parseU32(l[d1 + 1 .. d2])) |ln| {
                try out.append(alloc, .{ .path = l[0..d1], .line = ln, .text = l[d2 + 1 ..] });
                break;
            }
        }
    }
    return out.items;
}

/// `codegraph node`: `**Location:** ruta:N` y el bloque con `N\ttexto`.
pub fn nodeShownLines(alloc: Allocator, text: []const u8) ![]const GrepyLine {
    var out: std.ArrayList(GrepyLine) = .empty;
    var path: []const u8 = "";
    var in_code = false;
    var cbm_path: []const u8 = "";
    var cbm_ln: ?u32 = null;
    var cbm_outline = false;
    var in_cbm = false;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |raw| {
        const l = std.mem.trimEnd(u8, raw, "\r");
        if (in_cbm) {
            if (l.len == 0 or !std.mem.startsWith(u8, l, "  ")) {
                in_cbm = false;
            } else {
                const body0 = l[2..];
                const ln = cbm_ln.?;
                // Si el arnés numeró el snippet (`  40\t...`), quitar el prefijo
                // para guardar la línea exacta de archivo en el ledger.
                const body = if (std.mem.indexOfScalar(u8, body0, '\t')) |tab|
                    (if ((parseU32(body0[0..tab]) orelse 0) == ln) body0[tab + 1 ..] else body0)
                else
                    body0;
                try out.append(alloc, .{ .path = cbm_path, .line = ln, .text = body });
                cbm_ln = ln + 1;
                continue;
            }
        }
        if (std.mem.startsWith(u8, l, "file_path: ")) {
            cbm_path = std.mem.trim(u8, l["file_path: ".len..], " ");
            continue;
        }
        if (std.mem.startsWith(u8, l, "start_line: ")) {
            cbm_ln = parseU32(std.mem.trim(u8, l["start_line: ".len..], " "));
            continue;
        }
        if (std.mem.startsWith(u8, l, "source_mode: ")) {
            cbm_outline = std.mem.indexOf(u8, l, "outline") != null;
            continue;
        }
        if (std.mem.eql(u8, l, "source: |") and !cbm_outline and cbm_path.len > 0 and cbm_ln != null) {
            in_cbm = true;
            continue;
        }
        if (std.mem.startsWith(u8, l, "**Location:** ")) {
            const loc = l["**Location:** ".len..];
            const c = std.mem.lastIndexOfScalar(u8, loc, ':') orelse continue;
            path = loc[0..c];
            continue;
        }
        if (std.mem.startsWith(u8, l, "```")) {
            in_code = !in_code and path.len > 0;
            continue;
        }
        if (!in_code) continue;
        const tab = std.mem.indexOfScalar(u8, l, '\t') orelse continue;
        const ln = parseU32(std.mem.trim(u8, l[0..tab], " ")) orelse continue;
        try out.append(alloc, .{ .path = path, .line = ln, .text = l[tab + 1 ..] });
    }
    return out.items;
}

/// `graph node` devuelve un código que ya está en el contexto sin cambios
/// (el modelo lo leyó con sed): el bloque se cambia por una línea y la traza
/// de callers y callees queda. `base` resuelve las rutas de codegraph (la
/// raíz). null si no aplica (bloque corto, algo nuevo o cambiado).
pub fn dedupeNodeSource(alloc: Allocator, text: []const u8, base: []const u8, ledger: *const Ledger, valid: []const bool) !?[]const u8 {
    const lines = try nodeShownLines(alloc, text);
    if (lines.len < min_dedupe_lines) return null;
    for (lines) |l| {
        const key = try std.fs.path.resolve(alloc, &.{ base, l.path });
        if (!ledger.seen(key, l.line, l.text, valid)) return null;
    }
    // 1) Bloque markdown de codegraph (``` ... ```).
    if (std.mem.indexOf(u8, text, "\n```")) |open| {
        const body_start = (std.mem.indexOfScalarPos(u8, text, open + 1, '\n') orelse return null) + 1;
        const close = std.mem.indexOfPos(u8, text, body_start, "```") orelse return null;
        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(alloc, text[0 .. open + 1]);
        try out.print(alloc, "[source lines {d}-{d} of {s} unchanged since you read them above; not repeated]\n", .{ lines[0].line, lines[lines.len - 1].line, lines[0].path });
        const after_close = std.mem.indexOfScalarPos(u8, text, close, '\n') orelse text.len;
        if (after_close < text.len) try out.appendSlice(alloc, text[after_close + 1 ..]);
        return out.items;
    }
    // 2) Bloque YAML `source: |` de cbm get_code_snippet.
    const hdr = std.mem.indexOf(u8, text, "\nsource: |\n") orelse return null;
    const body_start = hdr + "\nsource: |\n".len;
    var pos = body_start;
    while (pos < text.len) {
        const nl = std.mem.indexOfScalarPos(u8, text, pos, '\n') orelse text.len;
        const l = std.mem.trimEnd(u8, text[pos..nl], "\r");
        if (l.len == 0 or !std.mem.startsWith(u8, l, "  ")) break;
        pos = if (nl < text.len) nl + 1 else text.len;
    }
    if (pos == body_start) return null;
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(alloc, text[0..body_start]);
    try out.print(alloc, "  [source lines {d}-{d} of {s} unchanged since you read them above; not repeated]\n", .{ lines[0].line, lines[lines.len - 1].line, lines[0].path });
    if (pos < text.len) try out.appendSlice(alloc, text[pos..]);
    return out.items;
}

// ---------------------------------------------------------------------------
// 8. Pistas de exact (hallazgos 2 y 5).
// ---------------------------------------------------------------------------

const def_keywords = [_][]const u8{ "fn", "func", "fun", "def", "function", "class", "struct", "interface", "trait", "enum", "protocol", "impl" };

/// exact buscando una DEFINICIÓN conocida (`fn foo`, `(fn|def) foo`,
/// `fn (foo|bar)`, `class Foo`): el primer nombre, para la pista de
/// `graph node`. null si no tiene esa forma.
pub fn definitionSearchName(query: []const u8) ?[]const u8 {
    var q = std.mem.trim(u8, query, " ^");
    // Prefijos de regex comunes: `\s*`, `(pub )?`, `(pub\s+)?`, `export `.
    var guard: usize = 0;
    while (guard < 8) : (guard += 1) {
        const before = q.len;
        for ([_][]const u8{ "\\s*", "\\s+", "(pub )?", "(pub\\s+)?", "pub ", "export ", "async ", "static ", "public ", "private ", "(export )?", "(async )?", "\\b" }) |pfx| {
            if (std.mem.startsWith(u8, q, pfx)) q = q[pfx.len..];
        }
        if (q.len == before) break;
    }
    // Palabra clave sola o alternancia de palabras clave: `fn`, `(fn|def)`.
    var kw_ok = false;
    if (q.len > 0 and q[0] == '(') {
        const close = std.mem.indexOfScalar(u8, q, ')') orelse return null;
        var it = std.mem.splitScalar(u8, q[1..close], '|');
        kw_ok = true;
        while (it.next()) |w| {
            if (!inWords(&def_keywords, w)) kw_ok = false;
        }
        if (kw_ok) q = q[close + 1 ..];
    } else {
        const w = identAt(q);
        if (inWords(&def_keywords, w)) {
            kw_ok = true;
            q = q[w.len..];
        }
    }
    if (!kw_ok) return null;
    // Separador: espacio, `\s+`, `\s*`.
    for ([_][]const u8{ "\\s+", "\\s*", " +", " " }) |sep| {
        if (std.mem.startsWith(u8, q, sep)) {
            q = q[sep.len..];
            break;
        }
    } else return null;
    // Nombre: `foo` o `(foo|bar)`.
    if (q.len > 0 and q[0] == '(') q = q[1..];
    const name = identAt(q);
    if (name.len < 2 or inWords(&def_keywords, name)) return null;
    return name;
}

fn plainWord(w: []const u8) bool {
    const t = std.mem.trim(u8, w, " ");
    if (t.len < 3) return false;
    for (t) |c| {
        if (!(std.ascii.isLower(c) or c == ' ' or c >= 0x80)) return false;
    }
    return true;
}

/// exact adivinando palabras (`retry|backoff|reintento`): tres o más
/// alternativas y la mayoría palabras sueltas en minúscula, no
/// identificadores. Es donde concept busca por significado.
pub fn guessingWords(query: []const u8) bool {
    var q = std.mem.trim(u8, query, " ");
    if (q.len > 1 and q[0] == '(' and q[q.len - 1] == ')') q = q[1 .. q.len - 1];
    if (std.mem.indexOfAny(u8, q, "()[]\\") != null) return false;
    var total: usize = 0;
    var plain: usize = 0;
    var it = std.mem.splitScalar(u8, q, '|');
    while (it.next()) |w| {
        total += 1;
        if (plainWord(w)) plain += 1;
    }
    return total >= 3 and plain * 3 >= total * 2;
}

fn lowerWord(w: []const u8) bool {
    if (w.len == 0) return false;
    for (w) |c| {
        if (!(std.ascii.isLower(c) or c >= 0x80)) return false;
    }
    return true;
}

/// Una frase en prosa sin forma de código (para el 0 resultados): dos o
/// más palabras en minúscula, sin signos de regex ni de código.
pub fn plainPhrase(query: []const u8) bool {
    const q = std.mem.trim(u8, query, " ");
    if (q.len < 6 or std.mem.indexOfAny(u8, q, "|()[]\\.*+?{}^$_:/<>=\"'") != null) return false;
    var words: usize = 0;
    var it = std.mem.tokenizeScalar(u8, q, ' ');
    while (it.next()) |w| {
        words += 1;
        if (!lowerWord(w)) return false;
    }
    return words >= 2;
}

pub const hint_definition_fmt = "[Grepy: to read a definition you know by name, graph node '{s}' returns its code plus its callers and callees in one call.]";
pub const hint_concept = "[Grepy: guessing the code's words? concept finds code by meaning: describe the behaviour in English, in the code's terms.]";

// ---------------------------------------------------------------------------
// 9. `graph node` con una ruta: ¿es una ruta de archivo?
// ---------------------------------------------------------------------------

/// Un query de `graph node` que nombra un archivo (`src/app/x.rs`,
/// `main.zig`) y no un símbolo (`Foo::bar`, `Foo.bar`, `run`).
pub fn looksLikeFilePath(q0: []const u8) bool {
    const q = std.mem.trim(u8, q0, " ");
    if (q.len == 0 or q.len > 400) return false;
    if (std.mem.indexOfAny(u8, q, " \t()[]{}|*?<>,;'\"`$") != null) return false;
    if (std.mem.indexOf(u8, q, "::") != null) return false;
    if (q[0] == '-') return false;
    const base = std.fs.path.basename(q);
    if (isExtensionlessFile(base)) return true;
    const ext = extOf(base);
    if (ext.len == 0) return false;
    if (!nativeMapSupported(base) and !codeExtension(ext)) return false;
    return true;
}

fn isExtensionlessFile(base: []const u8) bool {
    if (std.mem.startsWith(u8, base, ".env")) return true;
    const known = [_][]const u8{
        "Makefile",      "GNUmakefile",   "Dockerfile", "Containerfile", "Rakefile",
        "Gemfile",       "Procfile",      "Justfile",   "Jenkinsfile",   "Vagrantfile",
        "Tiltfile",      "Brewfile",      "Podfile",    "Fastfile",      "Caddyfile",
        "CODEOWNERS",    "LICENSE",       "CHANGELOG",  ".gitignore",    ".dockerignore",
        ".editorconfig", ".sembleignore",
    };
    for (known) |k| if (std.mem.eql(u8, base, k)) return true;
    return false;
}

fn codeExtension(ext: []const u8) bool {
    const more = [_][]const u8{
        ".json",  ".sql",     ".sh",    ".css", ".scss", ".html",   ".xml",    ".gradle",
        ".proto", ".graphql", ".ex",    ".exs", ".erl",  ".hs",     ".ml",     ".clj",
        ".r",     ".jl",      ".nim",   ".v",   ".sol",  ".txt",    ".conf",   ".cfg",
        ".ini",   ".env",     ".cmake", ".nix", ".tf",   ".tfvars", ".prisma", ".astro",
    };
    for (more) |m| if (std.mem.eql(u8, ext, m)) return true;
    return false;
}
