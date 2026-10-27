//! Porte TALLADO desde fx: src/core/permissions/permissions.zig (archivo fx
//! completo: 3386 líneas). PLAN_CARCASA C3.
//!
//! La cadena de permisos del cascarón consume de aquí una sola función:
//! `permissionDecisionFromIndex` (fx:128-134, VERBATIM), que approval_decision
//! usa para traducir el índice del draft a la decisión. Se talla todo el
//! resto de fx (motor de reglas, gates, auto-classifier, integración con
//! ejecución/workspace): es política del arnés fx; las decisiones de permiso
//! del arnés de Thrifty llegan por su propio camino en C6.

const types = @import("../shared/types.zig");

pub fn permissionDecisionFromIndex(index: u8) types.ToolPermissionDecision {
    return switch (index) {
        0 => .once,
        1 => .always,
        else => .deny,
    };
}
