//! Saneamiento de texto del asistente, reparación UTF-8/mojibake, recorte de
//! contexto, poda cuántica de imágenes y utilidades de rutas/tokens slash.
const std = @import("std");
const display_width = @import("../shared/display_width.zig");
const fsutil = @import("../../fsutil.zig");
const utf8safe = @import("../../utf8safe.zig");

/// `text` recortado a `max` code points con "…"; `keep_end` conserva el
/// final (rutas: lo que importa es el directorio, no la raíz).
pub fn fitText(alloc: std.mem.Allocator, text: []const u8, max: usize, keep_end: bool) ![]u8 {
    const n = std.unicode.utf8CountCodepoints(text) catch text.len;
    if (n <= max) return alloc.dupe(u8, text);
    if (max == 0) return alloc.dupe(u8, "");
    const keep = max - 1;
    if (keep_end) return std.fmt.allocPrint(alloc, "…{s}", .{text[codepointByteIndex(text, n - keep)..]});
    return std.fmt.allocPrint(alloc, "{s}…", .{text[0..codepointByteIndex(text, keep)]});
}

pub fn codepointByteIndex(text: []const u8, k: usize) usize {
    var i: usize = 0;
    var seen: usize = 0;
    while (i < text.len and seen < k) : (seen += 1) {
        i += std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
    }
    return @min(i, text.len);
}

pub fn isImageExtension(path: []const u8) bool {
    const exts = [_][]const u8{ ".png", ".PNG", ".jpg", ".JPG", ".jpeg", ".JPEG", ".webp", ".WEBP", ".gif", ".GIF", ".heic", ".HEIC", ".heif", ".HEIF", ".tiff", ".TIFF", ".bmp", ".BMP" };
    for (exts) |ext| {
        if (std.mem.endsWith(u8, path, ext)) return true;
    }
    return false;
}

pub fn normalizeImagePath(alloc: std.mem.Allocator, home: []const u8, input: []const u8) ![]u8 {
    var raw = std.mem.trim(u8, input, " \t\r\n");
    if ((raw.len >= 2 and raw[0] == '"' and raw[raw.len - 1] == '"') or
        (raw.len >= 2 and raw[0] == '\'' and raw[raw.len - 1] == '\''))
    {
        raw = raw[1 .. raw.len - 1];
    }
    var unescaped: std.ArrayList(u8) = .empty;
    defer unescaped.deinit(alloc);
    var idx: usize = 0;
    while (idx < raw.len) {
        if (raw[idx] == '\\' and idx + 1 < raw.len) {
            try unescaped.append(alloc, raw[idx + 1]);
            idx += 2;
        } else {
            try unescaped.append(alloc, raw[idx]);
            idx += 1;
        }
    }
    const path_str = unescaped.items;
    if (path_str.len > 0 and path_str[0] == '~') {
        if (path_str.len == 1) {
            return try alloc.dupe(u8, home);
        } else if (path_str[1] == '/' or path_str[1] == '\\') {
            return try std.fmt.allocPrint(alloc, "{s}{s}", .{ home, path_str[1..] });
        }
    }
    return try alloc.dupe(u8, path_str);
}

pub fn textAfterImagePlaceholders(text: []const u8) []const u8 {
    var s = std.mem.trimStart(u8, text, " \t\r\n");
    while (s.len > 0 and s[0] == '[') {
        const close = std.mem.indexOfScalar(u8, s, ']') orelse break;
        const inside = s[1..close];
        if (std.mem.startsWith(u8, inside, "Image") or std.mem.startsWith(u8, inside, "image")) {
            s = std.mem.trimStart(u8, s[close + 1 ..], " \t\r\n");
        } else {
            break;
        }
    }
    return s;
}

pub fn isFilesystemPath(alloc: std.mem.Allocator, token: []const u8) bool {
    if (token.len == 0 or token[0] != '/') return false;
    // Rutas con subdirectorios (/tmp/foo, /var/log, /Users/dev) nunca son comandos slash.
    if (std.mem.indexOfScalar(u8, token[1..], '/') != null) return true;
    // Directorios o archivos existentes en el sistema (/tmp, /etc, /var, /Users, etc.).
    return fsutil.fileExists(alloc, token);
}

pub fn looksLikeSlashToken(token: []const u8) bool {
    if (token.len < 2 or token[0] != '/') return false;
    if (!std.ascii.isAlphabetic(token[1])) return false;
    for (token[2..]) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '-')) return false;
    }
    return true;
}

pub fn truncateTitle(alloc: std.mem.Allocator, text: []const u8, max_width: usize) ![]u8 {
    const clean = try sanitizeToValidUtf8(alloc, text);
    defer alloc.free(clean);
    if (display_width.visibleWidth(clean) <= max_width) {
        return alloc.dupe(u8, clean);
    }
    const prefix = display_width.prefixByWidth(clean, max_width -| 1);
    return std.fmt.allocPrint(alloc, "{s}…", .{prefix});
}

/// El argumento de `cmd` (sin espacios alrededor) si `text` es ese comando,
/// solo o seguido de espacio; null si es otro.
pub fn slashArg(text: []const u8, cmd: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, text, cmd)) return null;
    const rest = text[cmd.len..];
    if (rest.len > 0 and rest[0] != ' ' and rest[0] != '\t') return null;
    return std.mem.trim(u8, rest, " \t");
}

/// La fila "• Thinking" lleva una fila en blanco encima salvo que lo que
/// tiene arriba (la cola parcial o la última línea liberada) ya esté en
/// blanco: sin esto el label quedaba pegado al último párrafo.
pub fn thinkingNeedsGap(released: []const u8, partial: []const u8) bool {
    if (partial.len > 0) return !lineIsBlank(partial);
    if (released.len == 0) return false;
    const body = released[0 .. released.len - 1];
    const start = if (std.mem.lastIndexOfScalar(u8, body, '\n')) |i| i + 1 else 0;
    return !lineIsBlank(body[start..]);
}

/// Una línea sin nada visible: solo espacios y escapes (CSI de estilo, OSC
/// de hipervínculos).
pub fn lineIsBlank(line: []const u8) bool {
    var i: usize = 0;
    while (i < line.len) {
        const b = line[i];
        if (b == 0x1b and i + 1 < line.len and line[i + 1] == '[') {
            i += 2;
            while (i < line.len and !(line[i] >= 0x40 and line[i] <= 0x7e)) : (i += 1) {}
            i += 1;
            continue;
        }
        if (b == 0x1b and i + 1 < line.len and line[i + 1] == ']') {
            i += 2;
            while (i < line.len and line[i] != 0x07 and line[i] != 0x1b) : (i += 1) {}
            i += if (i < line.len and line[i] == 0x1b) 2 else 1;
            continue;
        }
        if (b != ' ' and b != '\t' and b != '\r' and b != '\n') return false;
        i += 1;
    }
    return true;
}

pub fn excludedPathComponent(name: []const u8) bool {
    const excluded = [_][]const u8{
        ".git",       ".zig-cache", "zig-out", "node_modules", "target",
        "dist",       "build",      ".venv",   ".cache",       ".next",
        ".Trash",     ".npm",       ".cargo",  "Library",      ".zvec-grep",
        ".codegraph",
    };
    for (excluded) |entry| {
        if (std.mem.eql(u8, name, entry)) return true;
    }
    return false;
}

pub fn indexOfIgnoreCase(haystack: []const u8, needle: []const u8) ?usize {
    if (needle.len == 0) return 0;
    if (needle.len > haystack.len) return null;
    var index: usize = 0;
    while (index + needle.len <= haystack.len) : (index += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[index .. index + needle.len], needle)) return index;
    }
    return null;
}

/// Recorta el prefijo SGR y el conector "├/└ " de una fila hija del grupo
/// de fx, dejando la frase ("Ran <cmd>") para reemitirla con el bullet.
pub fn phraseAfterConnector(line: []const u8) []const u8 {
    var index: usize = 0;
    while (index + 2 <= line.len and line[index] == 0x1b and line[index + 1] == '[') {
        var end = index + 2;
        while (end < line.len and line[end] != 'm') end += 1;
        index = if (end < line.len) end + 1 else line.len;
    }
    if (std.mem.startsWith(u8, line[index..], "├")) {
        index += "├".len;
    } else if (std.mem.startsWith(u8, line[index..], "└")) {
        index += "└".len;
    }
    if (index < line.len and line[index] == ' ') index += 1;
    return line[index..];
}

/// El texto del modelo es DATO, no código de terminal. Sólo el renderer de
/// Thrifty puede emitir SGR/OSC. Un ESC crudo se muestra como `\x1b` para que
/// ni un OSC 52 ni un CSI 2J puedan escapar la conversación.
pub fn sanitizeAssistantTerminalText(alloc: std.mem.Allocator, text: []const u8) ![]const u8 {
    var needs_escape = false;
    for (text) |byte| {
        if (byte == 0x1b or byte == 0x7f or (byte < 0x20 and byte != '\n' and byte != '\t')) {
            needs_escape = true;
            break;
        }
    }
    if (!needs_escape) return text;

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    for (text, 0..) |byte, i| {
        // CRLF es un fin de línea: el \r se descarta (escapado, dejaba un
        // «\x0d» visible al final de cada renglón y partía las tablas).
        if (byte == '\r' and i + 1 < text.len and text[i + 1] == '\n') continue;
        switch (byte) {
            0x1b => try out.appendSlice(alloc, "\\x1b"),
            0x7f => try out.appendSlice(alloc, "\\x7f"),
            '\n', '\t' => try out.append(alloc, byte),
            else => {
                if (byte < 0x20) {
                    var buf: [4]u8 = undefined;
                    try out.appendSlice(alloc, std.fmt.bufPrint(&buf, "\\x{x:0>2}", .{byte}) catch "?");
                } else {
                    try out.append(alloc, byte);
                }
            },
        }
    }
    return out.toOwnedSlice(alloc);
}

pub const prefix_image_max_count: usize = 100;
pub const prefix_image_max_bytes: usize = 20 * 1024 * 1024;
pub const prefix_image_count_quantum: usize = 20;
pub const prefix_image_byte_quantum: usize = 10 * 1024 * 1024;

/// Número de ocurrencias de imagen más antiguas a retirar del prefijo según
/// el algoritmo por cuantos escalonados de `deepseek-harness` (`content.ts`:
/// `offloadedImagePrefixCount`). Mientras no se rebase el presupuesto ni en
/// cantidad ni en bytes, devuelve 0 para conservar el prefijo cacheado; al
/// rebasarlo, poda un múltiplo de quantum de una vez en lugar de deslizar
/// la frontera turno a turno.
pub fn prefixImageOffloadCount(
    lengths: []const usize,
    max_count: usize,
    max_bytes: usize,
    count_quantum: usize,
    byte_quantum: usize,
) usize {
    var total_bytes: usize = 0;
    for (lengths) |len| total_bytes +|= len;
    const excess_count = if (lengths.len > max_count) lengths.len - max_count else 0;
    const excess_bytes = if (total_bytes > max_bytes) total_bytes - max_bytes else 0;
    if (excess_count == 0 and excess_bytes == 0) return 0;

    const cq = @max(count_quantum, 1);
    const bq = @max(byte_quantum, 1);
    const count_steps = if (excess_count == 0) 0 else std.math.divCeil(usize, excess_count, cq) catch std.math.maxInt(usize);
    const byte_steps = if (excess_bytes == 0) 0 else std.math.divCeil(usize, excess_bytes, bq) catch std.math.maxInt(usize);
    const remove_count = count_steps *| cq;
    const remove_bytes = byte_steps *| bq;

    var count: usize = 0;
    var removed_bytes: usize = 0;
    for (lengths) |len| {
        const count_ok = count >= remove_count;
        const bytes_ok = remove_bytes == 0 or removed_bytes >= remove_bytes;
        if (count_ok and bytes_ok) break;
        removed_bytes +|= len;
        count += 1;
    }
    return count;
}

pub fn imageUrlPayloadLen(part: std.json.Value) ?usize {
    if (part != .object) return null;
    const kind = part.object.get("type") orelse return null;
    if (kind != .string or !std.mem.eql(u8, kind.string, "image_url")) return null;
    const image_url = part.object.get("image_url") orelse return 0;
    if (image_url != .object) return 0;
    const url = image_url.object.get("url") orelse return 0;
    return if (url == .string) url.string.len else 0;
}

/// Copia el mensaje sustituyendo sus content-parts de imagen por una nota de
/// texto cuando caen por debajo de `strip_limit` (o todos si es `null`).
/// Devuelve `null` si ninguna imagen de este mensaje cambia, para no copiar ni
/// mutar mensajes innecesariamente.
pub fn stripImageParts(
    alloc: std.mem.Allocator,
    obj: std.json.ObjectMap,
    seen_images: *usize,
    strip_limit: ?usize,
) !?std.json.ObjectMap {
    const content = obj.get("content") orelse return null;
    if (content != .array) return null;

    const start_idx = seen_images.*;
    var img_count: usize = 0;
    var strip_any = false;
    for (content.array.items) |part| {
        if (imageUrlPayloadLen(part) != null) {
            const idx = start_idx + img_count;
            if (strip_limit == null or idx < strip_limit.?) strip_any = true;
            img_count += 1;
        }
    }
    seen_images.* = start_idx + img_count;
    if (!strip_any) return null;

    var copy: std.json.ObjectMap = .empty;
    var it = obj.iterator();
    while (it.next()) |entry| {
        if (std.mem.eql(u8, entry.key_ptr.*, "content")) continue;
        try copy.put(alloc, entry.key_ptr.*, entry.value_ptr.*);
    }
    var parts = std.json.Array.init(alloc);
    var cursor = start_idx;
    for (content.array.items) |part| {
        if (imageUrlPayloadLen(part) != null) {
            const should_strip = strip_limit == null or cursor < strip_limit.?;
            cursor += 1;
            if (should_strip) {
                var note: std.json.ObjectMap = .empty;
                try note.put(alloc, "type", .{ .string = "text" });
                try note.put(alloc, "text", .{ .string = "[imagen omitida del contexto]" });
                try parts.append(.{ .object = note });
                continue;
            }
        }
        try parts.append(part);
    }
    try copy.put(alloc, "content", .{ .array = parts });
    return copy;
}

/// Tope (bytes) de la salida de un comando que viaja al modelo.
pub const model_output_cap: usize = 16_000;

/// Protección de contexto: la observación que va al modelo conserva la cola
/// de `limit` bytes con un aviso de lo que se quitó. El corte avanza hasta la
/// siguiente frontera de carácter: cortar a mitad de un `─` o una `é` dejaba
/// bytes de continuación sueltos al principio de la cola (UTF-8 inválido en
/// el body). Si cabe, devuelve `text` tal cual.
pub fn capModelOutput(alloc: std.mem.Allocator, text: []const u8, limit: usize) ![]const u8 {
    if (text.len <= limit) return text;
    const start = utf8safe.forwardBoundary(text, text.len - limit);
    return try std.fmt.allocPrint(
        alloc,
        "... [output truncated: the first {d} bytes were omitted] ...\n{s}",
        .{ start, text[start..] },
    );
}

/// Marcadores típicos de doble codificación. Son solo un filtro barato: la
/// decisión real la toma la validación UTF-8 tramo a tramo.
pub fn hasMojibakeMarkers(text: []const u8) bool {
    const markers = [_][]const u8{
        "Ã",
        "Â",
        "â€",
        "Ã¡",
        "Ã©",
        "Ã³",
        "Ãº",
        "Ã±",
        "Â¿",
        "Â¡",
    };
    for (markers) |marker| {
        if (std.mem.indexOf(u8, text, marker) != null) return true;
    }
    return false;
}

/// Repara texto doblemente codificado (UTF-8 leído como Latin-1) TRAMO A TRAMO.
///
/// El proveedor (zai/bigmodel) devuelve el UTF-8 original leído como Latin-1 y
/// re-codificado: `á` (C3 A1) llega como `Ã¡` (C3 83 C2 A1). Todos los
/// codepoints de una secuencia corrompida caben en un byte, de modo que un
/// codepoint > U+00FF SIEMPRE es texto legítimo del modelo (hangul `아이유`,
/// `—`, emoji) y corta el tramo. Antes se abortaba la reparación completa ante
/// el primer carácter legítimo fuera de Latin-1: un solo nombre en coreano
/// dejaba todo el mensaje en mojibake.
///
/// Cada tramo se reinterpreta como Latin-1 y solo se sustituye si el resultado
/// (a) difiere del original y (b) es UTF-8 válido. Así el texto limpio con
/// "…", "→" o emoji nunca se toca.
pub fn repairMojibake(alloc: std.mem.Allocator, text: []const u8) ![]const u8 {
    if (text.len == 0) return text;
    if (!hasMojibakeMarkers(text)) return text;

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var scratch: std.ArrayList(u8) = .empty;
    defer scratch.deinit(alloc);

    var changed = false;
    var run_start: usize = 0;
    var index: usize = 0;
    while (index < text.len) {
        const seq_len = std.unicode.utf8ByteSequenceLength(text[index]) catch return text;
        if (index + seq_len > text.len) return text;
        const cp = std.unicode.utf8Decode(text[index .. index + seq_len]) catch return text;
        const end = index + seq_len;
        if (cp > 0xFF) {
            try repairLatin1Run(alloc, &out, &scratch, text[run_start..index], &changed);
            try out.appendSlice(alloc, text[index..end]);
            run_start = end;
        }
        index = end;
    }
    try repairLatin1Run(alloc, &out, &scratch, text[run_start..], &changed);

    if (!changed) {
        out.deinit(alloc);
        return text;
    }
    return try out.toOwnedSlice(alloc);
}

pub fn sanitizeToValidUtf8(alloc: std.mem.Allocator, bytes: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var i: usize = 0;
    while (i < bytes.len) {
        if (bytes[i] < 0x80) {
            try out.append(alloc, bytes[i]);
            i += 1;
        } else {
            const seq_len = std.unicode.utf8ByteSequenceLength(bytes[i]) catch {
                try out.appendSlice(alloc, "\xEF\xBF\xBD");
                i += 1;
                continue;
            };
            if (i + seq_len > bytes.len) {
                while (i < bytes.len) : (i += 1) {
                    try out.appendSlice(alloc, "\xEF\xBF\xBD");
                }
                break;
            }
            if ((std.unicode.utf8Decode(bytes[i .. i + seq_len]) catch null) == null) {
                try out.appendSlice(alloc, "\xEF\xBF\xBD");
                i += 1;
                continue;
            }
            try out.appendSlice(alloc, bytes[i .. i + seq_len]);
            i += seq_len;
        }
    }
    return out.toOwnedSlice(alloc);
}

/// Repara un tramo formado solo por codepoints <= U+00FF reinterpretándolo como
/// Latin-1, de forma VORAZ: cada byte que encabeza una secuencia UTF-8 válida se
/// emite tal cual (eso deshace la doble codificación) y el byte que no puede
/// iniciarla se re-emite como su codepoint original. Así un tramo con basura a
/// medias no pierde la reparación de sus vecinos.
pub fn repairLatin1Run(
    alloc: std.mem.Allocator,
    out: *std.ArrayList(u8),
    scratch: *std.ArrayList(u8),
    run: []const u8,
    changed: *bool,
) !void {
    if (run.len == 0) return;
    var ascii_only = true;
    for (run) |byte| {
        if (byte >= 0x80) {
            ascii_only = false;
            break;
        }
    }
    if (ascii_only) {
        try out.appendSlice(alloc, run);
        return;
    }

    scratch.clearRetainingCapacity();
    var index: usize = 0;
    while (index < run.len) {
        const seq_len = std.unicode.utf8ByteSequenceLength(run[index]) catch 0;
        const end = @min(index + seq_len, run.len);
        const cp = std.unicode.utf8Decode(run[index..end]) catch 0;
        if (cp == 0 or cp > 0xFF) return out.appendSlice(alloc, run);
        try scratch.append(alloc, @intCast(cp));
        index = end;
    }

    const mark = out.items.len;
    index = 0;
    while (index < scratch.items.len) {
        if (scratch.items[index] < 0x80) {
            try out.append(alloc, scratch.items[index]);
            index += 1;
            continue;
        }
        const seq_len = std.unicode.utf8ByteSequenceLength(scratch.items[index]) catch 0;
        const end = @min(index + seq_len, scratch.items.len);
        const sequence = scratch.items[index..end];
        // El resultado de deshacer la doble codificación es UTF-8 normal: sus
        // codepoints pueden pasar de U+00FF sin problema (hangul, emoji).
        const decodes = seq_len > 0 and std.unicode.utf8ValidateSlice(sequence);
        if (decodes) {
            try out.appendSlice(alloc, sequence);
            index = end;
            continue;
        }
        // Byte suelto: se conserva el codepoint original tal cual llegó.
        var buffer: [4]u8 = undefined;
        const len = std.unicode.utf8Encode(@intCast(scratch.items[index]), &buffer) catch 1;
        try out.appendSlice(alloc, buffer[0..len]);
        index += 1;
    }
    if (std.mem.eql(u8, out.items[mark..], run)) return;
    changed.* = true;
}

test "text_sanitize: neutraliza escapes de terminal y valida slash tokens" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const safe = try sanitizeAssistantTerminalText(a, "hola\x1b]52;c;secret\x07\r\nlinea");
    try std.testing.expectEqualStrings("hola\\x1b]52;c;secret\\x07\nlinea", safe);

    try std.testing.expect(looksLikeSlashToken("/compact"));
    try std.testing.expect(!looksLikeSlashToken("/Users/dev"));
}
