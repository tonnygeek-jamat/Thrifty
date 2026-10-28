//! Guarda del cuerpo de un 200 del proveedor. Los cuatro modelos HTTP
//! (litellm, textbased, response y providers) leían `parsed.object` sin
//! comprobar el tipo: un gateway que contestaba 200 con `[]`, `null` o un
//! string tumbaba el proceso con un panic a mitad de turno. Aquí se valida
//! una sola vez y el fallo sale como error del proveedor, con el cuerpo en
//! el texto de error del modelo.
const std = @import("std");
const Value = std.json.Value;

/// Parsea el cuerpo y exige un objeto JSON. Los errores de sintaxis salen
/// tal cual (un 200 con HTML sigue dando SyntaxError); un JSON válido que no
/// es objeto devuelve error.InvalidProviderResponse.
pub fn parseObject(alloc: std.mem.Allocator, body: []const u8) !Value {
    const parsed = try std.json.parseFromSliceLeaky(Value, alloc, body, .{});
    if (parsed != .object) return error.InvalidProviderResponse;
    return parsed;
}

/// Tope del extracto del cuerpo que se guarda en el texto de error.
pub const excerpt_max: usize = 512;

/// Prefijo de `text` de a lo sumo `max` bytes sin cortar un carácter UTF-8
/// a la mitad (retrocede sobre los bytes de continuación 0b10xxxxxx).
pub fn utf8Prefix(text: []const u8, max: usize) []const u8 {
    if (text.len <= max) return text;
    var end = max;
    while (end > 0 and (text[end] & 0xC0) == 0x80) end -= 1;
    return text[0..end];
}

/// Texto de error de un 200 que no es objeto: «HTTP 200: <cuerpo truncado>».
pub fn invalidBodyText(alloc: std.mem.Allocator, body: []const u8) ![]const u8 {
    return std.fmt.allocPrint(alloc, "HTTP 200: {s}", .{utf8Prefix(body, excerpt_max)});
}
