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
pub const max_watched: usize = 24;
pub const max_file_bytes: usize = 1 << 20;

const Entry = struct {
    abs: []u8,
    display: []u8,
    /// Contenido antes del comando; null si el archivo todavía no existía.
    before: ?[]u8,
};

pub const Snapshot = struct {
    entries: std.ArrayList(Entry) = .empty,

    pub fn deinit(self: *Snapshot, alloc: Allocator) void {
        for (self.entries.items) |e| {
            alloc.free(e.abs);
            alloc.free(e.display);
            if (e.before) |b| alloc.free(b);
        }
        self.entries.deinit(alloc);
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
    var snap: Snapshot = .{};
    errdefer snap.deinit(alloc);
    var tokens = try scanTokens(alloc, command);
    defer tokens.deinit(alloc);

    var bases: std.ArrayList([]const u8) = .empty;
    defer bases.deinit(alloc);
    try bases.append(alloc, cwd);
    for (tokens.items) |t| if (t.after_cd) try bases.append(alloc, t.text);

    for (tokens.items) |t| {
        if (snap.entries.items.len >= max_watched) break;
        if (t.after_cd or !plausiblePath(t.text)) continue;
        for (bases.items) |base| {
            const abs = try resolve(alloc, cwd, base, t.text);
            if (snap.has(abs)) {
                alloc.free(abs);
                break;
            }
            switch (try readSmallText(alloc, abs)) {
                .text => |content| {
                    try snap.entries.append(alloc, .{ .abs = abs, .display = try displayPath(alloc, cwd, abs), .before = content });
                    break;
                },
                .missing => {
                    const creatable = (t.after_redirect or hasExtension(t.text)) and parentExists(alloc, abs);
                    if (creatable and base.ptr == cwd.ptr) {
                        try snap.entries.append(alloc, .{ .abs = abs, .display = try displayPath(alloc, cwd, abs), .before = null });
                        break;
                    }
                    alloc.free(abs);
                },
                .skip => {
                    alloc.free(abs);
                    break;
                },
            }
        }
    }
    return snap;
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
    return out.toOwnedSlice(alloc);
}

pub fn freeChanges(alloc: Allocator, list: []Change) void {
    for (list) |c| c.deinit(alloc);
    alloc.free(list);
}

const Token = struct {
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
        if (isSeparator(b)) {
            i += 1;
            continue;
        }
        const start = i;
        while (i < command.len and !isSeparator(command[i]) and command[i] != '>') i += 1;
        const word = command[start..i];
        try tokens.append(alloc, .{
            .text = word,
            .after_cd = std.mem.eql(u8, prev_word, "cd"),
            .after_redirect = redirect_next or std.mem.eql(u8, prev_word, "tee") or std.mem.eql(u8, prev_word, "-a"),
        });
        redirect_next = false;
        prev_word = word;
    }
    return tokens;
}

fn isSeparator(b: u8) bool {
    return switch (b) {
        ' ', '\t', '\n', '\r', ';', '|', '&', '<', '(', ')', '`', '\'', '"', '=', ',', '{', '}', '[', ']' => true,
        else => false,
    };
}

fn plausiblePath(text: []const u8) bool {
    if (text.len == 0 or text.len > 1024) return false;
    if (text[0] == '-' or text[0] == '$' or text[0] == '~') return false;
    if (std.mem.indexOfAny(u8, text, "*?$\\:") != null) return false;
    if (std.mem.eql(u8, text, ".") or std.mem.eql(u8, text, "..") or std.mem.endsWith(u8, text, "/")) return false;
    // Flags pegadas (s/a/b/, 1,10p) y palabras sueltas sin forma de ruta:
    // la palabra sin "/" ni "." solo cuenta si existe (Makefile, LICENSE).
    return true;
}

fn hasExtension(text: []const u8) bool {
    const ext = std.fs.path.extension(std.fs.path.basename(text));
    if (ext.len < 2 or ext.len > 9) return false;
    for (ext[1..]) |c| if (!std.ascii.isAlphanumeric(c)) return false;
    return true;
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
    var threaded = std.Io.Threaded.init(alloc, .{});
    defer threaded.deinit();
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
    const parent = std.fs.path.dirname(abs) orelse return false;
    var threaded = std.Io.Threaded.init(alloc, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var dir = std.Io.Dir.cwd().openDir(io, parent, .{}) catch return false;
    dir.close(io);
    return true;
}
