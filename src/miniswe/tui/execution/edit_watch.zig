//! Qué archivos cambió un comando de bash.
//!
//! El arnés edita con bash (sed -i, cat > f, python con open(), tee...), así
//! que no hay un tool de edición que traiga el diff. Antes de correr el
//! comando se fotografían los archivos que nombra; al terminar se comparan.
//! Un archivo que cambió es un Update, uno que apareció es un Write y uno que
//! desapareció es un Delete. Lo que el comando no nombra no se vigila: el
//! costo es leer unos pocos archivos chicos, nunca recorrer el repo.
const std = @import("std");
const tool_rows = @import("../output/tool_rows.zig");

const Allocator = std.mem.Allocator;

/// Archivos vigilados por comando y tamaño máximo de cada uno (un diff de un
/// archivo más grande no se lee de un vistazo).
pub const max_watched: usize = 128;
pub const max_file_bytes: usize = 4 << 20;

const Entry = struct {
    abs: []u8,
    display: []u8,
    /// Contenido antes del comando; null si el archivo todavía no existía.
    before: ?[]u8,
};

const WatchedDir = struct {
    abs: []u8,
};

pub const Snapshot = struct {
    cwd_copy: []u8 = &.{},
    entries: std.ArrayList(Entry) = .empty,
    dirs: std.ArrayList(WatchedDir) = .empty,

    pub fn deinit(self: *Snapshot, alloc: Allocator) void {
        if (self.cwd_copy.len > 0) alloc.free(self.cwd_copy);
        for (self.entries.items) |e| {
            alloc.free(e.abs);
            alloc.free(e.display);
            if (e.before) |b| alloc.free(b);
        }
        self.entries.deinit(alloc);
        for (self.dirs.items) |d| alloc.free(d.abs);
        self.dirs.deinit(alloc);
    }

    fn hasDir(self: *const Snapshot, abs: []const u8) bool {
        for (self.dirs.items) |d| if (std.mem.eql(u8, d.abs, abs)) return true;
        return false;
    }

    fn has(self: *const Snapshot, abs: []const u8) bool {
        for (self.entries.items) |e| if (std.mem.eql(u8, e.abs, abs)) return true;
        return false;
    }
};

/// Cambio detectado. `before`/`after` son propiedad del cambio.
pub const Change = struct {
    path: []u8,
    before: ?[]u8,
    after: ?[]u8,

    pub fn view(self: Change) tool_rows.FileChange {
        return .{ .path = self.path, .before = self.before, .after = self.after };
    }

    pub fn deinit(self: Change, alloc: Allocator) void {
        alloc.free(self.path);
        if (self.before) |b| alloc.free(b);
        if (self.after) |a| alloc.free(a);
    }
};

/// Fotografía los archivos que el comando nombra (relativos a `cwd` o a los
/// `cd` del propio comando). Los que aún no existen se vigilan solo si su
/// carpeta existe y parecen un archivo (llevan extensión o van tras `>`/tee).
pub fn capture(alloc: Allocator, cwd: []const u8, command: []const u8) !Snapshot {
    var snap: Snapshot = .{ .cwd_copy = if (cwd.len > 0) try alloc.dupe(u8, cwd) else &.{} };
    errdefer snap.deinit(alloc);
    var tokens = try scanTokens(alloc, command);
    defer tokens.deinit(alloc);
    const heredocs = try heredocBodies(alloc, command);
    defer alloc.free(heredocs);

    // La carpeta vigente en cada punto del comando: cada `cd` la cambia (un
    // `cd` relativo se resuelve contra la anterior, `cd -` vuelve a la
    // previa) y un `cd` dentro de un heredoc es texto, no un comando.
    var owned: std.ArrayList([]u8) = .empty;
    defer {
        for (owned.items) |o| alloc.free(o);
        owned.deinit(alloc);
    }
    var bases: std.ArrayList([]const u8) = .empty;
    defer bases.deinit(alloc);
    const token_base = try alloc.alloc([]const u8, tokens.items.len);
    defer alloc.free(token_base);
    var cur: []const u8 = cwd;
    var prev: []const u8 = cwd;
    try bases.append(alloc, cwd);
    for (tokens.items, 0..) |t, k| {
        token_base[k] = cur;
        if (!t.after_cd or inRanges(heredocs, t.pos)) continue;
        if (std.mem.eql(u8, t.text, "-")) {
            const tmp = cur;
            cur = prev;
            prev = tmp;
            continue;
        }
        const next = try resolveIn(alloc, cur, t.text);
        try owned.append(alloc, next);
        prev = cur;
        cur = next;
        try bases.append(alloc, next);
    }

    for (tokens.items, 0..) |t, k| {
        if (snap.entries.items.len >= max_watched) break;
        if (t.after_cd) continue;
        const here = token_base[k];
        if (plausibleGlob(t.text)) {
            try captureGlob(alloc, cwd, here, t.text, &snap);
            continue;
        }
        if (!plausiblePath(t.text)) continue;
        // 1) Un archivo que ya existe: primero en la carpeta vigente en ese
        //    punto, después en el cwd y en las demás bases del comando.
        var placed = false;
        var tried: usize = 0;
        while (tried < bases.items.len + 1) : (tried += 1) {
            const base = if (tried == 0) here else bases.items[tried - 1];
            if (tried > 0 and std.mem.eql(u8, base, here)) continue;
            const abs = try resolveIn(alloc, base, t.text);
            if (snap.has(abs)) {
                alloc.free(abs);
                placed = true;
                break;
            }
            if (isWatchableDirectory(abs)) {
                try captureDirectoryTree(alloc, cwd, abs, 0, &snap);
                if (!snap.hasDir(abs) and snap.dirs.items.len < 16) {
                    try snap.dirs.append(alloc, .{ .abs = abs });
                } else {
                    alloc.free(abs);
                }
                placed = true;
                break;
            }
            switch (try readSmallText(alloc, abs)) {
                .text => |content| {
                    try snap.entries.append(alloc, .{ .abs = abs, .display = try displayPath(alloc, cwd, abs), .before = content });
                    placed = true;
                    break;
                },
                .missing => alloc.free(abs),
                .skip => {
                    alloc.free(abs);
                    placed = true;
                    break;
                },
            }
        }
        if (placed) continue;
        // 2) Uno que el comando va a crear: relativo a la carpeta vigente en
        //    ese punto del comando.
        const trimmed_token = std.mem.trimEnd(u8, t.text, "/");
        if (trimmed_token.len == 0) continue;
        const abs = try resolveIn(alloc, here, trimmed_token);
        const creatable = (t.after_redirect or hasExtension(trimmed_token)) and parentExists(alloc, abs);
        if (creatable and !snap.has(abs)) {
            try snap.entries.append(alloc, .{ .abs = abs, .display = try displayPath(alloc, cwd, abs), .before = null });
        } else {
            alloc.free(abs);
        }
    }
    return snap;
}

const Range = struct { start: usize, end: usize };

fn inRanges(ranges: []const Range, pos: usize) bool {
    for (ranges) |r| if (pos >= r.start and pos < r.end) return true;
    return false;
}

/// Cuerpos de heredoc (`<<EOF`, `<<'EOF'`, `<<-EOF`) del comando: lo que hay
/// dentro es texto aunque diga `cd build`.
fn heredocBodies(alloc: Allocator, cmd: []const u8) ![]Range {
    var out: std.ArrayList(Range) = .empty;
    errdefer out.deinit(alloc);
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, cmd, i, "<<")) |at| {
        var j = at + 2;
        if (j < cmd.len and cmd[j] == '<') {
            i = j + 1;
            continue; // <<< here-string
        }
        if (j < cmd.len and cmd[j] == '-') j += 1;
        while (j < cmd.len and (cmd[j] == ' ' or cmd[j] == '\t')) j += 1;
        var d_start = j;
        var quote: ?u8 = null;
        if (j < cmd.len and (cmd[j] == '\'' or cmd[j] == '"')) {
            quote = cmd[j];
            d_start = j + 1;
        }
        var d_end = d_start;
        while (d_end < cmd.len) : (d_end += 1) {
            const c = cmd[d_end];
            if (quote) |q| {
                if (c == q) break;
            } else if (!(std.ascii.isAlphanumeric(c) or c == '_')) break;
        }
        const delim = cmd[d_start..d_end];
        if (delim.len == 0) {
            i = at + 2;
            continue;
        }
        const body_start = (std.mem.indexOfScalarPos(u8, cmd, d_end, '\n') orelse cmd.len) + 1;
        var line_start = body_start;
        var body_end = cmd.len;
        while (line_start < cmd.len) {
            const nl = std.mem.indexOfScalarPos(u8, cmd, line_start, '\n') orelse cmd.len;
            if (std.mem.eql(u8, std.mem.trim(u8, cmd[line_start..nl], " \t\r"), delim)) {
                body_end = line_start;
                break;
            }
            line_start = nl + 1;
        }
        if (body_start < body_end) try out.append(alloc, .{ .start = body_start, .end = body_end });
        i = @max(body_end, at + 2);
    }
    return out.toOwnedSlice(alloc);
}

/// Compara la foto con el disco. El llamador libera cada Change y el slice.
pub fn changes(alloc: Allocator, snap: *const Snapshot) ![]Change {
    var out: std.ArrayList(Change) = .empty;
    errdefer {
        for (out.items) |c| c.deinit(alloc);
        out.deinit(alloc);
    }
    for (snap.entries.items) |e| {
        const now: ?[]u8 = switch (try readSmallText(alloc, e.abs)) {
            .text => |content| content,
            .missing => null,
            .skip => continue,
        };
        const same = if (e.before) |b| (if (now) |n| std.mem.eql(u8, b, n) else false) else now == null;
        if (same) {
            if (now) |n| alloc.free(n);
            continue;
        }
        try out.append(alloc, .{
            .path = try alloc.dupe(u8, e.display),
            .before = if (e.before) |b| try alloc.dupe(u8, b) else null,
            .after = now,
        });
    }
    // Detectar archivos recién creados dentro de carpetas explícitamente nombradas.
    for (snap.dirs.items) |d| {
        try collectNewInDir(alloc, snap.cwd_copy, d.abs, 0, snap, &out);
    }
    return out.toOwnedSlice(alloc);
}

pub fn freeChanges(alloc: Allocator, list: []Change) void {
    for (list) |c| c.deinit(alloc);
    alloc.free(list);
}

const Token = struct {
    /// Posición en el comando (para saber si cae dentro de un heredoc).
    pos: usize = 0,
    text: []const u8,
    after_cd: bool = false,
    after_redirect: bool = false,
};

/// Palabras del comando (heredocs incluidos: ahí viven los open("x", "w")).
/// Las comillas, operadores y paréntesis separan; `>` y `tee` marcan la
/// palabra siguiente como destino de escritura y `cd` como carpeta base.
fn scanTokens(alloc: Allocator, command: []const u8) !std.ArrayList(Token) {
    var tokens: std.ArrayList(Token) = .empty;
    errdefer tokens.deinit(alloc);
    var redirect_next = false;
    var prev_word: []const u8 = "";
    var i: usize = 0;
    while (i < command.len) {
        const b = command[i];
        if (b == '>') {
            redirect_next = true;
            i += 1;
            continue;
        }
        if (b == '\'' or b == '"') {
            if (quotedSinglePath(command, i)) |quoted| {
                try tokens.append(alloc, .{
                    .pos = quoted.inner_start,
                    .text = quoted.inner,
                    .after_cd = std.mem.eql(u8, prev_word, "cd"),
                    .after_redirect = redirect_next or std.mem.eql(u8, prev_word, "tee") or std.mem.eql(u8, prev_word, "-a"),
                });
                redirect_next = false;
                prev_word = quoted.inner;
                i = quoted.end;
                continue;
            }
            i += 1;
            continue;
        }
        if (isSeparator(b)) {
            i += 1;
            continue;
        }
        const start = i;
        while (i < command.len and !isSeparator(command[i]) and command[i] != '>') i += 1;
        const word = command[start..i];
        try tokens.append(alloc, .{
            .pos = start,
            .text = word,
            .after_cd = std.mem.eql(u8, prev_word, "cd"),
            .after_redirect = redirect_next or std.mem.eql(u8, prev_word, "tee") or std.mem.eql(u8, prev_word, "-a"),
        });
        redirect_next = false;
        prev_word = word;
    }
    return tokens;
}

const QuotedToken = struct {
    inner_start: usize,
    inner: []const u8,
    end: usize,
};

fn quotedSinglePath(command: []const u8, start: usize) ?QuotedToken {
    const quote = command[start];
    const opposite: u8 = if (quote == '"') '\'' else '"';
    var j = start + 1;
    while (j < command.len) : (j += 1) {
        const c = command[j];
        if (c == quote) {
            return .{
                .inner_start = start + 1,
                .inner = command[start + 1 .. j],
                .end = j + 1,
            };
        }
        if (c == opposite or c == '\n' or c == '\r' or c == ';' or c == '|' or c == '&' or c == '<' or c == '>' or c == '(' or c == ')') {
            return null;
        }
    }
    return null;
}

fn isSeparator(b: u8) bool {
    return switch (b) {
        ' ', '\t', '\n', '\r', ';', '|', '&', '<', '(', ')', '`', '\'', '"', '=', ',', '{', '}', '[', ']' => true,
        else => false,
    };
}

fn plausiblePath(text_raw: []const u8) bool {
    const text = std.mem.trimEnd(u8, text_raw, "/");
    if (text.len == 0 or text.len > 1024) return false;
    if (text[0] == '-' or text[0] == '$' or text[0] == '~') return false;
    if (std.mem.indexOfAny(u8, text, "*?$\\:") != null) return false;
    if (std.mem.eql(u8, text, ".") or std.mem.eql(u8, text, "..")) return false;
    return true;
}

fn plausibleGlob(text: []const u8) bool {
    if (text.len == 0 or text.len > 1024) return false;
    if (text[0] == '-' or text[0] == '$' or text[0] == '~') return false;
    if (std.mem.indexOfAny(u8, text, "$\\:") != null) return false;
    const base = std.fs.path.basename(text);
    if (std.mem.indexOfAny(u8, base, "*?") == null) return false;
    if (std.fs.path.dirname(text)) |dir| {
        if (std.mem.indexOfAny(u8, dir, "*?") != null) return false;
    }
    return true;
}

fn wildcardMatch(pattern: []const u8, name: []const u8) bool {
    var pi: usize = 0;
    var ni: usize = 0;
    var star_pi: ?usize = null;
    var star_ni: usize = 0;
    while (ni < name.len) {
        if (pi < pattern.len and (pattern[pi] == '?' or pattern[pi] == name[ni])) {
            pi += 1;
            ni += 1;
        } else if (pi < pattern.len and pattern[pi] == '*') {
            star_pi = pi;
            pi += 1;
            star_ni = ni;
        } else if (star_pi) |sp| {
            pi = sp + 1;
            star_ni += 1;
            ni = star_ni;
        } else return false;
    }
    while (pi < pattern.len and pattern[pi] == '*') pi += 1;
    return pi == pattern.len;
}

const ignored_watch_dirs = [_][]const u8{
    ".git",
    "node_modules",
    ".venv",
    "venv",
    ".zig-cache",
    "zig-cache",
    "zig-out",
    "target",
    "dist",
    "build",
    ".codegraph",
    ".codegraph-shadow",
    ".thrifty",
    ".claude",
    "__pycache__",
};

fn isIgnoredDirName(name: []const u8) bool {
    if (name.len == 0) return true;
    for (ignored_watch_dirs) |ig| if (std.mem.eql(u8, name, ig)) return true;
    return false;
}

fn isWatchableDirectory(abs: []const u8) bool {
    if (abs.len <= 1 or std.mem.eql(u8, abs, "/tmp") or std.mem.eql(u8, abs, "/private/tmp")) return false;
    if (std.c.getenv("HOME")) |h| {
        if (std.mem.eql(u8, abs, std.mem.span(h))) return false;
    }
    const base = std.fs.path.basename(abs);
    if (isIgnoredDirName(base)) return false;
    var threaded: std.Io.Threaded = .init_single_threaded;
    const st = std.Io.Dir.cwd().statFile(threaded.io(), abs, .{}) catch return false;
    return st.kind == .directory;
}

fn captureGlob(alloc: Allocator, cwd: []const u8, base: []const u8, pattern_path: []const u8, snap: *Snapshot) !void {
    const pat = std.fs.path.basename(pattern_path);
    const parent_rel = std.fs.path.dirname(pattern_path) orelse ".";
    const dir_abs = try resolveIn(alloc, base, parent_rel);
    defer alloc.free(dir_abs);
    if (isIgnoredDirName(std.fs.path.basename(dir_abs))) return;
    var threaded: std.Io.Threaded = .init_single_threaded;
    const io = threaded.io();
    var dir = std.Io.Dir.cwd().openDir(io, dir_abs, .{ .iterate = true }) catch return;
    defer dir.close(io);
    var it = dir.iterate();
    while (snap.entries.items.len < max_watched) {
        const entry = (it.next(io) catch break) orelse break;
        if (entry.kind != .file) continue;
        if (entry.name.len > 0 and entry.name[0] == '.' and pat[0] != '.') continue;
        if (!wildcardMatch(pat, entry.name)) continue;
        const abs = try std.fs.path.join(alloc, &.{ dir_abs, entry.name });
        if (snap.has(abs)) {
            alloc.free(abs);
            continue;
        }
        switch (try readSmallText(alloc, abs)) {
            .text => |content| try snap.entries.append(alloc, .{ .abs = abs, .display = try displayPath(alloc, cwd, abs), .before = content }),
            .missing, .skip => alloc.free(abs),
        }
    }
}

fn captureDirectoryTree(alloc: Allocator, cwd: []const u8, dir_abs: []const u8, depth: u8, snap: *Snapshot) !void {
    if (depth > 4 or snap.entries.items.len >= max_watched) return;
    var threaded: std.Io.Threaded = .init_single_threaded;
    const io = threaded.io();
    var dir = std.Io.Dir.cwd().openDir(io, dir_abs, .{ .iterate = true }) catch return;
    defer dir.close(io);
    var it = dir.iterate();
    while (snap.entries.items.len < max_watched) {
        const entry = (it.next(io) catch break) orelse break;
        if (isIgnoredDirName(entry.name)) continue;
        const child_abs = try std.fs.path.join(alloc, &.{ dir_abs, entry.name });
        if (entry.kind == .directory) {
            defer alloc.free(child_abs);
            try captureDirectoryTree(alloc, cwd, child_abs, depth + 1, snap);
        } else if (entry.kind == .file) {
            if (snap.has(child_abs)) {
                alloc.free(child_abs);
                continue;
            }
            switch (try readSmallText(alloc, child_abs)) {
                .text => |content| try snap.entries.append(alloc, .{ .abs = child_abs, .display = try displayPath(alloc, cwd, child_abs), .before = content }),
                .missing, .skip => alloc.free(child_abs),
            }
        } else {
            alloc.free(child_abs);
        }
    }
}

fn collectNewInDir(alloc: Allocator, cwd: []const u8, dir_abs: []const u8, depth: u8, snap: *const Snapshot, out: *std.ArrayList(Change)) !void {
    if (depth > 4 or out.items.len >= max_watched) return;
    var threaded: std.Io.Threaded = .init_single_threaded;
    const io = threaded.io();
    var dir = std.Io.Dir.cwd().openDir(io, dir_abs, .{ .iterate = true }) catch return;
    defer dir.close(io);
    var it = dir.iterate();
    while (out.items.len < max_watched) {
        const entry = (it.next(io) catch break) orelse break;
        if (isIgnoredDirName(entry.name)) continue;
        const child_abs = try std.fs.path.join(alloc, &.{ dir_abs, entry.name });
        defer alloc.free(child_abs);
        if (entry.kind == .directory) {
            try collectNewInDir(alloc, cwd, child_abs, depth + 1, snap, out);
        } else if (entry.kind == .file and !snap.has(child_abs)) {
            switch (try readSmallText(alloc, child_abs)) {
                .text => |content| try out.append(alloc, .{
                    .path = try displayPath(alloc, cwd, child_abs),
                    .before = null,
                    .after = content,
                }),
                .missing, .skip => {},
            }
        }
    }
}

fn hasExtension(text: []const u8) bool {
    const ext = std.fs.path.extension(std.fs.path.basename(text));
    if (ext.len < 2 or ext.len > 9) return false;
    for (ext[1..]) |c| if (!std.ascii.isAlphanumeric(c)) return false;
    return true;
}

/// `text` dentro de `base` (ya resuelta: el cwd o un `cd` del comando).
fn resolveIn(alloc: Allocator, base: []const u8, text_raw: []const u8) ![]u8 {
    const text = std.mem.trimEnd(u8, text_raw, "/");
    if (text.len == 0) return alloc.dupe(u8, base);
    if (std.fs.path.isAbsolute(text)) return alloc.dupe(u8, text);
    return std.fs.path.resolve(alloc, &.{ base, text });
}

fn resolve(alloc: Allocator, cwd: []const u8, base: []const u8, text: []const u8) ![]u8 {
    if (std.fs.path.isAbsolute(text)) return alloc.dupe(u8, text);
    const root = if (base.ptr == cwd.ptr or std.fs.path.isAbsolute(base)) base else try std.fs.path.join(alloc, &.{ cwd, base });
    defer if (root.ptr != base.ptr) alloc.free(root);
    return std.fs.path.resolve(alloc, &.{ root, text });
}

fn displayPath(alloc: Allocator, cwd: []const u8, abs: []const u8) ![]u8 {
    if (cwd.len > 0 and std.mem.startsWith(u8, abs, cwd) and abs.len > cwd.len + 1 and abs[cwd.len] == '/') {
        return alloc.dupe(u8, abs[cwd.len + 1 ..]);
    }
    return alloc.dupe(u8, abs);
}

const ReadResult = union(enum) { text: []u8, missing, skip };

/// Lee el archivo si es texto chico. `skip` cubre carpetas, binarios,
/// archivos grandes y cualquier error que no sea "no existe".
fn readSmallText(alloc: Allocator, abs: []const u8) !ReadResult {
    var threaded: std.Io.Threaded = .init_single_threaded;
    const io = threaded.io();
    // Solo archivos regulares: leer /dev/stdin, una tty o un FIFO que el
    // comando nombre bloquearía la TUI esperando datos que nunca llegan.
    const info = std.Io.Dir.cwd().statFile(io, abs, .{}) catch |err| return switch (err) {
        error.FileNotFound => .missing,
        else => .skip,
    };
    if (info.kind != .file or info.size > max_file_bytes) return .skip;
    const content = std.Io.Dir.cwd().readFileAlloc(io, abs, alloc, .limited(max_file_bytes)) catch |err| return switch (err) {
        error.FileNotFound => .missing,
        error.OutOfMemory => error.OutOfMemory,
        else => .skip,
    };
    if (std.mem.indexOfScalar(u8, content[0..@min(content.len, 8192)], 0) != null) {
        alloc.free(content);
        return .skip;
    }
    return .{ .text = content };
}

fn parentExists(alloc: Allocator, abs: []const u8) bool {
    _ = alloc;
    const parent = std.fs.path.dirname(abs) orelse return false;
    var threaded: std.Io.Threaded = .init_single_threaded;
    const io = threaded.io();
    var dir = std.Io.Dir.cwd().openDir(io, parent, .{}) catch return false;
    dir.close(io);
    return true;
}

test "edit_watch: expande globs (src/*.zig) y directorios (zig fmt src/) detectando ediciones y archivos nuevos" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var threaded: std.Io.Threaded = .init_single_threaded;
    const io = threaded.io();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    const src_dir = try std.fmt.allocPrint(a, "{s}/src", .{root});
    try std.Io.Dir.cwd().createDirPath(io, src_dir);
    const f1 = try std.fmt.allocPrint(a, "{s}/uno.zig", .{src_dir});
    const f2 = try std.fmt.allocPrint(a, "{s}/dos.zig", .{src_dir});
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = f1, .data = "const x=1;\n" });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = f2, .data = "const y=2;\n" });

    // 1) Glob src/*.zig
    var snap_glob = try capture(a, root, "sed -i '' 's/const/pub const/' src/*.zig");
    defer snap_glob.deinit(a);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = f1, .data = "pub const x=1;\n" });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = f2, .data = "pub const y=2;\n" });
    const ch_glob = try changes(a, &snap_glob);
    defer freeChanges(a, ch_glob);
    try std.testing.expectEqual(@as(usize, 2), ch_glob.len);

    // 2) Directorio explícito `src/` (ej. zig fmt src/ o generador)
    var snap_dir = try capture(a, root, "zig fmt src/");
    defer snap_dir.deinit(a);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = f1, .data = "pub const x = 1;\n" });
    const f3 = try std.fmt.allocPrint(a, "{s}/generado.zig", .{src_dir});
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = f3, .data = "pub const z = 3;\n" });
    const ch_dir = try changes(a, &snap_dir);
    defer freeChanges(a, ch_dir);
    try std.testing.expectEqual(@as(usize, 2), ch_dir.len);
}
