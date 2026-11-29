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
pub const cache_fit = @import("cache_fit.zig");

pub const State = state.State;
pub const Plan = slice.Plan;
pub const Ledger = ledger.Ledger;

/// Cómo se ejecuta una pasada de compactación. En los tres modos, si hay
/// conversación delante del último paso, se compacta: ninguno se queda sin
/// corte por no encontrar un mensaje del usuario.
pub const Mode = enum {
    /// `/compact`: la orden explícita del usuario. Trabaja en cualquier
    /// tamaño de contexto siempre que haya turnos o pasos previos que resumir,
    /// conservando hasta ~20K literales sin importar el modelo ni su ventana.
    manual,
    /// El contexto rebasó el punto de compactación (300K, o el 80% del límite
    /// real conocido): conserva 100K (o el 20% de ese límite).
    auto,
    /// El proveedor ya rechazó el request por tamaño: recortar al 10% de la
    /// ventana y aceptar cualquier reducción.
    overflow,
};

/// Punto de la compactación automática para un límite real (o sin él).
pub const thresholdFor = budget.thresholdFor;
/// Conveniencia: qué conserva la automática para un límite real y su umbral.
pub const keepBudgetFor = budget.keepBudgetFor;
