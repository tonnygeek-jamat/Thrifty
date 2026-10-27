//! Resúmenes MCP que render_input dibuja. TALLADO INERTE desde fx:
//! src/core/mcp/mcp_runtime.zig (runtime MCP de fx que no se porta).
//! PLAN_CARCASA C3. MenuArgumentField llega del tallado de app_mcp_runtime.

pub const app_mcp_runtime = @import("../app/app_mcp_runtime.zig");

pub const MenuArgumentField = app_mcp_runtime.MenuArgumentField;

pub const PromptSummary = struct {
    server_name: []u8,
    name: []u8,
    title: ?[]u8 = null,
    description: ?[]u8 = null,
};

pub const ResourceSummary = struct {
    server_name: []u8,
    uri: []u8,
    name: []u8,
    title: ?[]u8 = null,
    description: ?[]u8 = null,
    mime_type: ?[]u8 = null,
    is_template: bool = false,
};
