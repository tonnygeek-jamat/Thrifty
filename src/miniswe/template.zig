//! Motor de plantillas Jinja2 (StrictUndefined) con el subconjunto exacto que
//! usan default.yaml, mini.yaml y los templates internos del código.
//!
//! Sobre strings, `length`, los índices y los slices cuentan code points como
//! el `str` de Python (no bytes): `output.output[:5000]` nunca parte un
//! carácter y `| length < 10000` elige la misma rama que Jinja. Con UTF-8
//! inválido, cada subparte inválida cuenta como un carácter, igual que tras
//! `decode(errors="replace")`.
const std = @import("std");
const Value = std.json.Value;
const utf8safe = @import("utf8safe.zig");

pub const TemplateError = error{ UndefinedVariable, TemplateSyntaxError, OutOfMemory };

pub const Problem = struct {
    line: usize,
    near: []const u8,
    reason: []const u8,
};

// ---------- AST de expresiones ----------

const BinOp = enum { add, sub, mul, div, concat, eq, ne, lt, le, gt, ge, land, lor, in };

const Expr = union(enum) {
    lit: Value,
    path: []const []const u8,
    bin: struct { op: BinOp, l: *Expr, r: *Expr },
    not: *Expr,
    neg: *Expr,
    slice: struct { e: *Expr, lo: ?*Expr, hi: ?*Expr },
    index: struct { e: *Expr, i: *Expr },
    filter: struct { e: *Expr, name: []const u8, args: []const *Expr },
    list: []const *Expr,
    isdef: *Expr,
    notdef: *Expr,
};

// ---------- Tokens ----------

const TokKind = enum {
    ident,
    num_int,
    num_float,
    str,
    kw_and,
    kw_or,
    kw_not,
    kw_in,
    kw_is,
    kw_defined,
    kw_true,
    kw_false,
    kw_none,
    lparen,
    rparen,
    lsq,
    rsq,
    comma,
    colon,
    dot,
    pipe,
    tilde,
    plus,
    minus,
    star,
    slash,
    eq,
    ne,
    lt,
    le,
    gt,
    ge,
    end,
};

const Tok = struct {
    kind: TokKind,
    text: []const u8 = "",
    ival: i64 = 0,
    fval: f64 = 0,
};

fn tokenize(alloc: std.mem.Allocator, src: []const u8) TemplateError![]Tok {
    var toks: std.ArrayList(Tok) = .empty;
    var i: usize = 0;
    while (i < src.len) {
        const c = src[i];
        if (c == ' ' or c == '\t' or c == '\n' or c == '\r') {
            i += 1;
            continue;
        }
        if (std.ascii.isAlphabetic(c) or c == '_') {
            const start = i;
            while (i < src.len and (std.ascii.isAlphanumeric(src[i]) or src[i] == '_')) i += 1;
            const w = src[start..i];
            const kind: TokKind = if (std.mem.eql(u8, w, "and")) .kw_and else if (std.mem.eql(u8, w, "or"))
                .kw_or
            else if (std.mem.eql(u8, w, "not"))
                .kw_not
            else if (std.mem.eql(u8, w, "in"))
                .kw_in
            else if (std.mem.eql(u8, w, "is"))
                .kw_is
            else if (std.mem.eql(u8, w, "defined"))
                .kw_defined
            else if (std.mem.eql(u8, w, "true"))
                .kw_true
            else if (std.mem.eql(u8, w, "false"))
                .kw_false
            else if (std.mem.eql(u8, w, "none"))
                .kw_none
            else
                .ident;
            try toks.append(alloc, .{ .kind = kind, .text = w });
            continue;
        }
        if (std.ascii.isDigit(c)) {
            const start = i;
            while (i < src.len and std.ascii.isDigit(src[i])) i += 1;
            var is_float = false;
            if (i + 1 < src.len and src[i] == '.' and std.ascii.isDigit(src[i + 1])) {
                is_float = true;
                i += 1;
                while (i < src.len and std.ascii.isDigit(src[i])) i += 1;
            }
            const w = src[start..i];
            if (is_float) {
                try toks.append(alloc, .{
                    .kind = .num_float,
                    .text = w,
                    .fval = std.fmt.parseFloat(f64, w) catch return error.TemplateSyntaxError,
                });
            } else {
                try toks.append(alloc, .{
                    .kind = .num_int,
                    .text = w,
                    .ival = std.fmt.parseInt(i64, w, 10) catch return error.TemplateSyntaxError,
                });
            }
            continue;
        }
        if (c == '"' or c == '\'') {
            const quote = c;
            i += 1;
            var buf: std.ArrayList(u8) = .empty;
            while (i < src.len and src[i] != quote) {
                if (src[i] == '\\' and i + 1 < src.len) {
                    i += 1;
                    const esc: u8 = switch (src[i]) {
                        'n' => '\n',
                        't' => '\t',
                        'r' => '\r',
                        else => src[i],
                    };
                    try buf.append(alloc, esc);
                } else {
                    try buf.append(alloc, src[i]);
                }
                i += 1;
            }
            if (i >= src.len) return error.TemplateSyntaxError;
            i += 1;
            try toks.append(alloc, .{ .kind = .str, .text = buf.items });
            continue;
        }
        if (i + 1 < src.len) {
            const two = src[i .. i + 2];
            const kind2: ?TokKind = if (std.mem.eql(u8, two, "==")) .eq else if (std.mem.eql(u8, two, "!=")) .ne else if (std.mem.eql(u8, two, "<=")) .le else if (std.mem.eql(u8, two, ">=")) .ge else null;
            if (kind2) |k| {
                try toks.append(alloc, .{ .kind = k });
                i += 2;
                continue;
            }
        }
        const kind1: TokKind = switch (c) {
            '(' => .lparen,
            ')' => .rparen,
            '[' => .lsq,
            ']' => .rsq,
            ',' => .comma,
            ':' => .colon,
            '.' => .dot,
            '|' => .pipe,
            '~' => .tilde,
            '+' => .plus,
            '-' => .minus,
            '*' => .star,
            '/' => .slash,
            '<' => .lt,
            '>' => .gt,
            else => return error.TemplateSyntaxError,
        };
        try toks.append(alloc, .{ .kind = kind1 });
        i += 1;
    }
    try toks.append(alloc, .{ .kind = .end });
    return toks.items;
}

// ---------- Parser de expresiones ----------

const ExprParser = struct {
    alloc: std.mem.Allocator,
    toks: []const Tok,
    pos: usize = 0,

    fn peek(self: *ExprParser) Tok {
        return self.toks[self.pos];
    }

    fn advance(self: *ExprParser) Tok {
        const t = self.toks[self.pos];
        if (t.kind != .end) self.pos += 1;
        return t;
    }

    fn expect(self: *ExprParser, k: TokKind) TemplateError!void {
        if (self.peek().kind != k) return error.TemplateSyntaxError;
        _ = self.advance();
    }

    fn mk(self: *ExprParser, e: Expr) TemplateError!*Expr {
        const p = try self.alloc.create(Expr);
        p.* = e;
        return p;
    }

    fn parseExpr(self: *ExprParser) TemplateError!*Expr {
        return self.parseOr();
    }

    fn parseOr(self: *ExprParser) TemplateError!*Expr {
        var l = try self.parseAnd();
        while (self.peek().kind == .kw_or) {
            _ = self.advance();
            const r = try self.parseAnd();
            l = try self.mk(.{ .bin = .{ .op = .lor, .l = l, .r = r } });
        }
        return l;
    }

    fn parseAnd(self: *ExprParser) TemplateError!*Expr {
        var l = try self.parseNot();
        while (self.peek().kind == .kw_and) {
            _ = self.advance();
            const r = try self.parseNot();
            l = try self.mk(.{ .bin = .{ .op = .land, .l = l, .r = r } });
        }
        return l;
    }

    fn parseNot(self: *ExprParser) TemplateError!*Expr {
        if (self.peek().kind == .kw_not) {
            _ = self.advance();
            const e = try self.parseNot();
            return self.mk(.{ .not = e });
        }
        return self.parseComparison();
    }

    fn parseComparison(self: *ExprParser) TemplateError!*Expr {
        const l = try self.parseConcat();
        const t = self.peek();
        switch (t.kind) {
            .eq, .ne, .lt, .le, .gt, .ge => {
                _ = self.advance();
                const r = try self.parseConcat();
                const op: BinOp = switch (t.kind) {
                    .eq => .eq,
                    .ne => .ne,
                    .lt => .lt,
                    .le => .le,
                    .gt => .gt,
                    .ge => .ge,
                    else => unreachable,
                };
                return self.mk(.{ .bin = .{ .op = op, .l = l, .r = r } });
            },
            .kw_in => {
                _ = self.advance();
                const r = try self.parseConcat();
                return self.mk(.{ .bin = .{ .op = .in, .l = l, .r = r } });
            },
            .kw_is => {
                _ = self.advance();
                var negate = false;
                if (self.peek().kind == .kw_not) {
                    _ = self.advance();
                    negate = true;
                }
                if (self.peek().kind != .kw_defined) return error.TemplateSyntaxError;
                _ = self.advance();
                return if (negate) self.mk(.{ .notdef = l }) else self.mk(.{ .isdef = l });
            },
            else => return l,
        }
    }

    fn parseConcat(self: *ExprParser) TemplateError!*Expr {
        var l = try self.parseArith();
        while (self.peek().kind == .tilde) {
            _ = self.advance();
            const r = try self.parseArith();
            l = try self.mk(.{ .bin = .{ .op = .concat, .l = l, .r = r } });
        }
        return l;
    }

    fn parseArith(self: *ExprParser) TemplateError!*Expr {
        var l = try self.parseTerm();
        while (true) {
            const t = self.peek();
            if (t.kind == .plus or t.kind == .minus) {
                _ = self.advance();
                const r = try self.parseTerm();
                const op: BinOp = if (t.kind == .plus) .add else .sub;
                l = try self.mk(.{ .bin = .{ .op = op, .l = l, .r = r } });
            } else break;
        }
        return l;
    }

    fn parseTerm(self: *ExprParser) TemplateError!*Expr {
        var l = try self.parseUnary();
        while (true) {
            const t = self.peek();
            if (t.kind == .star or t.kind == .slash) {
                _ = self.advance();
                const r = try self.parseUnary();
                const op: BinOp = if (t.kind == .star) .mul else .div;
                l = try self.mk(.{ .bin = .{ .op = op, .l = l, .r = r } });
            } else break;
        }
        return l;
    }

    fn parseUnary(self: *ExprParser) TemplateError!*Expr {
        if (self.peek().kind == .minus) {
            _ = self.advance();
            const e = try self.parseUnary();
            return self.mk(.{ .neg = e });
        }
        return self.parsePostfix();
    }

    fn parsePostfix(self: *ExprParser) TemplateError!*Expr {
        var e = try self.parsePrimary();
        while (true) {
            const t = self.peek();
            switch (t.kind) {
                .dot => {
                    _ = self.advance();
                    const id = self.advance();
                    if (id.kind != .ident) return error.TemplateSyntaxError;
                    switch (e.*) {
                        .path => |segs| {
                            var list = try self.alloc.alloc([]const u8, segs.len + 1);
                            @memcpy(list[0..segs.len], segs);
                            list[segs.len] = id.text;
                            e = try self.mk(.{ .path = list });
                        },
                        else => return error.TemplateSyntaxError,
                    }
                },
                .lsq => {
                    _ = self.advance();
                    var lo: ?*Expr = null;
                    var hi: ?*Expr = null;
                    var is_slice = false;
                    if (self.peek().kind != .colon) {
                        lo = try self.parseExpr();
                    } else {
                        is_slice = true;
                    }
                    if (self.peek().kind == .colon) {
                        is_slice = true;
                        _ = self.advance();
                        if (self.peek().kind != .rsq) hi = try self.parseExpr();
                    }
                    try self.expect(.rsq);
                    if (is_slice) {
                        e = try self.mk(.{ .slice = .{ .e = e, .lo = lo, .hi = hi } });
                    } else {
                        e = try self.mk(.{ .index = .{ .e = e, .i = lo.? } });
                    }
                },
                .pipe => {
                    _ = self.advance();
                    const name = self.advance();
                    if (name.kind != .ident) return error.TemplateSyntaxError;
                    var args: std.ArrayList(*Expr) = .empty;
                    if (self.peek().kind == .lparen) {
                        _ = self.advance();
                        if (self.peek().kind != .rparen) {
                            while (true) {
                                try args.append(self.alloc, try self.parseExpr());
                                if (self.peek().kind == .comma) {
                                    _ = self.advance();
                                    continue;
                                }
                                break;
                            }
                        }
                        try self.expect(.rparen);
                    }
                    e = try self.mk(.{ .filter = .{ .e = e, .name = name.text, .args = args.items } });
                },
                else => return e,
            }
        }
    }

    fn parsePrimary(self: *ExprParser) TemplateError!*Expr {
        const t = self.advance();
        switch (t.kind) {
            .num_int => return self.mk(.{ .lit = .{ .integer = t.ival } }),
            .num_float => return self.mk(.{ .lit = .{ .float = t.fval } }),
            .str => return self.mk(.{ .lit = .{ .string = t.text } }),
            .kw_true => return self.mk(.{ .lit = .{ .bool = true } }),
            .kw_false => return self.mk(.{ .lit = .{ .bool = false } }),
            .kw_none => return self.mk(.{ .lit = .{ .null = {} } }),
            .lparen => {
                const e = try self.parseExpr();
                try self.expect(.rparen);
                return e;
            },
            .lsq => {
                var items: std.ArrayList(*Expr) = .empty;
                if (self.peek().kind != .rsq) {
                    while (true) {
                        try items.append(self.alloc, try self.parseExpr());
                        if (self.peek().kind == .comma) {
                            _ = self.advance();
                            continue;
                        }
                        break;
                    }
                }
                try self.expect(.rsq);
                return self.mk(.{ .list = items.items });
            },
            .ident => {
                const segs = try self.alloc.alloc([]const u8, 1);
                segs[0] = t.text;
                return self.mk(.{ .path = segs });
            },
            else => return error.TemplateSyntaxError,
        }
    }
};

fn filterArity(name: []const u8) ?struct { min: usize, max: usize } {
    if (std.mem.eql(u8, name, "length")) return .{ .min = 0, .max = 0 };
    if (std.mem.eql(u8, name, "tojson")) return .{ .min = 0, .max = 0 };
    if (std.mem.eql(u8, name, "int")) return .{ .min = 0, .max = 1 };
    if (std.mem.eql(u8, name, "lower")) return .{ .min = 0, .max = 0 };
    if (std.mem.eql(u8, name, "upper")) return .{ .min = 0, .max = 0 };
    if (std.mem.eql(u8, name, "trim")) return .{ .min = 0, .max = 1 };
    if (std.mem.eql(u8, name, "default")) return .{ .min = 0, .max = 2 };
    if (std.mem.eql(u8, name, "replace")) return .{ .min = 2, .max = 3 };
    return null;
}

fn validateExpr(alloc: std.mem.Allocator, e: *Expr, reason: *?[]const u8) TemplateError!void {
    switch (e.*) {
        .lit => {},
        .path => {},
        .bin => |b| {
            try validateExpr(alloc, b.l, reason);
            try validateExpr(alloc, b.r, reason);
        },
        .not, .neg, .isdef, .notdef => |x| try validateExpr(alloc, x, reason),
        .slice => |s| {
            try validateExpr(alloc, s.e, reason);
            if (s.lo) |x| try validateExpr(alloc, x, reason);
            if (s.hi) |x| try validateExpr(alloc, x, reason);
        },
        .index => |ix| {
            try validateExpr(alloc, ix.e, reason);
            try validateExpr(alloc, ix.i, reason);
        },
        .filter => |f| {
            try validateExpr(alloc, f.e, reason);
            for (f.args) |arg| try validateExpr(alloc, arg, reason);
            const arity = filterArity(f.name) orelse {
                reason.* = std.fmt.allocPrint(alloc, "unknown filter '{s}'", .{f.name}) catch return error.OutOfMemory;
                return error.TemplateSyntaxError;
            };
            if (f.args.len < arity.min or f.args.len > arity.max) {
                reason.* = "invalid filter arguments";
                return error.TemplateSyntaxError;
            }
        },
        .list => |items| for (items) |item| try validateExpr(alloc, item, reason),
    }
}

// ---------- Evaluación ----------

const Scope = struct {
    alloc: std.mem.Allocator,
    globals: Value,
    locals: *std.json.ObjectMap,

    fn lookup(self: *Scope, name: []const u8) ?Value {
        if (self.locals.get(name)) |v| return v;
        if (self.globals == .object) return self.globals.object.get(name);
        return null;
    }
};

pub fn truthy(v: Value) bool {
    return switch (v) {
        .null => false,
        .bool => |b| b,
        .integer => |i| i != 0,
        .float => |f| f != 0.0,
        .string => |s| s.len != 0,
        .array => |a| a.items.len != 0,
        .object => |o| o.count() != 0,
        .number_string => true,
    };
}

pub fn deepEq(a: Value, b: Value) bool {
    switch (a) {
        .null => return b == .null,
        .bool => |x| return b == .bool and b.bool == x,
        .integer => |x| return switch (b) {
            .integer => |y| x == y,
            .float => |y| @as(f64, @floatFromInt(x)) == y,
            else => false,
        },
        .float => |x| return switch (b) {
            .float => |y| x == y,
            .integer => |y| x == @as(f64, @floatFromInt(y)),
            else => false,
        },
        .number_string => |s| return b == .number_string and std.mem.eql(u8, s, b.number_string),
        .string => |x| return b == .string and std.mem.eql(u8, x, b.string),
        .array => |x| {
            if (b != .array) return false;
            if (x.items.len != b.array.items.len) return false;
            for (x.items, b.array.items) |ai, bi| {
                if (!deepEq(ai, bi)) return false;
            }
            return true;
        },
        .object => |x| {
            if (b != .object) return false;
            if (x.count() != b.object.count()) return false;
            var it = x.iterator();
            while (it.next()) |e| {
                const bv = b.object.get(e.key_ptr.*) orelse return false;
                if (!deepEq(e.value_ptr.*, bv)) return false;
            }
            return true;
        },
    }
}

fn toF64(v: Value) ?f64 {
    return switch (v) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        else => null,
    };
}

fn evalIn(scope: *Scope, e: *Expr) TemplateError!Value {
    switch (e.*) {
        .lit => |v| return v,
        .path => |segs| {
            var v: Value = scope.lookup(segs[0]) orelse return error.UndefinedVariable;
            for (segs[1..]) |seg| {
                if (v != .object) return error.TemplateSyntaxError;
                v = v.object.get(seg) orelse return error.UndefinedVariable;
            }
            return v;
        },
        .bin => |b| {
            if (b.op == .land) {
                const l = try evalIn(scope, b.l);
                if (!truthy(l)) return l;
                return evalIn(scope, b.r);
            }
            if (b.op == .lor) {
                const l = try evalIn(scope, b.l);
                if (truthy(l)) return l;
                return evalIn(scope, b.r);
            }
            const l = try evalIn(scope, b.l);
            const r = try evalIn(scope, b.r);
            switch (b.op) {
                .eq => return .{ .bool = deepEq(l, r) },
                .ne => return .{ .bool = !deepEq(l, r) },
                .lt, .le, .gt, .ge => {
                    if (toF64(l)) |lf| {
                        if (toF64(r)) |rf| {
                            return .{ .bool = switch (b.op) {
                                .lt => lf < rf,
                                .le => lf <= rf,
                                .gt => lf > rf,
                                .ge => lf >= rf,
                                else => unreachable,
                            } };
                        }
                    } else if (l == .string and r == .string) {
                        const ord = std.mem.order(u8, l.string, r.string);
                        return .{ .bool = switch (b.op) {
                            .lt => ord == .lt,
                            .le => ord != .gt,
                            .gt => ord == .gt,
                            .ge => ord != .lt,
                            else => unreachable,
                        } };
                    }
                    return error.TemplateSyntaxError;
                },
                .in => {
                    if (r == .array) {
                        for (r.array.items) |item| {
                            if (deepEq(item, l)) return .{ .bool = true };
                        }
                        return .{ .bool = false };
                    }
                    if (r == .string and l == .string) {
                        return .{ .bool = std.mem.indexOf(u8, r.string, l.string) != null };
                    }
                    return error.TemplateSyntaxError;
                },
                .add => {
                    if (l == .integer and r == .integer) {
                        return if (std.math.add(i64, l.integer, r.integer)) |res|
                            .{ .integer = res }
                        else |_|
                            .{ .float = @as(f64, @floatFromInt(l.integer)) + @as(f64, @floatFromInt(r.integer)) };
                    }
                    if (l == .string and r == .string) {
                        const joined = try std.mem.concat(scope.alloc, u8, &[_][]const u8{ l.string, r.string });
                        return .{ .string = joined };
                    }
                    if (toF64(l)) |lf| {
                        if (toF64(r)) |rf| return .{ .float = lf + rf };
                    }
                    return error.TemplateSyntaxError;
                },
                .sub => {
                    if (l == .integer and r == .integer) {
                        return if (std.math.sub(i64, l.integer, r.integer)) |res|
                            .{ .integer = res }
                        else |_|
                            .{ .float = @as(f64, @floatFromInt(l.integer)) - @as(f64, @floatFromInt(r.integer)) };
                    }
                    if (toF64(l)) |lf| {
                        if (toF64(r)) |rf| return .{ .float = lf - rf };
                    }
                    return error.TemplateSyntaxError;
                },
                .mul => {
                    if (l == .integer and r == .integer) {
                        return if (std.math.mul(i64, l.integer, r.integer)) |res|
                            .{ .integer = res }
                        else |_|
                            .{ .float = @as(f64, @floatFromInt(l.integer)) * @as(f64, @floatFromInt(r.integer)) };
                    }
                    if (toF64(l)) |lf| {
                        if (toF64(r)) |rf| return .{ .float = lf * rf };
                    }
                    return error.TemplateSyntaxError;
                },
                .div => {
                    if (toF64(l)) |lf| {
                        if (toF64(r)) |rf| {
                            if (rf == 0) return error.TemplateSyntaxError;
                            return .{ .float = lf / rf };
                        }
                    }
                    return error.TemplateSyntaxError;
                },
                .concat => {
                    const ls = try fmtValue(scope.alloc, l);
                    const rs = try fmtValue(scope.alloc, r);
                    return .{ .string = try std.mem.concat(scope.alloc, u8, &[_][]const u8{ ls, rs }) };
                },
                .land, .lor => unreachable,
            }
        },
        .not => |x| return .{ .bool = !truthy(try evalIn(scope, x)) },
        .neg => |x| {
            const v = try evalIn(scope, x);
            if (v == .integer) {
                if (v.integer == std.math.minInt(i64)) {
                    return .{ .float = -@as(f64, @floatFromInt(v.integer)) };
                }
                return .{ .integer = -v.integer };
            }
            if (toF64(v)) |f| return .{ .float = -f };
            return error.TemplateSyntaxError;
        },
        .slice => |s| {
            const v = try evalIn(scope, s.e);
            const len: i64 = switch (v) {
                // str de Python: largo en code points, no en bytes.
                .string => |x| @intCast(utf8safe.countCodepoints(x)),
                .array => |x| @intCast(x.items.len),
                else => return error.TemplateSyntaxError,
            };
            var lo: i64 = 0;
            var hi: i64 = len;
            if (s.lo) |lex| {
                const lv = try evalIn(scope, lex);
                const x = toF64(lv) orelse return error.TemplateSyntaxError;
                lo = floatToI64(x) orelse return error.TemplateSyntaxError;
                if (lo < 0) lo = len + lo;
            }
            if (s.hi) |hex| {
                const hv = try evalIn(scope, hex);
                const x = toF64(hv) orelse return error.TemplateSyntaxError;
                hi = floatToI64(x) orelse return error.TemplateSyntaxError;
                if (hi < 0) hi = len + hi;
            }
            if (lo < 0) lo = 0;
            if (hi > len) hi = len;
            if (lo > hi) lo = hi;
            if (lo < 0) lo = 0;
            const ulo: usize = @intCast(lo);
            const uhi: usize = @intCast(hi);
            return switch (v) {
                .string => |x| blk: {
                    // Índices de code point → bytes: el corte nunca cae a
                    // mitad de un carácter.
                    const blo = utf8safe.byteOffsetOfCodepoint(x, ulo);
                    const bhi = blo + utf8safe.byteOffsetOfCodepoint(x[blo..], uhi - ulo);
                    break :blk .{ .string = x[blo..bhi] };
                },
                .array => |arr| blk: {
                    var out = std.json.Array.init(scope.alloc);
                    try out.appendSlice(arr.items[ulo..uhi]);
                    break :blk .{ .array = out };
                },
                else => error.TemplateSyntaxError,
            };
        },
        .index => |ix| {
            const v = try evalIn(scope, ix.e);
            const iv = try evalIn(scope, ix.i);
            const idx_f = toF64(iv) orelse return error.TemplateSyntaxError;
            var idx: i64 = floatToI64(idx_f) orelse return error.TemplateSyntaxError;
            const len: i64 = switch (v) {
                .string => |x| @intCast(utf8safe.countCodepoints(x)),
                .array => |x| @intCast(x.items.len),
                else => return error.TemplateSyntaxError,
            };
            if (idx < 0) idx = len + idx;
            if (idx < 0 or idx >= len) return error.TemplateSyntaxError;
            const ui: usize = @intCast(idx);
            return switch (v) {
                // s[i] de Python: un carácter completo, no un byte.
                .string => |x| blk: {
                    const b0 = utf8safe.byteOffsetOfCodepoint(x, ui);
                    break :blk .{ .string = x[b0 .. b0 + utf8safe.step(x, b0)] };
                },
                .array => |arr| arr.items[ui],
                else => error.TemplateSyntaxError,
            };
        },
        .filter => |f| {
            var v: Value = undefined;
            if (std.mem.eql(u8, f.name, "default")) {
                v = evalIn(scope, f.e) catch |err| {
                    if (err != error.UndefinedVariable) return err;
                    if (f.args.len > 0) return evalIn(scope, f.args[0]);
                    return .{ .string = "" };
                };
                if (f.args.len > 1 and truthy(try evalIn(scope, f.args[1])) and !truthy(v)) {
                    return evalIn(scope, f.args[0]);
                }
                return v;
            }
            v = try evalIn(scope, f.e);
            if (std.mem.eql(u8, f.name, "length")) {
                return switch (v) {
                    .string => |s| .{ .integer = @intCast(utf8safe.countCodepoints(s)) },
                    .array => |arr| .{ .integer = @intCast(arr.items.len) },
                    .object => |o| .{ .integer = @intCast(o.count()) },
                    else => error.TemplateSyntaxError,
                };
            }
            if (std.mem.eql(u8, f.name, "tojson")) {
                return .{ .string = try tojson(scope.alloc, v) };
            }
            if (std.mem.eql(u8, f.name, "int")) {
                if (f.args.len == 1) {
                    const fallback = try evalIn(scope, f.args[0]);
                    const parsed = parseIntFilterValue(v) orelse return fallback;
                    return .{ .integer = parsed };
                }
                const parsed = parseIntFilterValue(v) orelse return .{ .integer = 0 };
                return .{ .integer = parsed };
            }
            if (std.mem.eql(u8, f.name, "trim")) {
                const chars = if (f.args.len == 1) blk: {
                    const arg = try evalIn(scope, f.args[0]);
                    if (arg != .string) return error.TemplateSyntaxError;
                    break :blk arg.string;
                } else " \t\n\r\x0b\x0c";
                return switch (v) {
                    .string => |s| .{ .string = std.mem.trim(u8, s, chars) },
                    else => v,
                };
            }
            if (std.mem.eql(u8, f.name, "replace")) {
                if (f.args.len < 2) return error.TemplateSyntaxError;
                const old_val = try evalIn(scope, f.args[0]);
                const new_val = try evalIn(scope, f.args[1]);
                if (old_val != .string or new_val != .string) return error.TemplateSyntaxError;
                const old = old_val.string;
                const new = new_val.string;
                var remaining: ?usize = null;
                if (f.args.len == 3) {
                    const count = toF64(try evalIn(scope, f.args[2])) orelse return error.TemplateSyntaxError;
                    if (!std.math.isFinite(count)) return error.TemplateSyntaxError;
                    if (count >= 0) {
                        const ci = floatToI64(count) orelse std.math.maxInt(i64);
                        remaining = @intCast(ci);
                    }
                }
                if (v != .string or old.len == 0) return error.TemplateSyntaxError;
                var out: std.ArrayList(u8) = .empty;
                var i: usize = 0;
                while (i < v.string.len) {
                    if (remaining) |*left| {
                        if (left.* == 0) break;
                    }
                    if (i + old.len <= v.string.len and std.mem.eql(u8, v.string[i .. i + old.len], old)) {
                        if (remaining) |*left| left.* -= 1;
                        try out.appendSlice(scope.alloc, new);
                        i += old.len;
                    } else {
                        try out.append(scope.alloc, v.string[i]);
                        i += 1;
                    }
                }
                if (i < v.string.len) try out.appendSlice(scope.alloc, v.string[i..]);
                return .{ .string = out.items };
            }
            if (std.mem.eql(u8, f.name, "lower")) {
                if (v == .string) {
                    var lower_buf = try scope.alloc.alloc(u8, v.string.len);
                    for (v.string, 0..) |c, idx| lower_buf[idx] = std.ascii.toLower(c);
                    return .{ .string = lower_buf };
                }
                return v;
            }
            if (std.mem.eql(u8, f.name, "upper")) {
                if (v == .string) {
                    var upper_buf = try scope.alloc.alloc(u8, v.string.len);
                    for (v.string, 0..) |c, idx| upper_buf[idx] = std.ascii.toUpper(c);
                    return .{ .string = upper_buf };
                }
                return v;
            }
            return error.TemplateSyntaxError;
        },
        .list => |items| {
            var arr = std.json.Array.init(scope.alloc);
            for (items) |item| try arr.append(try evalIn(scope, item));
            return .{ .array = arr };
        },
        .isdef => |x| {
            _ = evalIn(scope, x) catch |err| {
                if (err == error.UndefinedVariable) return .{ .bool = false };
                return err;
            };
            return .{ .bool = true };
        },
        .notdef => |x| {
            _ = evalIn(scope, x) catch |err| {
                if (err == error.UndefinedVariable) return .{ .bool = true };
                return err;
            };
            return .{ .bool = false };
        },
    }
}

// ---------- Formato de salida ----------

pub fn floatRepr(alloc: std.mem.Allocator, f: f64) TemplateError![]const u8 {
    const s = std.fmt.allocPrint(alloc, "{d}", .{f}) catch return error.OutOfMemory;
    if (std.mem.indexOfAny(u8, s, ".eE") == null) {
        return std.fmt.allocPrint(alloc, "{s}.0", .{s}) catch return error.OutOfMemory;
    }
    return s;
}

pub fn fmtValue(alloc: std.mem.Allocator, v: Value) TemplateError![]const u8 {
    return switch (v) {
        .string => |s| s,
        .integer => |i| std.fmt.allocPrint(alloc, "{d}", .{i}) catch error.OutOfMemory,
        .float => |f| floatRepr(alloc, f),
        .bool => |b| if (b) "True" else "False",
        .null => "None",
        .number_string => |s| s,
        .array => |arr| blk: {
            var buf: std.ArrayList(u8) = .empty;
            try buf.append(alloc, '[');
            for (arr.items, 0..) |item, n| {
                if (n > 0) try buf.appendSlice(alloc, ", ");
                try buf.appendSlice(alloc, try fmtValue(alloc, item));
            }
            try buf.append(alloc, ']');
            break :blk buf.items;
        },
        .object => |o| blk: {
            var buf: std.ArrayList(u8) = .empty;
            try buf.append(alloc, '{');
            var it = o.iterator();
            var n: usize = 0;
            while (it.next()) |e| {
                if (n > 0) try buf.appendSlice(alloc, ", ");
                try buf.appendSlice(alloc, "'");
                try buf.appendSlice(alloc, e.key_ptr.*);
                try buf.appendSlice(alloc, "': ");
                try buf.appendSlice(alloc, try fmtValue(alloc, e.value_ptr.*));
                n += 1;
            }
            try buf.append(alloc, '}');
            break :blk buf.items;
        },
    };
}

/// Convierte un float finito al entero truncado en rango i64.
fn floatToI64(x: f64) ?i64 {
    if (!std.math.isFinite(x)) return null;
    const t = @trunc(x);
    if (t < @as(f64, @floatFromInt(std.math.minInt(i64))) or t >= 9223372036854775808.0) return null;
    return @intFromFloat(t);
}

fn parseIntFilterValue(v: Value) ?i64 {
    switch (v) {
        .integer => |i| return i,
        .float => |f| return floatToI64(f),
        .bool => |b| return @intFromBool(b),
        .number_string => |s| {
            const trimmed = std.mem.trim(u8, s, " \t\r\n");
            if (std.fmt.parseInt(i64, trimmed, 10)) |i| return i else |_| {}
            if (std.fmt.parseFloat(f64, trimmed)) |f| return floatToI64(f) else |_| {}
            return null;
        },
        .string => |s| {
            const trimmed = std.mem.trim(u8, s, " \t\r\n");
            if (trimmed.len == 0) return null;
            if (std.fmt.parseInt(i64, trimmed, 10)) |i| return i else |_| {}
            if (std.fmt.parseFloat(f64, trimmed)) |f| return floatToI64(f) else |_| {}
            return null;
        },
        else => return null,
    }
}

/// json.dumps con separadores por defecto de Python (", " y ": ").
pub fn tojson(alloc: std.mem.Allocator, v: Value) TemplateError![]const u8 {
    var buf: std.ArrayList(u8) = .empty;
    try tojsonInto(alloc, &buf, v);
    return buf.items;
}

fn appendUnicodeEscape(alloc: std.mem.Allocator, buf: *std.ArrayList(u8), cp: u21) TemplateError!void {
    var tmp: [6]u8 = undefined;
    if (cp >= 0x10000) {
        const adjusted = cp - 0x10000;
        const hi: u16 = 0xD800 + @as(u16, @intCast(adjusted >> 10));
        const lo: u16 = 0xDC00 + @as(u16, @intCast(adjusted & 0x3FF));
        const hs = std.fmt.bufPrint(&tmp, "\\u{x:0>4}", .{hi}) catch unreachable;
        try buf.appendSlice(alloc, hs);
        const ls = std.fmt.bufPrint(&tmp, "\\u{x:0>4}", .{lo}) catch unreachable;
        try buf.appendSlice(alloc, ls);
    } else {
        const hs = std.fmt.bufPrint(&tmp, "\\u{x:0>4}", .{cp}) catch unreachable;
        try buf.appendSlice(alloc, hs);
    }
}

fn tojsonString(alloc: std.mem.Allocator, buf: *std.ArrayList(u8), s: []const u8) TemplateError!void {
    try buf.append(alloc, '"');
    var clean_start: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        const c = s[i];
        if (c < 0x80) {
            if (c >= 0x20 and c != '"' and c != '\\') {
                i += 1;
                continue;
            }
            if (i > clean_start) try buf.appendSlice(alloc, s[clean_start..i]);
            switch (c) {
                '"' => try buf.appendSlice(alloc, "\\\""),
                '\\' => try buf.appendSlice(alloc, "\\\\"),
                '\n' => try buf.appendSlice(alloc, "\\n"),
                '\r' => try buf.appendSlice(alloc, "\\r"),
                '\t' => try buf.appendSlice(alloc, "\\t"),
                0x08 => try buf.appendSlice(alloc, "\\b"),
                0x0C => try buf.appendSlice(alloc, "\\f"),
                else => try appendUnicodeEscape(alloc, buf, c),
            }
            i += 1;
            clean_start = i;
        } else if (utf8safe.validSeqLen(s, i)) |n| {
            // UTF-8 crudo (no \uXXXX): el stack de zai/bigmodel alimenta los
            // escapes literales al modelo y este genera mojibake al copiarlos.
            i += n;
        } else {
            // Byte inválido escapeado como latin-1 para garantizar UTF-8 válido.
            if (i > clean_start) try buf.appendSlice(alloc, s[clean_start..i]);
            try appendUnicodeEscape(alloc, buf, c);
            i += 1;
            clean_start = i;
        }
    }
    if (i > clean_start) try buf.appendSlice(alloc, s[clean_start..i]);
    try buf.append(alloc, '"');
}

fn tojsonInto(alloc: std.mem.Allocator, buf: *std.ArrayList(u8), v: Value) TemplateError!void {
    switch (v) {
        .null => try buf.appendSlice(alloc, "null"),
        .bool => |b| try buf.appendSlice(alloc, if (b) "true" else "false"),
        .integer => |i| {
            const s = std.fmt.allocPrint(alloc, "{d}", .{i}) catch return error.OutOfMemory;
            try buf.appendSlice(alloc, s);
        },
        .float => |f| try buf.appendSlice(alloc, try floatRepr(alloc, f)),
        .number_string => |s| try buf.appendSlice(alloc, s),
        .string => |s| try tojsonString(alloc, buf, s),
        .array => |arr| {
            try buf.append(alloc, '[');
            for (arr.items, 0..) |item, n| {
                if (n > 0) try buf.appendSlice(alloc, ", ");
                try tojsonInto(alloc, buf, item);
            }
            try buf.append(alloc, ']');
        },
        .object => |o| {
            try buf.append(alloc, '{');
            var it = o.iterator();
            var n: usize = 0;
            while (it.next()) |e| {
                if (n > 0) try buf.appendSlice(alloc, ", ");
                try tojsonString(alloc, buf, e.key_ptr.*);
                try buf.appendSlice(alloc, ": ");
                try tojsonInto(alloc, buf, e.value_ptr.*);
                n += 1;
            }
            try buf.append(alloc, '}');
        },
    }
}

// ---------- AST de template ----------

const Node = union(enum) {
    text: []const u8,
    output: *Expr,
    set: struct { name: []const u8, expr: *Expr },
    if_stmt: struct { arms: []const Arm },
};

const Arm = struct { cond: ?*Expr, body: []const Node };

const Frame = struct {
    arms: std.ArrayList(Arm) = .empty,
    body: std.ArrayList(Node) = .empty,
    cond: ?*Expr,
    saw_else: bool = false,
};

const TagKind = enum { output, stmt, comment };

const TagFind = struct {
    at: usize,
    header_len: usize,
    left_strip: bool,
    tag_kind: TagKind,
    found: bool,
};

const TplParser = struct {
    alloc: std.mem.Allocator,
    src: []const u8,
    pos: usize = 0,
    tag_at: usize = 0,
    problem: ?[]const u8 = null,
    top: std.ArrayList(Node) = .empty,
    stack: std.ArrayList(Frame) = .empty,

    fn curBody(self: *TplParser) *std.ArrayList(Node) {
        if (self.stack.items.len > 0) return &self.stack.items[self.stack.items.len - 1].body;
        return &self.top;
    }

    fn parseAll(self: *TplParser) TemplateError![]const Node {
        while (true) {
            const find = self.findTag();
            var text = self.src[self.pos..find.at];
            if (find.left_strip) text = std.mem.trimEnd(u8, text, " \t\r\n");
            if (text.len > 0) {
                try self.curBody().append(self.alloc, .{ .text = try self.alloc.dupe(u8, text) });
            }
            if (!find.found) break;
            self.tag_at = find.at;
            self.pos = find.at + find.header_len;
            const closed = try self.findCloser(find.tag_kind);
            const content = std.mem.trim(u8, closed.content, " \t\r\n");
            if (find.tag_kind == .output) {
                const node = try self.outputNode(content);
                try self.curBody().append(self.alloc, node);
            } else if (find.tag_kind == .stmt) {
                try self.statement(content);
            }
            if (closed.right_strip) {
                while (self.pos < self.src.len) {
                    const c = self.src[self.pos];
                    if (c == ' ' or c == '\t' or c == '\r' or c == '\n') {
                        self.pos += 1;
                    } else break;
                }
            }
        }
        if (self.stack.items.len > 0) {
            self.problem = "missing {% endif %}";
            return error.TemplateSyntaxError;
        }
        return self.top.items;
    }

    fn findTag(self: *TplParser) TagFind {
        const out = std.mem.indexOfPos(u8, self.src, self.pos, "{{");
        const stmt = std.mem.indexOfPos(u8, self.src, self.pos, "{%");
        const comm = std.mem.indexOfPos(u8, self.src, self.pos, "{#");
        if (out == null and stmt == null and comm == null) {
            return .{ .at = self.src.len, .header_len = 0, .left_strip = false, .tag_kind = .output, .found = false };
        }
        var at = self.src.len;
        var tag_kind: TagKind = .output;
        if (out) |o| {
            if (o < at) {
                at = o;
                tag_kind = .output;
            }
        }
        if (stmt) |s| {
            if (s < at) {
                at = s;
                tag_kind = .stmt;
            }
        }
        if (comm) |c| {
            if (c < at) {
                at = c;
                tag_kind = .comment;
            }
        }
        var header_len: usize = 2;
        var left_strip = false;
        if (at + 2 < self.src.len and self.src[at + 2] == '-') {
            left_strip = true;
            header_len = 3;
        }
        return .{
            .at = at,
            .header_len = header_len,
            .left_strip = left_strip,
            .tag_kind = tag_kind,
            .found = true,
        };
    }

    const CloseRes = struct { content: []const u8, right_strip: bool };

    fn findCloser(self: *TplParser, kind: TagKind) TemplateError!CloseRes {
        const dash: []const u8 = switch (kind) {
            .output => "-}}",
            .stmt => "-%}",
            .comment => "-#}",
        };
        const plain: []const u8 = switch (kind) {
            .output => "}}",
            .stmt => "%}",
            .comment => "#}",
        };
        var i = self.pos;
        var in_sq = false;
        var in_dq = false;
        while (i < self.src.len) {
            const c = self.src[i];
            if (kind != .comment and (in_sq or in_dq)) {
                if (c == '\\' and i + 1 < self.src.len) {
                    i += 2;
                    continue;
                }
                if (in_sq and c == '\'') in_sq = false else if (in_dq and c == '"') in_dq = false;
                i += 1;
                continue;
            }
            if (kind != .comment and (c == '\'' or c == '"')) {
                if (c == '\'') in_sq = true else in_dq = true;
                i += 1;
                continue;
            }
            if (std.mem.startsWith(u8, self.src[i..], dash)) {
                const content = self.src[self.pos..i];
                self.pos = i + dash.len;
                return .{ .content = content, .right_strip = true };
            }
            if (std.mem.startsWith(u8, self.src[i..], plain)) {
                const content = self.src[self.pos..i];
                self.pos = i + plain.len;
                return .{ .content = content, .right_strip = false };
            }
            i += 1;
        }
        self.problem = "unclosed tag";
        return error.TemplateSyntaxError;
    }

    fn outputNode(self: *TplParser, content: []const u8) TemplateError!Node {
        if (content.len == 0) return error.TemplateSyntaxError;
        var p = ExprParser{ .alloc = self.alloc, .toks = try tokenize(self.alloc, content) };
        const e = p.parseExpr() catch |err| {
            if (err == error.TemplateSyntaxError and self.problem == null) self.problem = "unsupported syntax in expression";
            return err;
        };
        if (p.peek().kind != .end) {
            if (self.problem == null) self.problem = "unsupported syntax in expression";
            return error.TemplateSyntaxError;
        }
        validateExpr(self.alloc, e, &self.problem) catch |err| return err;
        return .{ .output = e };
    }

    fn parseCond(self: *TplParser, src: []const u8) TemplateError!*Expr {
        var p = ExprParser{ .alloc = self.alloc, .toks = try tokenize(self.alloc, src) };
        const e = p.parseExpr() catch |err| {
            if (err == error.TemplateSyntaxError and self.problem == null) self.problem = "unsupported syntax in expression";
            return err;
        };
        if (p.peek().kind != .end) {
            if (self.problem == null) self.problem = "unsupported syntax in expression";
            return error.TemplateSyntaxError;
        }
        validateExpr(self.alloc, e, &self.problem) catch |err| return err;
        return e;
    }

    fn statement(self: *TplParser, content: []const u8) TemplateError!void {
        const trimmed_stmt = std.mem.trim(u8, content, " \t\r\n");
        var it = std.mem.tokenizeAny(u8, trimmed_stmt, " \t\r\n");
        const word = it.next() orelse return error.TemplateSyntaxError;
        const rest = std.mem.trimStart(u8, it.rest(), " \t\r\n");
        if (std.mem.eql(u8, word, "if")) {
            if (rest.len == 0) return error.TemplateSyntaxError;
            const cond = try self.parseCond(rest);
            try self.stack.append(self.alloc, .{ .cond = cond });
        } else if (std.mem.eql(u8, word, "elif")) {
            if (self.stack.items.len == 0) return error.TemplateSyntaxError;
            if (rest.len == 0) return error.TemplateSyntaxError;
            if (self.stack.items[self.stack.items.len - 1].saw_else) return error.TemplateSyntaxError;
            const cond = try self.parseCond(rest);
            var frame = &self.stack.items[self.stack.items.len - 1];
            try frame.arms.append(self.alloc, .{ .cond = frame.cond, .body = frame.body.items });
            frame.body = .empty;
            frame.cond = cond;
        } else if (std.mem.eql(u8, word, "else")) {
            if (self.stack.items.len == 0) return error.TemplateSyntaxError;
            if (rest.len != 0) return error.TemplateSyntaxError;
            var frame = &self.stack.items[self.stack.items.len - 1];
            if (frame.saw_else) return error.TemplateSyntaxError;
            frame.saw_else = true;
            try frame.arms.append(self.alloc, .{ .cond = frame.cond, .body = frame.body.items });
            frame.body = .empty;
            frame.cond = null;
        } else if (std.mem.eql(u8, word, "endif")) {
            if (self.stack.items.len == 0) return error.TemplateSyntaxError;
            if (rest.len != 0) return error.TemplateSyntaxError;
            var frame = self.stack.pop() orelse return error.TemplateSyntaxError;
            try frame.arms.append(self.alloc, .{ .cond = frame.cond, .body = frame.body.items });
            try self.curBody().append(self.alloc, .{ .if_stmt = .{ .arms = frame.arms.items } });
        } else if (std.mem.eql(u8, word, "set")) {
            const eq_at = std.mem.indexOfScalar(u8, rest, '=') orelse return error.TemplateSyntaxError;
            const name = std.mem.trim(u8, rest[0..eq_at], " \t");
            const expr_src = std.mem.trim(u8, rest[eq_at + 1 ..], " \t");
            if (name.len == 0 or expr_src.len == 0) return error.TemplateSyntaxError;
            const e = try self.parseCond(expr_src);
            try self.curBody().append(self.alloc, .{ .set = .{
                .name = try self.alloc.dupe(u8, name),
                .expr = e,
            } });
        } else {
            self.problem = try std.fmt.allocPrint(self.alloc, "unsupported tag '{s}' (supported: if/elif/else/endif/set)", .{word});
            return error.TemplateSyntaxError;
        }
    }
};

// ---------- render ----------

pub fn render(alloc: std.mem.Allocator, src: []const u8, vars: Value) TemplateError![]const u8 {
    var parser = TplParser{ .alloc = alloc, .src = src };
    const nodes = try parser.parseAll();
    var locals: std.json.ObjectMap = .empty;
    var scope = Scope{ .alloc = alloc, .globals = vars, .locals = &locals };
    var out: std.ArrayList(u8) = .empty;
    try execNodes(alloc, nodes, &scope, &out);
    return out.items;
}

pub fn check(alloc: std.mem.Allocator, src: []const u8) error{OutOfMemory}!?Problem {
    var parser = TplParser{ .alloc = alloc, .src = src };
    _ = parser.parseAll() catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            var line: usize = 1;
            for (src[0..@min(parser.tag_at, src.len)]) |c| {
                if (c == '\n') line += 1;
            }
            const end = @min(src.len, parser.tag_at + 60);
            return .{
                .line = line,
                .near = alloc.dupe(u8, src[@min(parser.tag_at, src.len)..end]) catch return error.OutOfMemory,
                .reason = parser.problem orelse "invalid template syntax",
            };
        },
    };
    return null;
}

fn execNodes(alloc: std.mem.Allocator, nodes: []const Node, scope: *Scope, out: *std.ArrayList(u8)) TemplateError!void {
    for (nodes) |node| {
        switch (node) {
            .text => |t| try out.appendSlice(alloc, t),
            .output => |e| {
                const v = try evalIn(scope, e);
                try out.appendSlice(alloc, try fmtValue(alloc, v));
            },
            .set => |s| {
                const v = try evalIn(scope, s.expr);
                try scope.locals.put(alloc, s.name, v);
            },
            .if_stmt => |ifn| {
                for (ifn.arms) |arm| {
                    const take = blk: {
                        if (arm.cond) |c| {
                            const v = try evalIn(scope, c);
                            break :blk truthy(v);
                        }
                        break :blk true;
                    };
                    if (take) {
                        try execNodes(alloc, arm.body, scope, out);
                        break;
                    }
                }
            },
        }
    }
}
