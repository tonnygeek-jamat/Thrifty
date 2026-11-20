//! AIDER F2 — mapas de los archivos que nombra el usuario (2026-11-01).
//!
//! aider agrega al chat los archivos que el usuario menciona. Aquí, con la
//! bandera AIDER encendida, cuando el mensaje del usuario nombra un archivo
//! largo (≥ `min_lines` líneas) del proyecto, la nota del arnés de ese turno
//! lleva su mapa de Grepy (símbolos con número de línea): el modelo lee solo
//! las líneas que necesita en vez de descubrir la forma del archivo a
//! pedazos. Para no chocar con Grepy, un `graph <archivo>` posterior sobre
//! el MISMO contenido contesta con `alreadyAboveNote` (ver `AttachedMaps`).
//!
//! Módulo PURO salvo `FsResolver` (que solo lee el disco). Lo que hace el
//! integrador (app.zig):
//!   1. `extractCandidates(mensaje)` → `resolve(cwd, candidatos, resolver)`
//!      → rutas relativas al proyecto (a lo más `max_files`).
//!   2. Por cada una con ≥ `min_lines` líneas: el mapa con
//!      `grepy_read.formatFullMap` y `renderAttachment` en la nota del turno;
//!      `AttachedMaps.record(clave, contenido, turno)`.
//!   3. En un `graph <archivo>` con `AttachedMaps.isAbove(...)`:
//!      `alreadyAboveNote` en vez del mapa.
//!
//! Texto que lee el modelo: inglés, corto. Comentarios: español.
const std = @import("std");
const io_mod = @import("../tui/shared/io.zig");
const workspace_walk = @import("../tui/workspace/workspace_walk.zig");

const Allocator = std.mem.Allocator;

/// Solo se adjunta el mapa de archivos de al menos estas líneas.
pub const min_lines: usize = 200;
/// Mapas adjuntos por mensaje del usuario (en orden de mención).
pub const max_files: usize = 2;
/// Candidatos que se sacan de un mensaje (un pegado enorme no dispara
/// cientos de búsquedas).
pub const max_candidates: usize = 32;
/// Entradas que recorre `FsResolver` buscando un nombre suelto.
pub const max_walk_entries: usize = 20_000;
/// Un token más largo que esto no es una ruta que alguien escriba.
const max_token_len: usize = 512;

// ---------------------------------------------------------------------------
// 1. Candidatos en el mensaje del usuario.
// ---------------------------------------------------------------------------

pub const Kind = enum {
    /// Lleva '/' (relativa, `./x`, o absoluta): se prueba tal cual.
    path,
    /// Nombre suelto (`grepy.zig`): se busca en el proyecto.
    basename,
};

pub const Candidate = struct {
    /// Normalizada: sin `./`, sin `//`, sin sufijo `:línea`.
    text: []const u8,
    kind: Kind,
};

/// Extensiones de código que hacen candidato a un nombre suelto (sin '/').
const code_extensions = [_][]const u8{
    "zig",  "rs",     "ts",   "tsx",   "js",    "jsx",  "mjs", "cjs",
    "py",   "go",     "java", "kt",    "swift", "c",    "h",   "cc",
    "cpp",  "hpp",    "cs",   "rb",    "php",   "lua",  "sh",  "md",
    "yaml", "yml",    "toml", "json",  "sql",   "html", "css", "scss",
    "vue",  "svelte", "dart", "scala", "ex",    "exs",
};

/// Nombres de tecnologías que parecen archivos ("Node.js").
const tech_names = [_][]const u8{
    "node.js",     "vue.js",     "next.js",   "nuxt.js",  "react.js",
    "express.js",  "three.js",   "d3.js",     "chart.js", "ember.js",
    "backbone.js", "angular.js", "alpine.js", "nest.js",  "p5.js",
    "solid.js",    "deno.js",    "bun.js",
};

/// Separadores ASCII: un token (ruta o nombre) nunca los contiene.
fn asciiSeparator(c: u8) bool {
    return switch (c) {
        ' ', '\t', '\n', '\r', 0x0b, 0x0c, 0 => true,
        '`', '"', '\'', '(', ')', '[', ']', '{', '}', '<', '>' => true,
        ',', ';', '|', '*', '=', '&' => true,
        else => false,
    };
}

/// Puntuación y espacios Unicode que rodean rutas en prosa (español:
/// ¿ ¡ « » “ ” …; también rayas, espacios raros y la puntuación de ancho
/// completo).
fn unicodeSeparator(cp: u21) bool {
    return switch (cp) {
        0x00A0, 0x00A1, 0x00AB, 0x00BB, 0x00BF => true,
        0x2000...0x200B, 0x2013, 0x2014, 0x2018, 0x2019, 0x201C, 0x201D => true,
        0x2026, 0x2028, 0x2029, 0x202F, 0x2039, 0x203A, 0x205F => true,
        0x3000, 0x3001, 0x3002, 0x300C, 0x300D, 0xFEFF => true,
        0xFF01, 0xFF08, 0xFF09, 0xFF0C, 0xFF1A, 0xFF1B, 0xFF1F => true,
        else => false,
    };
}

/// Bytes del separador que empieza en `i` (0 = no es separador). Un byte
/// UTF-8 inválido cuenta como separador de 1 byte: nunca se corta a media
/// secuencia ni se arma un token con basura.
fn separatorLen(text: []const u8, i: usize) usize {
    const c = text[i];
    if (c < 0x80) return if (asciiSeparator(c)) 1 else 0;
    const n = std.unicode.utf8ByteSequenceLength(c) catch return 1;
    if (i + n > text.len) return 1;
    const cp = std.unicode.utf8Decode(text[i .. i + n]) catch return 1;
    return if (unicodeSeparator(cp)) n else 0;
}

/// Largo del carácter (no separador) que empieza en `i`.
fn charLen(text: []const u8, i: usize) usize {
    const c = text[i];
    if (c < 0x80) return 1;
    const n = std.unicode.utf8ByteSequenceLength(c) catch return 1;
    return @min(@as(usize, n), text.len - i);
}

/// Referencias a archivos en `text`, sin duplicados (misma clase y texto) y
/// en el orden de la primera mención, a lo más `max_candidates`. Todo queda
/// en `a` (liberar con `freeCandidates`).
pub fn extractCandidates(a: Allocator, text: []const u8) ![]Candidate {
    var out: std.ArrayList(Candidate) = .empty;
    errdefer {
        for (out.items) |c| a.free(c.text);
        out.deinit(a);
    }
    var i: usize = 0;
    while (i < text.len and out.items.len < max_candidates) {
        const s = separatorLen(text, i);
        if (s > 0) {
            i += s;
            continue;
        }
        const start = i;
        while (i < text.len and separatorLen(text, i) == 0) i += charLen(text, i);
        const cand = (try candidateFrom(a, text[start..i])) orelse continue;
        if (containsCandidate(out.items, cand)) {
            a.free(cand.text);
            continue;
        }
        out.append(a, cand) catch |e| {
            a.free(cand.text);
            return e;
        };
    }
    return out.toOwnedSlice(a);
}

pub fn freeCandidates(a: Allocator, cands: []const Candidate) void {
    for (cands) |c| a.free(c.text);
    a.free(cands);
}

fn containsCandidate(list: []const Candidate, c: Candidate) bool {
    for (list) |x| {
        if (x.kind == c.kind and std.mem.eql(u8, x.text, c.text)) return true;
    }
    return false;
}

/// Puntuación que se quita al final de un token ("src/x.zig." "¿…zig?").
const trailing_punct = ".,;:!?";
/// …y al principio (`@src/x.zig` al estilo de las menciones).
const leading_punct = "@:!?";

fn candidateFrom(a: Allocator, raw: []const u8) !?Candidate {
    var t = raw;
    while (t.len > 0 and std.mem.indexOfScalar(u8, leading_punct, t[0]) != null) t = t[1..];
    t = std.mem.trimEnd(u8, t, trailing_punct);
    if (t.len == 0 or t.len > max_token_len) return null;
    if (urlish(t)) return null;
    t = std.mem.trimEnd(u8, stripLineSuffix(t), trailing_punct);
    if (t.len == 0) return null;
    for (t) |c| if (!pathByte(c)) return null;
    if (std.mem.indexOfScalar(u8, t, '/') != null) return pathCandidate(a, t);
    return basenameCandidate(a, t);
}

/// URLs y dominios: nunca son archivos del proyecto.
fn urlish(t: []const u8) bool {
    if (std.mem.indexOf(u8, t, "://") != null) return true;
    const prefixes = [_][]const u8{ "www.", "mailto:", "data:" };
    for (prefixes) |p| {
        if (t.len >= p.len and std.ascii.eqlIgnoreCase(t[0..p.len], p)) return true;
    }
    return false;
}

/// Quita `:120`, `:120:5`, `:10-20` y `#L12`, `#L12-L30` del final.
fn stripLineSuffix(t: []const u8) []const u8 {
    var out = t;
    if (std.mem.lastIndexOfScalar(u8, out, '#')) |h| {
        if (lineSpec(out[h + 1 ..], true)) out = out[0..h];
    }
    if (std.mem.indexOfScalar(u8, out, ':')) |c| {
        if (lineSpec(out[c + 1 ..], false)) out = out[0..c];
    }
    return out;
}

fn lineSpec(s: []const u8, allow_l: bool) bool {
    if (s.len == 0) return false;
    if (!(std.ascii.isDigit(s[0]) or (allow_l and s[0] == 'L'))) return false;
    var digit = false;
    for (s) |c| {
        if (std.ascii.isDigit(c)) {
            digit = true;
        } else if (!(c == ':' or c == '-' or c == ',' or (allow_l and c == 'L'))) {
            return false;
        }
    }
    return digit;
}

/// Bytes que puede tener una ruta escrita en prosa. Los no ASCII (ya
/// validados como UTF-8 y no separadores) se aceptan: `docs/diseño.md`.
fn pathByte(c: u8) bool {
    if (c >= 0x80) return true;
    if (std.ascii.isAlphanumeric(c)) return true;
    return switch (c) {
        '_', '-', '.', '/', '+', '@', '~' => true,
        else => false,
    };
}

/// El último componente termina en una extensión: letra inicial, 1–12
/// alfanuméricos ASCII (`.zig`, `.proto`; nunca `2.5`, `v1.2`).
fn hasFileExtension(name: []const u8) bool {
    const dot = std.mem.lastIndexOfScalar(u8, name, '.') orelse return false;
    if (dot == 0 or dot + 1 >= name.len) return false;
    const ext = name[dot + 1 ..];
    if (ext.len > 12 or !std.ascii.isAlphabetic(ext[0])) return false;
    for (ext) |c| if (!std.ascii.isAlphanumeric(c)) return false;
    return true;
}

fn pathCandidate(a: Allocator, t: []const u8) !?Candidate {
    // `~/x` es del home, no del proyecto (y no se expande aquí).
    if (t[0] == '~') return null;
    const absolute = t[0] == '/';
    var parts: std.ArrayList([]const u8) = .empty;
    defer parts.deinit(a);
    var it = std.mem.splitScalar(u8, t, '/');
    while (it.next()) |p| {
        if (p.len == 0 or std.mem.eql(u8, p, ".")) continue;
        if (std.mem.eql(u8, p, "..")) return null;
        try parts.append(a, p);
    }
    if (parts.items.len == 0) return null;
    if (!hasFileExtension(parts.items[parts.items.len - 1])) return null;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    if (absolute) try out.append(a, '/');
    for (parts.items, 0..) |p, i| {
        if (i > 0) try out.append(a, '/');
        try out.appendSlice(a, p);
    }
    return .{ .text = try out.toOwnedSlice(a), .kind = .path };
}

fn basenameCandidate(a: Allocator, t: []const u8) !?Candidate {
    if (std.mem.indexOf(u8, t, "..") != null) return null;
    // Correos y respaldos no son archivos que alguien nombre así.
    if (std.mem.indexOfScalar(u8, t, '@') != null or std.mem.indexOfScalar(u8, t, '~') != null) return null;
    const dot = std.mem.lastIndexOfScalar(u8, t, '.') orelse return null;
    if (dot == 0 or dot + 1 >= t.len) return null;
    const stem = t[0..dot];
    if (!codeExtension(t[dot + 1 ..])) return null;
    if (!hasLetter(stem) or versionLike(stem)) return null;
    for (tech_names) |n| if (std.ascii.eqlIgnoreCase(t, n)) return null;
    return .{ .text = try a.dupe(u8, t), .kind = .basename };
}

fn codeExtension(ext: []const u8) bool {
    for (code_extensions) |e| if (std.ascii.eqlIgnoreCase(ext, e)) return true;
    return false;
}

fn hasLetter(s: []const u8) bool {
    for (s) |c| if (std.ascii.isAlphabetic(c) or c >= 0x80) return true;
    return false;
}

/// `v2.0.1`, `1.2`: una versión, no el nombre de un archivo.
fn versionLike(stem: []const u8) bool {
    var s = stem;
    if (s.len > 0 and (s[0] == 'v' or s[0] == 'V')) s = s[1..];
    if (s.len == 0) return false;
    var digit = false;
    for (s) |c| {
        if (std.ascii.isDigit(c)) {
            digit = true;
        } else if (c != '.') return false;
    }
    return digit;
}

// ---------------------------------------------------------------------------
// 2. De candidatos a rutas del proyecto.
// ---------------------------------------------------------------------------

/// Cómo el integrador mira el proyecto. Las rutas son relativas al cwd del
/// proyecto, ya normalizadas (sin `.`, `..` ni componentes vacíos).
pub const Resolver = struct {
    ctx: *anyopaque,
    /// `rel` es un archivo regular del proyecto (un symlink que sale del
    /// proyecto no cuenta).
    exists: *const fn (ctx: *anyopaque, rel: []const u8) bool,
    /// La ÚNICA ruta relativa del proyecto cuyo último componente es `name`
    /// (en `a`, la libera quien llama); null si no hay o hay varias. Lo que
    /// devuelva se vuelve a validar (`exists`, sin `..`, mismo nombre).
    findBasename: *const fn (ctx: *anyopaque, a: Allocator, name: []const u8) anyerror!?[]const u8,
};

/// Rutas relativas al proyecto, en orden de mención, sin duplicados, a lo
/// más `max`. `cwd` es el directorio del proyecto tal como lo ve el usuario
/// (absoluto): una ruta absoluta vale solo si está debajo, y se vuelve
/// relativa. Un nombre suelto: primero en la raíz (gana), si no la
/// coincidencia única de `findBasename`. Una ruta relativa que no existe
/// (`tui/app.zig`) vale si el único archivo con ese nombre termina en ella.
/// Todo queda en `a` (liberar con `freePaths`).
pub fn resolve(a: Allocator, cwd: []const u8, candidates: []const Candidate, r: Resolver, max: usize) ![][]const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (out.items) |p| a.free(p);
        out.deinit(a);
    }
    for (candidates) |c| {
        if (out.items.len >= max) break;
        const got = switch (c.kind) {
            .path => try resolvePath(a, cwd, c.text, r),
            .basename => try resolveBasename(a, c.text, r),
        } orelse continue;
        if (containsStr(out.items, got)) {
            a.free(got);
            continue;
        }
        out.append(a, got) catch |e| {
            a.free(got);
            return e;
        };
    }
    return out.toOwnedSlice(a);
}

pub fn freePaths(a: Allocator, paths: []const []const u8) void {
    for (paths) |p| a.free(p);
    a.free(paths);
}

fn containsStr(list: []const []const u8, s: []const u8) bool {
    for (list) |x| if (std.mem.eql(u8, x, s)) return true;
    return false;
}

fn resolvePath(a: Allocator, cwd: []const u8, text: []const u8, r: Resolver) !?[]const u8 {
    if (text.len > 0 and text[0] == '/') {
        const rel = relativeTo(cwd, text) orelse return null;
        if (!safeRelative(rel) or !r.exists(r.ctx, rel)) return null;
        return try a.dupe(u8, rel);
    }
    if (!safeRelative(text)) return null;
    if (r.exists(r.ctx, text)) return try a.dupe(u8, text);
    // Ruta parcial: el único archivo con ese nombre, si termina en ella.
    if (std.mem.indexOfScalar(u8, text, '/') == null) return null;
    const name = lastComponent(text);
    const found = (try r.findBasename(r.ctx, a, name)) orelse return null;
    if (acceptFound(found, name, r) and endsWithComponents(found, text)) return found;
    a.free(found);
    return null;
}

fn resolveBasename(a: Allocator, name: []const u8, r: Resolver) !?[]const u8 {
    if (!safeRelative(name) or std.mem.indexOfScalar(u8, name, '/') != null) return null;
    // En la raíz gana (`build.zig`): sin búsqueda.
    if (r.exists(r.ctx, name)) return try a.dupe(u8, name);
    const found = (try r.findBasename(r.ctx, a, name)) orelse return null;
    if (acceptFound(found, name, r)) return found;
    a.free(found);
    return null;
}

/// Lo que devuelve `findBasename` no se cree a ciegas.
fn acceptFound(found: []const u8, name: []const u8, r: Resolver) bool {
    if (!safeRelative(found)) return false;
    if (!std.mem.eql(u8, lastComponent(found), name)) return false;
    return r.exists(r.ctx, found);
}

fn lastComponent(p: []const u8) []const u8 {
    const i = std.mem.lastIndexOfScalar(u8, p, '/') orelse return p;
    return p[i + 1 ..];
}

/// `found` termina en `suffix` en una frontera de componente.
fn endsWithComponents(found: []const u8, suffix: []const u8) bool {
    if (found.len <= suffix.len or !std.mem.endsWith(u8, found, suffix)) return false;
    return found[found.len - suffix.len - 1] == '/';
}

/// `abs` relativa a `cwd` (absoluto), o null si no está debajo.
fn relativeTo(cwd: []const u8, abs: []const u8) ?[]const u8 {
    if (cwd.len == 0 or cwd[0] != '/') return null;
    const root = std.mem.trimEnd(u8, cwd, "/");
    if (abs.len <= root.len + 1 or !std.mem.startsWith(u8, abs, root)) return null;
    if (abs[root.len] != '/') return null;
    return abs[root.len + 1 ..];
}

/// Relativa, normalizada y sin salir del proyecto: ni `/` inicial, ni `.`,
/// `..` o componentes vacíos, ni NUL ni `\`.
pub fn safeRelative(rel: []const u8) bool {
    if (rel.len == 0 or rel[0] == '/') return false;
    if (std.mem.indexOfScalar(u8, rel, 0) != null) return false;
    if (std.mem.indexOfScalar(u8, rel, '\\') != null) return false;
    var it = std.mem.splitScalar(u8, rel, '/');
    while (it.next()) |p| {
        if (p.len == 0 or std.mem.eql(u8, p, ".") or std.mem.eql(u8, p, "..")) return false;
    }
    return true;
}

// ---------------------------------------------------------------------------
// 3. El resolver sobre un directorio real.
// ---------------------------------------------------------------------------

/// Resolver sobre el disco. `exists`: archivo regular cuyo realpath queda
/// bajo el realpath de la raíz (un symlink que escapa no cuenta).
/// `findBasename`: recorrido en anchura, acotado a `max_entries` entradas,
/// que salta las carpetas de `workspace_walk.excluded_directories` (.git,
/// node_modules, target, zig-out, .zig-cache, dist, build…), no sigue
/// symlinks (ni de carpeta ni de archivo) y da null si hay más de una
/// coincidencia o si el tope no alcanzó para recorrer todo (no se adivina).
/// No lee .gitignore: si el integrador tiene el índice de Grepy, puede
/// poner su propio `findBasename`.
pub const FsResolver = struct {
    alloc: Allocator,
    /// realpath de la raíz del proyecto.
    root_real: []const u8,
    max_entries: usize = max_walk_entries,
    /// Recorridos del árbol hechos. Todos los nombres de una resolución
    /// salen de UN recorrido (revisión 2026-11-01, F2-submit-latency: una
    /// traza pegada hacía un recorrido por marco antes de pintar el prompt).
    walks: usize = 0,
    index: ?Index = null,

    /// Nombre de archivo → su única ruta relativa (null = más de una), del
    /// último recorrido. `complete = false`: el tope no alcanzó (no se
    /// adivina nada). Se rehace si cambia `max_entries`.
    const Index = struct {
        arena: std.heap.ArenaAllocator,
        names: std.StringHashMapUnmanaged(?[]const u8) = .empty,
        complete: bool = true,
        max_entries: usize,
    };

    pub fn init(alloc: Allocator, root: []const u8) !FsResolver {
        return .{ .alloc = alloc, .root_real = try io_mod.realpathAlloc(alloc, root) };
    }

    pub fn deinit(self: *FsResolver) void {
        if (self.index) |*idx| idx.arena.deinit();
        self.alloc.free(self.root_real);
        self.* = undefined;
    }

    pub fn resolver(self: *FsResolver) Resolver {
        return .{ .ctx = self, .exists = fsExists, .findBasename = fsFindBasename };
    }

    pub fn isFile(self: *const FsResolver, rel: []const u8) bool {
        if (!safeRelative(rel)) return false;
        const joined = std.fmt.allocPrint(self.alloc, "{s}/{s}", .{ self.root_real, rel }) catch return false;
        defer self.alloc.free(joined);
        const real = io_mod.realpathAlloc(self.alloc, joined) catch return false;
        defer self.alloc.free(real);
        if (!under(self.root_real, real)) return false;
        const st = std.Io.Dir.cwd().statFile(io_mod.getIo(), real, .{}) catch return false;
        return st.kind == .file;
    }

    pub fn find(self: *FsResolver, a: Allocator, name: []const u8) !?[]const u8 {
        if (name.len == 0 or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return null;
        if (std.mem.indexOfScalar(u8, name, '/') != null or std.mem.indexOfScalar(u8, name, 0) != null) return null;
        const idx = try self.ensureIndex();
        if (!idx.complete) return null;
        const hit = idx.names.get(name) orelse return null;
        const path = hit orelse return null;
        return try a.dupe(u8, path);
    }

    fn ensureIndex(self: *FsResolver) !*Index {
        if (self.index) |*idx| {
            if (idx.max_entries == self.max_entries) return idx;
            idx.arena.deinit();
            self.index = null;
        }
        self.index = .{ .arena = std.heap.ArenaAllocator.init(self.alloc), .max_entries = self.max_entries };
        const idx = &self.index.?;
        errdefer {
            idx.arena.deinit();
            self.index = null;
        }
        self.walks += 1;
        try self.walk(idx);
        return idx;
    }

    /// Recorrido en anchura desde la raíz: cada archivo regular a su nombre.
    fn walk(self: *FsResolver, idx: *Index) !void {
        const arena = idx.arena.allocator();
        const io = io_mod.getIo();
        var root_dir = std.Io.Dir.cwd().openDir(io, self.root_real, .{ .iterate = true }) catch {
            idx.complete = false;
            return;
        };
        defer root_dir.close(io);
        var queue: std.ArrayList([]const u8) = .empty;
        try queue.append(arena, "");
        var seen: usize = 0;
        var head: usize = 0;
        while (head < queue.items.len) : (head += 1) {
            const rel_dir = queue.items[head];
            const nested = rel_dir.len > 0;
            var dir = if (!nested)
                root_dir
            else
                root_dir.openDir(io, rel_dir, .{ .iterate = true, .follow_symlinks = false }) catch continue;
            defer if (nested) dir.close(io);
            var it = dir.iterate();
            while (it.next(io) catch null) |entry| {
                seen += 1;
                if (seen > self.max_entries) {
                    idx.complete = false;
                    return;
                }
                switch (entry.kind) {
                    .directory => {
                        if (workspace_walk.excludedDirectory(entry.name)) continue;
                        try queue.append(arena, try joinRel(arena, rel_dir, entry.name));
                    },
                    .file => {
                        const gop = try idx.names.getOrPut(arena, entry.name);
                        if (gop.found_existing) {
                            gop.value_ptr.* = null;
                        } else {
                            gop.key_ptr.* = try arena.dupe(u8, entry.name);
                            gop.value_ptr.* = try joinRel(arena, rel_dir, entry.name);
                        }
                    },
                    else => {},
                }
            }
        }
    }
};

fn fsExists(ctx: *anyopaque, rel: []const u8) bool {
    const self: *FsResolver = @ptrCast(@alignCast(ctx));
    return self.isFile(rel);
}

fn fsFindBasename(ctx: *anyopaque, a: Allocator, name: []const u8) anyerror!?[]const u8 {
    const self: *FsResolver = @ptrCast(@alignCast(ctx));
    return self.find(a, name);
}

/// `p` está debajo de `root` (ambos absolutos y resueltos).
fn under(root: []const u8, p: []const u8) bool {
    if (std.mem.eql(u8, root, "/")) return p.len > 1 and p[0] == '/';
    return p.len > root.len and std.mem.startsWith(u8, p, root) and p[root.len] == '/';
}

fn joinRel(a: Allocator, dir: []const u8, name: []const u8) ![]const u8 {
    if (dir.len == 0) return a.dupe(u8, name);
    return std.fmt.allocPrint(a, "{s}/{s}", .{ dir, name });
}

// ---------------------------------------------------------------------------
// 4. Lo que lee el modelo.
// ---------------------------------------------------------------------------

/// Bloque de la nota del turno para un archivo nombrado. `map_text` es la
/// salida de `grepy_read.formatFullMap` (va tal cual, sin los saltos del
/// final).
pub fn renderAttachment(a: Allocator, rel_path: []const u8, total_lines: usize, map_text: []const u8) ![]u8 {
    const body = std.mem.trimEnd(u8, map_text, "\n");
    return std.fmt.allocPrint(
        a,
        "You named {s} ({d} lines). Its Grepy map (symbols with line numbers) is below; read only the lines you need:\n{s}",
        .{ rel_path, total_lines, body },
    );
}

/// Respuesta a `graph <archivo>` cuando su mapa ya está arriba con el mismo
/// contenido.
pub fn alreadyAboveNote(a: Allocator, rel_path: []const u8) ![]u8 {
    return std.fmt.allocPrint(
        a,
        "The Grepy map of {s} is already above (attached to the user's message; the file is unchanged). Read only the lines you need: sed -n 'A,Bp' {s}",
        .{ rel_path, rel_path },
    );
}

/// Lo que tiene que quedar del presupuesto de graph para adjuntar otro mapa
/// en el mismo mensaje (todos los adjuntos de un mensaje caben en UNA
/// salida de graph, `grepy_shape.budget_cp`).
pub const min_attachment_cp: usize = 1_500;

/// ¿El mapa adjunto (de `attached_source`: codegraph o nativo) vale por el
/// que daría `graph node <archivo>` con `graph_engine`? Sí con el mismo
/// motor, o con codegraph/nativo (graph cae al nativo si el índice no
/// describe el archivo, igual que el adjunto). Con cbm (.zig, .rs) no: un
/// graph pedido después trae el mapa del motor, no la nota corta.
pub fn attachmentStandsForGraph(attached_source: []const u8, graph_engine: []const u8) bool {
    if (std.mem.eql(u8, graph_engine, "cbm")) return std.mem.eql(u8, attached_source, "cbm");
    return true;
}

/// Respuesta de Grepy a `graph <archivo>` cuando el mapa de ese archivo ya
/// está en el contexto (de cualquier fuente: otro `graph`, el mapa de lo que
/// falta leer o un adjunto) y el archivo no cambió desde entonces.
pub fn mapRepeatNote(a: Allocator, query: []const u8) ![]u8 {
    return std.fmt.allocPrint(
        a,
        "The map of '{s}' is already in your context above (the file has not changed since). Read only the lines you need.",
        .{query},
    );
}

/// Mapas adjuntos a mensajes del usuario: clave del archivo (la misma que
/// usa Grepy, ruta absoluta normalizada) → hash del contenido y turno en
/// cuya nota quedó. El integrador marca en `valid` los turnos que siguen en
/// el contexto (una compactación o un rewind los sacan).
pub const AttachedMaps = struct {
    const Entry = struct { hash: u64, turn: u32 };
    entries: std.StringHashMapUnmanaged(Entry) = .empty,

    pub fn record(self: *AttachedMaps, a: Allocator, key: []const u8, content: []const u8, turn: u32) !void {
        const e: Entry = .{ .hash = contentHash(content), .turn = turn };
        if (self.entries.getPtr(key)) |v| {
            v.* = e;
            return;
        }
        const k = try a.dupe(u8, key);
        errdefer a.free(k);
        try self.entries.put(a, k, e);
    }

    /// El mapa de `key` está arriba con ESTE contenido y su turno sigue en
    /// el contexto.
    pub fn isAbove(self: *const AttachedMaps, key: []const u8, content: []const u8, valid: []const bool) bool {
        const e = self.entries.get(key) orelse return false;
        if (e.turn >= valid.len or !valid[e.turn]) return false;
        return e.hash == contentHash(content);
    }

    pub fn clear(self: *AttachedMaps, a: Allocator) void {
        self.deinit(a);
    }

    pub fn deinit(self: *AttachedMaps, a: Allocator) void {
        var it = self.entries.iterator();
        while (it.next()) |e| a.free(e.key_ptr.*);
        self.entries.deinit(a);
        self.* = .{};
    }
};

fn contentHash(content: []const u8) u64 {
    return std.hash.Wyhash.hash(0x9e3779b97f4a7c15, content);
}
