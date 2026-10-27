//! Estado del menú /usage del footer. TALLADO INERTE desde fx:
//! src/core/session/usage_menu.zig. PLAN_CARCASA C3: el dashboard de uso
//! real vive en usage/usage.zig (portado VERBATIM); este estado de menú
//! arranca cerrado y lo abre el arnés anfitrión.

pub const State = struct {
    open: bool = false,

    pub fn close(self: *State) void {
        self.open = false;
    }
};
