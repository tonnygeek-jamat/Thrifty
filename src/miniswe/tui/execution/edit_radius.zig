//! Radio obligatorio tras editar una definición.
//!
//! Cuando un comando cambia la firma de una función (o la renombra o la
//! borra), sus callers siguen llamando a la firma vieja: el arnés corre
//! `codegraph impact` sobre el símbolo VIEJO y anexa sus dependientes
//! directos a la salida que ve el modelo, sin esperar a que el modelo se
//! acuerde de pedirlo. Codegraph no reindexa al consultar, así que justo
//! después de la edición el grafo todavía describe el código de antes (lo que
//! se quiere); luego `sync` lo pone al día para las consultas siguientes.
//!
//! Solo cuenta la firma: los cambios dentro del cuerpo no rompen a quien
//! llama, y anexar el radio en cada edición sería ruido que se reenvía en
//! cada request del turno.
const std = @import("std");
const edit_watch = @import("edit_watch.zig");

const Allocator = std.mem.Allocator;

/// Símbolos por comando (una edición que toca muchas firmas a la vez no
/// necesita un radio por cada una para avisar del problema).
pub const max_symbols: usize = 3;
/// Dependientes listados por símbolo; el resto se resume con un contador.
pub const max_listed: usize = 40;
/// Deja el índice al día después del radio (el radio sale del de antes).
pub const sync_command = "codegraph sync -q";

pub const Definition = struct {
    name: []const u8,
    path: []const u8,
};

const keywords = [_][]const u8{ "fn", "def", "function", "func" };
const modifiers = [_][]const u8{
    "pub",    "async",    "const",  "unsafe",  "extern", "\"C\"",     "export",   "default",
    "inline", "noinline", "static", "private", "public", "protected", "override", "abstract",
};

fn inList(list: []const []const u8, word: []const u8) bool {
    for (list) |w| if (std.mem.eql(u8, w, word)) return true;
    return false;
}

fn isIdentStart(c: u8) bool {
    return std.ascii.isAlphabetic(c) or c == '_' or c == '$';
}

fn isIdent(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '$';
}

/// Nombre que define la línea, o null. Reconoce `fn` (Rust, Zig), `def`
/// (Python), `function` (JS/TS) y `func` (Go, con receptor) tras
/// modificadores como pub, pub(crate), async, export o extern "C".
pub fn definitionName(line: []const u8) ?[]const u8 {
    var rest = std.mem.trimStart(u8, line, " \t");
    var words: usize = 0;
    while (words < 8) : (words += 1) {
        const end = std.mem.indexOfAny(u8, rest, " \t(") orelse return null;
        const word = rest[0..end];
        rest = rest[end..];
        // `function*` (generador de JS) lleva el asterisco pegado.
        if (inList(&keywords, std.mem.trimEnd(u8, word, "*"))) return nameAfterKeyword(rest);
        if (!inList(&modifiers, word)) return null;
        // pub(crate), pub(super)...
        if (rest.len > 0 and rest[0] == '(') {
            const close = std.mem.indexOfScalar(u8, rest, ')') orelse return null;
            rest = rest[close + 1 ..];
        }
        rest = std.mem.trimStart(u8, rest, " \t");
    }
    return null;
}

fn nameAfterKeyword(after: []const u8) ?[]const u8 {
    var rest = std.mem.trimStart(u8, after, " \t");
    // Receptor de Go: func (s *Server) Handle(
    if (rest.len > 0 and rest[0] == '(') {
        const close = std.mem.indexOfScalar(u8, rest, ')') orelse return null;
        rest = std.mem.trimStart(u8, rest[close + 1 ..], " \t");
    }
    // Generador de JS: function* name(
    if (rest.len > 0 and rest[0] == '*') rest = std.mem.trimStart(u8, rest[1..], " \t");
    if (rest.len == 0 or !isIdentStart(rest[0])) return null;
    var i: usize = 0;
    while (i < rest.len and isIdent(rest[i])) i += 1;
    const name = rest[0..i];
    const tail = std.mem.trimStart(u8, rest[i..], " \t");
    if (tail.len == 0 or (tail[0] != '(' and tail[0] != '<' and tail[0] != '[')) return null;
    return name;
}

const Signature = struct {
    name: []const u8,
    /// Líneas de la firma sin sangría, unidas por "\n" (una firma de varias
    /// líneas cambia aunque la del nombre siga igual).
    text: []u8,
};

fn opensBody(line: []const u8) bool {
    const t = std.mem.trimEnd(u8, line, " \t\r");
    return std.mem.indexOfScalar(u8, t, '{') != null or std.mem.endsWith(u8, t, ":") or std.mem.endsWith(u8, t, ";");
}

fn signatures(alloc: Allocator, content: []const u8) !std.ArrayList(Signature) {
    var out: std.ArrayList(Signature) = .empty;
    errdefer freeSignatures(alloc, &out);
    var lines: std.ArrayList([]const u8) = .empty;
    defer lines.deinit(alloc);
    var it = std.mem.splitScalar(u8, content, '\n');
    while (it.next()) |l| try lines.append(alloc, l);
    for (lines.items, 0..) |line, i| {
        const name = definitionName(line) orelse continue;
        var text: std.ArrayList(u8) = .empty;
        errdefer text.deinit(alloc);
        var j = i;
        while (j < lines.items.len and j < i + 8) : (j += 1) {
            if (j > i) try text.append(alloc, '\n');
            try text.appendSlice(alloc, std.mem.trim(u8, lines.items[j], " \t\r"));
            if (opensBody(lines.items[j])) break;
        }
        try out.append(alloc, .{ .name = name, .text = try text.toOwnedSlice(alloc) });
    }
    return out;
}

fn freeSignatures(alloc: Allocator, list: *std.ArrayList(Signature)) void {
    for (list.items) |s| alloc.free(s.text);
    list.deinit(alloc);
}

/// Definiciones cuya firma cambió o desapareció en los archivos editados.
/// Nombres y rutas apuntan a la memoria de `changes`; el slice es del
/// llamador. Un archivo nuevo no tiene callers todavía.
pub fn changedDefinitions(alloc: Allocator, changes: []const edit_watch.Change) ![]Definition {
    var out: std.ArrayList(Definition) = .empty;
    errdefer out.deinit(alloc);
    for (changes) |change| {
        const before = change.before orelse continue;
        var old = try signatures(alloc, before);
        defer freeSignatures(alloc, &old);
        var new: std.ArrayList(Signature) = if (change.after) |after| try signatures(alloc, after) else .empty;
        defer freeSignatures(alloc, &new);
        for (old.items) |sig| {
            if (out.items.len >= max_symbols) return out.toOwnedSlice(alloc);
            const kept = for (new.items) |n| {
                if (std.mem.eql(u8, n.name, sig.name) and std.mem.eql(u8, n.text, sig.text)) break true;
            } else false;
            if (kept) continue;
            const seen = for (out.items) |d| {
                if (std.mem.eql(u8, d.name, sig.name) and std.mem.eql(u8, d.path, change.path)) break true;
            } else false;
            if (!seen) try out.append(alloc, .{ .name = sig.name, .path = change.path });
        }
    }
    return out.toOwnedSlice(alloc);
}

/// Cita un valor para /bin/sh (mismo criterio que Grepy).
fn appendQuoted(alloc: Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
    try out.append(alloc, '\'');
    for (s) |ch| {
        if (ch == '\'') try out.appendSlice(alloc, "'\\''") else try out.append(alloc, ch);
    }
    try out.append(alloc, '\'');
}

/// Dependientes directos (depth 1: los que llaman a la firma vieja), en
/// JSON para resumirlos sin depender del formato de texto de codegraph.
pub fn impactCommand(alloc: Allocator, def: Definition) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.appendSlice(alloc, "codegraph impact ");
    try appendQuoted(alloc, &out, def.name);
    try out.appendSlice(alloc, " --file ");
    try appendQuoted(alloc, &out, def.path);
    try out.appendSlice(alloc, " --depth 1 --json");
    return out.toOwnedSlice(alloc);
}

/// Etiqueta de la fila del transcript, con la forma de Grepy.
pub fn label(alloc: Allocator, name: []const u8) ![]u8 {
    return std.fmt.allocPrint(alloc, "graph impact '{s}'", .{name});
}

fn field(v: std.json.Value, key: []const u8) ?std.json.Value {
    if (v != .object) return null;
    return v.object.get(key);
}

fn strField(v: std.json.Value, key: []const u8) []const u8 {
    const f = field(v, key) orelse return "";
    return if (f == .string) f.string else "";
}

fn intField(v: std.json.Value, key: []const u8) i64 {
    const f = field(v, key) orelse return 0;
    return if (f == .integer) f.integer else 0;
}

/// Resumen para el modelo (y la fila del transcript) a partir del JSON de
/// `impactCommand`. null si codegraph no conoce el símbolo (lenguaje sin
/// gramática, archivo fuera del índice): ahí no hay nada útil que decir.
pub fn summarize(alloc: Allocator, def: Definition, json_text: []const u8) !?[]u8 {
    return summarizeWithChanges(alloc, def, json_text, &.{});
}

pub fn summarizeWithChanges(alloc: Allocator, def: Definition, json_text: []const u8, changes: []const edit_watch.Change) !?[]u8 {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const start = std.mem.indexOfScalar(u8, json_text, '{') orelse return null;
    const root = std.json.parseFromSliceLeaky(std.json.Value, a, json_text[start..], .{}) catch return null;
    if (field(root, "filteredOut")) |fo| {
        if (fo == .bool and fo.bool) return null;
    }
    const defs = field(root, "definitions") orelse return null;
    if (defs != .array or defs.array.items.len == 0) return null;

    const Group = struct { file: []const u8, updated_in_this_command: bool, names: std.ArrayList(u8) };
    var groups: std.ArrayList(Group) = .empty;
    var total: usize = 0;
    var updated_total: usize = 0;
    var old_group_count: usize = 0;
    var listed: usize = 0;
    var where: []const u8 = def.path;
    var located = false;
    for (defs.array.items) |entry| {
        if (field(entry, "filteredOut")) |fo| {
            if (fo == .bool and fo.bool) continue;
        }
        const d = field(entry, "definition") orelse continue;
        const id = strField(d, "id");
        if (!located) {
            located = true;
            where = try std.fmt.allocPrint(a, "{s}:{d}", .{ strField(d, "filePath"), intField(d, "startLine") });
        }
        const affected = field(entry, "affected") orelse continue;
        if (affected != .array) continue;
        for (affected.array.items) |dep| {
            if (std.mem.eql(u8, strField(dep, "id"), id)) continue;
            const file = strField(dep, "filePath");
            var changed_in_command = false;
            var old_name_absent = false;
            for (changes) |ch| {
                if (std.mem.eql(u8, ch.path, file)) {
                    changed_in_command = true;
                    if (ch.after) |after| {
                        if (std.mem.indexOf(u8, after, def.name) == null) {
                            old_name_absent = true;
                        }
                    }
                    break;
                }
            }
            if (changed_in_command and old_name_absent) {
                updated_total += 1;
                if (listed >= max_listed) continue;
                listed += 1;
                const updated_group = for (groups.items) |*g| {
                    if (std.mem.eql(u8, g.file, file) and g.updated_in_this_command) break g;
                } else blk: {
                    try groups.append(a, .{ .file = file, .updated_in_this_command = true, .names = .empty });
                    break :blk &groups.items[groups.items.len - 1];
                };
                if (updated_group.names.items.len > 0) try updated_group.names.appendSlice(a, ", ");
                try updated_group.names.print(a, "{s}:{d}", .{ strField(dep, "name"), intField(dep, "startLine") });
                continue;
            }
            total += 1;
            if (listed >= max_listed) continue;
            listed += 1;
            const group = for (groups.items) |*g| {
                if (std.mem.eql(u8, g.file, file) and !g.updated_in_this_command) break g;
            } else blk: {
                try groups.append(a, .{ .file = file, .updated_in_this_command = false, .names = .empty });
                    old_group_count += 1;
                break :blk &groups.items[groups.items.len - 1];
            };
            if (group.names.items.len > 0) try group.names.appendSlice(a, ", ");
            try group.names.print(a, "{s}:{d}", .{ strField(dep, "name"), intField(dep, "startLine") });
        }
    }

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    if (total == 0 and updated_total > 0) {
        try out.print(alloc, "This edit changed the definition of {s} ({s}). {d} direct dependent{s} {s} updated in the same command:", .{
            def.name,
            where,
            updated_total,
            if (updated_total == 1) "" else "s",
            if (updated_total == 1) "was" else "were",
        });
        for (groups.items) |g| try out.print(alloc, "\n{s}: {s}", .{ g.file, g.names.items });
        return try out.toOwnedSlice(alloc);
    }
    if (total == 0) {
        try out.print(alloc, "This edit changed the definition of {s} ({s}). No other code calls it, so nothing else needs updating.", .{ def.name, where });
        return try out.toOwnedSlice(alloc);
    }
    try out.print(alloc, "This edit changed the definition of {s} ({s}). {d} direct dependent{s} in {d} file{s} still {s} the old definition; update the ones the change breaks:", .{
        def.name,                          where,
        total,                             if (total == 1) "" else "s",
        old_group_count,                   if (old_group_count == 1) "" else "s",
        if (total == 1) "uses" else "use",
    });
    for (groups.items) |g| try out.print(alloc, "\n{s}: {s}", .{ g.file, g.names.items });
    if (updated_total > 0) {
        try out.print(alloc, "\nUpdated in the same command: {d} dependent{s}", .{ updated_total, if (updated_total == 1) "" else "s" });
    }
    if (total > listed) try out.print(alloc, "\n... +{d} more (Grepy graph impact for the full list)", .{total - listed});
    return try out.toOwnedSlice(alloc);
}
