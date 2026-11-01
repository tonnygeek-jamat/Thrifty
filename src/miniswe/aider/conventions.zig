//! AIDER F4 — convenciones del proyecto en la nota del primer turno.
//!
//! aider carga CONVENTIONS.md como archivo de solo lectura para que el modelo
//! siga las reglas del proyecto desde el primer mensaje. Aquí, con la bandera
//! MSWEA_AIDER, el arnés busca el primer archivo de convenciones con contenido
//! real y lo mete (recortado) en la nota del primer turno:
//!
//! - candidatos por prioridad: AGENTS.md, CONVENTIONS.md, CLAUDE.md;
//! - `isSubstantive` descarta lo vacío, lo de menos de 64 bytes útiles y las
//!   remisiones ("@AGENTS.md", "See AGENTS.md": las reales de los repos del
//!   usuario miden 10-11 bytes);
//! - `find` mira primero el cwd y, si nada sirve, sube por los padres hasta la
//!   raíz del repo (el directorio con .git, incluido). Fuera de un repo solo
//!   mira el cwd. Nunca sube por encima de HOME (incluido) ni de la raíz;
//! - se salta lo que no es archivo regular (un FIFO colgaría el arranque al
//!   abrirlo), los enlaces simbólicos que salen del repo, lo que pasa de
//!   1 MiB y lo que no es UTF-8. Los errores de IO no se propagan: solo OOM;
//! - `render` arma el bloque en inglés que lee el modelo, recortado a
//!   `max_bytes` en límite de línea.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

/// Nombres que se buscan en cada directorio, en orden de prioridad.
pub const candidates = [_][]const u8{ "AGENTS.md", "CONVENTIONS.md", "CLAUDE.md" };

/// Tope del contenido que entra en la nota (bytes del cuerpo, sin cabecera
/// ni pie).
pub const max_bytes = 6000;

/// Archivos más grandes que esto no se leen.
pub const max_file_bytes: usize = 1 << 20;

/// Menos de esto (tras recortar espacios) no son convenciones.
pub const min_substantive_bytes = 64;

/// Una línea de remisión ("See AGENTS.md for the rules.") es corta.
const max_pointer_line_bytes = 160;
const max_pointer_words = 12;

const bom = "\xEF\xBB\xBF";
const spaces = " \t\r\n\x0b\x0c";

/// Archivo hallado. `rel_path` es relativo al cwd ("AGENTS.md",
/// "../AGENTS.md"); `content` son los bytes tal cual (UTF-8 válido).
pub const Found = struct {
    rel_path: []const u8,
    content: []const u8,

    /// Libera lo que devolvió `find` con el mismo asignador.
    pub fn deinit(self: Found, a: Allocator) void {
        a.free(self.rel_path);
        a.free(self.content);
    }
};

fn stripBom(s: []const u8) []const u8 {
    return if (std.mem.startsWith(u8, s, bom)) s[bom.len..] else s;
}

// ---------------------------------------------------------------- contenido

/// ¿Hay convenciones de verdad? No: vacío, solo espacios, menos de
/// `min_substantive_bytes` útiles, o un archivo que solo remite a otro.
pub fn isSubstantive(content: []const u8) bool {
    const body = std.mem.trim(u8, stripBom(content), spaces);
    if (body.len < min_substantive_bytes) return false;
    return !isPointerOnly(body);
}

/// Todas las líneas con texto son remisiones (los títulos `#` no cuentan
/// ni a favor ni en contra) y hay al menos una.
fn isPointerOnly(body: []const u8) bool {
    var pointers: usize = 0;
    var it = std.mem.splitScalar(u8, body, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trim(u8, raw, spaces);
        if (line.len == 0 or line[0] == '#') continue;
        if (!isPointerLine(line)) return false;
        pointers += 1;
    }
    return pointers > 0;
}

fn isPointerLine(line: []const u8) bool {
    // Import de Claude Code: "@AGENTS.md", "@./docs/x.md", "@~/.claude/y.md".
    if (line[0] == '@' and line.len > 1 and std.mem.findAny(u8, line, " \t") == null) return true;
    // Remisión corta que nombra un .md: "See AGENTS.md",
    // "Read [CONVENTIONS.md](./CONVENTIONS.md) first."
    if (line.len > max_pointer_line_bytes) return false;
    var words: usize = 0;
    var names_md = false;
    var it = std.mem.tokenizeAny(u8, line, " \t");
    while (it.next()) |w| {
        words += 1;
        if (namesMarkdown(w)) names_md = true;
    }
    return names_md and words <= max_pointer_words;
}

/// La palabra contiene ".md" (sin distinguir mayúsculas) que no sigue con
/// letra o dígito: "AGENTS.md", "`CLAUDE.md`", "[a.md](./a.md)".
fn namesMarkdown(word: []const u8) bool {
    var from: usize = 0;
    while (std.mem.findScalarPos(u8, word, from, '.')) |dot| : (from = dot + 1) {
        if (dot + 3 > word.len) return false;
        if (!std.ascii.eqlIgnoreCase(word[dot + 1 .. dot + 3], "md")) continue;
        if (dot + 3 == word.len or !std.ascii.isAlphanumeric(word[dot + 3])) return true;
    }
    return false;
}

// ---------------------------------------------------------------- búsqueda

/// Primer archivo de convenciones con contenido. Mira `cwd` y, si nada
/// sirve, sus padres hasta la raíz del repo (incluida); fuera de un repo
/// solo `cwd`. `home` (si llega) es el techo de esa subida, incluido.
/// Un cwd que no existe o cualquier error de IO dan null; solo falla por
/// memoria. Lo devuelto vive en `a` (liberar con `Found.deinit`).
pub fn find(a: Allocator, cwd: []const u8, home: ?[]const u8) Allocator.Error!?Found {
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var threaded = std.Io.Threaded.init(arena, .{});
    defer threaded.deinit();
    const io = threaded.io();

    // Rutas canónicas: /tmp → /private/tmp, cwd que llega por un enlace.
    const start = (try realPath(arena, io, cwd)) orelse return null;
    const st = std.Io.Dir.cwd().statFile(io, start, .{}) catch return null;
    if (st.kind != .directory) return null;
    const ceiling: ?[]const u8 = if (home) |h|
        (try realPath(arena, io, h)) orelse try std.fs.path.resolveAlloc(arena, &.{h})
    else
        null;
    const top = try repoRoot(arena, io, start, ceiling);
    // Los enlaces no pueden salir de aquí: el repo, o el cwd fuera de un repo.
    const boundary = top orelse start;

    var dir = start;
    var depth: usize = 0;
    while (true) : (depth += 1) {
        for (candidates) |name| {
            const full = try std.fs.path.join(arena, &.{ dir, name });
            const content = (try readCandidate(arena, io, full, boundary)) orelse continue;
            if (!isSubstantive(content)) continue;
            const rel = try relPath(a, depth, name);
            errdefer a.free(rel);
            return .{ .rel_path = rel, .content = try a.dupe(u8, content) };
        }
        if (std.mem.eql(u8, dir, boundary)) break;
        dir = std.fs.path.dirname(dir) orelse break;
    }
    return null;
}

/// `realpath(3)`; null si no existe o no se puede resolver.
fn realPath(arena: Allocator, io: Io, p: []const u8) Allocator.Error!?[]const u8 {
    if (p.len == 0) return null;
    return std.Io.Dir.cwd().realPathFileAlloc(io, p, arena) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
}

/// El directorio más cercano (desde `start` hacia arriba) que contiene .git
/// (carpeta o archivo, como en worktrees y submódulos). La búsqueda para en
/// `ceiling` (incluido) y en la raíz del sistema de archivos.
fn repoRoot(arena: Allocator, io: Io, start: []const u8, ceiling: ?[]const u8) Allocator.Error!?[]const u8 {
    var dir = start;
    while (true) {
        const git = try std.fs.path.join(arena, &.{ dir, ".git" });
        if (std.Io.Dir.cwd().statFile(io, git, .{ .follow_symlinks = false })) |_| {
            return dir;
        } else |_| {}
        if (ceiling) |c| if (std.mem.eql(u8, dir, c)) return null;
        dir = std.fs.path.dirname(dir) orelse return null;
    }
}

/// `path` es `root` o está debajo de `root` (ambas canónicas).
fn isWithin(path: []const u8, root: []const u8) bool {
    if (!std.mem.startsWith(u8, path, root)) return false;
    if (path.len == root.len) return true;
    return root[root.len - 1] == '/' or path[root.len] == '/';
}

/// Contenido de `full` si es un archivo regular (o un enlace a uno dentro de
/// `boundary`), de hasta `max_file_bytes` y UTF-8 válido; si no, null.
fn readCandidate(arena: Allocator, io: Io, full: []const u8, boundary: []const u8) Allocator.Error!?[]const u8 {
    const cwd_dir = std.Io.Dir.cwd();
    const lst = cwd_dir.statFile(io, full, .{ .follow_symlinks = false }) catch return null;
    var path = full;
    switch (lst.kind) {
        .file => {},
        .sym_link => {
            const real = (try realPath(arena, io, full)) orelse return null;
            if (!isWithin(real, boundary)) return null;
            path = real;
        },
        // Directorios, FIFOs, sockets, dispositivos: ni se abren.
        else => return null,
    }
    if (path.ptr != full.ptr) {
        const target = cwd_dir.statFile(io, path, .{ .follow_symlinks = false }) catch return null;
        if (target.kind != .file) return null;
    }
    var file = cwd_dir.openFile(io, path, .{ .follow_symlinks = false, .allow_directory = false }) catch return null;
    defer file.close(io);
    // Se revisa el descriptor abierto: lo que se lee es lo que se comprobó.
    const fst = file.stat(io) catch return null;
    if (fst.kind != .file or fst.size > max_file_bytes) return null;
    var reader = file.reader(io, &.{});
    const data = reader.interface.allocRemaining(arena, .limited(max_file_bytes + 1)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (data.len > max_file_bytes) return null;
    if (!std.unicode.utf8ValidateSlice(data)) return null;
    return data;
}

/// "../" × `depth` + `name`.
fn relPath(a: Allocator, depth: usize, name: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    for (0..depth) |_| try out.appendSlice(a, "../");
    try out.appendSlice(a, name);
    return out.toOwnedSlice(a);
}

// ---------------------------------------------------------------- render

/// Bloque para la nota del primer turno:
/// "Project conventions from <rel_path> (follow them):\n<contenido>", con el
/// contenido normalizado y recortado a `max_bytes`.
pub fn render(a: Allocator, found: Found) Allocator.Error![]u8 {
    return renderLimited(a, found, max_bytes);
}

/// `render` con otro tope. Normaliza (sin BOM, CRLF→LF, sin espacios al
/// final de cada línea ni líneas en blanco al principio o al final) y, si el
/// cuerpo pasa de `limit`, se queda con las líneas enteras que caben (una
/// sola línea enorme se corta en un inicio de carácter UTF-8) y añade
/// "(<N> more lines not shown; read <rel_path> for the rest.)" (en singular
/// si es una).
pub fn renderLimited(a: Allocator, found: Found, limit: usize) Allocator.Error![]u8 {
    var norm: std.ArrayList(u8) = .empty;
    defer norm.deinit(a);
    var it = std.mem.splitScalar(u8, stripBom(found.content), '\n');
    var first = true;
    while (it.next()) |raw| {
        if (!first) try norm.append(a, '\n');
        first = false;
        try norm.appendSlice(a, std.mem.trimEnd(u8, raw, " \t\r\x0b\x0c"));
    }
    const body = std.mem.trim(u8, norm.items, "\n");
    const cut = cutAt(body, limit);
    const shown = std.mem.trimEnd(u8, body[0..cut.keep], " \t\n");

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    try out.print(a, "Project conventions from {s} (follow them):\n{s}", .{ found.rel_path, shown });
    if (cut.hidden_lines > 0) {
        const noun = if (cut.hidden_lines == 1) "line" else "lines";
        try out.print(a, "\n({d} more {s} not shown; read {s} for the rest.)", .{ cut.hidden_lines, noun, found.rel_path });
    }
    return out.toOwnedSlice(a);
}

/// ¿`render` recortó el cuerpo? (Para el registro de uso: mismo
/// normalizado que `renderLimited`.)
pub fn truncated(found: Found) bool {
    var len: usize = 0;
    var lead = true;
    var pending_nl: usize = 0;
    var it = std.mem.splitScalar(u8, stripBom(found.content), '\n');
    while (it.next()) |raw| {
        const t = std.mem.trimEnd(u8, raw, " \t\r\x0b\x0c");
        if (t.len == 0) {
            if (!lead) pending_nl += 1;
            continue;
        }
        if (!lead) len += pending_nl + 1;
        lead = false;
        pending_nl = 0;
        len += t.len;
    }
    return len > max_bytes;
}

const Cut = struct { keep: usize, hidden_lines: usize };

/// Dónde cortar `body` (sin '\n' al principio ni al final) para que lo que
/// queda mida como mucho `limit` bytes, y cuántas líneas quedan fuera.
fn cutAt(body: []const u8, limit: usize) Cut {
    if (body.len <= limit) return .{ .keep = body.len, .hidden_lines = 0 };
    // El último '\n' en un índice <= limit cierra la última línea que cabe.
    if (std.mem.findScalarLast(u8, body[0 .. limit + 1], '\n')) |nl| {
        return .{ .keep = nl, .hidden_lines = std.mem.count(u8, body[nl + 1 ..], "\n") + 1 };
    }
    // Ni la primera línea cabe: se corta dentro de ella, en un inicio de
    // carácter (nunca a mitad de una secuencia UTF-8). Esa línea cuenta como
    // no mostrada.
    var keep = limit;
    while (keep > 0 and (body[keep] & 0xC0) == 0x80) keep -= 1;
    return .{ .keep = keep, .hidden_lines = std.mem.count(u8, body[keep..], "\n") + 1 };
}
