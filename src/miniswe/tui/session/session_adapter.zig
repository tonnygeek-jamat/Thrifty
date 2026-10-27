//! Adaptador de sesión: sólo el tipo que render_input dibuja. TALLADO INERTE
//! desde fx: src/core/session/session_adapter.zig (el adaptador real de fx
//! con Store/BlobHost es arnés y no entra). PLAN_CARCASA C3: Thrifty traerá
//! sus sesiones (C6+). Se conserva la forma del tipo anidado ForkPoint que
//! render_input referencia.

pub const Session = struct {
    title: []const u8 = "",
    active: bool = false,

    pub const ForkPoint = struct {
        turn: u64,
        prompt: []const u8 = "",
    };
};
