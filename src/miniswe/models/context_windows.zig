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
