//! Motor regex minimal (VM backtracking) con el subconjunto que usa el clon:
//! literales, '.', clases [..] con rangos y negación, \s \S \d \D \w \W \n \t \r,
//! grupos ( ) y (?: ), alternación |, cuantificadores * + ? (gulosos y
//! perezosos), anclas ^ $, flags inline (?s) (?i).
const std = @import("std");

pub const RegexError = error{ InvalidPattern, OutOfMemory };

pub const Span = struct { start: usize, end: usize };

pub const Match = struct {
    whole: Span,
    groups: []?Span,
};

const ClassItem = struct { lo: u8, hi: u8 };

const Class = struct {
    negated: bool = false,
    items: []const ClassItem,

    fn matches(self: Class, c: u8, icase: bool) bool {
        var hit = false;
        for (self.items) |it| {
            if (c >= it.lo and c <= it.hi) {
                hit = true;
                break;
            }
            if (icase) {
                const lc = std.ascii.toLower(c);
                const uc = std.ascii.toUpper(c);
                if ((lc >= it.lo and lc <= it.hi) or (uc >= it.lo and uc <= it.hi)) {
                    hit = true;
                    break;
                }
            }
        }
        return hit != self.negated;
    }
};

const Inst = union(enum) {
    char: u8,
    any,
    class: Class,
    split: struct { x: u32, y: u32 },
    jmp: u32,
    save: u32,
    match,
    assert_start,
    assert_end,
};

pub const Program = struct {
    insts: []const Inst,
    n_groups: usize,
    icase: bool,

    pub fn nSlots(self: Program) usize {
        return (self.n_groups + 1) * 2;
    }
};

fn wsItems(alloc: std.mem.Allocator) RegexError![]const ClassItem {
    const items = try alloc.alloc(ClassItem, 4);
    items[0] = .{ .lo = ' ', .hi = ' ' };
    items[1] = .{ .lo = '\t', .hi = '\t' };
    items[2] = .{ .lo = '\n', .hi = '\r' };
    items[3] = .{ .lo = 0x0b, .hi = 0x0c };
    return items;
}

fn digitItems(alloc: std.mem.Allocator) RegexError![]const ClassItem {
    const items = try alloc.alloc(ClassItem, 1);
    items[0] = .{ .lo = '0', .hi = '9' };
    return items;
}

fn wordItems(alloc: std.mem.Allocator) RegexError![]const ClassItem {
    const items = try alloc.alloc(ClassItem, 4);
    items[0] = .{ .lo = 'a', .hi = 'z' };
    items[1] = .{ .lo = 'A', .hi = 'Z' };
    items[2] = .{ .lo = '0', .hi = '9' };
    items[3] = .{ .lo = '_', .hi = '_' };
    return items;
}

fn anyButNewline(alloc: std.mem.Allocator) RegexError!Class {
    const items = try alloc.alloc(ClassItem, 2);
    items[0] = .{ .lo = 0, .hi = '\n' - 1 };
    items[1] = .{ .lo = '\n' + 1, .hi = 255 };
    return .{ .items = items };
}

const Compiler = struct {
    alloc: std.mem.Allocator,
    insts: std.ArrayList(Inst) = .empty,
    n_groups: usize = 0,
    dotall: bool = false,
    icase: bool = false,

    fn emit(self: *Compiler, inst: Inst) RegexError!u32 {
        try self.insts.append(self.alloc, inst);
        return @intCast(self.insts.items.len - 1);
    }

    /// alternación: rama ('|' rama)* — emite cadena de splits + jmp al final.
    fn parseAlt(self: *Compiler, pat: []const u8, i: *usize) RegexError!void {
        var jump_ends: std.ArrayList(u32) = .empty;
        var first_split: u32 = 0;
        var branches: usize = 0;
        while (true) {
            const next = try self.emit(.{ .split = .{ .x = 0, .y = 0 } });
            if (branches == 0) first_split = next;
            branches += 1;
            self.insts.items[next].split.x = next + 1;
            try self.parseSeq(pat, i);
            const j = try self.emit(.{ .jmp = 0 });
            try jump_ends.append(self.alloc, j);
            if (i.* < pat.len and pat[i.*] == '|') {
                i.* += 1;
                self.insts.items[next].split.y = @intCast(self.insts.items.len);
                continue;
            }
            self.insts.items[next].split.y = @intCast(self.insts.items.len);
            break;
        }
        const end: u32 = @intCast(self.insts.items.len);
        for (jump_ends.items) |j| {
            self.insts.items[j] = .{ .jmp = end };
        }
        // una sola rama: el split inicial crearía una alternativa vacía espuria
        if (branches == 1) {
            self.insts.items[first_split] = .{ .jmp = first_split + 1 };
        }
    }

    fn parseSeq(self: *Compiler, pat: []const u8, i: *usize) RegexError!void {
        while (i.* < pat.len) {
            const c = pat[i.*];
            if (c == '|' or c == ')') return;
            const atom_start: u32 = @intCast(self.insts.items.len);
            if (c == '(') {
                i.* += 1;
                if (i.* < pat.len and pat[i.*] == '?') {
                    if (i.* + 1 < pat.len and pat[i.* + 1] == ':') {
                        i.* += 2;
                    } else {
                        // (?flags) inline
                        var j = i.* + 1;
                        var flags_only = j < pat.len;
                        while (j < pat.len and pat[j] != ')') : (j += 1) {
                            if (!std.ascii.isAlphabetic(pat[j])) {
                                flags_only = false;
                                break;
                            }
                        }
                        if (flags_only and j < pat.len and pat[j] == ')') {
                            var k = i.* + 1;
                            while (k < j) : (k += 1) {
                                switch (pat[k]) {
                                    's' => self.dotall = true,
                                    'i' => self.icase = true,
                                    else => return error.InvalidPattern,
                                }
                            }
                            i.* = j + 1;
                            continue;
                        }
                        return error.InvalidPattern;
                    }
                }
                self.n_groups += 1;
                const gidx = self.n_groups;
                _ = try self.emit(.{ .save = @intCast(gidx * 2) });
                try self.parseAlt(pat, i);
                if (i.* >= pat.len or pat[i.*] != ')') return error.InvalidPattern;
                i.* += 1;
                _ = try self.emit(.{ .save = @intCast(gidx * 2 + 1) });
            } else if (c == '[') {
                const cls = try self.parseClass(pat, i);
                _ = try self.emit(.{ .class = cls });
            } else if (c == '^') {
                i.* += 1;
                _ = try self.emit(.assert_start);
            } else if (c == '$') {
                i.* += 1;
                _ = try self.emit(.assert_end);
            } else if (c == '.') {
                i.* += 1;
                if (self.dotall) {
                    _ = try self.emit(.any);
                } else {
                    _ = try self.emit(.{ .class = try anyButNewline(self.alloc) });
                }
            } else if (c == '\\') {
                i.* += 1;
                if (i.* >= pat.len) return error.InvalidPattern;
                const e = pat[i.*];
                i.* += 1;
                switch (e) {
                    's' => _ = try self.emit(.{ .class = .{ .items = try wsItems(self.alloc) } }),
                    'S' => _ = try self.emit(.{ .class = .{ .items = try wsItems(self.alloc), .negated = true } }),
                    'd' => _ = try self.emit(.{ .class = .{ .items = try digitItems(self.alloc) } }),
                    'D' => _ = try self.emit(.{ .class = .{ .items = try digitItems(self.alloc), .negated = true } }),
                    'w' => _ = try self.emit(.{ .class = .{ .items = try wordItems(self.alloc) } }),
                    'W' => _ = try self.emit(.{ .class = .{ .items = try wordItems(self.alloc), .negated = true } }),
                    'n' => _ = try self.emit(.{ .char = '\n' }),
                    't' => _ = try self.emit(.{ .char = '\t' }),
                    'r' => _ = try self.emit(.{ .char = '\r' }),
                    else => _ = try self.emit(.{ .char = e }),
                }
            } else {
                i.* += 1;
                _ = try self.emit(.{ .char = c });
            }
            if (i.* < pat.len) {
                const q = pat[i.*];
                if (q == '*' or q == '+' or q == '?') {
                    i.* += 1;
                    var lazy = false;
                    if (i.* < pat.len and pat[i.*] == '?') {
                        lazy = true;
                        i.* += 1;
                    }
                    try self.quantify(atom_start, q, lazy);
                }
            }
        }
    }

    fn parseClass(self: *Compiler, pat: []const u8, i: *usize) RegexError!Class {
        i.* += 1; // '['
        var negated = false;
        if (i.* < pat.len and pat[i.*] == '^') {
            negated = true;
            i.* += 1;
        }
        var items: std.ArrayList(ClassItem) = .empty;
        var first = true;
        while (i.* < pat.len) {
            const c = pat[i.*];
            if (c == ']' and !first) {
                i.* += 1;
                return .{ .negated = negated, .items = items.items };
            }
            first = false;
            var lo: u8 = undefined;
            if (c == '\\') {
                i.* += 1;
                if (i.* >= pat.len) return error.InvalidPattern;
                const e = pat[i.*];
                switch (e) {
                    's' => {
                        try items.appendSlice(self.alloc, try wsItems(self.alloc));
                        i.* += 1;
                        continue;
                    },
                    'd' => {
                        try items.appendSlice(self.alloc, try digitItems(self.alloc));
                        i.* += 1;
                        continue;
                    },
                    'w' => {
                        try items.appendSlice(self.alloc, try wordItems(self.alloc));
                        i.* += 1;
                        continue;
                    },
                    'n' => lo = '\n',
                    't' => lo = '\t',
                    'r' => lo = '\r',
                    else => lo = e,
                }
                i.* += 1;
            } else {
                lo = c;
                i.* += 1;
            }
            if (i.* + 1 < pat.len and pat[i.*] == '-' and pat[i.* + 1] != ']') {
                i.* += 1;
                var hi = pat[i.*];
                if (hi == '\\') {
                    i.* += 1;
                    if (i.* >= pat.len) return error.InvalidPattern;
                    hi = pat[i.*];
                }
                i.* += 1;
                try items.append(self.alloc, .{ .lo = lo, .hi = hi });
            } else {
                try items.append(self.alloc, .{ .lo = lo, .hi = lo });
            }
        }
        return error.InvalidPattern;
    }

    fn quantify(self: *Compiler, atom_start: u32, q: u8, lazy: bool) RegexError!void {
        switch (q) {
            '*' => {
                try self.insts.insert(self.alloc, atom_start, .{ .split = .{ .x = 0, .y = 0 } });
                const end: u32 = @intCast(self.insts.items.len);
                const after: u32 = end + 1;
                const body: u32 = atom_start + 1;
                self.insts.items[atom_start] = if (lazy)
                    .{ .split = .{ .x = after, .y = body } }
                else
                    .{ .split = .{ .x = body, .y = after } };
                _ = try self.emit(.{ .jmp = atom_start });
            },
            '+' => {
                const end: u32 = @intCast(self.insts.items.len);
                const after: u32 = end + 1;
                _ = try self.emit(if (lazy)
                    .{ .split = .{ .x = after, .y = atom_start } }
                else
                    .{ .split = .{ .x = atom_start, .y = after } });
            },
            '?' => {
                try self.insts.insert(self.alloc, atom_start, .{ .split = .{ .x = 0, .y = 0 } });
                const end: u32 = @intCast(self.insts.items.len);
                const after: u32 = end;
                const body: u32 = atom_start + 1;
                self.insts.items[atom_start] = if (lazy)
                    .{ .split = .{ .x = after, .y = body } }
                else
                    .{ .split = .{ .x = body, .y = after } };
            },
            else => unreachable,
        }
    }
};

pub fn compile(alloc: std.mem.Allocator, pattern: []const u8) RegexError!Program {
    var c = Compiler{ .alloc = alloc };
    var i: usize = 0;
    _ = try c.emit(.{ .save = 0 });
    try c.parseAlt(pattern, &i);
    if (i != pattern.len) return error.InvalidPattern;
    _ = try c.emit(.{ .save = 1 });
    _ = try c.emit(.match);
    return .{
        .insts = c.insts.items,
        .n_groups = c.n_groups,
        .icase = c.icase,
    };
}

fn run(prog: Program, subj: []const u8, pc_in: u32, sp_in: usize, slots: []?usize) bool {
    var pc = pc_in;
    var sp = sp_in;
    while (true) {
        switch (prog.insts[pc]) {
            .char => |ch| {
                if (sp >= subj.len) return false;
                const c = subj[sp];
                const hit = if (prog.icase)
                    (c == ch or std.ascii.toLower(c) == std.ascii.toLower(ch))
                else
                    c == ch;
                if (!hit) return false;
                sp += 1;
                pc += 1;
            },
            .any => {
                if (sp >= subj.len) return false;
                sp += 1;
                pc += 1;
            },
            .class => |cls| {
                if (sp >= subj.len) return false;
                if (!cls.matches(subj[sp], prog.icase)) return false;
                sp += 1;
                pc += 1;
            },
            .assert_start => {
                if (sp != 0) return false;
                pc += 1;
            },
            .assert_end => {
                if (!(sp == subj.len or (sp + 1 == subj.len and subj[sp] == '\n'))) return false;
                pc += 1;
            },
            .jmp => |t| pc = t,
            .split => |s| {
                if (run(prog, subj, s.x, sp, slots)) return true;
                pc = s.y;
            },
            .save => |slot| {
                const old = slots[slot];
                slots[slot] = sp;
                if (run(prog, subj, pc + 1, sp, slots)) return true;
                slots[slot] = old;
                return false;
            },
            .match => return true,
        }
    }
}

pub fn findFirst(alloc: std.mem.Allocator, pattern: []const u8, subj: []const u8) RegexError!?Match {
    const prog = try compile(alloc, pattern);
    const slots = try alloc.alloc(?usize, prog.nSlots());
    var start: usize = 0;
    while (start <= subj.len) : (start += 1) {
        for (slots) |*s| s.* = null;
        if (run(prog, subj, 0, start, slots)) {
            return try matchOf(alloc, prog, slots);
        }
    }
    return null;
}

fn matchOf(alloc: std.mem.Allocator, prog: Program, slots: []?usize) RegexError!Match {
    var groups = try alloc.alloc(?Span, prog.n_groups);
    for (0..prog.n_groups) |g| {
        if (slots[(g + 1) * 2]) |gs| {
            if (slots[(g + 1) * 2 + 1]) |ge| {
                groups[g] = .{ .start = gs, .end = ge };
            }
        }
    }
    return Match{
        .whole = .{ .start = slots[0].?, .end = slots[1] orelse slots[0].? },
        .groups = groups,
    };
}

/// Matches no solapadas de izquierda a derecha (como re.finditer).
pub fn findAll(alloc: std.mem.Allocator, pattern: []const u8, subj: []const u8) RegexError![]Match {
    const prog = try compile(alloc, pattern);
    const slots = try alloc.alloc(?usize, prog.nSlots());
    var out: std.ArrayList(Match) = .empty;
    var start: usize = 0;
    while (start <= subj.len) {
        for (slots) |*s| s.* = null;
        if (run(prog, subj, 0, start, slots)) {
            const m = try matchOf(alloc, prog, slots);
            try out.append(alloc, m);
            if (m.whole.end == m.whole.start) {
                start = m.whole.end + 1;
            } else {
                start = m.whole.end;
            }
            continue;
        }
        start += 1;
    }
    return out.items;
}
