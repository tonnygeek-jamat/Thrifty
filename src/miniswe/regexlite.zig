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

    fn relocateFrom(self: *Compiler, from: u32) void {
        for (self.insts.items[from + 1 ..]) |*inst| {
            switch (inst.*) {
                .jmp => |*t| {
                    if (t.* >= from) t.* += 1;
                },
                .split => |*s| {
                    if (s.x >= from) s.x += 1;
                    if (s.y >= from) s.y += 1;
                },
                else => {},
            }
        }
    }

    /// alternación: rama ('|' rama)* — emite cadena de splits + jmp al final.
    fn parseAlt(self: *Compiler, pat: []const u8, i: *usize) RegexError!void {
        var jump_ends: std.ArrayList(u32) = .empty;
        defer jump_ends.deinit(self.alloc);
        while (true) {
            const branch_start: u32 = @intCast(self.insts.items.len);
            try self.parseSeq(pat, i);
            if (i.* < pat.len and pat[i.*] == '|') {
                i.* += 1;
                try self.insts.insert(self.alloc, branch_start, .{ .split = .{ .x = branch_start + 1, .y = 0 } });
                self.relocateFrom(branch_start);
                const j = try self.emit(.{ .jmp = 0 });
                try jump_ends.append(self.alloc, j);
                self.insts.items[branch_start].split.y = @intCast(self.insts.items.len);
                continue;
            }
            break;
        }
        const end: u32 = @intCast(self.insts.items.len);
        for (jump_ends.items) |j| {
            self.insts.items[j] = .{ .jmp = end };
        }
    }

    fn parseSeq(self: *Compiler, pat: []const u8, i: *usize) RegexError!void {
        while (i.* < pat.len) {
            const c = pat[i.*];
            if (c == '|' or c == ')') return;
            const atom_start: u32 = @intCast(self.insts.items.len);
            if (c == '(') {
                i.* += 1;
                var capturing = true;
                if (i.* < pat.len and pat[i.*] == '?') {
                    if (i.* + 1 < pat.len and pat[i.* + 1] == ':') {
                        i.* += 2;
                        capturing = false;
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
                if (capturing) {
                    self.n_groups += 1;
                    const gidx = self.n_groups;
                    _ = try self.emit(.{ .save = @intCast(gidx * 2) });
                    try self.parseAlt(pat, i);
                    if (i.* >= pat.len or pat[i.*] != ')') return error.InvalidPattern;
                    i.* += 1;
                    _ = try self.emit(.{ .save = @intCast(gidx * 2 + 1) });
                } else {
                    try self.parseAlt(pat, i);
                    if (i.* >= pat.len or pat[i.*] != ')') return error.InvalidPattern;
                    i.* += 1;
                }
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
        errdefer items.deinit(self.alloc);
        var first = true;
        while (i.* < pat.len) {
            const c = pat[i.*];
            if (c == ']' and !first) {
                i.* += 1;
                return .{ .negated = negated, .items = try items.toOwnedSlice(self.alloc) };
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
                self.relocateFrom(atom_start);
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
                self.relocateFrom(atom_start);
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
    errdefer c.insts.deinit(alloc);
    var i: usize = 0;
    _ = try c.emit(.{ .save = 0 });
    try c.parseAlt(pattern, &i);
    if (i != pattern.len) return error.InvalidPattern;
    _ = try c.emit(.{ .save = 1 });
    _ = try c.emit(.match);
    return .{
        .insts = try c.insts.toOwnedSlice(alloc),
        .n_groups = c.n_groups,
        .icase = c.icase,
    };
}

const Choice = struct { pc: u32, sp: usize, undo_len: usize };
const Undo = struct { slot: u32, prev: ?usize };
const SeenKey = struct { pc: u32, sp: usize };

const VmScratch = struct {
    choices: std.ArrayList(Choice) = .empty,
    undos: std.ArrayList(Undo) = .empty,
    seen_bits: []u8 = &.{},
    seen_stride: usize = 0,
    seen_map: std.AutoHashMapUnmanaged(SeenKey, void) = .empty,
    use_map: bool = false,

    fn deinit(self: *VmScratch, alloc: std.mem.Allocator) void {
        self.choices.deinit(alloc);
        self.undos.deinit(alloc);
        if (self.seen_bits.len > 0) alloc.free(self.seen_bits);
        self.seen_map.deinit(alloc);
        self.* = .{};
    }

    fn resetAttempt(self: *VmScratch) void {
        self.choices.clearRetainingCapacity();
        self.undos.clearRetainingCapacity();
    }

    fn clearSeen(self: *VmScratch) void {
        if (self.seen_bits.len > 0) @memset(self.seen_bits, 0);
        self.seen_map.clearRetainingCapacity();
    }

    fn markSplitVisited(
        self: *VmScratch,
        alloc: std.mem.Allocator,
        inst_count: usize,
        subj_len: usize,
        pc: u32,
        sp: usize,
    ) RegexError!bool {
        if (!self.use_map and self.seen_bits.len == 0) {
            const stride = subj_len + 1;
            const total_bits = std.math.mul(usize, inst_count, stride) catch std.math.maxInt(usize);
            if (total_bits <= 8 * 1024 * 1024) {
                const byte_len = (total_bits + 7) / 8;
                self.seen_bits = try alloc.alloc(u8, @max(byte_len, 1));
                @memset(self.seen_bits, 0);
                self.seen_stride = stride;
            } else {
                self.use_map = true;
            }
        }
        if (!self.use_map) {
            const bit_idx = @as(usize, pc) * self.seen_stride + sp;
            const byte_idx = bit_idx >> 3;
            const mask = @as(u8, 1) << @intCast(bit_idx & 7);
            if ((self.seen_bits[byte_idx] & mask) != 0) return false;
            self.seen_bits[byte_idx] |= mask;
            return true;
        }
        const gop = try self.seen_map.getOrPut(alloc, .{ .pc = pc, .sp = sp });
        return !gop.found_existing;
    }
};

fn run(
    alloc: std.mem.Allocator,
    scratch: *VmScratch,
    prog: Program,
    subj: []const u8,
    sp_in: usize,
    slots: []?usize,
) RegexError!bool {
    scratch.resetAttempt();
    var pc: u32 = 0;
    var sp = sp_in;
    while (true) {
        var fail = false;
        switch (prog.insts[pc]) {
            .char => |ch| {
                if (sp >= subj.len) {
                    fail = true;
                } else {
                    const c = subj[sp];
                    const hit = if (prog.icase)
                        (c == ch or std.ascii.toLower(c) == std.ascii.toLower(ch))
                    else
                        c == ch;
                    if (!hit) {
                        fail = true;
                    } else {
                        sp += 1;
                        pc += 1;
                    }
                }
            },
            .any => {
                if (sp >= subj.len) {
                    fail = true;
                } else {
                    sp += 1;
                    pc += 1;
                }
            },
            .class => |cls| {
                if (sp >= subj.len or !cls.matches(subj[sp], prog.icase)) {
                    fail = true;
                } else {
                    sp += 1;
                    pc += 1;
                }
            },
            .assert_start => {
                if (sp != 0) {
                    fail = true;
                } else {
                    pc += 1;
                }
            },
            .assert_end => {
                if (!(sp == subj.len or (sp + 1 == subj.len and subj[sp] == '\n'))) {
                    fail = true;
                } else {
                    pc += 1;
                }
            },
            .jmp => |t| pc = t,
            .split => |s| {
                const fresh = try scratch.markSplitVisited(alloc, prog.insts.len, subj.len, pc, sp);
                if (!fresh) {
                    fail = true;
                } else {
                    try scratch.choices.append(alloc, .{
                        .pc = s.y,
                        .sp = sp,
                        .undo_len = scratch.undos.items.len,
                    });
                    pc = s.x;
                }
            },
            .save => |slot| {
                try scratch.undos.append(alloc, .{ .slot = slot, .prev = slots[slot] });
                slots[slot] = sp;
                pc += 1;
            },
            .match => return true,
        }
        if (fail) {
            const choice = scratch.choices.pop() orelse return false;
            while (scratch.undos.items.len > choice.undo_len) {
                const u = scratch.undos.pop().?;
                slots[u.slot] = u.prev;
            }
            pc = choice.pc;
            sp = choice.sp;
        }
    }
}

pub fn findFirst(alloc: std.mem.Allocator, pattern: []const u8, subj: []const u8) RegexError!?Match {
    var scratch_arena = std.heap.ArenaAllocator.init(alloc);
    defer scratch_arena.deinit();
    const salloc = scratch_arena.allocator();
    const prog = try compile(salloc, pattern);
    const slots = try salloc.alloc(?usize, prog.nSlots());
    var scratch = VmScratch{};
    var start: usize = 0;
    while (start <= subj.len) : (start += 1) {
        for (slots) |*s| s.* = null;
        if (try run(salloc, &scratch, prog, subj, start, slots)) {
            return try matchOf(alloc, prog, slots);
        }
    }
    return null;
}

fn matchOf(alloc: std.mem.Allocator, prog: Program, slots: []?usize) RegexError!Match {
    const groups = try alloc.alloc(?Span, prog.n_groups);
    @memset(groups, null);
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
    var scratch_arena = std.heap.ArenaAllocator.init(alloc);
    defer scratch_arena.deinit();
    const salloc = scratch_arena.allocator();
    const prog = try compile(salloc, pattern);
    const slots = try salloc.alloc(?usize, prog.nSlots());
    var scratch = VmScratch{};
    var out: std.ArrayList(Match) = .empty;
    errdefer {
        for (out.items) |m| alloc.free(m.groups);
        out.deinit(alloc);
    }
    var start: usize = 0;
    while (start <= subj.len) {
        for (slots) |*s| s.* = null;
        if (try run(salloc, &scratch, prog, subj, start, slots)) {
            const m = try matchOf(alloc, prog, slots);
            try out.append(alloc, m);
            scratch.clearSeen();
            if (m.whole.end == m.whole.start) {
                start = m.whole.end + 1;
            } else {
                start = m.whole.end;
            }
            continue;
        }
        start += 1;
    }
    return try out.toOwnedSlice(alloc);
}

test "regexlite: alternación no matchea vacío, (a)? no cicla, (?:) no captura y sin stack overflow" {
    const t = std.testing;
    // Alternación a|b no debe matchear cadena vacía ni comando distinto.
    try t.expect((try findFirst(t.allocator, "^ls|^git status", "rm -rf /")) == null);
    if (try findFirst(t.allocator, "^ls|^git status", "git status -s")) |m| {
        defer t.allocator.free(m.groups);
        try t.expectEqual(@as(usize, 0), m.whole.start);
        try t.expectEqual(@as(usize, 10), m.whole.end);
    } else return error.TestUnexpectedResult;

    // Grupo opcional y cuantificado: no entra en bucle y grupo no tomado vale null (no undefined).
    if (try findFirst(t.allocator, "(a)?(b)", "b")) |m| {
        defer t.allocator.free(m.groups);
        try t.expectEqual(@as(usize, 2), m.groups.len);
        try t.expect(m.groups[0] == null);
        try t.expectEqual(@as(usize, 0), m.groups[1].?.start);
        try t.expectEqual(@as(usize, 1), m.groups[1].?.end);
    } else return error.TestUnexpectedResult;

    // (a)* con alternación interna (a|b)* no cicla ni corrompe saltos.
    if (try findFirst(t.allocator, "(a|b)*c", "abac")) |m| {
        defer t.allocator.free(m.groups);
        try t.expectEqual(@as(usize, 0), m.whole.start);
        try t.expectEqual(@as(usize, 4), m.whole.end);
    } else return error.TestUnexpectedResult;

    // Grupo no capturante (?:...) no desplaza los índices de captura.
    if (try findFirst(t.allocator, "(?:foo) (bar)", "foo bar")) |m| {
        defer t.allocator.free(m.groups);
        try t.expectEqual(@as(usize, 1), m.groups.len);
        try t.expectEqual(@as(usize, 4), m.groups[0].?.start);
        try t.expectEqual(@as(usize, 7), m.groups[0].?.end);
    } else return error.TestUnexpectedResult;

    // Ciclos anulables (a*)* y entradas grandes (200 KiB) con .* no desbordan pila ni cuelgan.
    try t.expect((try findFirst(t.allocator, "(a*)*b", "aaaaaaaaaaaaaac")) == null);
    const big = try t.allocator.alloc(u8, 200 * 1024);
    defer t.allocator.free(big);
    @memset(big, 'x');
    if (try findFirst(t.allocator, ".*$", big)) |m| {
        defer t.allocator.free(m.groups);
        try t.expectEqual(big.len, m.whole.end);
    } else return error.TestUnexpectedResult;
}
