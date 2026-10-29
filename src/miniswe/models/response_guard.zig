//! Guarda del cuerpo de un 200 del proveedor. Los cuatro modelos HTTP
//! (litellm, textbased, response y providers) leían `parsed.object` sin
//! comprobar el tipo: un gateway que contestaba 200 con `[]`, `null` o un
//! string tumbaba el proceso con un panic a mitad de turno. Aquí se valida
//! una sola vez y el fallo sale como error del proveedor, con el cuerpo en
//! el texto de error del modelo.
const std = @import("std");
const Value = std.json.Value;

/// Profundidad máxima aceptada en un 200. La respuesta normal está en torno
/// a 10 niveles y el historial añade unos 3 al persistirla. A partir de 64,
/// serializar `extra.response` se acerca al límite interno de 256 y deja de
/// ser un payload creíble.
pub const max_response_depth: usize = 64;

/// Parsea el cuerpo y exige un objeto JSON. Los errores de sintaxis salen
/// tal cual (un 200 con HTML sigue dando SyntaxError); un JSON válido que no
/// es objeto devuelve error.InvalidProviderResponse.
pub fn parseObject(alloc: std.mem.Allocator, body: []const u8) !Value {
    if (try depthExceeds(alloc, body, max_response_depth)) return error.ResponseTooDeep;
    const parsed = try std.json.parseFromSliceLeaky(Value, alloc, body, .{});
    if (parsed != .object) return error.InvalidProviderResponse;
    return parsed;
}

/// Recorre los tokens sin construir el Value para cortar antes de que la
/// recursión llegue al serializador. Los corchetes dentro de strings no suben
/// la pila. Un JSON inválido devuelve false: el parse real dicta el error.
pub fn depthExceeds(alloc: std.mem.Allocator, body: []const u8, limit: usize) !bool {
    var scanner = std.json.Scanner.initCompleteInput(alloc, body);
    defer scanner.deinit();
    while (true) {
        const token = scanner.next() catch return false;
        if (scanner.stackHeight() > limit) return true;
        if (token == .end_of_document) return false;
    }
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

/// Texto visible para los dos errores de shape que el propio guard detecta.
pub fn parseErrorText(alloc: std.mem.Allocator, body: []const u8, e: anyerror) !?[]const u8 {
    return switch (e) {
        error.InvalidProviderResponse => try invalidBodyText(alloc, body),
        error.ResponseTooDeep => "HTTP 200: response with more than 64 nesting levels.",
        else => null,
    };
}
