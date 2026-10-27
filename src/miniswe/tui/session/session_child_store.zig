//! Capacidad de almacenamiento de sesiones hijo. TALLADO INERTE desde fx:
//! src/core/session/session_child_store.zig (archivo fx completo: 2101
//! líneas). PLAN_CARCASA C5/C6.
//!
//! El cascarón no lleva el arnés de sesiones de fx: ningún blob-store ni
//! carpeta de sesión entra jamás (mandato del usuario). Este módulo expone
//! los tipos que el chrome del transcript completo (worker/screen/runtime)
//! referencia — ManagedChildKind (VERBATIM fx:12), ManagedFile y
//! SessionChildCapability (superficie: deinit/delete/createExclusiveFile,
//! las tres operaciones que el código del screen invoca) — con semántica
//! inerte: createExclusiveFile/delete devuelven error.SessionChildStoreAbsent
//! y toda capacidad permanece nula en el cascarón hasta que el arnés de
//! Thrifty provea su propio almacenamiento (C6+). Los tests de fx que
//! ejercían el almacenamiento real se apartan en sus archivos.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const ManagedChildKind = enum {
    background_records,
    background_logs,
    command_artifacts,
    browser_artifacts,
    tool_results,
    subagent_control,
    terminal_state,
    terminal_proofs,
    /// Session-scoped context supplied by the client that created it, such as
    /// an ACP client system prompt.
    client_context,
};

pub const ManagedFile = struct {
    alloc: Allocator,
    relative_name: []u8,
    file: std.Io.File,

    pub fn deinit(self: *ManagedFile) void {
        self.alloc.free(self.relative_name);
        self.* = undefined;
    }

    pub fn stat(self: *ManagedFile) !std.Io.File.Stat {
        _ = self;
        return error.SessionChildStoreAbsent;
    }

    pub fn readRange(self: *ManagedFile, alloc: Allocator, offset: u64, len: usize) ![]u8 {
        _ = self;
        _ = offset;
        return alloc.dupe(u8, ""[0..@min(len, 0)]);
    }
};

pub const SessionChildCapability = struct {
    const InertImpl = struct { alloc: Allocator };

    impl: *InertImpl,

    pub fn deinit(self: *SessionChildCapability) void {
        const alloc = self.impl.alloc;
        alloc.destroy(self.impl);
        self.* = undefined;
    }

    pub fn createExclusiveFile(
        self: *SessionChildCapability,
        alloc: Allocator,
        kind: ManagedChildKind,
        name: []const u8,
    ) !ManagedFile {
        _ = self;
        _ = kind;
        _ = name;
        _ = alloc;
        return error.SessionChildStoreAbsent;
    }

    pub fn openFileReadOnly(
        self: *SessionChildCapability,
        alloc: std.mem.Allocator,
        kind: ManagedChildKind,
        name: []const u8,
    ) !ManagedFile {
        _ = self;
        _ = alloc;
        _ = kind;
        _ = name;
        return error.SessionChildStoreAbsent;
    }

    pub fn cloneReadOnly(self: *const SessionChildCapability, alloc: std.mem.Allocator) !SessionChildCapability {
        _ = self;
        _ = alloc;
        return error.SessionChildStoreAbsent;
    }

    pub fn delete(
        self: *SessionChildCapability,
        kind: ManagedChildKind,
        name: []const u8,
    ) !void {
        _ = self;
        _ = kind;
        _ = name;
        return error.SessionChildStoreAbsent;
    }
};
