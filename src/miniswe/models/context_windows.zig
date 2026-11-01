//! Ventanas de contexto VERIFICADAS, para no inventar un denominador.
//!
//! Fuentes (consultadas el 2026-10-26):
//!   - docs.z.ai, página de GLM-5.3: «GLM-5.3 currently supports text-only
//!     inputs, with a 1M-token context window and a maximum output length of
//!     128K tokens.»
//!   - models.dev (mismo catálogo del que Maka proyecta capacidades):
//!     `zai/glm-5.3-flash`, `zai/glm-5.3` y `zhipuai/glm-5.3-flash` →
//!     límite de contexto 1.000.000.
//!
//! Regla del contrato (CONTRATO_CACHE_TOKENS §ventana): config del modelo >
//! `MSWEA_CONTEXT_WINDOW` > esta tabla > **sin denominador**. Nada de un 200k
//! fijo para cualquier modelo.
//!
//! La tabla es deliberadamente corta: sólo entran modelos con cifra confirmada
//! y consistente entre fuentes. Donde las fuentes discrepan (p. ej. la familia
//! GLM-5/5.1/5.2 según el proveedor), no se adivina: `null` y el statusline
//! publica sólo lo usado.
const std = @import("std");

const Entry = struct { name: []const u8, window: u32 };

const entries = [_]Entry{
    // GLM-5.3 y sus variantes: 1M confirmado por docs.z.ai y models.dev.
    .{ .name = "glm-5.3", .window = 1_000_000 },
    .{ .name = "glm-5.3-flash", .window = 1_000_000 },
    .{ .name = "glm-5.3-flashx", .window = 1_000_000 },
    .{ .name = "glm-5.3-prime", .window = 1_000_000 },
};

/// Ventana de contexto del modelo, o `null` si no está verificada.
/// Acepta el nombre con prefijo de proveedor (`zai/glm-5.3-flash`,
/// `zai-org/GLM-5.3-Flash`) y no distingue mayúsculas.
pub fn lookup(model_name: []const u8) ?u32 {
    // Catálogo portado desde Maka: 89 modelos con ventana verificada.
    if (@import("model_registry.zig").find(model_name)) |entry| return entry.context_window;
    var bare = model_name;
    if (std.mem.lastIndexOfScalar(u8, bare, '/')) |slash| bare = bare[slash + 1 ..];
    bare = std.mem.trim(u8, bare, " \t");

    var buf: [128]u8 = undefined;
    if (bare.len > buf.len) return null;
    const lower = std.ascii.lowerString(&buf, bare);
    for (entries) |e| {
        if (std.mem.eql(u8, lower, e.name)) return e.window;
    }
    return null;
}

/// Límite de contexto que declara el error de overflow del proveedor:
/// `This model's maximum context length is 131072 tokens` → 131 072;
/// `prompt is too long: 210000 tokens > 200000 maximum` → 200 000;
/// `... exceeds the limit of 262144 tokens` → 262 144. null si el texto no
/// trae una cifra creíble (≥ 1 000) junto a «maximum», «limit» o «context».
/// Con ella la TUI aprende la ventana real cuando el registro la sobrestima
/// (PLAN_PARIDAD_CACHE_DSH B2: muse-wonder registrado en 1M colapsó en 262k).
pub fn limitFromOverflowText(text: []const u8) ?u32 {
    var buf: [4096]u8 = undefined;
    const n = @min(text.len, buf.len);
    const lower = std.ascii.lowerString(buf[0..n], text[0..n]);
    // `N maximum`: la cifra justo antes de la palabra.
    if (std.mem.indexOf(u8, lower, " maximum")) |at| {
        var end = at;
        while (end > 0 and lower[end - 1] == ' ') end -= 1;
        var start = end;
        while (start > 0 and std.ascii.isDigit(lower[start - 1])) start -= 1;
        if (end > start) {
            if (credible(lower[start..end])) |v| return v;
        }
    }
    // `maximum context length is N`, `limit of N`, `context window of N`.
    for ([_][]const u8{ "maximum", "limit", "context" }) |word| {
        var from: usize = 0;
        while (std.mem.indexOfPos(u8, lower, from, word)) |at| {
            from = at + word.len;
            var i = from;
            // La cifra tiene que llegar pronto: «maximum context length is».
            const stop = @min(lower.len, from + 40);
            while (i < stop and !std.ascii.isDigit(lower[i])) i += 1;
            if (i >= stop) continue;
            var j = i;
            while (j < lower.len and std.ascii.isDigit(lower[j])) j += 1;
            if (credible(lower[i..j])) |v| return v;
        }
    }
    return null;
}

fn credible(digits: []const u8) ?u32 {
    const v = std.fmt.parseInt(u64, digits, 10) catch return null;
    if (v < 1000 or v > std.math.maxInt(u32)) return null;
    return @intCast(v);
}
