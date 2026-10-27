//! Accesos a workspaces adicionales. TALLADO INERTE desde fx:
//! src/core/workspace/workspace_access.zig. PLAN_CARCASA C3: el arnés de
//! workspaces fx (scanning con pathing) no entra; Entry conserva su forma
//! VERBATIM (fx:40-46) y el acceso lista cero entradas hasta que Thrifty
//! alimente las suyas (C6+).

pub const max_additional_directories: usize = 10;

pub const Entry = struct {
    path: []u8,
    saved: bool,
    command_line: bool,
    available: bool,
    active: bool,
};

pub const SavedSource = struct {
    source: []const u8 = "",
    identity: []const u8 = "",
};

pub const WorkspaceAccess = struct {
    pub fn additionalCount(self: *const WorkspaceAccess) usize {
        _ = self;
        return 0;
    }
};
