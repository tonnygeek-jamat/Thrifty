//! Lexer de shell (subconjunto de bash) para clasificar un comando sin
//! ejecutarlo: palabras ya sin comillas ni escapes, los operadores entre
//! comandos simples y las redirecciones de cada uno.
//!
//! Lo que no se puede analizar con seguridad devuelve null y quien clasifica
//! lo trata como "no sé": sustitución de comandos (`$(…)`, backticks),
//! sustitución de procesos (`<(…)`, `>(…)`), subshells y grupos (`( )`,
//! `{ }`), heredocs (`<<`), `$'…'`, `;;` y comillas sin cerrar.
const std = @import("std");

/// Operador entre dos comandos simples.
pub const Op = enum {
    /// `|`
    pipe,
    /// `|&` (stdout y stderr al siguiente)
    pipe_all,
    /// `&&`
    and_if,
    /// `||`
    or_if,
    /// `;` o salto de línea
    seq,
    /// `&` (en segundo plano)
    background,
};

pub const Redirect = struct {
    /// `<`, `<<<`, `<>`, `<&`, `>`, `>>`, `>&`, `>|`, `&>` o `&>>`.
    op: []const u8,
    /// Descriptor explícito (`2>`), si lo hay.
    fd: ?u32 = null,
    target: []const u8,
};

pub const Word = struct {
    /// Texto sin comillas ni escapes (las expansiones `$VAR` quedan tal cual).
    text: []const u8,
    /// Llevaba comillas o escapes.
    quoted: bool = false,
};

pub const Simple = struct {
    words: []const Word,
    redirects: []const Redirect,
};

pub const Command = struct {
    simples: []const Simple,
    /// `ops[i]` une `simples[i]` con `simples[i + 1]`.
    ops: []const Op,
};

/// null si el comando usa algo que este lexer no analiza (ver arriba) o no
/// es sintaxis válida (`a | | b`, `&& b`).
pub fn parse(alloc: std.mem.Allocator, cmd: []const u8) error{OutOfMemory}!?Command {
    var lexer = Lexer{ .alloc = alloc, .src = cmd };
    return lexer.run();
}

const Unsupported = error{Unsupported};
const LexError = error{ Unsupported, OutOfMemory };

const Lexer = struct {
    alloc: std.mem.Allocator,
    src: []const u8,
    i: usize = 0,
    simples: std.ArrayList(Simple) = .empty,
    ops: std.ArrayList(Op) = .empty,
    words: std.ArrayList(Word) = .empty,
    redirects: std.ArrayList(Redirect) = .empty,

    fn run(self: *Lexer) error{OutOfMemory}!?Command {
        self.lex() catch |err| switch (err) {
            error.Unsupported => return null,
            error.OutOfMemory => return error.OutOfMemory,
        };
        return .{ .simples = self.simples.items, .ops = self.ops.items };
    }

    fn peek(self: *const Lexer, offset: usize) u8 {
        const at = self.i + offset;
        return if (at < self.src.len) self.src[at] else 0;
    }

    fn lex(self: *Lexer) LexError!void {
        while (self.i < self.src.len) {
            const c = self.src[self.i];
            switch (c) {
                ' ', '\t' => self.i += 1,
                '\n' => {
                    self.i += 1;
                    try self.operator(.seq);
                },
                '#' => {
                    // Al inicio de una palabra: comentario hasta el salto.
                    while (self.i < self.src.len and self.src[self.i] != '\n') self.i += 1;
                },
                '|' => {
                    if (self.peek(1) == '|') {
                        self.i += 2;
                        try self.operator(.or_if);
                    } else if (self.peek(1) == '&') {
                        self.i += 2;
                        try self.operator(.pipe_all);
                    } else {
                        self.i += 1;
                        try self.operator(.pipe);
                    }
                },
                '&' => {
                    if (self.peek(1) == '&') {
                        self.i += 2;
                        try self.operator(.and_if);
                    } else if (self.peek(1) == '>') {
                        const append = self.peek(2) == '>';
                        self.i += if (append) 3 else 2;
                        try self.redirect(if (append) "&>>" else "&>", null);
                    } else {
                        self.i += 1;
                        try self.operator(.background);
                    }
                },
                ';' => {
                    if (self.peek(1) == ';') return error.Unsupported;
                    self.i += 1;
                    try self.operator(.seq);
                },
                '(', ')', '`' => return error.Unsupported,
                '<', '>' => try self.redirectAt(null),
                else => {
                    const word = try self.readWord();
                    // `2>` / `1>&2`: dígitos pegados a la redirección son su fd.
                    if (!word.quoted and word.text.len > 0 and allDigits(word.text) and
                        (self.peek(0) == '<' or self.peek(0) == '>'))
                    {
                        const fd = std.fmt.parseInt(u32, word.text, 10) catch return error.Unsupported;
                        try self.redirectAt(fd);
                        continue;
                    }
                    if (!word.quoted and (std.mem.eql(u8, word.text, "{") or std.mem.eql(u8, word.text, "}"))) {
                        return error.Unsupported;
                    }
                    try self.words.append(self.alloc, word);
                },
            }
        }
        try self.finish();
    }

    /// Cierra el comando simple en curso con `op`. Separadores repetidos
    /// (líneas en blanco, `;` al final) no crean comandos vacíos; un pipe o
    /// `&&` sin comando a la izquierda es un error de sintaxis.
    fn operator(self: *Lexer, op: Op) LexError!void {
        const empty = self.words.items.len == 0 and self.redirects.items.len == 0;
        if (empty) {
            if (op == .seq) return;
            return error.Unsupported;
        }
        try self.pushSimple();
        try self.ops.append(self.alloc, op);
    }

    fn pushSimple(self: *Lexer) LexError!void {
        try self.simples.append(self.alloc, .{
            .words = try self.words.toOwnedSlice(self.alloc),
            .redirects = try self.redirects.toOwnedSlice(self.alloc),
        });
    }

    fn finish(self: *Lexer) LexError!void {
        const empty = self.words.items.len == 0 and self.redirects.items.len == 0;
        if (!empty) {
            try self.pushSimple();
            return;
        }
        // `cmd ;` o `cmd\n` al final: el separador sobra. `cmd |` no.
        if (self.ops.items.len == 0) return;
        if (self.ops.items[self.ops.items.len - 1] != .seq) return error.Unsupported;
        _ = self.ops.pop();
    }

    /// Redirección que empieza en `<` o `>` (con el fd ya leído, si hubo).
    fn redirectAt(self: *Lexer, fd: ?u32) LexError!void {
        const c = self.src[self.i];
        const n1 = self.peek(1);
        if (c == '<') {
            if (n1 == '<') {
                if (self.peek(2) != '<') return error.Unsupported; // heredoc
                self.i += 3;
                return self.redirect("<<<", fd);
            }
            if (n1 == '(') return error.Unsupported;
            if (n1 == '>') {
                self.i += 2;
                return self.redirect("<>", fd);
            }
            if (n1 == '&') {
                self.i += 2;
                return self.redirect("<&", fd);
            }
            self.i += 1;
            return self.redirect("<", fd);
        }
        if (n1 == '(') return error.Unsupported;
        if (n1 == '>') {
            self.i += 2;
            return self.redirect(">>", fd);
        }
        if (n1 == '&') {
            self.i += 2;
            return self.redirect(">&", fd);
        }
        if (n1 == '|') {
            self.i += 2;
            return self.redirect(">|", fd);
        }
        self.i += 1;
        return self.redirect(">", fd);
    }

    fn redirect(self: *Lexer, op: []const u8, fd: ?u32) LexError!void {
        while (self.i < self.src.len and (self.src[self.i] == ' ' or self.src[self.i] == '\t')) self.i += 1;
        if (self.i >= self.src.len or isMeta(self.src[self.i])) return error.Unsupported;
        const target = try self.readWord();
        if (target.text.len == 0) return error.Unsupported;
        try self.redirects.append(self.alloc, .{ .op = op, .fd = fd, .target = target.text });
    }

    fn readWord(self: *Lexer) LexError!Word {
        var buf: std.ArrayList(u8) = .empty;
        var quoted = false;
        while (self.i < self.src.len) {
            const c = self.src[self.i];
            if (isMeta(c)) break;
            switch (c) {
                '\\' => {
                    if (self.i + 1 >= self.src.len) {
                        try buf.append(self.alloc, '\\');
                        self.i += 1;
                        continue;
                    }
                    const next = self.src[self.i + 1];
                    self.i += 2;
                    // Continuación de línea: desaparece.
                    if (next == '\n') continue;
                    try buf.append(self.alloc, next);
                    quoted = true;
                },
                '\'' => {
                    const close = std.mem.indexOfScalarPos(u8, self.src, self.i + 1, '\'') orelse return error.Unsupported;
                    try buf.appendSlice(self.alloc, self.src[self.i + 1 .. close]);
                    self.i = close + 1;
                    quoted = true;
                },
                '"' => {
                    self.i += 1;
                    var closed = false;
                    while (self.i < self.src.len) {
                        const d = self.src[self.i];
                        if (d == '"') {
                            self.i += 1;
                            closed = true;
                            break;
                        }
                        if (d == '`') return error.Unsupported;
                        if (d == '$' and (self.peek(1) == '(' or self.peek(1) == '{')) {
                            if (self.peek(1) == '(') return error.Unsupported;
                            try self.copyBraced(&buf);
                            continue;
                        }
                        if (d == '\\' and self.i + 1 < self.src.len) {
                            const e = self.src[self.i + 1];
                            if (e == '$' or e == '`' or e == '"' or e == '\\') {
                                try buf.append(self.alloc, e);
                                self.i += 2;
                                continue;
                            }
                            if (e == '\n') {
                                self.i += 2;
                                continue;
                            }
                        }
                        try buf.append(self.alloc, d);
                        self.i += 1;
                    }
                    if (!closed) return error.Unsupported;
                    quoted = true;
                },
                '$' => {
                    const next = self.peek(1);
                    if (next == '(' or next == '\'') return error.Unsupported;
                    if (next == '{') {
                        try self.copyBraced(&buf);
                        continue;
                    }
                    try buf.append(self.alloc, '$');
                    self.i += 1;
                },
                '`' => return error.Unsupported,
                else => {
                    try buf.append(self.alloc, c);
                    self.i += 1;
                },
            }
        }
        return .{ .text = try buf.toOwnedSlice(self.alloc), .quoted = quoted };
    }

    /// `${…}` tal cual (sin anidar sustituciones de comandos ni asignaciones `${VAR=...}`).
    fn copyBraced(self: *Lexer, buf: *std.ArrayList(u8)) LexError!void {
        const close = std.mem.indexOfScalarPos(u8, self.src, self.i + 2, '}') orelse return error.Unsupported;
        const inner = self.src[self.i .. close + 1];
        if (std.mem.indexOfAny(u8, inner, "`=") != null or std.mem.indexOf(u8, inner, "$(") != null) return error.Unsupported;
        try buf.appendSlice(self.alloc, inner);
        self.i = close + 1;
    }
};

fn isMeta(c: u8) bool {
    return switch (c) {
        ' ', '\t', '\n', '|', '&', ';', '<', '>', '(', ')' => true,
        else => false,
    };
}

fn allDigits(text: []const u8) bool {
    for (text) |c| if (c < '0' or c > '9') return false;
    return true;
}

// ---------------------------------------------------------------------------

fn expectWords(cmd: []const u8, expected: []const []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const parsed = (try parse(arena.allocator(), cmd)) orelse return error.TestUnexpectedNull;
    try std.testing.expectEqual(@as(usize, 1), parsed.simples.len);
    const words = parsed.simples[0].words;
    try std.testing.expectEqual(expected.len, words.len);
    for (expected, words) |want, got| try std.testing.expectEqualStrings(want, got.text);
}

fn expectUnsupported(cmd: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expect((try parse(arena.allocator(), cmd)) == null);
}

test "las comillas y los escapes se resuelven: los operadores entre comillas son texto" {
    try expectWords("grep -E 'a|b' f.txt", &.{ "grep", "-E", "a|b", "f.txt" });
    try expectWords("echo \"a > b; c\"", &.{ "echo", "a > b; c" });
    try expectWords("find . -name x '-delete'", &.{ "find", ".", "-name", "x", "-delete" });
    try expectWords("find . -del\\ete", &.{ "find", ".", "-delete" });
    try expectWords("echo \"$HOME\" ${USER}", &.{ "echo", "$HOME", "${USER}" });
    try expectWords("cat a\\\nb", &.{ "cat", "ab" });
}

test "operadores, redirecciones y separadores sobrantes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const parsed = (try parse(a, "cd src && grep -n x a.zig 2>/dev/null | head -5;\n")).?;
    try std.testing.expectEqual(@as(usize, 3), parsed.simples.len);
    try std.testing.expectEqualSlices(Op, &.{ .and_if, .pipe }, parsed.ops);
    try std.testing.expectEqual(@as(usize, 1), parsed.simples[1].redirects.len);
    const r = parsed.simples[1].redirects[0];
    try std.testing.expectEqualStrings(">", r.op);
    try std.testing.expectEqual(@as(?u32, 2), r.fd);
    try std.testing.expectEqualStrings("/dev/null", r.target);

    const dup = (try parse(a, "cat x 2>&1")).?;
    try std.testing.expectEqualStrings(">&", dup.simples[0].redirects[0].op);
    try std.testing.expectEqualStrings("1", dup.simples[0].redirects[0].target);
}

test "lo que no se analiza con seguridad devuelve null" {
    try expectUnsupported("echo $(rm x)");
    try expectUnsupported("echo `rm x`");
    try expectUnsupported("echo \"$(rm x)\"");
    try expectUnsupported("diff <(ls) <(ls a)");
    try expectUnsupported("cat >(tee x)");
    try expectUnsupported("(cat a)");
    try expectUnsupported("{ cat a; }");
    try expectUnsupported("cat <<EOF\nx\nEOF");
    try expectUnsupported("echo 'sin cerrar");
    try expectUnsupported("echo $'\\x41'");
    try expectUnsupported("cat a | | wc");
    try expectUnsupported("&& cat a");
    try expectUnsupported("cat a |");
    try expectUnsupported("cat >");
}
