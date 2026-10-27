//! Captura/replay de salida de comandos. TALLADO INERTE desde fx:
//! src/core/session/command_replay_store.zig (archivo fx completo: 2185
//! líneas). PLAN_CARCASA C5/C6.
//!
//! El chrome del transcript completo referencia de aquí Capture (superficie:
//! create/appendAccepted/retain) y Reader (superficie: deinit/size). Con el
//! almacén de sesiones fx ausente, la captura no retiene nada (retain
//! devuelve null) y el lector permanece vacío: el replay de comandos llega
//! cuando el arnés de Thrifty provea su propia fuente (C6+).

const std = @import("std");
const Allocator = std.mem.Allocator;
const session_child_store = @import("session_child_store.zig");
const types = @import("../shared/types.zig");
const command_output_content = @import("../tooling/command_output_content.zig");

const Stream = command_output_content.Stream;

pub const CapturePolicy = enum {
    best_effort,
    required,
};

pub const Capture = struct {
    inline_limit: usize,
    backing: ?void = null,
    capture_policy: CapturePolicy = .best_effort,
    had_output: bool = false,
    sealed: bool = false,

    pub fn create(
        alloc: Allocator,
        inline_limit: usize,
        capability: ?*session_child_store.SessionChildCapability,
    ) !*Capture {
        _ = capability;
        const capture = try alloc.create(Capture);
        capture.* = .{ .inline_limit = inline_limit };
        return capture;
    }

    pub fn appendAccepted(
        self: *Capture,
        alloc: Allocator,
        stream: Stream,
        bytes: []const u8,
    ) void {
        _ = self;
        _ = alloc;
        _ = stream;
        _ = bytes;
    }

    pub fn retain(
        self: *Capture,
        alloc: Allocator,
    ) ?types.CommandOutputReplay {
        _ = self;
        _ = alloc;
        return null;
    }

    pub fn destroy(self: *Capture, alloc: Allocator) void {
        alloc.destroy(self);
    }
};

pub const Frame = struct {
    stream: Stream,
    payload: []u8,
};

pub const Byte = struct {
    stream: Stream,
    value: u8,
};

pub const Reader = struct {
    size: usize = 0,

    pub fn open(
        alloc: Allocator,
        capability: *session_child_store.SessionChildCapability,
        request: anytype,
    ) !Reader {
        _ = alloc;
        _ = capability;
        _ = request;
        return error.ResultStoreAbsent;
    }

    pub fn deinit(self: *Reader) void {
        self.* = .{};
    }

    pub fn next(self: *Reader, alloc: Allocator) !?Frame {
        _ = self;
        _ = alloc;
        return null;
    }

    pub fn nextByte(self: *Reader) !?Byte {
        _ = self;
        return null;
    }
};
