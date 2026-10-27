//! Menús del Runtime del composer, versión cascarón. NUEVO de Thrifty
//! (PLAN_CARCASA C2): en fx, runtime.zig compone cinco estados de menú que
//! viven en módulos del arnés (slash_commands/command_specs.HelpMenu,
//! config/settings_catalog.Menu y .StatuslineMenu, session/usage_menu.State,
//! workspace/workspace_menu.State). El cascarón no porta ese arnés: estos
//! tipos inertes ocupan su lugar en Runtime con la misma superficie que
//! runtime.zig (y el footer en C3) consumen. Cuando el arnés de Thrifty
//! alimenté un menú real, el tipo correspondiente crece aquí con su
//! estado y sus entradas; mientras, close() es idempotente y sin efecto.

pub const HelpMenu = struct {
    pub fn close(self: *HelpMenu) void {
        _ = self;
    }
};

pub const Menu = struct {
    pub fn close(self: *Menu) void {
        _ = self;
    }
};

pub const StatuslineMenu = struct {
    pub fn close(self: *StatuslineMenu) void {
        _ = self;
    }
};

pub const UsageMenu = struct {
    pub fn close(self: *UsageMenu) void {
        _ = self;
    }
};

pub const WorkspaceMenu = struct {
    pub fn close(self: *WorkspaceMenu) void {
        _ = self;
    }
};
