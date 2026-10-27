//! Snapshot de sign-in que el footer dibuja. TALLADO INERTE desde fx:
//! src/core/auth/login_flow.zig. PLAN_CARCASA C3: sin oauth de fx; el estado
//! por defecto es "no firmado". Team conserva la forma VERBATIM (fx:47-56).

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const SignInState = enum {
    idle,
    polling,
    succeeded,
    failed,
    cancelled,
};

pub const Team = struct {
    id: []u8,
    slug: []u8,
    name: []u8,

    pub fn deinit(self: *Team, alloc: Allocator) void {
        alloc.free(self.id);
        alloc.free(self.slug);
        alloc.free(self.name);
        self.* = undefined;
    }
};

pub const Stage = enum {
    idle,
    connecting,
    connected,
};

pub const SignInSnapshot = struct {
    state: SignInState = .idle,
    verification_uri: []const u8 = "",
    verification_uri_complete: ?[]const u8 = null,
    user_code: []const u8 = "",
    accepts_manual_code: bool = false,
};
