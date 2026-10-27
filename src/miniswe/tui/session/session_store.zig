//! Resumen de sesión persistida. TALLADO desde fx:
//! src/core/session/session_store.zig (que re-exporta
//! session_store_types.SessionSummary, fx:56/store_types:57-87).
//! PLAN_CARCASA C3: la forma y los métodos se conservan VERBATIM con una
//! edición documentada — los strings owned ([]u8 en fx) pasan a borrowed
//! ([]const u8) porque en el cascarón las summaries las construye el arnés
//! anfitrión y no hay ownership de fx; conversation_language (enum de la
//! sesión fx) pasa a un alias simple. El listado persistente de fx es
//! arnés: Thrifty alimenta las suyas (C6+).

const std = @import("std");
const Allocator = std.mem.Allocator;

/// Conversation language tag stored in session records.
pub const ConversationLanguage = @import("../shared/types.zig").ConversationLanguage;

pub const SessionSummary = struct {
    id: []const u8,
    workspace_root: ?[]const u8 = null,
    origin_workspace_root: ?[]const u8 = null,
    title: ?[]const u8 = null,
    preview: ?[]const u8 = null,
    display_metadata_present: bool = false,
    created_at_ms: i64 = 0,
    updated_at_ms: i64 = 0,
    conversation_language: ConversationLanguage = .default(),
    history_len: usize = 0,
    has_checkpoint: bool = false,
    has_managed_children: bool = false,

    pub fn hasResumableContent(self: SessionSummary) bool {
        return self.history_len != 0 or self.has_checkpoint or self.has_managed_children;
    }

    pub fn deinit(self: *SessionSummary, alloc: Allocator) void {
        _ = alloc;
        self.* = undefined;
    }
};

pub const SessionListScope = enum {
    current_workspace,
    all_workspaces,
};
