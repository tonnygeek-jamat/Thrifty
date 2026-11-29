//! Clon de minisweagent/models/utils/cache_control.py, con una desviación
//! deliberada: además del punto de cache al final de la conversación (lo que
//! hace el original), se marca también el final del system prompt del arnés.
//! Son 2 de los 4 puntos que admite Anthropic; el de la cabeza es el que
//! conserva el prefijo estable cuando la cola se reescribe.
const std = @import("std");
const Value = std.json.Value;
const serialize = @import("../serialize.zig");

pub const Mode = enum { default_end };

pub fn parseMode(s: ?[]const u8) error{InvalidCacheControlMode}!?Mode {
    const v = s orelse return null;
    if (std.mem.eql(u8, v, "default_end")) return .default_end;
    return error.InvalidCacheControlMode;
}

/// TTL del punto de cache. null = el default de Anthropic (5 min). `"1h"`
/// lo pide DSH con `PI_CACHE_RETENTION=long` y en sus datos sobrevive a
/// idles de 20 a 32 min (PLAN_PARIDAD_CACHE_DSH fase E). Lo fija
/// `setCacheControlTtl` antes de marcar; los marcadores de un mismo request
/// llevan el mismo TTL.
threadlocal var marker_ttl: ?[]const u8 = null;

/// Apaga los puntos de cache de los requests que este hilo arme a partir de
/// ahora (y quita los que los mensajes ya traigan). Es para peticiones de un
/// solo uso —el resumen de una compactación que va como transcripción—: un
/// punto en ellas hace que el proveedor ESCRIBA en cache (más caro que la
/// entrada normal) un prefijo que nadie vuelve a pedir. Quien lo apaga lo
/// vuelve a encender al terminar su request.
threadlocal var markers_off: bool = false;
/// Petición auxiliar de resumen que reusa el prefijo: puede LEER un
/// `CachedContent` existente pero no debe crear ni reemplazar recursos en
/// Google (el prefijo completo se descarta en cuanto el resumen termina).
threadlocal var summary_reuse_only: bool = false;
/// Petición auxiliar de resumen de un solo uso (transcripción comprimida):
/// no reusa el prefijo KV, así que omite `tools` y `tool_choice` para ahorrar
/// tokens de esquema e impedir que el modelo gaste la llamada invocando una
/// herramienta en vez de devolver el resumen en texto.
threadlocal var summary_no_tools: bool = false;

pub fn setMarkersOff(off: bool) void {
    markers_off = off;
}

pub fn isMarkersOff() bool {
    return markers_off;
}

pub fn setSummaryReuseOnly(reuse_only: bool) void {
    summary_reuse_only = reuse_only;
}

pub fn isSummaryReuseOnly() bool {
    return summary_reuse_only;
}

pub fn setSummaryNoTools(no_tools: bool) void {
    summary_no_tools = no_tools;
}

pub fn isSummaryNoTools() bool {
    return summary_no_tools;
}

fn ephemeral(alloc: std.mem.Allocator) std.mem.Allocator.Error!Value {
    var o: std.json.ObjectMap = .empty;
    try o.put(alloc, "type", .{ .string = "ephemeral" });
    if (marker_ttl) |ttl| try o.put(alloc, "ttl", .{ .string = ttl });
    return .{ .object = o };
}

/// Bloques de contenido que el mensaje aporta al request de Anthropic: el
/// texto, cada tool_use y cada tool_result cuentan uno.
fn blockCount(entry: Value) usize {
    if (entry != .object) return 1;
    var n: usize = 0;
    if (entry.object.get("content")) |c| {
        switch (c) {
            .array => |arr| n += arr.items.len,
            .string => |text| n += @intFromBool(text.len > 0),
            else => {},
        }
    }
    if (entry.object.get("tool_calls")) |calls| {
        if (calls == .array) n += calls.array.items.len;
    }
    return @max(n, 1);
}

/// Anthropic busca el hit hasta ~20 bloques antes del punto de cache. Un
/// paso con 10 o más tools paralelas mete más que eso entre el punto del
/// request anterior y el nuevo, y la búsqueda ya no llega a la entrada
/// escrita: miss completo. Con un punto intermedio en el último mensaje del
/// request anterior (justo antes del assistant que abrió el paso), la entrada
/// se encuentra. 18 deja margen bajo el lookback.
pub const lookback_blocks: usize = 18;

fn intermediateIndex(out: []const Value) ?usize {
    if (out.len < 3) return null;
    var i = out.len - 1;
    var blocks: usize = 0;
    while (i > 0) : (i -= 1) {
        blocks += blockCount(out[i]);
        const role = if (out[i] == .object) out[i].object.get("role") else null;
        if (role != null and role.? == .string and std.mem.eql(u8, role.?.string, "assistant")) {
            if (blocks <= lookback_blocks) return null;
            return i - 1;
        }
    }
    return null;
}

fn clearCacheControl(alloc: std.mem.Allocator, entry: *Value) std.mem.Allocator.Error!void {
    if (entry.* == .object) {
        const content_ptr = entry.object.getPtr("content");
        if (content_ptr) |cp| {
            if (cp.* == .array) {
                for (cp.array.items) |*item| {
                    if (item.* == .object) {
                        _ = item.object.orderedRemove("cache_control");
                    }
                }
            }
        }
        _ = entry.object.orderedRemove("cache_control");
    }
    _ = alloc;
}

fn isEmptyTextBlock(item: Value) bool {
    if (item != .object) return false;
    const t_kind = item.object.get("type") orelse return false;
    if (t_kind != .string or !std.mem.eql(u8, t_kind.string, "text")) return false;
    const text = item.object.get("text") orelse return true;
    return text == .string and text.string.len == 0;
}

fn isSystemEntry(entry: Value) bool {
    if (entry != .object) return false;
    const role = entry.object.get("role") orelse return false;
    if (role != .string) return false;
    return std.mem.eql(u8, role.string, "system");
}

fn contentText(entry: Value) ?[]const u8 {
    const content = entry.object.get("content") orelse return null;
    if (content == .null) return null;
    if (content == .string) return content.string;
    if (content == .array and content.array.items.len == 1) {
        const first = content.array.items[0];
        if (first == .object) {
            if (first.object.get("text")) |t| {
                if (t == .string) return t.string;
            }
        }
    }
    return "";
}

fn setCacheControlOnEntry(alloc: std.mem.Allocator, entry: *Value) std.mem.Allocator.Error!void {
    if (entry.* != .object) return;
    const role = entry.object.get("role");
    const is_tool = role != null and role.? == .string and std.mem.eql(u8, role.?.string, "tool");
    const content = entry.object.get("content") orelse {
        try entry.object.put(alloc, "cache_control", try ephemeral(alloc));
        return;
    };
    if (is_tool) {
        if (content == .array) {
            const cp = entry.object.getPtr("content").?;
            for (cp.array.items) |*item| {
                if (item.* == .object) {
                    _ = item.object.orderedRemove("cache_control");
                }
            }
        }
        try entry.object.put(alloc, "cache_control", try ephemeral(alloc));
        return;
    }
    if (content == .null) {
        try entry.object.put(alloc, "cache_control", try ephemeral(alloc));
        return;
    }
    if (content != .array) {
        const text = contentText(entry.*) orelse "";
        if (text.len == 0) {
            try entry.object.put(alloc, "cache_control", try ephemeral(alloc));
            return;
        }
        var block: std.json.ObjectMap = .empty;
        try block.put(alloc, "type", .{ .string = "text" });
        try block.put(alloc, "text", .{ .string = try alloc.dupe(u8, text) });
        try block.put(alloc, "cache_control", try ephemeral(alloc));
        var arr = std.json.Array.init(alloc);
        try arr.append(.{ .object = block });
        try entry.object.put(alloc, "content", .{ .array = arr });
        return;
    }
    const cp = entry.object.getPtr("content").?;
    var i: usize = cp.array.items.len;
    while (i > 0) {
        i -= 1;
        if (cp.array.items[i] == .object and !isEmptyTextBlock(cp.array.items[i])) {
            try cp.array.items[i].object.put(alloc, "cache_control", try ephemeral(alloc));
            return;
        }
    }
    try entry.object.put(alloc, "cache_control", try ephemeral(alloc));
}

/// `setCacheControl` con TTL explícito en los marcadores (null = 5 min).
pub fn setCacheControlTtl(
    alloc: std.mem.Allocator,
    messages: []const Value,
    mode: ?Mode,
    ttl: ?[]const u8,
) std.mem.Allocator.Error![]Value {
    marker_ttl = ttl;
    defer marker_ttl = null;
    return setCacheControl(alloc, messages, mode, 0);
}

pub fn setCacheControl(
    alloc: std.mem.Allocator,
    messages: []const Value,
    mode: ?Mode,
    last_n_messages_offset: u32,
) std.mem.Allocator.Error![]Value {
    _ = last_n_messages_offset; // deprecado sin efecto
    if (mode == null) {
        var out = try alloc.alloc(Value, messages.len);
        for (messages, 0..) |m, i| out[i] = m;
        return out;
    }
    if (markers_off) {
        var clean = try alloc.alloc(Value, messages.len);
        for (messages, 0..) |m, i| {
            clean[i] = try serialize.deepCopy(alloc, m);
            try clearCacheControl(alloc, &clean[i]);
        }
        return clean;
    }
    var out: std.ArrayList(Value) = .empty;
    var i: usize = messages.len;
    while (i > 0) {
        i -= 1;
        var entry = try serialize.deepCopy(alloc, messages[i]);
        try clearCacheControl(alloc, &entry);
        if (i == messages.len - 1) {
            try setCacheControlOnEntry(alloc, &entry);
        }
        try out.append(alloc, entry);
    }
    // invertir (estaban en orden inverso)
    var a: usize = 0;
    var b: usize = out.items.len;
    while (a + 1 < b) {
        const tmp = out.items[a];
        out.items[a] = out.items[b - 1];
        out.items[b - 1] = tmp;
        a += 1;
        b -= 1;
    }
    // Cabeza: el system prompt del arnés es política estable. Marcar también
    // su final le da al proveedor un punto de cache que SOBREVIVE cuando la
    // cola se reescribe (poda de imágenes, compactación, /clear); con sólo el
    // punto de la cola, ese prefijo se vuelve a escribir entero. Anthropic
    // admite hasta 4 puntos por petición: aquí se usan 2. Si el system es el
    // único mensaje, la marca de cola ya lo cubre.
    if (out.items.len > 1 and isSystemEntry(out.items[0])) {
        try setCacheControlOnEntry(alloc, &out.items[0]);
    }
    // Tercer punto (de 4) solo cuando el último paso supera el lookback.
    if (intermediateIndex(out.items)) |at| {
        if (at > 0 or !isSystemEntry(out.items[0])) try setCacheControlOnEntry(alloc, &out.items[at]);
    }
    return out.items;
}
