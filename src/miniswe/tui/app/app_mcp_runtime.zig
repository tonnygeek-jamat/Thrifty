//! Argumentos de menú MCP. TALLADO INERTE desde fx:
//! src/core/app/app_mcp_runtime.zig (módulo del App de fx que no se porta).
//! PLAN_CARCASA C3: sólo la forma del tipo que mcp_menu_presentation dibuja.

const std = @import("std");

pub const MenuArgumentField = struct {
    name: []u8,
    required: bool = false,
    value: std.ArrayList(u8) = .empty,

    fn deinit(self: *MenuArgumentField, alloc: std.mem.Allocator) void {
        alloc.free(self.name);
        self.value.deinit(alloc);
        self.* = undefined;
    }
};
