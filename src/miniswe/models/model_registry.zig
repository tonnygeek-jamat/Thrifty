//! Catálogo de modelos PORTADO 1:1 desde Maka (`@maka/core` →
//! `model-metadata.generated.js`, derivado de models.dev) cruzado con lo que el
//! gateway local cliproxy expone realmente en `/v1/models`.
//!
//! Cada entrada lleva la RUTA con la que se sirve aquí, la ventana de contexto,
//! la salida máxima, los niveles de esfuerzo de razonamiento, si acepta
//! imágenes. NO lleva salud: una medición congelada envejece en cuanto cambia
//! una credencial y producía avisos falsos (claude-opus-5-5 "sin credencial"
//! respondiendo HTTP 200). La explicación de un fallo sale SOLO de la respuesta
//! real del gateway (explainProviderError).
//!
//! Rutas:
//!   .cliproxy → gateway local (127.0.0.1:18317, sin api-key). La afinidad de
//!               sesión se ata con `prompt_cache_key`, que es también la clave
//!               del prompt cache de la config de cliproxy.
//!   .zai      → open.bigmodel.cn/api/coding/paas/v4 (GLM_API_KEY)
//!   .kimi     → api.kimi.com/coding/v1 (KIMI_API_KEY)
//!   .deepseek → api.deepseek.com/v1 (DEEPSEEK_API_KEY)
//!   .vertex   → Vertex AI pay per use, endpoint OpenAI-compatible del
//!               proyecto (`…/endpoints/openapi`), con token OAuth del service
//!               account (vertex_auth.zig). Ids `vertex/<modelo>`; el body
//!               lleva `google/<modelo>`.
const std = @import("std");
const response_guard = @import("response_guard.zig");

pub const Route = enum { cliproxy, zai, kimi, deepseek, vertex };

/// Motivo de un fallo REAL, clasificado desde la respuesta del gateway.
pub const Health = enum {
    ok,
    /// El plan/la suscripción no incluye este modelo (403/426/1311/1113).
    quota,
    /// El gateway no tiene credencial viva para ese upstream (503).
    auth,
    /// El upstream no reconoce el id (400 model_not_found).
    not_served,
    /// Límite o cuota temporal del proveedor (429).
    rate,
    /// Ruta directa: el proveedor rechazó la credencial o no llegó ninguna
    /// (401, o 403 «invalid api key»).
    credential,
    /// Ruta directa: el proveedor no está disponible (502/503/504).
    unavailable,
};

pub fn healthNote(health: Health) []const u8 {
    return switch (health) {
        .ok => "",
        .quota => "el plan de esa cuenta no incluye este modelo",
        .auth => "el gateway local no tiene credencial viva para este modelo",
        .not_served => "el upstream no sirve ese id",
        .rate => "límite o cuota temporal del proveedor",
        .credential => "el proveedor rechazó la credencial",
        .unavailable => "el proveedor no está disponible o está saturado",
    };
}

/// Por dónde viajó el request que falló. El default (gateway) reproduce la
/// explicación de siempre; una ruta directa (z.ai, Kimi, OpenAI…) no puede
/// culpar al gateway local y nombra la clave que se mandó.
pub const ErrorContext = struct {
    gateway: bool = true,
    /// Quién rechazó la clave en la nota («z.ai», «Kimi»…).
    provider_label: []const u8 = "",
    /// Variable de entorno con la clave de esa ruta («GLM_API_KEY»).
    key_env: []const u8 = "",
    /// La variable existe y no está vacía (si no, el request salió sin
    /// cabecera de autorización).
    key_present: bool = true,
};

pub const Entry = struct {
    id: []const u8,
    route: Route,
    context_window: u32,
    max_output: u32,
    efforts: []const []const u8,
    vision: bool,
    supports_web_search: bool = false,
    /// Aclaración opcional para la UI (p. ej. dónde está el mismo modelo por
    /// otra cuenta/upstream).
    note: []const u8 = "",
};

pub const cliproxy_default_base = "http://127.0.0.1:18317/v1";
pub const zai_default_base = "https://open.bigmodel.cn/api/coding/paas/v4";
pub const kimi_default_base = "https://api.kimi.com/coding/v1";
pub const deepseek_default_base = "https://api.deepseek.com/v1";

pub const entries = [_]Entry{
    // anthropic
    .{ .id = "claude-fable-5", .route = .cliproxy, .context_window = 1000000, .max_output = 128000, .vision = true, .efforts = &.{ "low", "medium", "high", "xhigh", "max" } },
    // anthropic
    .{ .id = "claude-fable-5-1", .route = .cliproxy, .context_window = 1000000, .max_output = 128000, .vision = true, .efforts = &.{ "low", "medium", "high", "xhigh", "max" } },
    // inferido
    .{ .id = "claude-fable-5-1-devin", .route = .cliproxy, .context_window = 1000000, .max_output = 128000, .vision = true, .efforts = &.{ "low", "medium", "high", "xhigh", "max" } },
    // alias:claude-fable-5-1
    .{ .id = "claude-fable-5-5", .route = .cliproxy, .context_window = 1000000, .max_output = 128000, .vision = true, .efforts = &.{ "low", "medium", "high", "xhigh", "max" } },
    // github-copilot
    .{ .id = "claude-fable-5.1", .route = .cliproxy, .context_window = 1000000, .max_output = 128000, .vision = true, .efforts = &.{ "low", "medium", "high", "xhigh", "max" } },
    // anthropic
    .{ .id = "claude-fable-5-2", .route = .cliproxy, .context_window = 1000000, .max_output = 128000, .vision = true, .efforts = &.{ "low", "medium", "high", "xhigh", "max" } },
    // alias:claude-fable-5-2
    .{ .id = "claude-fable-5.2", .route = .cliproxy, .context_window = 1000000, .max_output = 128000, .vision = true, .efforts = &.{ "low", "medium", "high", "xhigh", "max" } },
    // alias:claude-fable-5-1
    .{ .id = "claude-fable-5.5", .route = .cliproxy, .context_window = 1000000, .max_output = 128000, .vision = true, .efforts = &.{ "low", "medium", "high", "xhigh", "max" } },
    // anthropic
    .{ .id = "claude-haiku-4-5-20251001", .route = .cliproxy, .context_window = 200000, .max_output = 64000, .vision = true, .efforts = &.{} },
    // anthropic
    .{ .id = "claude-opus-4-5-20251101", .route = .cliproxy, .context_window = 200000, .max_output = 64000, .vision = true, .efforts = &.{ "low", "medium", "high" } },
    // anthropic
    .{ .id = "claude-opus-4-6", .route = .cliproxy, .context_window = 1000000, .max_output = 128000, .vision = true, .efforts = &.{ "low", "medium", "high", "max" } },
    // inferido
    .{ .id = "claude-opus-4-6-thinking", .route = .cliproxy, .context_window = 1000000, .max_output = 128000, .vision = true, .efforts = &.{ "low", "medium", "high", "max" } },
    // anthropic
    .{ .id = "claude-opus-4-7", .route = .cliproxy, .context_window = 1000000, .max_output = 128000, .vision = true, .efforts = &.{ "low", "medium", "high", "xhigh", "max" } },
    // anthropic
    .{ .id = "claude-opus-4-8", .route = .cliproxy, .context_window = 1000000, .max_output = 128000, .vision = true, .efforts = &.{ "low", "medium", "high", "xhigh", "max" } },
    // anthropic
    .{ .id = "claude-opus-5", .route = .cliproxy, .context_window = 1000000, .max_output = 128000, .vision = true, .efforts = &.{ "low", "medium", "high", "xhigh", "max" } },
    // anthropic
    .{ .id = "claude-opus-5-5", .route = .cliproxy, .context_window = 1000000, .max_output = 128000, .vision = true, .efforts = &.{ "low", "medium", "high", "xhigh", "max" } },
    // inferido
    .{ .id = "claude-opus-5-5-high", .route = .cliproxy, .context_window = 1000000, .max_output = 128000, .vision = true, .efforts = &.{ "low", "medium", "high", "xhigh", "max" } },
    // github-copilot
    .{ .id = "claude-opus-5.5", .route = .cliproxy, .context_window = 1000000, .max_output = 128000, .vision = true, .efforts = &.{ "low", "medium", "high", "xhigh", "max" } },
    // anthropic
    .{ .id = "claude-sonnet-4-5-20250929", .route = .cliproxy, .context_window = 1000000, .max_output = 64000, .vision = true, .efforts = &.{} },
    // anthropic
    .{ .id = "claude-sonnet-4-6", .route = .cliproxy, .context_window = 1000000, .max_output = 128000, .vision = true, .efforts = &.{ "low", "medium", "high", "max" } },
    // anthropic
    .{ .id = "claude-sonnet-5", .route = .cliproxy, .context_window = 1000000, .max_output = 128000, .vision = true, .efforts = &.{ "low", "medium", "high", "xhigh", "max" } },
    // inferido
    // La ruta "anthropic" del gateway está caída (token inválido); el mismo
    // Sonnet 5.5 sí se sirve por antigravity como `claude-sonnet-5-5-high`.
    .{ .id = "claude-sonnet-5-5", .route = .cliproxy, .context_window = 1000000, .max_output = 128000, .vision = true, .note = "por antigravity está como claude-sonnet-5-5-high", .efforts = &.{ "low", "medium", "high", "xhigh", "max" } },
    // inferido
    .{ .id = "claude-sonnet-5-5-high", .route = .cliproxy, .context_window = 1000000, .max_output = 128000, .vision = true, .efforts = &.{ "low", "medium", "high", "xhigh", "max" } },
    // Sonnet 5.5 servido por antigravity con la cuenta que sí tiene acceso
    // (la variante tonnygeek/... responde 404 en el upstream).
    .{ .id = "estudiaconmigoelverbo/claude-sonnet-5-5-high", .route = .cliproxy, .context_window = 1000000, .max_output = 128000, .vision = true, .note = "antigravity · Sonnet 5.5", .efforts = &.{ "low", "medium", "high", "xhigh", "max" } },
    // alias:gpt-5.6-terra
    .{ .id = "codex-auto-review", .route = .cliproxy, .context_window = 1050000, .max_output = 128000, .vision = true, .efforts = &.{ "none", "low", "medium", "high", "xhigh", "max" } },
    // inferido
    .{ .id = "composer-2.5", .route = .cliproxy, .context_window = 256000, .max_output = 64000, .vision = false, .efforts = &.{ "low", "medium", "high" } },
    // inferido
    .{ .id = "composer-2.5-fast", .route = .cliproxy, .context_window = 256000, .max_output = 64000, .vision = false, .efforts = &.{ "low", "medium", "high" } },
    // deepseek (catálogo oficial vivo de api.deepseek.com/v1/models)
    .{ .id = "deepseek-flash", .route = .deepseek, .context_window = 1048576, .max_output = 393216, .vision = true, .efforts = &.{ "off", "low", "high", "max" } },
    // deepseek (catálogo oficial vivo de api.deepseek.com/v1/models)
    .{ .id = "deepseek-v4-pro", .route = .deepseek, .context_window = 1048576, .max_output = 393216, .vision = false, .efforts = &.{ "off", "low", "high", "max" } },
    // alias:claude-fable-5-1
    .{ .id = "fable-5-1", .route = .cliproxy, .context_window = 1000000, .max_output = 128000, .vision = true, .efforts = &.{ "low", "medium", "high", "xhigh", "max" } },
    // alias:claude-fable-5-1
    .{ .id = "fable-5.1", .route = .cliproxy, .context_window = 1000000, .max_output = 128000, .vision = true, .efforts = &.{ "low", "medium", "high", "xhigh", "max" } },
    // alias:claude-fable-5-2
    .{ .id = "fable-5-2", .route = .cliproxy, .context_window = 1000000, .max_output = 128000, .vision = true, .efforts = &.{ "low", "medium", "high", "xhigh", "max" } },
    // alias:claude-fable-5-2
    .{ .id = "fable-5.2", .route = .cliproxy, .context_window = 1000000, .max_output = 128000, .vision = true, .efforts = &.{ "low", "medium", "high", "xhigh", "max" } },
    // opencode
    .{ .id = "gemini-3-flash", .route = .cliproxy, .context_window = 1048576, .max_output = 65536, .vision = true, .supports_web_search = true, .efforts = &.{ "minimal", "low", "medium", "high" } },
    // google
    .{ .id = "gemini-3.1-flash-lite", .route = .cliproxy, .context_window = 1048576, .max_output = 65536, .vision = true, .supports_web_search = true, .efforts = &.{ "minimal", "low", "medium", "high" } },
    // google
    .{ .id = "gemini-3.5-flash-lite", .route = .cliproxy, .context_window = 1048576, .max_output = 65536, .vision = true, .supports_web_search = true, .efforts = &.{ "minimal", "low", "medium", "high" } },
    // google
    .{ .id = "gemini-3.8-flash", .route = .cliproxy, .context_window = 1048576, .max_output = 65536, .vision = true, .supports_web_search = true, .efforts = &.{ "low", "medium", "high" } },
    // inferido
    .{ .id = "gemini-3.8-flash-high", .route = .cliproxy, .context_window = 1000000, .max_output = 64000, .vision = true, .supports_web_search = true, .efforts = &.{ "low", "medium", "high" } },
    // inferido
    .{ .id = "gemini-3.8-flash-low", .route = .cliproxy, .context_window = 1000000, .max_output = 64000, .vision = true, .supports_web_search = true, .efforts = &.{ "low", "medium", "high" } },
    // inferido
    .{ .id = "gemini-3.8-flash-medium", .route = .cliproxy, .context_window = 1000000, .max_output = 64000, .vision = true, .supports_web_search = true, .efforts = &.{ "low", "medium", "high" } },
    // inferido
    .{ .id = "gemini-3.8-flash-tiered", .route = .cliproxy, .context_window = 1000000, .max_output = 64000, .vision = true, .supports_web_search = true, .efforts = &.{ "low", "medium", "high" } },
    // inferido
    .{ .id = "gemini-4-argon", .route = .cliproxy, .context_window = 1000000, .max_output = 64000, .vision = true, .supports_web_search = true, .efforts = &.{ "low", "medium", "high" } },
    // inferido
    .{ .id = "gemini-4-argon-high", .route = .cliproxy, .context_window = 1000000, .max_output = 64000, .vision = true, .supports_web_search = true, .efforts = &.{ "low", "medium", "high" } },
    // inferido
    .{ .id = "gemini-4-argon-low", .route = .cliproxy, .context_window = 1000000, .max_output = 64000, .vision = true, .supports_web_search = true, .efforts = &.{ "low", "medium", "high" } },
    // inferido
    .{ .id = "gemini-4-argon-medium", .route = .cliproxy, .context_window = 1000000, .max_output = 64000, .vision = true, .supports_web_search = true, .efforts = &.{ "low", "medium", "high" } },
    // google
    .{ .id = "gemini-4-hydrogen", .route = .cliproxy, .context_window = 1048576, .max_output = 262144, .vision = true, .supports_web_search = true, .efforts = &.{ "low", "medium", "high", "extra" } },
    .{ .id = "gemini-4-hydrogen-low", .route = .cliproxy, .context_window = 1048576, .max_output = 262144, .vision = true, .supports_web_search = true, .efforts = &.{ "low", "medium", "high" } },
    .{ .id = "gemini-4-hydrogen-medium", .route = .cliproxy, .context_window = 1048576, .max_output = 262144, .vision = true, .supports_web_search = true, .efforts = &.{ "low", "medium", "high" } },
    .{ .id = "gemini-4-hydrogen-high", .route = .cliproxy, .context_window = 1048576, .max_output = 262144, .vision = true, .supports_web_search = true, .efforts = &.{ "low", "medium", "high" } },
    .{ .id = "gemini-4-hydrogen-xhigh", .route = .cliproxy, .context_window = 1048576, .max_output = 262144, .vision = true, .supports_web_search = true, .efforts = &.{ "low", "medium", "high", "extra" } },
    .{ .id = "gemini-4-hydrogen-tiered-high", .route = .cliproxy, .context_window = 1048576, .max_output = 262144, .vision = true, .supports_web_search = true, .efforts = &.{ "low", "medium", "high" } },
    .{ .id = "gemini-4-hydrogen-tiered-xhigh", .route = .cliproxy, .context_window = 1048576, .max_output = 262144, .vision = true, .supports_web_search = true, .efforts = &.{ "low", "medium", "high", "extra" } },
    .{ .id = "gemini-4-hydrogen-sonar", .route = .cliproxy, .context_window = 1048576, .max_output = 65536, .vision = true, .supports_web_search = true, .efforts = &.{ "low", "medium", "high" } },
    // Gemini 4 Neon / Carbon por CLIProxy (antigravity): el gateway expone el
    // esfuerzo EN EL ID (hoy solo neon-xhigh y carbon-high, ver /v1/models).
    // Niveles oficiales de Google: Neon low|medium|high|xhigh, Carbon
    // low|medium|high (test_srt ADR-225). Sin cifra pública de ventana: la de
    // la familia Gemini 4 (1M) y la salida máxima del gateway (64K).
    .{ .id = "cliproxy/gemini-4-neon-xhigh", .route = .cliproxy, .context_window = 1048576, .max_output = 65536, .vision = true, .supports_web_search = true, .note = "Gemini 4 Neon por CLIProxy (antigravity)", .efforts = &.{} },
    .{ .id = "cliproxy/gemini-4-carbon-high", .route = .cliproxy, .context_window = 1048576, .max_output = 65536, .vision = true, .supports_web_search = true, .note = "Gemini 4 Carbon por CLIProxy (antigravity)", .efforts = &.{} },
    // Gemini 4 Neon / Carbon por Vertex AI, pay per use (cuenta tonnygeek,
    // service account de test_srt). Niveles OFICIALES de thinking_level
    // (cloud.google.com/vertex-ai/generative-ai/docs/thinking y
    // ai.google.dev/gemini-api/docs/thinking, 2026-11-24): Neon
    // low|medium|high|xhigh (default high), Carbon low|medium|high (default
    // medium; xhigh da «Thinking level is unsupported»). Viajan como
    // thinking_level nativo (vertexThinkingLevel en litellm.zig): el campo
    // OpenAI reasoning_effort de Vertex rechaza `xhigh`. Vision verificada.
    .{ .id = "vertex/gemini-4-neon", .route = .vertex, .context_window = 1048576, .max_output = 65536, .vision = true, .note = "Vertex AI · pay per use", .efforts = &.{ "low", "medium", "high", "xhigh" } },
    .{ .id = "vertex/gemini-4-carbon", .route = .vertex, .context_window = 1048576, .max_output = 65536, .vision = true, .note = "Vertex AI · pay per use", .efforts = &.{ "low", "medium", "high" } },
    // zai
    .{ .id = "glm-4.5", .route = .zai, .context_window = 131072, .max_output = 98304, .vision = false, .efforts = &.{} },
    // zai
    .{ .id = "glm-4.5-air", .route = .zai, .context_window = 131072, .max_output = 98304, .vision = false, .efforts = &.{} },
    // zai
    .{ .id = "glm-4.5-flash", .route = .zai, .context_window = 131072, .max_output = 98304, .vision = false, .efforts = &.{} },
    // zai
    .{ .id = "glm-4.5v", .route = .zai, .context_window = 64000, .max_output = 16384, .vision = true, .efforts = &.{} },
    // zai
    .{ .id = "glm-4.6", .route = .zai, .context_window = 204800, .max_output = 131072, .vision = false, .efforts = &.{} },
    // zai
    .{ .id = "glm-4.6v", .route = .zai, .context_window = 128000, .max_output = 32768, .vision = true, .efforts = &.{} },
    // zai
    .{ .id = "glm-4.6v-flash", .route = .zai, .context_window = 128000, .max_output = 32768, .vision = true, .efforts = &.{} },
    // zai
    .{ .id = "glm-4.7", .route = .zai, .context_window = 204800, .max_output = 131072, .vision = false, .efforts = &.{} },
    // zai
    .{ .id = "glm-4.7-flash", .route = .zai, .context_window = 200000, .max_output = 131072, .vision = false, .efforts = &.{} },
    // zai
    .{ .id = "glm-4.7-flashx", .route = .zai, .context_window = 200000, .max_output = 131072, .vision = false, .efforts = &.{} },
    // zai
    .{ .id = "glm-5", .route = .zai, .context_window = 204800, .max_output = 131072, .vision = false, .efforts = &.{} },
    // zai
    .{ .id = "glm-5-turbo", .route = .zai, .context_window = 200000, .max_output = 131072, .vision = false, .efforts = &.{} },
    // zai
    .{ .id = "glm-5.1", .route = .zai, .context_window = 200000, .max_output = 131072, .vision = false, .efforts = &.{} },
    // zai
    .{ .id = "glm-5.2", .route = .zai, .context_window = 1000000, .max_output = 131072, .vision = false, .efforts = &.{ "high", "max" } },
    // zai-coding-plan
    .{ .id = "glm-5.2-highspeed", .route = .zai, .context_window = 1000000, .max_output = 131072, .vision = false, .efforts = &.{ "high", "max" } },
    // zai
    .{ .id = "glm-5.3", .route = .zai, .context_window = 1000000, .max_output = 131072, .vision = false, .efforts = &.{ "low", "high", "max" } },
    // zai
    .{ .id = "glm-5.3-flash", .route = .zai, .context_window = 1000000, .max_output = 131072, .vision = true, .efforts = &.{ "low", "high", "max" } },
    // zai
    .{ .id = "glm-5.3-flashx", .route = .zai, .context_window = 1000000, .max_output = 131072, .vision = true, .efforts = &.{ "low", "high", "max" } },
    // zai-coding-plan
    .{ .id = "glm-5.3-highspeed", .route = .zai, .context_window = 1000000, .max_output = 131072, .vision = false, .efforts = &.{ "low", "high", "max" } },
    // zai
    .{ .id = "glm-5v-turbo", .route = .zai, .context_window = 200000, .max_output = 131072, .vision = true, .efforts = &.{} },
    // openai
    .{ .id = "gpt-5.6-luna", .route = .cliproxy, .context_window = 1050000, .max_output = 128000, .vision = true, .efforts = &.{ "low", "medium", "high", "xhigh", "max" } },
    // openai
    .{ .id = "gpt-5.6-sol", .route = .cliproxy, .context_window = 1050000, .max_output = 128000, .vision = true, .efforts = &.{ "low", "medium", "high", "xhigh", "max" } },
    // openai
    .{ .id = "gpt-5.6-terra", .route = .cliproxy, .context_window = 1050000, .max_output = 128000, .vision = true, .efforts = &.{ "low", "medium", "high", "xhigh", "max" } },
    // inferido
    .{ .id = "gpt-6-astra", .route = .cliproxy, .context_window = 1050000, .max_output = 128000, .vision = true, .efforts = &.{ "low", "medium", "high", "xhigh", "max" } },
    // openai
    .{ .id = "gpt-6-luna", .route = .cliproxy, .context_window = 1050000, .max_output = 128000, .vision = true, .efforts = &.{ "low", "medium", "high", "xhigh", "max" } },
    // openai
    .{ .id = "gpt-6-sol", .route = .cliproxy, .context_window = 1050000, .max_output = 128000, .vision = true, .efforts = &.{ "low", "medium", "high", "xhigh", "max" } },
    // alias:gpt-5.6-terra
    .{ .id = "gpt-6-terra", .route = .cliproxy, .context_window = 1050000, .max_output = 128000, .vision = true, .efforts = &.{ "low", "medium", "high", "xhigh", "max" } },
    // openai
    .{ .id = "gpt-6.1-sol", .route = .cliproxy, .context_window = 1050000, .max_output = 128000, .vision = true, .efforts = &.{ "low", "medium", "high", "xhigh", "max" } },
    // alias:gpt-5.6-terra
    .{ .id = "gpt-6.1-terra", .route = .cliproxy, .context_window = 1050000, .max_output = 128000, .vision = true, .efforts = &.{ "low", "medium", "high", "xhigh", "max" } },
    // openai
    .{ .id = "gpt-6.2-astra", .route = .cliproxy, .context_window = 1050000, .max_output = 128000, .vision = true, .efforts = &.{ "low", "medium", "high", "xhigh", "max" } },
    // openai
    .{ .id = "gpt-6.2-sol", .route = .cliproxy, .context_window = 1050000, .max_output = 128000, .vision = true, .efforts = &.{ "low", "medium", "high", "xhigh", "max" } },
    // xai
    .{ .id = "grok-4.20-0309-non-reasoning", .route = .cliproxy, .context_window = 1000000, .max_output = 30000, .vision = true, .efforts = &.{} },
    // xai
    .{ .id = "grok-4.20-0309-reasoning", .route = .cliproxy, .context_window = 1000000, .max_output = 30000, .vision = true, .efforts = &.{} },
    // xai
    .{ .id = "grok-4.20-multi-agent-0309", .route = .cliproxy, .context_window = 1000000, .max_output = 30000, .vision = true, .efforts = &.{ "low", "medium", "high", "xhigh" } },
    // xai
    .{ .id = "grok-4.3", .route = .cliproxy, .context_window = 1000000, .max_output = 30000, .vision = true, .efforts = &.{ "none", "low", "medium", "high" } },
    // xai
    .{ .id = "grok-4.5", .route = .cliproxy, .context_window = 500000, .max_output = 500000, .vision = true, .efforts = &.{ "low", "medium", "high" } },
    // xai
    .{ .id = "grok-4.6", .route = .cliproxy, .context_window = 500000, .max_output = 500000, .vision = true, .efforts = &.{ "low", "medium", "high", "xhigh" } },
    // xai
    .{ .id = "grok-4.7", .route = .cliproxy, .context_window = 500000, .max_output = 500000, .vision = true, .efforts = &.{ "low", "medium", "high", "xhigh" } },
    // xai
    .{ .id = "grok-build-0.1", .route = .cliproxy, .context_window = 256000, .max_output = 256000, .vision = true, .efforts = &.{} },
    // inferido
    .{ .id = "grok-composer-2.5-fast", .route = .cliproxy, .context_window = 256000, .max_output = 64000, .vision = false, .efforts = &.{ "low", "medium", "high" } },
    // kimi-coding-plan
    .{ .id = "k3", .route = .kimi, .context_window = 1048576, .max_output = 131072, .vision = true, .efforts = &.{ "low", "high", "max" } },
    // kimi-coding-plan
    .{ .id = "k3-256k", .route = .kimi, .context_window = 262144, .max_output = 131072, .vision = true, .efforts = &.{ "low", "high", "max" } },
    // inferido
    .{ .id = "k3.1-pro", .route = .kimi, .context_window = 262144, .max_output = 131072, .vision = false, .efforts = &.{ "low", "high", "max" } },
    // inferido
    .{ .id = "k3.1-pro-highspeed", .route = .kimi, .context_window = 1048576, .max_output = 131072, .vision = false, .efforts = &.{ "low", "high", "max" } },
    // kimi-coding-plan
    .{ .id = "kimi-for-coding", .route = .kimi, .context_window = 1048576, .max_output = 32768, .vision = true, .efforts = &.{ "low", "high", "max" } },
    // kimi-coding-plan
    .{ .id = "kimi-for-coding-highspeed", .route = .kimi, .context_window = 262144, .max_output = 32768, .vision = true, .efforts = &.{} },
    // moonshot
    .{ .id = "kimi-k2.6", .route = .kimi, .context_window = 262144, .max_output = 262144, .vision = true, .efforts = &.{} },
    // moonshot
    .{ .id = "kimi-k2.7-code", .route = .kimi, .context_window = 262144, .max_output = 262144, .vision = true, .efforts = &.{} },
    // moonshot
    .{ .id = "kimi-k2.7-code-highspeed", .route = .kimi, .context_window = 262144, .max_output = 262144, .vision = true, .efforts = &.{} },
    // moonshot
    .{ .id = "kimi-k3", .route = .kimi, .context_window = 1048576, .max_output = 1048576, .vision = true, .efforts = &.{ "low", "high", "max" } },
    // opencode
    .{ .id = "muse-spark-1.2", .route = .cliproxy, .context_window = 1048576, .max_output = 131072, .vision = true, .efforts = &.{ "minimal", "low", "medium", "high", "xhigh" } },
    // opencode
    .{ .id = "muse-spark-1.3", .route = .cliproxy, .context_window = 1048576, .max_output = 131072, .vision = true, .efforts = &.{ "minimal", "low", "medium", "high", "xhigh" } },
    // observado: la sesión a64byxde colapsó en 262 144 (PLAN_PARIDAD_CACHE_DSH B2)
    .{ .id = "muse-wonder-1.0", .route = .cliproxy, .context_window = 262144, .max_output = 131072, .vision = true, .efforts = &.{ "minimal", "low", "medium", "high", "xhigh", "max" } },
    // observado: la sesión a64byxde colapsó en 262 144 (PLAN_PARIDAD_CACHE_DSH B2)
    .{ .id = "muse-wonder-1.0-contributor", .route = .cliproxy, .context_window = 262144, .max_output = 131072, .vision = true, .efforts = &.{ "minimal", "low", "medium", "high", "xhigh", "max" } },
    // observado: la sesión a64byxde colapsó en 262 144 (PLAN_PARIDAD_CACHE_DSH B2)
    .{ .id = "muse-wonder-full-1.0", .route = .cliproxy, .context_window = 262144, .max_output = 131072, .vision = true, .efforts = &.{ "minimal", "low", "medium", "high", "xhigh", "max" } },
    // observado: la sesión a64byxde colapsó en 262 144 (PLAN_PARIDAD_CACHE_DSH B2)
    .{ .id = "muse-wonder-full-1.0-contributor", .route = .cliproxy, .context_window = 262144, .max_output = 131072, .vision = true, .efforts = &.{ "minimal", "low", "medium", "high", "xhigh", "max" } },
};

// ---------------------------------------------------------------------------
// Explicación de fallos REALES (nunca por adelantado).
// ---------------------------------------------------------------------------

pub const Explanation = struct {
    health: Health,
    note: []const u8,
    /// Código HTTP (0 si el texto no lo trae, p. ej. "Rate limit exceeded").
    status: u16,
    /// "message" del cuerpo del proveedor (vacío si no hay).
    message: []const u8,
};

fn parseStatus(text: []const u8) u16 {
    if (!std.mem.startsWith(u8, text, "HTTP ")) return 0;
    var n: u16 = 0;
    var i: usize = 5;
    while (i < text.len and i < 8 and text[i] >= '0' and text[i] <= '9') : (i += 1) n = n * 10 + (text[i] - '0');
    return n;
}

fn isJsonSpace(ch: u8) bool {
    return ch == ' ' or ch == '\t' or ch == '\n' or ch == '\r';
}

/// Primer campo "message": "..." del cuerpo, acotado a 140 bytes sin cortar
/// un carácter UTF-8 (sin asignar memoria). Acepta espacios y saltos de
/// línea alrededor de los dos puntos (JSON con sangría de OpenAI o el
/// json.dumps por defecto); un "message" que no es clave se salta.
fn bodyMessage(text: []const u8) []const u8 {
    const key = "\"message\"";
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, text, from, key)) |at| {
        from = at + key.len;
        var i = from;
        while (i < text.len and isJsonSpace(text[i])) : (i += 1) {}
        if (i >= text.len or text[i] != ':') continue;
        i += 1;
        while (i < text.len and isJsonSpace(text[i])) : (i += 1) {}
        if (i >= text.len or text[i] != '"') continue;
        const start = i + 1;
        i = start;
        while (i < text.len and text[i] != '"') : (i += 1) {
            if (text[i] == '\\') i += 1;
        }
        const end = @min(i, text.len);
        return response_guard.utf8Prefix(text[start..end], 140);
    }
    return "";
}

fn contains(hay: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, hay, needle) != null;
}

/// Clasifica el texto de error del proveedor ("HTTP 426: {...}"). Devuelve
/// null si no hay señal clara: un motivo inventado es peor que ninguno.
pub fn explainProviderError(text: []const u8) ?Explanation {
    if (text.len == 0) return null;
    const status = parseStatus(text);
    const health: Health = blk: {
        if (std.mem.eql(u8, text, "Rate limit exceeded") or status == 429) break :blk .rate;
        if (contains(text, "model_not_found") or status == 404) break :blk .not_served;
        if (status == 403 or status == 426 or contains(text, "\"1311\"") or contains(text, "\"1113\"")) break :blk .quota;
        if (status == 401 or status == 503 or contains(text, "auth_unavailable")) break :blk .auth;
        return null;
    };
    return .{ .health = health, .note = healthNote(health), .status = status, .message = bodyMessage(text) };
}

fn containsIgnoreCase(hay: []const u8, needle: []const u8) bool {
    if (needle.len == 0 or hay.len < needle.len) return false;
    var i: usize = 0;
    while (i + needle.len <= hay.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(hay[i .. i + needle.len], needle)) return true;
    }
    return false;
}

/// Como explainProviderError, pero sabiendo por dónde viajó el request.
/// Con el gateway (default) la respuesta es idéntica a la de siempre. En una
/// ruta directa un 401 es la credencial del proveedor, un 503 es el
/// proveedor caído, y la cuota agotada de z.ai (1113/1308/1311, a veces con
/// 429) se mira antes que el límite temporal.
pub fn explainProviderErrorFor(text: []const u8, ctx: ErrorContext) ?Explanation {
    if (ctx.gateway) return explainProviderError(text);
    if (text.len == 0) return null;
    const status = parseStatus(text);
    const health: Health = blk: {
        if (contains(text, "\"1311\"") or contains(text, "\"1113\"") or contains(text, "\"1308\"")) break :blk .quota;
        if (std.mem.eql(u8, text, "Rate limit exceeded") or status == 429) break :blk .rate;
        if (contains(text, "model_not_found") or status == 404) break :blk .not_served;
        if (status == 401) break :blk .credential;
        if (status == 403 and (containsIgnoreCase(text, "invalid api key") or containsIgnoreCase(text, "unauthorized"))) break :blk .credential;
        if (status == 403 or status == 426) break :blk .quota;
        if (status == 502 or status == 503 or status == 504 or status == 529) break :blk .unavailable;
        return null;
    };
    return .{ .health = health, .note = healthNote(health), .status = status, .message = bodyMessage(text) };
}

/// ¿Tiene sentido volver a mandar el mismo mensaje? Solo para fallos
/// transitorios: un 400 o una credencial mala fallan igual al reintentar.
fn isRetryable(err_name: []const u8, status: u16) bool {
    const transient = [_][]const u8{ "RateLimitError", "InternalServerError", "ApiConnectionError", "TimeoutError" };
    for (transient) |name| {
        if (std.mem.eql(u8, err_name, name)) return true;
    }
    return status == 429 or (status >= 500 and status <= 599);
}

/// Bytes de control (incluido ESC) a espacio: el cuerpo del proveedor no
/// puede mover el cursor ni cambiar colores en el transcript.
fn sanitizeControl(line: []u8) void {
    for (line) |*ch| {
        if (ch.* < 0x20 or ch.* == 0x7f) ch.* = ' ';
    }
}

/// Línea del notice de error de API con el contexto de la ruta:
/// - explicado: «API: {err} · {motivo} (HTTP {n}: {mensaje}) — {cola}»; en
///   una credencial rechazada el motivo nombra la clave («falta GLM_API_KEY…»
///   o «z.ai rechazó GLM_API_KEY»);
/// - sin explicación pero con HTTP: «API: {err} (HTTP {n}: {mensaje})», para
///   que un 400 diga qué parámetro no gustó;
/// - error de transporte: «API: {err} (ConnectionRefused)».
/// La cola sugiere reintentar solo si el fallo es transitorio.
pub fn apiErrorLineFor(alloc: std.mem.Allocator, err_name: []const u8, provider_text: []const u8, ctx: ErrorContext) ![]const u8 {
    const tail: []const u8 = if (isTransientFailure(err_name, provider_text, ctx)) "el turno se cerró; reintenta" else "el turno se cerró";
    return apiErrorLineWithTail(alloc, err_name, provider_text, ctx, tail);
}

/// ¿El fallo es transitorio, de los que se arreglan volviendo a mandar el
/// mismo request? Es la regla de la cola «; reintenta» y la del reintento
/// automático de la TUI: un motivo definitivo (cuota agotada, id no
/// servido, credencial) no se arregla reintentando aunque llegue como 429,
/// y una URL inválida falla igual en cada intento.
pub fn isTransientFailure(err_name: []const u8, provider_text: []const u8, ctx: ErrorContext) bool {
    if (std.mem.startsWith(u8, provider_text, "URL inválida")) return false;
    const ex = explainProviderErrorFor(provider_text, ctx);
    const status: u16 = if (ex) |e| e.status else parseStatus(provider_text);
    const definitive = if (ex) |e| e.health == .quota or e.health == .not_served or e.health == .credential else false;
    return !definitive and isRetryable(err_name, status);
}

/// Línea del notice de error de API (formato de apiErrorLineFor) con la
/// cola que pida el llamador (p. ej. «reintento automático 2 en 30s»).
pub fn apiErrorLineWithTail(alloc: std.mem.Allocator, err_name: []const u8, provider_text: []const u8, ctx: ErrorContext, tail: []const u8) ![]const u8 {
    const ex = explainProviderErrorFor(provider_text, ctx);
    const status: u16 = if (ex) |e| e.status else parseStatus(provider_text);
    const message: []const u8 = if (ex) |e| e.message else bodyMessage(provider_text);

    var reason_buf: std.ArrayList(u8) = .empty;
    defer reason_buf.deinit(alloc);
    if (ex) |e| {
        try reason_buf.appendSlice(alloc, " · ");
        if (e.health == .credential and ctx.key_env.len > 0) {
            if (!ctx.key_present) {
                try reason_buf.print(alloc, "falta {s}: defínela en el .env de mini-swe-agent o expórtala", .{ctx.key_env});
            } else {
                const who = if (ctx.provider_label.len > 0) ctx.provider_label else "el proveedor";
                try reason_buf.print(alloc, "{s} rechazó {s}", .{ who, ctx.key_env });
            }
        } else {
            try reason_buf.appendSlice(alloc, e.note);
        }
    } else if (std.mem.eql(u8, err_name, "MissingApiKey") or std.mem.eql(u8, err_name, "UnroutableModel")) {
        // Corte antes de enviar (ruteo-proveedor-y-clave): el provider_text
        // YA es la explicación («falta KIMI_API_KEY para Kimi», «sin ruta
        // para 'azure/'…»).
        try reason_buf.print(alloc, " · {s}", .{response_guard.utf8Prefix(provider_text, 140)});
    }

    var detail_buf: std.ArrayList(u8) = .empty;
    defer detail_buf.deinit(alloc);
    if (status != 0 and message.len > 0) {
        try detail_buf.print(alloc, " (HTTP {d}: {s})", .{ status, message });
    } else if (status != 0) {
        try detail_buf.print(alloc, " (HTTP {d})", .{status});
    } else if (std.mem.startsWith(u8, provider_text, "Request failed: ")) {
        var cause = provider_text["Request failed: ".len..];
        if (std.mem.startsWith(u8, cause, "error.")) cause = cause["error.".len..];
        if (cause.len > 0) try detail_buf.print(alloc, " ({s})", .{response_guard.utf8Prefix(cause, 140)});
    } else if (std.mem.startsWith(u8, provider_text, "Timeout: ")) {
        try detail_buf.print(alloc, " ({s})", .{response_guard.utf8Prefix(provider_text["Timeout: ".len..], 140)});
    }

    const line = try std.fmt.allocPrint(alloc, "API: {s}{s}{s} — {s}", .{ err_name, reason_buf.items, detail_buf.items, tail });
    sanitizeControl(line);
    return line;
}

/// Línea del notice de error de API. Con explicación: motivo + HTTP + mensaje
/// del proveedor; sin ella, el formato de siempre.
pub fn apiErrorLine(alloc: std.mem.Allocator, err_name: []const u8, provider_text: []const u8) ![]const u8 {
    const tail = "el turno se cerró; reintenta";
    const ex = explainProviderError(provider_text) orelse
        return std.fmt.allocPrint(alloc, "API: {s} — {s}", .{ err_name, tail });
    if (ex.status != 0 and ex.message.len > 0)
        return std.fmt.allocPrint(alloc, "API: {s} · {s} (HTTP {d}: {s}) — {s}", .{ err_name, ex.note, ex.status, ex.message, tail });
    if (ex.status != 0)
        return std.fmt.allocPrint(alloc, "API: {s} · {s} (HTTP {d}) — {s}", .{ err_name, ex.note, ex.status, tail });
    return std.fmt.allocPrint(alloc, "API: {s} · {s} — {s}", .{ err_name, ex.note, tail });
}

fn isThinkingPresetOrBudget(tag: []const u8) bool {
    const trimmed = std.mem.trim(u8, tag, " \t");
    if (trimmed.len == 0) return false;
    for ([_][]const u8{ "minimal", "low", "medium", "high", "xhigh", "extra", "max", "auto", "none" }) |preset| {
        if (std.ascii.eqlIgnoreCase(trimmed, preset)) return true;
    }
    for (trimmed) |ch| {
        if (!std.ascii.isDigit(ch)) return false;
    }
    return true;
}

/// Quita el sufijo de thinking entre paréntesis de cliproxy (`modelo(xhigh)`
/// o `modelo(32768)`) sin alterar ids con otros caracteres.
pub fn stripThinkingSuffix(name: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, name, " \t");
    if (trimmed.len < 3 or trimmed[trimmed.len - 1] != ')') return trimmed;
    const open = std.mem.lastIndexOfScalar(u8, trimmed, '(') orelse return trimmed;
    if (open == 0) return trimmed;
    if (!isThinkingPresetOrBudget(trimmed[open + 1 .. trimmed.len - 1])) return trimmed;
    return trimmed[0..open];
}

fn indexOfIgnoreCaseAscii(haystack: []const u8, needle: []const u8) ?usize {
    if (needle.len == 0) return 0;
    if (haystack.len < needle.len) return null;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return i;
    }
    return null;
}

fn startsWithIgnoreCaseAscii(haystack: []const u8, needle: []const u8) bool {
    return haystack.len >= needle.len and std.ascii.eqlIgnoreCase(haystack[0..needle.len], needle);
}

/// Verdadero para modelos OpenAI / Codex reales con cache implícito por prefijo
/// (`prompt_cache_key` / `Session-Id`). Excluye dobles sintéticos (`openai/fake*`)
/// y los pesos abiertos `gpt-oss-*` de Antigravity.
pub fn isOpenAIModelName(name: []const u8) bool {
    var bare = stripThinkingSuffix(name);
    if (std.mem.lastIndexOfScalar(u8, bare, '/')) |slash| bare = bare[slash + 1 ..];
    bare = std.mem.trim(u8, bare, " \t");
    if (bare.len == 0) return false;
    if (startsWithIgnoreCaseAscii(bare, "gpt-oss")) return false;
    if (startsWithIgnoreCaseAscii(bare, "gpt-") or startsWithIgnoreCaseAscii(bare, "codex-")) return true;
    for ([_][]const u8{ "o1", "o3", "o4" }) |tag| {
        if (std.ascii.eqlIgnoreCase(bare, tag)) return true;
        if (bare.len > tag.len and startsWithIgnoreCaseAscii(bare, tag) and bare[tag.len] == '-') return true;
    }
    return false;
}

pub fn isGeminiModelName(name: []const u8) bool {
    return indexOfIgnoreCaseAscii(name, "gemini") != null;
}

/// Verdadero para modelos servidos en ruta directa de DeepSeek (cache
/// automático en disco por prefijo). Excluye enrutadores de terceros como
/// `openrouter/` o `groq/`.
pub fn isDeepSeekModelName(name: []const u8) bool {
    const trimmed = std.mem.trim(u8, stripThinkingSuffix(name), " \t");
    if (trimmed.len == 0) return false;
    if (std.mem.indexOfScalar(u8, trimmed, '/')) |slash| {
        return std.ascii.eqlIgnoreCase(trimmed[0..slash], "deepseek");
    }
    return startsWithIgnoreCaseAscii(trimmed, "deepseek-") or std.ascii.eqlIgnoreCase(trimmed, "deepseek");
}

/// Gemini 3+ soporta combinar `google_search` nativo con function calling en la
/// misma petición (Gemini 2.5 y anteriores rechazan mezclarlos).
pub fn supportsNativeWebSearch(name: []const u8) bool {
    if (find(name)) |entry| return entry.supports_web_search;
    var bare = stripThinkingSuffix(name);
    if (std.mem.lastIndexOfScalar(u8, bare, '/')) |slash| bare = bare[slash + 1 ..];
    const at = indexOfIgnoreCaseAscii(bare, "gemini-") orelse return false;
    const after = bare[at + "gemini-".len ..];
    var major: u32 = 0;
    var i: usize = 0;
    while (i < after.len and std.ascii.isDigit(after[i])) : (i += 1) {
        major = major *| 10 +| @as(u32, after[i] - '0');
    }
    if (i == 0) return false;
    return major >= 3;
}

/// Busca una entrada por id exacto o variante con cuenta (con o sin sufijo
/// de thinking entre paréntesis) sin recortar prefijos de proveedor.
pub fn findExactOrAccount(model_name: []const u8) ?Entry {
    for (entries) |entry| {
        if (std.ascii.eqlIgnoreCase(model_name, entry.id)) return entry;
    }
    const no_suffix = stripThinkingSuffix(model_name);
    if (no_suffix.len != model_name.len) {
        for (entries) |entry| {
            if (std.ascii.eqlIgnoreCase(no_suffix, entry.id)) return entry;
        }
    }
    return null;
}

/// Busca una entrada por id exacto (acepta prefijo de proveedor, sufijo de
/// thinking entre paréntesis de cliproxy y no distingue mayúsculas). Devuelve
/// `null` si el modelo no está portado.
pub fn find(model_name: []const u8) ?Entry {
    // Primero el id COMPLETO: el gateway expone variantes por cuenta
    // (`cuenta/modelo`) que apuntan a upstreams distintos y tienen su propia
    // salud. Si se recortara el prefijo de entrada, se perdería esa distinción.
    if (findExactOrAccount(model_name)) |entry| return entry;
    var bare = stripThinkingSuffix(model_name);
    if (std.mem.lastIndexOfScalar(u8, bare, '/')) |slash| bare = bare[slash + 1 ..];
    bare = std.mem.trim(u8, bare, " \t");
    if (bare.len == 0) return null;
    for (entries) |entry| {
        if (std.ascii.eqlIgnoreCase(bare, entry.id)) return entry;
    }
    return null;
}

test "el catálogo portado conserva contexto, esfuerzos y ruta de Maka" {
    // Claude Fable 5: 1M de contexto, cinco niveles, servido por el gateway.
    const fable = find("claude-fable-5") orelse return error.TestExpectedEntry;
    try std.testing.expectEqual(@as(u32, 1_000_000), fable.context_window);
    try std.testing.expectEqual(@as(u32, 128_000), fable.max_output);
    try std.testing.expectEqual(@as(usize, 5), fable.efforts.len);
    try std.testing.expectEqual(Route.cliproxy, fable.route);
    try std.testing.expect(fable.vision);

    // Acepta prefijo de proveedor y no distingue mayúsculas.
    try std.testing.expect(find("zai/GLM-5.3-Flash") != null);
    // GLM va directo a Z.AI, no por el gateway.
    const glm = find("glm-5.3-flash") orelse return error.TestExpectedEntry;
    try std.testing.expectEqual(Route.zai, glm.route);
    try std.testing.expectEqual(@as(u32, 1_000_000), glm.context_window);

    // Kimi directo.
    const kimi = find("kimi-k3") orelse return error.TestExpectedEntry;
    try std.testing.expectEqual(Route.kimi, kimi.route);

    // Gemini 4 Hydrogen: 1M contexto, 262k output, 4 niveles de razonamiento (low, medium, high, extra).
    const hydrogen = find("gemini-4-hydrogen") orelse return error.TestExpectedEntry;
    try std.testing.expectEqual(@as(u32, 1_048_576), hydrogen.context_window);
    try std.testing.expectEqual(@as(u32, 262_144), hydrogen.max_output);
    const hydrogen_xhigh = find("gemini-4-hydrogen-xhigh") orelse return error.TestExpectedEntry;
    try std.testing.expectEqual(@as(u32, 262_144), hydrogen_xhigh.max_output);
    try std.testing.expectEqualStrings("extra", hydrogen_xhigh.efforts[hydrogen_xhigh.efforts.len - 1]);
    const hydrogen_sonar = find("gemini-4-hydrogen-sonar") orelse return error.TestExpectedEntry;
    try std.testing.expectEqual(@as(u32, 65_536), hydrogen_sonar.max_output);
    try std.testing.expectEqualStrings("high", hydrogen_sonar.efforts[hydrogen_sonar.efforts.len - 1]);
    try std.testing.expectEqual(@as(usize, 4), hydrogen.efforts.len);
    try std.testing.expectEqualStrings("low", hydrogen.efforts[0]);
    try std.testing.expectEqualStrings("medium", hydrogen.efforts[1]);
    try std.testing.expectEqualStrings("high", hydrogen.efforts[2]);
    try std.testing.expectEqualStrings("extra", hydrogen.efforts[3]);
    try std.testing.expectEqual(Route.cliproxy, hydrogen.route);
    try std.testing.expect(hydrogen.vision);

    // Los modelos sin cuota se conservan (el fallo se explica al ocurrir).
    try std.testing.expect(find("grok-4.7") != null);

    // Un id desconocido no se inventa.
    try std.testing.expect(find("modelo-inexistente-xyz") == null);
}

test "el Sonnet 5.5 de antigravity está en el catálogo y el id con cuenta no se recorta" {
    // El 5.5 "de antigravity" es el variante -high: el id pelado cae en la ruta
    // anthropic del gateway, que está caída (auth) y remite a este.
    const plain = find("claude-sonnet-5-5") orelse return error.TestExpectedEntry;
    try std.testing.expect(std.mem.indexOf(u8, plain.note, "claude-sonnet-5-5-high") != null);

    const antigravity = find("claude-sonnet-5-5-high") orelse return error.TestExpectedEntry;
    try std.testing.expectEqual(@as(u32, 1_000_000), antigravity.context_window);

    // La variante por cuenta conserva su id completo (upstream distinto).
    const account = find("estudiaconmigoelverbo/claude-sonnet-5-5-high") orelse return error.TestExpectedEntry;
    try std.testing.expectEqualStrings("estudiaconmigoelverbo/claude-sonnet-5-5-high", account.id);
}
