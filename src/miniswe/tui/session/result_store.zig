//! Almacén de resultados grandes de sesión. TALLADO INERTE desde fx:
//! src/core/session/result_store.zig (archivo fx completo: 1583 líneas).
//! PLAN_CARCASA C5/C6.
//!
//! El chrome del transcript completo referencia de aquí los límites de
//! lectura (VERBATIM fx:16-18) y el lector ResultReader (VERBATIM fx:33-63:
//! unión file/bytes con readPage paginado). Las operaciones de almacenamiento
//! (storeLargeResultManaged/openReaderManaged/deleteManaged) quedan inertes:
//! sin almacén de sesión fx, devuelven error.ResultStoreAbsent — el arnés de
//! Thrifty decide en C6+ si alimenta resultados grandes con su propio mecanismo.

const std = @import("std");
const Allocator = std.mem.Allocator;
const session_child_store = @import("session_child_store.zig");
const types = @import("../shared/types.zig");

pub const read_default_bytes: usize = 8 * 1024;
pub const read_max_bytes: usize = 64 * 1024;
pub const full_read_chunk_bytes: usize = 64 * 1024;

pub const ResultReader = struct {
    source: Source,
    size: usize,

    const Source = union(enum) {
        file: session_child_store.ManagedFile,
        /// A v2 session's body, read whole from its blob (D44); owned.
        bytes: struct { alloc: Allocator, data: []u8 },
    };

    pub fn deinit(self: *ResultReader) void {
        switch (self.source) {
            .file => |*file| file.deinit(),
            .bytes => |body| body.alloc.free(body.data),
        }
        self.* = undefined;
    }

    pub fn readPage(
        self: *ResultReader,
        alloc: Allocator,
        offset: usize,
        max_bytes: usize,
    ) ![]u8 {
        if (offset >= self.size or max_bytes == 0) return alloc.dupe(u8, "");
        const len = @min(max_bytes, self.size - offset);
        return switch (self.source) {
            .file => |*file| file.readRange(alloc, offset, len),
            .bytes => |body| alloc.dupe(u8, body.data[offset..][0..len]),
        };
    }
};

pub fn storeLargeResultManaged(
    alloc: Allocator,
    capability: *session_child_store.SessionChildCapability,
    tool_call_id: []const u8,
    tool_name: []const u8,
    text: []const u8,
) ![]u8 {
    _ = alloc;
    _ = capability;
    _ = tool_call_id;
    _ = tool_name;
    _ = text;
    return error.ResultStoreAbsent;
}

pub fn openReaderManaged(
    alloc: Allocator,
    capability: *session_child_store.SessionChildCapability,
    handle: []const u8,
) !ResultReader {
    _ = alloc;
    _ = capability;
    _ = handle;
    return error.ResultStoreAbsent;
}

pub fn deleteManaged(
    capability: *session_child_store.SessionChildCapability,
    handle: []const u8,
) !void {
    _ = capability;
    _ = handle;
    return error.ResultStoreAbsent;
}
