//! Catálogo de modelos PORTADO 1:1 desde Maka (`@maka/core` →
//! `model-metadata.generated.js`, derivado de models.dev) cruzado con lo que el
//! gateway local cliproxy expone realmente en `/v1/models`.
//!
//! Cada entrada lleva la RUTA con la que se sirve aquí, la ventana de contexto,
//! la salida máxima, los niveles de esfuerzo de razonamiento, si acepta
//! imágenes y la SALUD medida con una petición real el 2026-10-27 (todos los
//! modelos se conservan aunque su cuenta no tenga cuota, como pidió el usuario).
//!
//! Rutas:
//!   .cliproxy → gateway local (127.0.0.1:18317, sin api-key). La afinidad de
//!               sesión se ata con `prompt_cache_key`, que es también la clave
//!               del prompt cache de la config de cliproxy.
//!   .zai      → open.bigmodel.cn/api/coding/paas/v4 (GLM_API_KEY)
//!   .kimi     → api.kimi.com/coding/v1 (OPENAI_API_KEY)
const std = @import("std");

pub const Route = enum { cliproxy, zai, kimi };

/// Resultado de la prueba de respuesta contra la ruta real.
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
};

pub fn healthNote(health: Health) []const u8 {
    return switch (health) {
        .ok => "",
        .quota => "el plan de esa cuenta no incluye este modelo",
        .auth => "el gateway local no tiene credencial viva para este modelo",
        .not_served => "el upstream no sirve ese id",
        .rate => "límite o cuota temporal del proveedor",
    };
}

pub const Entry = struct {
    id: []const u8,
    route: Route,
    context_window: u32,
    max_output: u32,
    efforts: []const []const u8,
    vision: bool,
    health: Health = .ok,
    /// Aclaración opcional para la UI (p. ej. dónde está el mismo modelo por
    /// otra cuenta/upstream).
    note: []const u8 = "",
};

pub const cliproxy_default_base = "http://127.0.0.1:18317/v1";
pub const zai_default_base = "https://open.bigmodel.cn/api/coding/paas/v4";
pub const kimi_default_base = "https://api.kimi.com/coding/v1";

pub const entries = [_]Entry{
    // anthropic — el gateway no tiene credencial viva
    .{ .id = "claude-fable-5", .route = .cliproxy, .context_window = 1000000, .max_output = 128000, .vision = true, .health = .auth, .efforts = &.{ "low", "medium", "high", "xhigh", "max" } },
    // anthropic — el gateway no tiene credencial viva
    .{ .id = "claude-fable-5-1", .route = .cliproxy, .context_window = 1000000, .max_output = 128000, .vision = true, .health = .auth, .efforts = &.{ "low", "medium", "high", "xhigh", "max" } },
    // inferido — el gateway no tiene credencial viva
    .{ .id = "claude-fable-5-1-devin", .route = .cliproxy, .context_window = 1000000, .max_output = 128000, .vision = true, .health = .auth, .efforts = &.{ "low", "medium", "high", "xhigh", "max" } },
    // alias:claude-fable-5-1 — el gateway no tiene credencial viva
    .{ .id = "claude-fable-5-5", .route = .cliproxy, .context_window = 1000000, .max_output = 128000, .vision = true, .health = .auth, .efforts = &.{ "low", "medium", "high", "xhigh", "max" } },
    // github-copilot — el gateway no tiene credencial viva
    .{ .id = "claude-fable-5.1", .route = .cliproxy, .context_window = 1000000, .max_output = 128000, .vision = true, .health = .auth, .efforts = &.{ "low", "medium", "high", "xhigh", "max" } },
    // alias:claude-fable-5-1 — el gateway no tiene credencial viva
    .{ .id = "claude-fable-5.5", .route = .cliproxy, .context_window = 1000000, .max_output = 128000, .vision = true, .health = .auth, .efforts = &.{ "low", "medium", "high", "xhigh", "max" } },
    // anthropic — el gateway no tiene credencial viva
    .{ .id = "claude-haiku-4-5-20251001", .route = .cliproxy, .context_window = 200000, .max_output = 64000, .vision = true, .health = .auth, .efforts = &.{} },
    // anthropic — el gateway no tiene credencial viva
    .{ .id = "claude-opus-4-5-20251101", .route = .cliproxy, .context_window = 200000, .max_output = 64000, .vision = true, .health = .auth, .efforts = &.{ "low", "medium", "high" } },
    // anthropic
    .{ .id = "claude-opus-4-6", .route = .cliproxy, .context_window = 1000000, .max_output = 128000, .vision = true, .health = .ok, .efforts = &.{ "low", "medium", "high", "max" } },
    // inferido
    .{ .id = "claude-opus-4-6-thinking", .route = .cliproxy, .context_window = 1000000, .max_output = 128000, .vision = true, .health = .ok, .efforts = &.{ "low", "medium", "high", "max" } },
    // anthropic — el gateway no tiene credencial viva
    .{ .id = "claude-opus-4-7", .route = .cliproxy, .context_window = 1000000, .max_output = 128000, .vision = true, .health = .auth, .efforts = &.{ "low", "medium", "high", "xhigh", "max" } },
    // anthropic — el gateway no tiene credencial viva
    .{ .id = "claude-opus-4-8", .route = .cliproxy, .context_window = 1000000, .max_output = 128000, .vision = true, .health = .auth, .efforts = &.{ "low", "medium", "high", "xhigh", "max" } },
    // anthropic — el gateway no tiene credencial viva
    .{ .id = "claude-opus-5", .route = .cliproxy, .context_window = 1000000, .max_output = 128000, .vision = true, .health = .auth, .efforts = &.{ "low", "medium", "high", "xhigh", "max" } },
    // anthropic — el gateway no tiene credencial viva
    .{ .id = "claude-opus-5-5", .route = .cliproxy, .context_window = 1000000, .max_output = 128000, .vision = true, .health = .auth, .efforts = &.{ "low", "medium", "high", "xhigh", "max" } },
    // inferido
    .{ .id = "claude-opus-5-5-high", .route = .cliproxy, .context_window = 1000000, .max_output = 128000, .vision = true, .health = .ok, .efforts = &.{ "low", "medium", "high", "xhigh", "max" } },
    // github-copilot — el gateway no tiene credencial viva
    .{ .id = "claude-opus-5.5", .route = .cliproxy, .context_window = 1000000, .max_output = 128000, .vision = true, .health = .auth, .efforts = &.{ "low", "medium", "high", "xhigh", "max" } },
    // anthropic — el gateway no tiene credencial viva
    .{ .id = "claude-sonnet-4-5-20250929", .route = .cliproxy, .context_window = 1000000, .max_output = 64000, .vision = true, .health = .auth, .efforts = &.{} },
    // anthropic
    .{ .id = "claude-sonnet-4-6", .route = .cliproxy, .context_window = 1000000, .max_output = 128000, .vision = true, .health = .ok, .efforts = &.{ "low", "medium", "high", "max" } },
    // anthropic — el gateway no tiene credencial viva
    .{ .id = "claude-sonnet-5", .route = .cliproxy, .context_window = 1000000, .max_output = 128000, .vision = true, .health = .auth, .efforts = &.{ "low", "medium", "high", "xhigh", "max" } },
    // inferido — el gateway no tiene credencial viva
    // La ruta "anthropic" del gateway está caída (token inválido); el mismo
    // Sonnet 5.5 sí se sirve por antigravity como `claude-sonnet-5-5-high`.
    .{ .id = "claude-sonnet-5-5", .route = .cliproxy, .context_window = 1000000, .max_output = 128000, .vision = true, .health = .auth, .note = "por antigravity está como claude-sonnet-5-5-high", .efforts = &.{ "low", "medium", "high", "xhigh", "max" } },
    // inferido
    .{ .id = "claude-sonnet-5-5-high", .route = .cliproxy, .context_window = 1000000, .max_output = 128000, .vision = true, .health = .ok, .efforts = &.{ "low", "medium", "high", "xhigh", "max" } },
    // Sonnet 5.5 servido por antigravity con la cuenta que sí tiene acceso
    // (la variante tonnygeek/... responde 404 en el upstream).
    .{ .id = "estudiaconmigoelverbo/claude-sonnet-5-5-high", .route = .cliproxy, .context_window = 1000000, .max_output = 128000, .vision = true, .health = .ok, .note = "antigravity · Sonnet 5.5", .efforts = &.{ "low", "medium", "high", "xhigh", "max" } },
    // alias:gpt-5.6-terra
    .{ .id = "codex-auto-review", .route = .cliproxy, .context_window = 1050000, .max_output = 128000, .vision = true, .health = .ok, .efforts = &.{ "none", "low", "medium", "high", "xhigh", "max" } },
    // inferido — el plan de esa cuenta no incluye este modelo
    .{ .id = "composer-2.5", .route = .cliproxy, .context_window = 256000, .max_output = 64000, .vision = false, .health = .quota, .efforts = &.{ "low", "medium", "high" } },
    // inferido — el plan de esa cuenta no incluye este modelo
    .{ .id = "composer-2.5-fast", .route = .cliproxy, .context_window = 256000, .max_output = 64000, .vision = false, .health = .quota, .efforts = &.{ "low", "medium", "high" } },
    // alias:claude-fable-5-1 — el gateway no tiene credencial viva
    .{ .id = "fable-5-1", .route = .cliproxy, .context_window = 1000000, .max_output = 128000, .vision = true, .health = .auth, .efforts = &.{ "low", "medium", "high", "xhigh", "max" } },
    // alias:claude-fable-5-1 — el gateway no tiene credencial viva
    .{ .id = "fable-5.1", .route = .cliproxy, .context_window = 1000000, .max_output = 128000, .vision = true, .health = .auth, .efforts = &.{ "low", "medium", "high", "xhigh", "max" } },
    // opencode
    .{ .id = "gemini-3-flash", .route = .cliproxy, .context_window = 1048576, .max_output = 65536, .vision = true, .health = .ok, .efforts = &.{ "minimal", "low", "medium", "high" } },
    // google
    .{ .id = "gemini-3.1-flash-lite", .route = .cliproxy, .context_window = 1048576, .max_output = 65536, .vision = true, .health = .ok, .efforts = &.{ "minimal", "low", "medium", "high" } },
    // google
    .{ .id = "gemini-3.5-flash-lite", .route = .cliproxy, .context_window = 1048576, .max_output = 65536, .vision = true, .health = .ok, .efforts = &.{ "minimal", "low", "medium", "high" } },
    // google
    .{ .id = "gemini-3.8-flash", .route = .cliproxy, .context_window = 1048576, .max_output = 65536, .vision = true, .health = .ok, .efforts = &.{ "low", "medium", "high" } },
    // inferido
    .{ .id = "gemini-3.8-flash-high", .route = .cliproxy, .context_window = 1000000, .max_output = 64000, .vision = true, .health = .ok, .efforts = &.{ "low", "medium", "high" } },
    // inferido
    .{ .id = "gemini-3.8-flash-low", .route = .cliproxy, .context_window = 1000000, .max_output = 64000, .vision = true, .health = .ok, .efforts = &.{ "low", "medium", "high" } },
    // inferido
    .{ .id = "gemini-3.8-flash-medium", .route = .cliproxy, .context_window = 1000000, .max_output = 64000, .vision = true, .health = .ok, .efforts = &.{ "low", "medium", "high" } },
    // inferido
    .{ .id = "gemini-4-argon", .route = .cliproxy, .context_window = 1000000, .max_output = 64000, .vision = true, .health = .ok, .efforts = &.{ "low", "medium", "high" } },
    // inferido
    .{ .id = "gemini-4-argon-high", .route = .cliproxy, .context_window = 1000000, .max_output = 64000, .vision = true, .health = .ok, .efforts = &.{ "low", "medium", "high" } },
    // inferido
    .{ .id = "gemini-4-argon-low", .route = .cliproxy, .context_window = 1000000, .max_output = 64000, .vision = true, .health = .ok, .efforts = &.{ "low", "medium", "high" } },
    // inferido
    .{ .id = "gemini-4-argon-medium", .route = .cliproxy, .context_window = 1000000, .max_output = 64000, .vision = true, .health = .ok, .efforts = &.{ "low", "medium", "high" } },
    // zai
    .{ .id = "glm-4.5", .route = .zai, .context_window = 131072, .max_output = 98304, .vision = false, .health = .ok, .efforts = &.{} },
    // zai
    .{ .id = "glm-4.5-air", .route = .zai, .context_window = 131072, .max_output = 98304, .vision = false, .health = .ok, .efforts = &.{} },
    // zai
    .{ .id = "glm-4.5-flash", .route = .zai, .context_window = 131072, .max_output = 98304, .vision = false, .health = .ok, .efforts = &.{} },
    // zai
    .{ .id = "glm-4.5v", .route = .zai, .context_window = 64000, .max_output = 16384, .vision = true, .health = .ok, .efforts = &.{} },
    // zai
    .{ .id = "glm-4.6", .route = .zai, .context_window = 204800, .max_output = 131072, .vision = false, .health = .ok, .efforts = &.{} },
    // zai
    .{ .id = "glm-4.6v", .route = .zai, .context_window = 128000, .max_output = 32768, .vision = true, .health = .ok, .efforts = &.{} },
    // zai — límite/cuota temporal del proveedor
    .{ .id = "glm-4.6v-flash", .route = .zai, .context_window = 128000, .max_output = 32768, .vision = true, .health = .rate, .efforts = &.{} },
    // zai
    .{ .id = "glm-4.7", .route = .zai, .context_window = 204800, .max_output = 131072, .vision = false, .health = .ok, .efforts = &.{} },
    // zai
    .{ .id = "glm-4.7-flash", .route = .zai, .context_window = 200000, .max_output = 131072, .vision = false, .health = .ok, .efforts = &.{} },
    // zai — límite/cuota temporal del proveedor
    .{ .id = "glm-4.7-flashx", .route = .zai, .context_window = 200000, .max_output = 131072, .vision = false, .health = .rate, .efforts = &.{} },
    // zai
    .{ .id = "glm-5", .route = .zai, .context_window = 204800, .max_output = 131072, .vision = false, .health = .ok, .efforts = &.{} },
    // zai
    .{ .id = "glm-5-turbo", .route = .zai, .context_window = 200000, .max_output = 131072, .vision = false, .health = .ok, .efforts = &.{} },
    // zai
    .{ .id = "glm-5.1", .route = .zai, .context_window = 200000, .max_output = 131072, .vision = false, .health = .ok, .efforts = &.{} },
    // zai
    .{ .id = "glm-5.2", .route = .zai, .context_window = 1000000, .max_output = 131072, .vision = false, .health = .ok, .efforts = &.{ "high", "max" } },
    // zai-coding-plan — límite/cuota temporal del proveedor
    .{ .id = "glm-5.2-highspeed", .route = .zai, .context_window = 1000000, .max_output = 131072, .vision = false, .health = .rate, .efforts = &.{ "high", "max" } },
    // zai
    .{ .id = "glm-5.3", .route = .zai, .context_window = 1000000, .max_output = 131072, .vision = false, .health = .ok, .efforts = &.{ "low", "high", "max" } },
    // zai
    .{ .id = "glm-5.3-flash", .route = .zai, .context_window = 1000000, .max_output = 131072, .vision = true, .health = .ok, .efforts = &.{ "low", "high", "max" } },
    // zai — límite/cuota temporal del proveedor
    .{ .id = "glm-5.3-flashx", .route = .zai, .context_window = 1000000, .max_output = 131072, .vision = true, .health = .rate, .efforts = &.{ "low", "high", "max" } },
    // zai-coding-plan — límite/cuota temporal del proveedor
    .{ .id = "glm-5.3-highspeed", .route = .zai, .context_window = 1000000, .max_output = 131072, .vision = false, .health = .rate, .efforts = &.{ "low", "high", "max" } },
    // zai — límite/cuota temporal del proveedor
    .{ .id = "glm-5v-turbo", .route = .zai, .context_window = 200000, .max_output = 131072, .vision = true, .health = .rate, .efforts = &.{} },
    // openai
    .{ .id = "gpt-5.6-luna", .route = .cliproxy, .context_window = 1050000, .max_output = 128000, .vision = true, .health = .ok, .efforts = &.{ "none", "low", "medium", "high", "xhigh", "max" } },
    // openai
    .{ .id = "gpt-5.6-terra", .route = .cliproxy, .context_window = 1050000, .max_output = 128000, .vision = true, .health = .ok, .efforts = &.{ "none", "low", "medium", "high", "xhigh", "max" } },
    // inferido — el upstream no sirve ese id
    .{ .id = "gpt-6-astra", .route = .cliproxy, .context_window = 1050000, .max_output = 128000, .vision = true, .health = .not_served, .efforts = &.{ "low", "medium", "high", "xhigh", "max" } },
    // openai
    .{ .id = "gpt-6-luna", .route = .cliproxy, .context_window = 1050000, .max_output = 128000, .vision = true, .health = .ok, .efforts = &.{ "none", "low", "medium", "high", "xhigh", "max" } },
    // openai — el upstream no sirve ese id
    .{ .id = "gpt-6-sol", .route = .cliproxy, .context_window = 1050000, .max_output = 128000, .vision = true, .health = .not_served, .efforts = &.{ "none", "low", "medium", "high", "xhigh", "max" } },
    // alias:gpt-5.6-terra
    .{ .id = "gpt-6-terra", .route = .cliproxy, .context_window = 1050000, .max_output = 128000, .vision = true, .health = .ok, .efforts = &.{ "none", "low", "medium", "high", "xhigh", "max" } },
    // alias:gpt-5.6-terra — el upstream no sirve ese id
    .{ .id = "gpt-6.1-terra", .route = .cliproxy, .context_window = 1050000, .max_output = 128000, .vision = true, .health = .not_served, .efforts = &.{ "none", "low", "medium", "high", "xhigh", "max" } },
    // xai — el plan de esa cuenta no incluye este modelo
    .{ .id = "grok-4.20-0309-non-reasoning", .route = .cliproxy, .context_window = 1000000, .max_output = 30000, .vision = true, .health = .quota, .efforts = &.{} },
    // xai — el plan de esa cuenta no incluye este modelo
    .{ .id = "grok-4.20-0309-reasoning", .route = .cliproxy, .context_window = 1000000, .max_output = 30000, .vision = true, .health = .quota, .efforts = &.{} },
    // xai — el plan de esa cuenta no incluye este modelo
    .{ .id = "grok-4.20-multi-agent-0309", .route = .cliproxy, .context_window = 1000000, .max_output = 30000, .vision = true, .health = .quota, .efforts = &.{ "low", "medium", "high", "xhigh" } },
    // xai — el plan de esa cuenta no incluye este modelo
    .{ .id = "grok-4.3", .route = .cliproxy, .context_window = 1000000, .max_output = 30000, .vision = true, .health = .quota, .efforts = &.{ "none", "low", "medium", "high" } },
    // xai — el plan de esa cuenta no incluye este modelo
    .{ .id = "grok-4.5", .route = .cliproxy, .context_window = 500000, .max_output = 500000, .vision = true, .health = .quota, .efforts = &.{ "low", "medium", "high" } },
    // xai — el plan de esa cuenta no incluye este modelo
    .{ .id = "grok-4.6", .route = .cliproxy, .context_window = 500000, .max_output = 500000, .vision = true, .health = .quota, .efforts = &.{ "low", "medium", "high", "xhigh" } },
    // xai — el plan de esa cuenta no incluye este modelo
    .{ .id = "grok-4.7", .route = .cliproxy, .context_window = 500000, .max_output = 500000, .vision = true, .health = .quota, .efforts = &.{ "low", "medium", "high", "xhigh" } },
    // xai — el plan de esa cuenta no incluye este modelo
    .{ .id = "grok-build-0.1", .route = .cliproxy, .context_window = 256000, .max_output = 256000, .vision = true, .health = .quota, .efforts = &.{} },
    // inferido — el gateway no tiene credencial viva
    .{ .id = "grok-composer-2.5-fast", .route = .cliproxy, .context_window = 256000, .max_output = 64000, .vision = false, .health = .auth, .efforts = &.{ "low", "medium", "high" } },
    // kimi-coding-plan — la suscripción no incluye Kimi Code
    .{ .id = "k3", .route = .kimi, .context_window = 1048576, .max_output = 131072, .vision = true, .health = .quota, .efforts = &.{ "low", "high", "max" } },
    // kimi-coding-plan — la suscripción no incluye Kimi Code
    .{ .id = "k3-256k", .route = .kimi, .context_window = 262144, .max_output = 131072, .vision = true, .health = .quota, .efforts = &.{ "low", "high", "max" } },
    // inferido — la suscripción no incluye Kimi Code
    .{ .id = "k3.1-pro", .route = .kimi, .context_window = 262144, .max_output = 131072, .vision = false, .health = .quota, .efforts = &.{ "low", "high", "max" } },
    // inferido — la suscripción no incluye Kimi Code
    .{ .id = "k3.1-pro-highspeed", .route = .kimi, .context_window = 1048576, .max_output = 131072, .vision = false, .health = .quota, .efforts = &.{ "low", "high", "max" } },
    // kimi-coding-plan — la suscripción no incluye Kimi Code
    .{ .id = "kimi-for-coding", .route = .kimi, .context_window = 1048576, .max_output = 32768, .vision = true, .health = .quota, .efforts = &.{ "low", "high", "max" } },
    // kimi-coding-plan — la suscripción no incluye Kimi Code
    .{ .id = "kimi-for-coding-highspeed", .route = .kimi, .context_window = 262144, .max_output = 32768, .vision = true, .health = .quota, .efforts = &.{} },
    // moonshot — la suscripción no incluye Kimi Code
    .{ .id = "kimi-k2.6", .route = .kimi, .context_window = 262144, .max_output = 262144, .vision = true, .health = .quota, .efforts = &.{} },
    // moonshot — la suscripción no incluye Kimi Code
    .{ .id = "kimi-k2.7-code", .route = .kimi, .context_window = 262144, .max_output = 262144, .vision = true, .health = .quota, .efforts = &.{} },
    // moonshot — la suscripción no incluye Kimi Code
    .{ .id = "kimi-k2.7-code-highspeed", .route = .kimi, .context_window = 262144, .max_output = 262144, .vision = true, .health = .quota, .efforts = &.{} },
    // moonshot — la suscripción no incluye Kimi Code
    .{ .id = "kimi-k3", .route = .kimi, .context_window = 1048576, .max_output = 1048576, .vision = true, .health = .quota, .efforts = &.{ "low", "high", "max" } },
    // opencode
    .{ .id = "muse-spark-1.2", .route = .cliproxy, .context_window = 1048576, .max_output = 131072, .vision = true, .health = .ok, .efforts = &.{ "minimal", "low", "medium", "high", "xhigh" } },
    // opencode
    .{ .id = "muse-spark-1.3", .route = .cliproxy, .context_window = 1048576, .max_output = 131072, .vision = true, .health = .ok, .efforts = &.{ "minimal", "low", "medium", "high", "xhigh" } },
    // inferido
    .{ .id = "muse-wonder-1.0", .route = .cliproxy, .context_window = 1048576, .max_output = 131072, .vision = true, .health = .ok, .efforts = &.{ "minimal", "low", "medium", "high", "xhigh", "max" } },
    // inferido
    .{ .id = "muse-wonder-1.0-contributor", .route = .cliproxy, .context_window = 1048576, .max_output = 131072, .vision = true, .health = .ok, .efforts = &.{ "minimal", "low", "medium", "high", "xhigh", "max" } },
    // inferido
    .{ .id = "muse-wonder-full-1.0", .route = .cliproxy, .context_window = 1048576, .max_output = 131072, .vision = true, .health = .ok, .efforts = &.{ "minimal", "low", "medium", "high", "xhigh", "max" } },
    // inferido
    .{ .id = "muse-wonder-full-1.0-contributor", .route = .cliproxy, .context_window = 1048576, .max_output = 131072, .vision = true, .health = .ok, .efforts = &.{ "minimal", "low", "medium", "high", "xhigh", "max" } },
};

/// Busca una entrada por id exacto (acepta prefijo de proveedor y no distingue
/// mayúsculas). Devuelve `null` si el modelo no está portado.
pub fn find(model_name: []const u8) ?Entry {
    // Primero el id COMPLETO: el gateway expone variantes por cuenta
    // (`cuenta/modelo`) que apuntan a upstreams distintos y tienen su propia
    // salud. Si se recortara el prefijo de entrada, se perdería esa distinción.
    for (entries) |entry| {
        if (std.ascii.eqlIgnoreCase(model_name, entry.id)) return entry;
    }
    var bare = model_name;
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

    // Los modelos con cuota agotada se conservan, marcados.
    const grok = find("grok-4.7") orelse return error.TestExpectedEntry;
    try std.testing.expectEqual(Health.quota, grok.health);
    try std.testing.expect(healthNote(grok.health).len > 0);

    // Un id desconocido no se inventa.
    try std.testing.expect(find("modelo-inexistente-xyz") == null);
}

test "el Sonnet 5.5 de antigravity está en el catálogo y el id con cuenta no se recorta" {
    // El 5.5 "de antigravity" es el variante -high: el id pelado cae en la ruta
    // anthropic del gateway, que está caída (auth) y remite a este.
    const plain = find("claude-sonnet-5-5") orelse return error.TestExpectedEntry;
    try std.testing.expectEqual(Health.auth, plain.health);
    try std.testing.expect(std.mem.indexOf(u8, plain.note, "claude-sonnet-5-5-high") != null);

    const antigravity = find("claude-sonnet-5-5-high") orelse return error.TestExpectedEntry;
    try std.testing.expectEqual(Health.ok, antigravity.health);
    try std.testing.expectEqual(@as(u32, 1_000_000), antigravity.context_window);

    // La variante por cuenta conserva su id completo (upstream distinto).
    const account = find("estudiaconmigoelverbo/claude-sonnet-5-5-high") orelse return error.TestExpectedEntry;
    try std.testing.expectEqualStrings("estudiaconmigoelverbo/claude-sonnet-5-5-high", account.id);
    try std.testing.expectEqual(Health.ok, account.health);
}
