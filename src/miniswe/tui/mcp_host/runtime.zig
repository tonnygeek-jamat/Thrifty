//! Estado/salud de un host MCP. TALLADO desde fx:
//! src/core/mcp_host/runtime.zig. PLAN_CARCASA C3: State y Status son datos
//! VERBATIM (dependen de mcp_contract, portado); el runtime de conexiones
//! fx no entra.

const mcp_contract = @import("../mcp/mcp_contract.zig");

pub const State = enum {
    idle,
    connecting,
    ready,
    retrying,
    failed,
    disabled,
    waiting_for_approval,
    rejected,
    unsupported,
    missing_env,
};

pub const Status = struct {
    name: []const u8,
    source: mcp_contract.ConfigSource,
    transport: mcp_contract.McpTransport,
    state: State,
    version: ?[]const u8 = null,
    tools: usize = 0,
    last_error: ?[]const u8 = null,
    needs_login: bool = false,
    signed_in: bool = false,
    /// The variable a `missing_env` server names.
    missing: ?[]const u8 = null,
    /// What the server told tx to tell the model about it.
    instructions: ?[]const u8 = null,
};
