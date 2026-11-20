//! Opciones de build del cascarón. NUEVO de Thrifty (PLAN_CARCASA C3):
//! en fx, `build_options` es un módulo generado por su build.zig
//! (app_version/git_commit/update_channel). El cascarón usa valores
//! estáticos: la versión del clon de Thrifty. Si el build de Thrifty
//! quiere inyectar la versión real, este archivo es el punto de reemplazo.

pub const app_version = "2.4.6";
pub const git_commit = "unknown";
pub const update_channel = "stable";
