//! Compactación de contexto de Thrifty.
//!
//! Un solo camino para `/compact`, la compactación automática por presupuesto
//! y la recuperación de un overflow del proveedor. La forma es la de fx
//! (los turnos nuevos se conservan intactos; usuarios y respuestas finales no
//! se parafrasean) con la mecánica de pi (presupuesto explícito de lo que se
//! conserva, corte en frontera de turno, resumen que se actualiza en vez de
//! rehacerse) y el input-fit de Maka (las salidas de herramientas viejas son
//! lo único que se sacrifica para que el turno de resumen quepa).
pub const budget = @import("budget.zig");
pub const slice = @import("slice.zig");
pub const summary = @import("summary.zig");
pub const state = @import("state.zig");
pub const view = @import("view.zig");
pub const ledger = @import("ledger.zig");
pub const lint = @import("lint.zig");
pub const records = @import("records.zig");

pub const State = state.State;
pub const Plan = slice.Plan;
pub const Ledger = ledger.Ledger;

/// Cómo se ejecuta una pasada de compactación.
pub const Mode = enum {
    /// Presupuesto normal: 20% de la ventana, y sólo si el recorte ≥ 20%.
    normal,
    /// El proveedor ya rechazó el request por tamaño: recortar al 10% de la
    /// ventana y aceptar cualquier reducción razonable.
    overflow,
};

/// Umbral de compactación automática para una ventana, o null si no aplica.
pub const thresholdFor = budget.thresholdFor;
/// Conveniencia: qué conservar para una ventana y su umbral.
pub const keepBudgetFor = budget.keepBudgetFor;
