//! ¿Puede leerse del cache del proveedor la petición de resumen?
//!
//! El resumen de una compactación reusa el prefijo literal de la conversación
//! (cabeza + tramo que se va a resumir) y pone la directiva al final: si ese
//! prefijo está en el cache del proveedor, el resumen se paga a precio de
//! lectura. Si NO está, se paga entero y además se escribe en cache un
//! prefijo que nadie vuelve a pedir.
//!
//! Auditoría 2026-11-12 (sesiones reales por el gateway local): de 5
//! compactaciones, 1 pegó (98.6%) y 4 no (1–4%), con 1.02M tokens escritos
//! para nada. En las 4 la causa fue la misma: el corte caía antes de la
//! última vez que el cache se había reiniciado.
//!
//! Un proveedor con puntos de cache explícitos (Anthropic) sólo encuentra el
//! prefijo donde un request anterior dejó un punto: la cola de cada request.
//! Cuando el cache se reinicia —una pausa más larga que su vida, la
//! compactación anterior, un cambio de effort o de modelo— los puntos viejos
//! desaparecen y los nuevos empiezan en la cola del primer request que sigue.
//! Un corte anterior a esa cola ya no tiene punto que leer.
//!
//! Aquí se saca esa foto de las mediciones que ya guarda cada respuesta
//! (`extra.prompt_tokens`, `extra.cached_tokens`, `extra.timestamp`); no hay
//! estado propio ni llamadas al proveedor.
const std = @import("std");

/// Una llamada facturada: la respuesta del asistente con lo que midió el
/// proveedor.
pub const Call = struct {
    /// Índice del mensaje del asistente en el historial.
    index: usize,
    prompt: u64,
    cached: u64,
    /// Hora de la respuesta (segundos); null si no se guardó.
    timestamp: ?f64,
};

pub const Snapshot = struct {
    /// Última llamada medida; null = no hay mediciones.
    last: ?Call = null,
    /// Índice del mensaje del asistente de la última llamada que NO leyó del
    /// cache el prefijo que ya se había enviado (la primera de la sesión
    /// cuenta: ahí empieza el cache). Los puntos de cache vigentes están en
    /// las colas de los requests desde esa llamada.
    reset_index: usize = 0,
};

/// Lo que se sabe del cache del proveedor en uso.
pub const Provider = struct {
    /// Vida del cache sin lecturas, en segundos; null = no se conoce.
    expiry_s: ?f64,
    /// Cache con puntos explícitos (Anthropic): el prefijo sólo pega donde
    /// un request anterior dejó un punto. Los que cachean por prefijo
    /// (z.ai, DeepSeek) encuentran cualquier prefijo común.
    breakpoints: bool,
};

/// Parte del prefijo ya enviado que tiene que haber pegado para que la
/// llamada no cuente como reinicio del cache.
const hit_share_percent: u64 = 50;

fn callAt(messages: []const std.json.Value, index: usize) ?Call {
    const msg = messages[index];
    if (msg != .object) return null;
    const extra = msg.object.get("extra") orelse return null;
    if (extra != .object) return null;
    if (extra.object.get("usage_missing")) |flag| {
        if (flag == .bool and flag.bool) return null;
    }
    const prompt = extra.object.get("prompt_tokens") orelse return null;
    if (prompt != .integer or prompt.integer <= 0) return null;
    const cached: u64 = if (extra.object.get("cached_tokens")) |v|
        (if (v == .integer and v.integer > 0) @intCast(v.integer) else 0)
    else
        0;
    const timestamp: ?f64 = if (extra.object.get("timestamp")) |v| switch (v) {
        .float => |f| f,
        .integer => |i| @floatFromInt(i),
        else => null,
    } else null;
    return .{ .index = index, .prompt = @intCast(prompt.integer), .cached = cached, .timestamp = timestamp };
}

/// Foto del cache según las llamadas medidas de `messages`.
pub fn snapshot(messages: []const std.json.Value) Snapshot {
    var out: Snapshot = .{};
    var previous: ?Call = null;
    for (messages, 0..) |_, index| {
        const call = callAt(messages, index) orelse continue;
        if (previous) |prev| {
            // Lo que ya se había enviado y este request repite: lo menor de
            // los dos prompts (tras compactar, el nuevo es más chico).
            const resent = @min(prev.prompt, call.prompt);
            const missed = resent -| call.cached;
            if (missed * 100 > resent * hit_share_percent) out.reset_index = index;
        } else {
            out.reset_index = index;
        }
        previous = call;
        out.last = call;
    }
    return out;
}

/// ¿Puede pegar en el cache un request que reusa el prefijo literal hasta
/// `cut` (primer mensaje que NO viaja)?
///
/// `view_reset`: índice desde el que cambió la vista enviada sin que todavía
/// haya una llamada medida que lo refleje (la compactación vigente: su
/// `messages_at_compaction`); 0 si no aplica.
///
/// Sin mediciones, sin hora o sin vida de cache conocida no se puede afirmar
/// que no pega: devuelve true y el resumen va como siempre.
pub fn replayCanHit(snap: Snapshot, provider: Provider, now_s: f64, cut: usize, view_reset: usize) bool {
    const last = snap.last orelse return true;
    if (provider.expiry_s) |expiry| {
        if (last.timestamp) |ts| {
            if (now_s - ts >= expiry) return false;
        }
    }
    // La vista cambió y todavía no se envió ningún request con ella: el
    // proveedor no la conoce, con ningún esquema de cache.
    if (view_reset > 0 and last.index < view_reset) return false;
    if (provider.breakpoints and cut < @max(snap.reset_index, view_reset)) return false;
    return true;
}

/// ¿Sigue vivo el cache? (misma regla de vencimiento que `replayCanHit`).
pub fn warm(snap: Snapshot, provider: Provider, now_s: f64) bool {
    const last = snap.last orelse return true;
    const expiry = provider.expiry_s orelse return true;
    const ts = last.timestamp orelse return true;
    return now_s - ts < expiry;
}
