//! AIDER — ideas de aider adaptadas a Thrifty, bajo una sola bandera.
//!
//! `MSWEA_AIDER` (encendida por defecto en el binario; `MSWEA_AIDER=0` la
//! apaga). Los contratos construyen la app con `aider = false`, así que con
//! la bandera apagada el arnés se comporta exactamente como antes.
//!
//! - `edit_check`: revisión de sintaxis del archivo editado (Zig, Python,
//!   JS, JSON); solo los errores NUEVOS viajan en la observación.
//! - `mentions`: archivos largos nombrados en el mensaje del usuario → su
//!   mapa de Grepy adjunto en la nota del turno.
//! - `analysis_only`: "solo análisis" / "no modifiques nada" → aviso en la
//!   nota del turno (por defecto: todo corre y las escrituras que se ven
//!   quedan en el registro de uso) o veto opcional de los comandos que
//!   escriben (`MSWEA_AIDER_ANALYSIS_VETO=1`).
//! - `conventions`: AGENTS.md / CONVENTIONS.md / CLAUDE.md del proyecto en
//!   la nota del turno (recortado) cuando no está ya en lo que se manda: el
//!   primer turno y el siguiente a una compactación que lo sacó.
//! - `usage`: registro local de uso (una línea JSON por evento; lo resume
//!   tools/aider/usage.py).
pub const edit_check = @import("aider/edit_check.zig");
pub const mentions = @import("aider/mentions.zig");
pub const analysis_only = @import("aider/analysis_only.zig");
pub const conventions = @import("aider/conventions.zig");
pub const usage = @import("aider/usage.zig");
