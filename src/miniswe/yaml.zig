//! Parser YAML del subconjunto exacto que usan los configs builtin:
//! mapas anidados por indentación, block scalars, listas por guiones
//! (incluidas listas de mapas), flow lists/maps, escalares tipados YAML 1.1.
const std = @import("std");
const Value = std.json.Value;

const Line = struct {
    indent: usize,
    content: []const u8,
    blank: bool,
};

pub const YamlError = error{ YamlParse, OutOfMemory };

const Parser = struct {
    alloc: std.mem.Allocator,
    lines: []const Line,
    i: usize = 0,
    pending: ?Line = null,

    fn peek(self: *Parser) ?Line {
        if (self.pending) |p| return p;
        while (self.i < self.lines.len) {
            const l = self.lines[self.i];
            if (l.blank or stripComment(l.content).len == 0) {
                self.i += 1;
                continue;
            }
            return l;
        }
        return null;
    }

    fn next(self: *Parser) ?Line {
        if (self.pending) |p| {
            self.pending = null;
            return p;
        }
        while (self.i < self.lines.len) {
            const l = self.lines[self.i];
            self.i += 1;
            if (l.blank or stripComment(l.content).len == 0) continue;
            return l;
        }
        return null;
    }

    /// Nodo bajo min_indent: mapa o secuencia.
    fn parseBlock(self: *Parser, min_indent: usize) YamlError!Value {
        const first = self.peek() orelse return .{ .null = {} };
        if (first.indent < min_indent) return .{ .null = {} };
        if (isDash(first.content)) return self.parseSequence(first.indent);
        return self.parseMapping(first.indent);
    }

    /// Une las lineas de continuacion de un escalar/flow multilinea
    /// (estilo yaml.dump: comillas dobles con backslash final, simples con
    /// folding a espacio, colecciones flow abiertas).
    fn joinContinuation(self: *Parser, first: []const u8) YamlError![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(self.alloc, std.mem.trim(u8, first, " \t"));
        while (!scalarComplete(out.items)) {
            const l = self.peek() orelse return error.YamlParse;
            _ = self.next().?;
            const cont = std.mem.trim(u8, l.content, " \t");
            const is_dq = out.items.len > 0 and out.items[0] == '"';
            if (is_dq and out.items[out.items.len - 1] == '\\') {
                // backslash final: la continuacion pega directo (sin espacio)
                _ = out.pop();
            } else {
                try out.append(self.alloc, ' ');
            }
            try out.appendSlice(self.alloc, cont);
        }
        return out.items;
    }

    fn parseMapping(self: *Parser, indent: usize) YamlError!Value {
        var map: std.json.ObjectMap = .empty;
        while (true) {
            const l = self.peek() orelse break;
            if (l.indent < indent) break;
            if (l.indent > indent) return error.YamlParse;
            if (isDash(l.content)) break;
            const consumed = self.next().?;
            const kv = splitKey(stripComment(consumed.content)) orelse return error.YamlParse;
            if (kv.value.len > 0) {
                const merged = try self.joinContinuation(kv.value);
                try map.put(self.alloc, kv.key, try self.parseInlineValue(merged, consumed.indent));
            } else {
                try map.put(self.alloc, kv.key, try self.parseNested(consumed.indent));
            }
        }
        return .{ .object = map };
    }

    /// Valor tras "key:" vacío: bloque anidado, secuencia al mismo indent, o null.
    fn parseNested(self: *Parser, key_indent: usize) YamlError!Value {
        const l = self.peek() orelse return .{ .null = {} };
        if (l.indent > key_indent) return self.parseBlock(key_indent + 1);
        if (l.indent == key_indent and isDash(l.content)) return self.parseSequence(key_indent);
        return .{ .null = {} };
    }

    fn parseSequence(self: *Parser, indent: usize) YamlError!Value {
        var arr = std.json.Array.init(self.alloc);
        while (true) {
            const l = self.peek() orelse break;
            if (l.indent != indent or !isDash(l.content)) {
                if (l.indent >= indent) return error.YamlParse;
                break;
            }
            _ = self.next().?;
            const rest = std.mem.trimStart(u8, l.content[1..], " \t");
            if (rest.len == 0) {
                // "- a secas": el ítem es el bloque que sigue (más indentado).
                const nxt = self.peek() orelse {
                    try arr.append(.{ .null = {} });
                    break;
                };
                if (nxt.indent > indent) {
                    try arr.append(try self.parseBlock(indent + 1));
                } else {
                    try arr.append(.{ .null = {} });
                }
            } else {
                // Ítem en la misma línea: escalar o mapa que continúa abajo.
                const offset = l.content.len - rest.len;
                self.pending = .{ .indent = indent + offset, .content = rest, .blank = false };
                if (findMapColon(rest) != null) {
                    try arr.append(try self.parseMapping(indent + offset));
                } else {
                    _ = self.next().?;
                    self.pending = null;
                    try arr.append(try parseFlowScalar(self.alloc, stripComment(rest)));
                }
            }
        }
        return .{ .array = arr };
    }

    /// Valor en la misma línea que la clave: block scalar header, flow o escalar.
    fn parseInlineValue(self: *Parser, raw: []const u8, key_indent: usize) YamlError!Value {
        const v = std.mem.trim(u8, raw, " \t");
        if (v.len > 0 and (v[0] == '|' or v[0] == '>')) {
            return self.parseBlockScalar(v, key_indent);
        }
        return parseFlowScalar(self.alloc, v);
    }

    fn parseBlockScalar(self: *Parser, header: []const u8, key_indent: usize) YamlError!Value {
        const is_folded = (header.len > 0 and header[0] == '>');
        var keep = false; // '|+', '>+'
        var strip = false; // '|-', '>-'
        var seen_chomp = false;
        var explicit_offset: ?usize = null;
        for (header[1..]) |c| {
            switch (c) {
                '-' => {
                    if (seen_chomp) return error.YamlParse;
                    strip = true;
                    seen_chomp = true;
                },
                '+' => {
                    if (seen_chomp) return error.YamlParse;
                    keep = true;
                    seen_chomp = true;
                },
                '1'...'9' => {
                    if (explicit_offset != null) return error.YamlParse;
                    explicit_offset = c - '0';
                },
                else => return error.YamlParse,
            }
        }
        var block_indent: ?usize = if (explicit_offset) |off| key_indent + off else null;
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(self.alloc);
        var prev_was_line = false;
        while (self.i < self.lines.len) {
            const l = self.lines[self.i];
            if (l.blank) {
                self.i += 1;
                try buf.appendSlice(self.alloc, "\n");
                prev_was_line = false;
                continue;
            }
            if (l.indent <= key_indent) break;
            if (block_indent) |bi| {
                if (l.indent < bi) break;
            } else {
                block_indent = l.indent;
            }
            const extra = l.indent - block_indent.?;
            if (is_folded and prev_was_line and extra == 0) {
                try buf.append(self.alloc, ' ');
            }
            var n: usize = 0;
            while (n < extra) : (n += 1) try buf.append(self.alloc, ' ');
            try buf.appendSlice(self.alloc, l.content);
            if (!is_folded) {
                try buf.append(self.alloc, '\n');
            }
            prev_was_line = true;
            self.i += 1;
        }
        if (is_folded and prev_was_line) {
            try buf.append(self.alloc, '\n');
        }
        var text: []const u8 = buf.items;
        if (!keep) {
            text = std.mem.trimEnd(u8, text, "\n");
            if (!strip) {
                const with_nl = try self.alloc.alloc(u8, text.len + 1);
                @memcpy(with_nl[0..text.len], text);
                with_nl[text.len] = '\n';
                text = with_nl;
            }
        }
        return .{ .string = try self.alloc.dupe(u8, text) };
    }
};

fn isDash(content: []const u8) bool {
    return content.len > 0 and content[0] == '-' and (content.len == 1 or content[1] == ' ' or content[1] == '\t');
}

const KeyVal = struct { key: []const u8, value: []const u8 };

/// Divide "key: value" respetando comillas. null si no hay llave.
fn splitKey(s: []const u8) ?KeyVal {
    const i = findMapColon(s) orelse return null;
    const key = std.mem.trim(u8, s[0..i], " \t");
    const value = s[i + 1 ..];
    if (key.len == 0) return null;
    if (key.len >= 2 and (key[0] == '\'' or key[0] == '"') and key[key.len - 1] == key[0]) {
        return .{ .key = key[1 .. key.len - 1], .value = value };
    }
    return .{ .key = key, .value = value };
}

/// Posición del ':' que separa llave de valor (seguido de espacio o fin de línea).
fn findMapColon(s: []const u8) ?usize {
    var in_sq = false;
    var in_dq = false;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        const c = s[i];
        if (in_sq) {
            if (c == '\'') in_sq = false;
        } else if (in_dq) {
            if (c == '\\') {
                i += 1;
            } else if (c == '"') in_dq = false;
        } else switch (c) {
            '\'' => in_sq = true,
            '"' => in_dq = true,
            ':' => {
                if (i + 1 == s.len or s[i + 1] == ' ' or s[i + 1] == '\t') return i;
            },
            else => {},
        }
    }
    return null;
}

/// Quita un comentario (solo con # precedido de espacio/tab o al inicio), respetando comillas.
/// Un escalar entre comillas esta cerrado en este texto?
fn quotedComplete(v: []const u8) bool {
    if (v.len < 1) return true;
    const q = v[0];
    if (q != '"' and q != '\'') return true;
    var i: usize = 1;
    while (i < v.len) {
        if (q == '"') {
            if (v[i] == '\\') {
                i += 2;
                continue;
            }
            if (v[i] == '"') return true;
        } else {
            if (v[i] == '\'') {
                if (i + 1 < v.len and v[i + 1] == '\'') {
                    i += 2;
                    continue;
                }
                return true;
            }
        }
        i += 1;
    }
    return false;
}

/// Una coleccion flow ([ o {) queda balanceada y sin comillas abiertas?
fn flowBalanced(v: []const u8) bool {
    var depth: i32 = 0;
    var in_sq = false;
    var in_dq = false;
    var i: usize = 0;
    while (i < v.len) : (i += 1) {
        const c = v[i];
        if (in_sq) {
            if (c == '\'') in_sq = false;
            continue;
        }
        if (in_dq) {
            if (c == '\\') i += 1 else if (c == '"') in_dq = false;
            continue;
        }
        switch (c) {
            '\'' => in_sq = true,
            '"' => in_dq = true,
            '[', '{' => depth += 1,
            ']', '}' => depth -= 1,
            else => {},
        }
    }
    return depth <= 0 and !in_sq and !in_dq;
}

/// Escalar o coleccion completa en una sola linea?
fn scalarComplete(v: []const u8) bool {
    if (v.len == 0) return true;
    if (v[0] == '"' or v[0] == '\'') return quotedComplete(v);
    if (v[0] == '[' or v[0] == '{') return flowBalanced(v);
    return true;
}
fn stripComment(s: []const u8) []const u8 {
    var in_sq = false;
    var in_dq = false;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        const c = s[i];
        if (in_sq) {
            if (c == '\'') in_sq = false;
        } else if (in_dq) {
            if (c == '\\') {
                i += 1;
            } else if (c == '"') in_dq = false;
        } else switch (c) {
            '\'' => in_sq = true,
            '"' => in_dq = true,
            '#' => {
                if (i == 0 or s[i - 1] == ' ' or s[i - 1] == '\t') {
                    return std.mem.trimEnd(u8, s[0..i], " \t");
                }
            },
            else => {},
        }
    }
    return std.mem.trimEnd(u8, s, " \t");
}

/// Posición del primer ':' de primer nivel (permite estilo JSON sin espacio).
fn findFlowColon(s: []const u8) ?usize {
    var in_sq = false;
    var in_dq = false;
    var depth: usize = 0;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        const c = s[i];
        if (in_sq) {
            if (c == '\'') in_sq = false;
        } else if (in_dq) {
            if (c == '\\') i += 1 else if (c == '"') in_dq = false;
        } else switch (c) {
            '\'' => in_sq = true,
            '"' => in_dq = true,
            '[', '{' => depth += 1,
            ']', '}' => {
                if (depth == 0) return null;
                depth -= 1;
            },
            ':' => {
                if (depth == 0) return i;
            },
            else => {},
        }
    }
    return null;
}

/// Valor suelto (escalar o flow), para specs key=value.
pub fn parseValue(alloc: std.mem.Allocator, v: []const u8) YamlError!Value {
    const s = std.mem.trim(u8, v, " \t");
    return parseFlowScalar(alloc, s);
}

// ---------- flow / escalares ----------

fn parseFlowScalar(alloc: std.mem.Allocator, v: []const u8) YamlError!Value {
    if (v.len > 0 and v[0] == '[') return parseFlow(alloc, v);
    if (v.len > 0 and v[0] == '{') return parseFlow(alloc, v);
    return typedScalar(alloc, v);
}

fn typedScalar(alloc: std.mem.Allocator, v: []const u8) YamlError!Value {
    const s = std.mem.trim(u8, v, " \t");
    if (s.len == 0) return .{ .null = {} };
    if (s.len >= 2 and s[0] == '\'' and s[s.len - 1] == '\'') {
        const inner = s[1 .. s.len - 1];
        if (std.mem.indexOf(u8, inner, "''") != null) {
            var res: std.ArrayList(u8) = .empty;
            errdefer res.deinit(alloc);
            var i: usize = 0;
            while (i < inner.len) {
                if (inner[i] == '\'' and i + 1 < inner.len and inner[i + 1] == '\'') {
                    try res.append(alloc, '\'');
                    i += 2;
                } else {
                    try res.append(alloc, inner[i]);
                    i += 1;
                }
            }
            return .{ .string = try res.toOwnedSlice(alloc) };
        }
        return .{ .string = try alloc.dupe(u8, inner) };
    }
    if (s.len >= 2 and s[0] == '"' and s[s.len - 1] == '"') {
        return .{ .string = try unescapeDoubleQuoted(alloc, s[1 .. s.len - 1]) };
    }
    if (std.mem.eql(u8, s, "~")) return .{ .null = {} };
    if (eqIgnoreCase(s, "null")) return .{ .null = {} };
    if (eqIgnoreCase(s, "true") or eqIgnoreCase(s, "yes") or eqIgnoreCase(s, "on")) return .{ .bool = true };
    if (eqIgnoreCase(s, "false") or eqIgnoreCase(s, "no") or eqIgnoreCase(s, "off")) return .{ .bool = false };
    if (looksInt(s)) {
        if (std.fmt.parseInt(i64, s, 10)) |n| {
            return .{ .integer = n };
        } else |_| {}
    }
    if (looksNumeric(s)) {
        const dup = try alloc.dupe(u8, s);
        var num = dup;
        if (num.len > 0 and num[num.len - 1] == '.') {
            const fixed = try alloc.alloc(u8, num.len + 1);
            @memcpy(fixed[0..num.len], num);
            fixed[num.len] = '0';
            num = fixed;
        }
        if (std.fmt.parseFloat(f64, num)) |f| {
            return .{ .float = f };
        } else |_| {}
    }
    return .{ .string = try alloc.dupe(u8, s) };
}

fn eqIgnoreCase(s: []const u8, lit: []const u8) bool {
    if (s.len != lit.len) return false;
    for (s, lit) |c, d| {
        if (std.ascii.toLower(c) != d) return false;
    }
    return true;
}

fn looksInt(s: []const u8) bool {
    var i: usize = 0;
    if (s[0] == '+' or s[0] == '-') i = 1;
    if (i >= s.len) return false;
    while (i < s.len) : (i += 1) {
        if (!std.ascii.isDigit(s[i])) return false;
    }
    return true;
}

fn looksNumeric(s: []const u8) bool {
    var i: usize = 0;
    if (s[0] == '+' or s[0] == '-') i = 1;
    var saw_digit = false;
    while (i < s.len) : (i += 1) {
        const c = s[i];
        if (std.ascii.isDigit(c)) {
            saw_digit = true;
        } else if (c != '.' and c != 'e' and c != 'E' and c != '+' and c != '-') {
            return false;
        }
    }
    return saw_digit;
}

/// Parsea flow: [a, b] o {k: v}. Recursivo.
fn parseFlow(alloc: std.mem.Allocator, src: []const u8) YamlError!Value {
    const s = std.mem.trim(u8, src, " \t");
    if (s.len < 2) return error.YamlParse;
    const open = s[0];
    const close: u8 = if (open == '[') ']' else '}';
    if (s[s.len - 1] != close) return error.YamlParse;
    const inner = s[1 .. s.len - 1];
    if (open == '[') {
        var arr = std.json.Array.init(alloc);
        if (std.mem.trim(u8, inner, " \t").len == 0) return .{ .array = arr };
        var it = SplitFlow{ .s = inner };
        while (it.next()) |part| {
            const trimmed = std.mem.trim(u8, part, " \t");
            if (trimmed.len == 0) continue;
            try arr.append(try parseFlowScalar(alloc, trimmed));
        }
        return .{ .array = arr };
    }
    var map: std.json.ObjectMap = .empty;
    var it = SplitFlow{ .s = inner };
    while (it.next()) |part| {
        const p = std.mem.trim(u8, part, " \t");
        if (p.len == 0) continue;
        const colon = findFlowColon(p) orelse return error.YamlParse;
        var key = std.mem.trim(u8, p[0..colon], " \t");
        if (key.len >= 2 and (key[0] == '\'' or key[0] == '"') and key[key.len - 1] == key[0]) {
            key = key[1 .. key.len - 1];
        }
        try map.put(alloc, key, try parseFlowScalar(alloc, p[colon + 1 ..]));
    }
    return .{ .object = map };
}

/// Divide por comas de primer nivel (respetando comillas, [] y {}).
const SplitFlow = struct {
    s: []const u8,
    i: usize = 0,

    fn next(self: *SplitFlow) ?[]const u8 {
        if (self.i > self.s.len) return null;
        const start = self.i;
        var depth: usize = 0;
        var in_sq = false;
        var in_dq = false;
        var i = start;
        while (i < self.s.len) : (i += 1) {
            const c = self.s[i];
            if (in_sq) {
                if (c == '\'') in_sq = false;
            } else if (in_dq) {
                if (c == '\\') i += 1 else if (c == '"') in_dq = false;
            } else switch (c) {
                '\'' => in_sq = true,
                '"' => in_dq = true,
                '[', '{' => depth += 1,
                ']', '}' => {
                    if (depth == 0) break;
                    depth -= 1;
                },
                ',' => {
                    if (depth == 0) {
                        const part = self.s[start..i];
                        self.i = i + 1;
                        return part;
                    }
                },
                else => {},
            }
        }
        if (start >= self.s.len) return null;
        const part = self.s[start..];
        self.i = self.s.len + 1;
        return part;
    }
};

pub fn parse(alloc: std.mem.Allocator, src: []const u8) YamlError!Value {
    var lines: std.ArrayList(Line) = .empty;
    defer lines.deinit(alloc);
    var it = std.mem.splitScalar(u8, src, '\n');
    while (it.next()) |raw| {
        var cut = raw.len;
        if (cut > 0 and raw[cut - 1] == '\r') cut -= 1;
        const no_cr = raw[0..cut];
        if (no_cr.len > 0 and no_cr[0] == '\t') return error.YamlParse;
        const trimmed_left = std.mem.trimStart(u8, no_cr, " ");
        if (trimmed_left.len > 0 and trimmed_left[0] == '\t') return error.YamlParse;
        const indent = no_cr.len - trimmed_left.len;
        const content = std.mem.trimEnd(u8, trimmed_left, " \t");
        const is_doc_boundary = (std.mem.eql(u8, content, "---") or std.mem.eql(u8, content, "..."));
        try lines.append(alloc, .{
            .indent = indent,
            .content = content,
            .blank = content.len == 0 or is_doc_boundary,
        });
    }
    var p = Parser{ .alloc = alloc, .lines = lines.items };
    return p.parseBlock(0);
}

/// Escapes de scalares doble-citados YAML/JSON: \\ \" \\n \\t \\r \\0 \\b \\f \\/ \\xHH \\uXXXX.
fn unescapeDoubleQuoted(alloc: std.mem.Allocator, s: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) {
        const c = s[i];
        if (c != '\\' or i + 1 >= s.len) {
            try out.append(alloc, c);
            i += 1;
            continue;
        }
        const e = s[i + 1];
        i += 2;
        switch (e) {
            'n' => try out.append(alloc, '\n'),
            't' => try out.append(alloc, '\t'),
            'r' => try out.append(alloc, '\r'),
            '0' => try out.append(alloc, 0),
            'b' => try out.append(alloc, 8),
            'f' => try out.append(alloc, 12),
            'a' => try out.append(alloc, 7),
            'e' => try out.append(alloc, 0x1b),
            '\\', '"', '\'', '/', ' ' => try out.append(alloc, e),
            'x', 'u', 'U' => {
                const hexlen: usize = switch (e) {
                    'x' => 2,
                    'u' => 4,
                    else => 8,
                };
                if (i + hexlen > s.len) return error.YamlParse;
                var cp: u32 = 0;
                var k: usize = 0;
                while (k < hexlen) : (k += 1) {
                    const d = std.fmt.charToDigit(s[i + k], 16) catch return error.YamlParse;
                    cp = cp * 16 + d;
                }
                i += hexlen;
                if (cp > 0x10FFFF) return error.YamlParse;
                var buf: [4]u8 = undefined;
                const n = std.unicode.utf8Encode(@intCast(cp), &buf) catch return error.YamlParse;
                try out.appendSlice(alloc, buf[0..n]);
            },
            else => return error.YamlParse,
        }
    }
    return out.items;
}
