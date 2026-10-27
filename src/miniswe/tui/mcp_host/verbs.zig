//! Verbos de hosts MCP. TALLADO INERTE desde fx:
//! src/core/mcp_host/verbs.zig. PLAN_CARCASA C3.

const std = @import("std");
const Allocator = std.mem.Allocator;
const runtime = @import("runtime.zig");
const Status = runtime.Status;

pub const Verb = struct {
    name: []const u8,
};

pub fn verbCount() usize {
    return 0;
}

/// The status in words, as `list`, `show`, and the menu say it.
pub fn statusText(arena: Allocator, s: Status) Allocator.Error![]const u8 {
    return switch (s.state) {
        .disabled => "disabled",
        .waiting_for_approval => "waiting for approval",
        .rejected => "rejected",
        .unsupported => "not supported",
        .missing_env => try arena.print("needs ${s}", .{s.missing orelse "a variable"}),
        else => if (s.needs_login) "needs login" else switch (s.state) {
            .ready => try arena.print("ready, {d} tool{s}", .{ s.tools, if (s.tools == 1) "" else "s" }),
            .connecting => "connecting",
            .retrying => "retrying",
            .failed => "failed",
            .idle => if (s.signed_in) "signed in" else "not started",
            else => unreachable,
        },
    };
}
