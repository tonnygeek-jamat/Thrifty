//! Porte tallado desde fx: src/core/shared/types.zig (archivo fx completo:
//! 3788 líneas). PLAN_TUI.md §2 + PLAN_CARCASA C2.
//!
//! Se conservan VERBATIM `Layout` (fx:6-14) y `Metrics` (fx:16-22), los
//! structs que consume el arnés TUI v2 (event_loop, shell_runtime,
//! terminal, terminal_diff); y desde C2, el subconjunto de imágenes del
//! composer: `ImageAttachment` (fx:1511-1533, con su doc de campos),
//! `dupeImageAttachmentSlice` (fx:3292-3350), `freeImageAttachment`
//! (fx:3353-3361) y `freeImageAttachmentSlice` (fx:3363-3366), que consumen
//! kill_ring, composer_deletion/replacement/history, registered_entities y
//! el tallado images/image_attachments.zig. Todo lo demás de fx (notices,
//! credenciales, modelos de chat, turns de sesión, etc.) sigue fuera: llega
//! con el transcript (C5) si su contrato lo pide.

const std = @import("std");
const skill_contract = @import("../skills/skill_contract.zig");

pub const Layout = struct {
    rows: u16,
    cols: u16,
    content_bottom: u16,
    divider_top_row: u16,
    input_row: u16,
    divider_bottom_row: u16,
    hint_row: u16,
};

pub const Metrics = struct {
    ansi_bytes: usize = 0,
    full_redraws: usize = 0,
    debounced_resizes: usize = 0,
    footer_line_updates: usize = 0,
    stream_chunks: usize = 0,
};

// ---------------------------------------------------------------------------
// Subconjunto de imágenes del composer (PLAN_CARCASA C2): VERBATIM de
// fx/src/core/shared/types.zig.
// ---------------------------------------------------------------------------

pub const ImageAttachment = struct {
    id: usize = 0,
    path: []u8,
    media_type: []u8,
    snapshot_path: ?[]u8 = null,
    snapshot_sha256: ?[]u8 = null,
    /// Owned decoded image bytes for sessions without a filesystem snapshot
    /// backend (libtx kernel sessions on native and wasm). When set, the
    /// attachment loads from memory instead of `snapshot_path`, and durable
    /// serializers embed the bytes so checkpoint/restore round-trips them.
    inline_data: ?[]u8 = null,
    /// Owned opaque host reference, never filesystem or network authority.
    source_ref: ?[]u8 = null,

    /// Whether the session no longer holds this image: a libtx session with
    /// an image store keeps only its newest images, and an older one keeps
    /// its digest, which names it in the host's store, without its bytes.
    pub fn droppedFromSession(self: ImageAttachment) bool {
        return self.inline_data == null and self.snapshot_path == null and self.snapshot_sha256 != null;
    }
};

pub fn dupeImageAttachmentSlice(alloc: std.mem.Allocator, attachments: []const ImageAttachment) ![]ImageAttachment {
    if (attachments.len == 0) return &.{};

    const copy = try alloc.alloc(ImageAttachment, attachments.len);
    errdefer alloc.free(copy);

    var copied: usize = 0;
    errdefer {
        var i: usize = 0;
        while (i < copied) : (i += 1) {
            freeImageAttachment(alloc, copy[i]);
        }
    }

    for (attachments, 0..) |attachment, i| {
        const path = try alloc.dupe(u8, attachment.path);
        errdefer alloc.free(path);

        const media_type = try alloc.dupe(u8, attachment.media_type);
        errdefer alloc.free(media_type);

        const snapshot_path = if (attachment.snapshot_path) |value|
            try alloc.dupe(u8, value)
        else
            null;
        errdefer if (snapshot_path) |value| alloc.free(value);

        const snapshot_sha256 = if (attachment.snapshot_sha256) |value|
            try alloc.dupe(u8, value)
        else
            null;
        errdefer if (snapshot_sha256) |value| alloc.free(value);

        const inline_data = if (attachment.inline_data) |value|
            try alloc.dupe(u8, value)
        else
            null;
        errdefer if (inline_data) |value| alloc.free(value);
        const source_ref = if (attachment.source_ref) |value|
            try alloc.dupe(u8, value)
        else
            null;
        copy[i] = .{
            .id = attachment.id,
            .path = path,
            .media_type = media_type,
            .snapshot_path = snapshot_path,
            .snapshot_sha256 = snapshot_sha256,
            .inline_data = inline_data,
            .source_ref = source_ref,
        };
        copied += 1;
    }
    return copy;
}

pub fn freeImageAttachment(alloc: std.mem.Allocator, attachment: ImageAttachment) void {
    alloc.free(attachment.path);
    alloc.free(attachment.media_type);
    if (attachment.snapshot_path) |path| alloc.free(path);
    if (attachment.snapshot_sha256) |sha256| alloc.free(sha256);
    if (attachment.inline_data) |data| alloc.free(data);
    if (attachment.source_ref) |source_ref| alloc.free(source_ref);
}

pub fn freeImageAttachmentSlice(alloc: std.mem.Allocator, attachments: []ImageAttachment) void {
    if (attachments.len == 0) return;
    for (attachments) |attachment| freeImageAttachment(alloc, attachment);
    alloc.free(attachments);
}

// ---------------------------------------------------------------------------
// Subconjunto C3 (PLAN_CARCASA): cadena de permisos/actividad/question y
// diff de aprobaciones — VERBATIM de fx/src/core/shared/types.zig.
// ---------------------------------------------------------------------------

pub const CommittedFilePresentation = struct {
    path: []const u8,
    kind: CommittedFilePresentationKind,
    lines: []const CommittedFilePresentationLine,
    additions: usize,
    deletions: usize,
    truncated: bool,
    previous_content: ?[]const u8 = null,
    after_content: ?[]const u8 = null,
    lifecycle_id: ?ToolLifecycleId = null,
    /// Content-addressed artifact handle holding the previous/after content
    /// pack in the session result store. When present, the durable record
    /// omits the inline contents and readers load them through the handle.
    /// In-memory live-turn presentations keep contents inline and leave this
    /// null; only the persistence projection sets it.
    content_handle: ?[]const u8 = null,
};

pub const CommittedFilePresentationLine = struct {
    kind: CommittedFilePresentationLineKind,
    old_line: ?u32 = null,
    new_line: ?u32 = null,
    text: []const u8,
};

pub const ContentHash = [std.crypto.hash.sha2.Sha256.digest_length]u8;

pub const PermissionAction = enum {
    allow,
    ask,
    deny,
};

pub const PermissionGrant = struct {
    tool_name: []u8,
    target_path: []u8,
};

pub const PermissionMode = enum {
    ask,
    auto,
    yolo,

    pub fn parse(raw: []const u8) ?PermissionMode {
        if (std.ascii.eqlIgnoreCase(raw, "ask")) return .ask;
        if (std.ascii.eqlIgnoreCase(raw, "auto")) return .auto;
        if (std.ascii.eqlIgnoreCase(raw, "full-access") or
            std.ascii.eqlIgnoreCase(raw, "full access") or
            std.ascii.eqlIgnoreCase(raw, "yolo")) return .yolo;
        return null;
    }
};

pub const PermissionRule = struct {
    permission: []u8,
    pattern: []u8,
    action: PermissionAction,
};

pub const PermissionRuleSet = struct {
    rules: []PermissionRule = &.{},

    pub fn deinit(self: *PermissionRuleSet, alloc: std.mem.Allocator) void {
        freePermissionRuleSlice(alloc, self.rules);
        self.* = .{};
    }
};

pub const QuestionBatchEntry = struct {
    question: []const u8,
    options: []const QuestionOption,
    /// Submission prompts return JSON {"value": string} or {"option": index},
    /// keeping typed text distinct from action labels such as Decline.
    submission: enum { none, input, choice } = .none,
};

pub const QuestionOption = struct {
    label: []const u8,
    description: ?[]const u8 = null,
};

pub const ResolveMode = enum {
    existing,
    create,
};

pub const RuleDecision = enum {
    none,
    allow,
    ask,
    deny,
};

pub const StreamState = struct {
    active: bool = false,
    phase: TurnPhase = .thinking,
    phase_step_id: u64 = 0,
    chunks: usize = 0,
    read_count: usize = 0,
    list_count: usize = 0,
    write_count: usize = 0,
    edit_count: usize = 0,
    open_count: usize = 0,
    command_count: usize = 0,
    subagent_count: usize = 0,
    token_progress: TurnTokenProgress = .{},
    last_activity_kind: ?ToolActivityKind = null,
    /// When the turn started; 0 hides the elapsed counter and activity blink.
    /// Monotonic for the whole turn: phase and tool boundaries never reset it.
    turn_started_ms: i64 = 0,
    /// When tx started waiting on user input (approval or question); 0 means
    /// not waiting. While set, the turn clock freezes at this instant;
    /// on resume the wait is excluded by shifting turn_started_ms forward.
    waiting_since_ms: i64 = 0,
    /// Qué está corriendo AHORA (p. ej. `bash: pytest -q`). Null cuando no hay
    /// una herramienta en vuelo. Es el segmento que convierte "Running (2m31s)"
    /// en algo que dice qué hace el agente.
    activity_label: ?[]const u8 = null,
};

pub const ToolActivityKind = enum {
    read,
    list,
    write,
    edit,
    open,
    command,
    subagent,
    ask,
};

pub const ToolCall = struct {
    id: []const u8,
    name: []const u8,
    arguments_json: []const u8,
    argument_integrity: ToolArgumentIntegrity = .valid,
    /// Set when tx rejected the raw arguments as `malformed_json`. Copies keep
    /// it; durable and provider encodings omit it.
    argument_diagnostic: ?ToolArgumentDiagnostic = null,
    provisional_id: ?[]const u8 = null,
    provider_result: ?[]const u8 = null,
    final_identity: FinalToolIdentity = .valid,
    provenance: ToolExecutionProvenance = .fx_local,
    /// Borrowed only for this action. Copies and durable/provider encodings omit it.
    resolved_skill: ?*const skill_contract.PreparedSkill = null,
    /// What this action works on, resolved from earlier results, such as the
    /// command whose saved output a `read_tool_result` call reads. Borrowed
    /// only for this action. Copies and durable/provider encodings omit it.
    resolved_display_target: ?[]const u8 = null,
};

pub const ToolLifecycleEvent = union(enum) {
    provisional: struct {
        id: ToolLifecycleId,
        presentation_group_id: ?ToolPresentationGroupId = null,
        tool_name: ?[]const u8,
        activity_kind: ToolActivityKind,
    },
    authoritative_started: struct {
        id: ToolLifecycleId,
        presentation_group_id: ?ToolPresentationGroupId = null,
        reconciles_provisional_call_id: ?[]const u8,
        tool_name: []const u8,
        activity_kind: ToolActivityKind,
        arguments_json: ?[]const u8 = null,
        place_after_current_transcript: bool = false,
        /// The call's `ToolCall.resolved_display_target`, for hosts that
        /// title a call when it starts. Borrowed for this push only; copies
        /// omit it.
        resolved_display_target: ?[]const u8 = null,
    },
    progress: struct {
        id: ToolLifecycleId,
        text: []const u8,
    },
    terminal: struct {
        id: ToolLifecycleId,
        outcome: ToolOutcome,
        result: ?[]const u8 = null,
        result_memory: ?ToolResultMemory = null,
        command_artifact_handle: ?[]const u8 = null,
    },
    turn_finished: TurnFinished,
};

pub const ToolLifecycleId = struct {
    turn_id: u64,
    call_id: []const u8,
};

pub const ToolPermissionDecision = enum {
    once,
    always,
    deny,
    policy_denied,
    permission_required,

    pub fn isDenied(self: ToolPermissionDecision) bool {
        return switch (self) {
            .deny, .policy_denied, .permission_required => true,
            .once, .always => false,
        };
    }

    pub fn denialReason(self: ToolPermissionDecision) ?ToolPermissionDenialReason {
        return switch (self) {
            .deny => .user_denied,
            .policy_denied => .policy_denied,
            .permission_required => .permission_required,
            .once, .always => null,
        };
    }
};

pub const TurnPhase = enum {
    thinking,
    generating,
    running,
    waiting_for_subagent,
};

/// Absolute per-turn token totals. Input covers only user-submitted prompt text
/// and stays estimated; output may become exact from provider usage.
pub const TurnTokenProgress = struct {
    input_tokens: u64 = 0,
    output_tokens: u64 = 0,
    input_exact: bool = true,
    output_exact: bool = true,
};

pub fn freePermissionGrantSlice(alloc: std.mem.Allocator, grants: []PermissionGrant) void {
    for (grants) |grant| {
        alloc.free(grant.tool_name);
        alloc.free(grant.target_path);
    }
    alloc.free(grants);
}

pub const CommittedFilePresentationKind = enum {
    added,
    edited,
};

pub const CommittedFilePresentationLineKind = enum {
    context,
    addition,
    deletion,
    elision,
    notice,
};

pub fn freePermissionRuleSlice(alloc: std.mem.Allocator, rules: []PermissionRule) void {
    if (rules.len == 0) return;
    for (rules) |rule| {
        alloc.free(rule.permission);
        alloc.free(rule.pattern);
    }
    alloc.free(rules);
}

pub const ToolPresentationGroupId = struct {
    turn_id: u64,
    anchor_step_id: u64,
};

pub const ToolPermissionDenialReason = enum {
    user_denied,
    auto_denied,
    review_caution,
    review_evidence_incomplete,
    review_unavailable,
    policy_denied,
    permission_required,
};

pub const ToolOutcomeKind = enum {
    completed,
    denied,
    cancelled,
    failed,
    deferred,
};

pub const ToolOutcome = struct {
    kind: ToolOutcomeKind,
    summary: []const u8,
};

pub const ToolArgumentIntegrity = enum {
    valid,
    malformed_json,
    non_object_json,

    pub fn classifySerialized(
        alloc: std.mem.Allocator,
        serialized: []const u8,
    ) std.mem.Allocator.Error!ToolArgumentIntegrity {
        var parsed = std.json.parseFromSlice(std.json.Value, alloc, serialized, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return .malformed_json,
        };
        defer parsed.deinit();
        return .valid;
    }

    pub fn classifyFunctionInput(
        alloc: std.mem.Allocator,
        serialized: []const u8,
    ) std.mem.Allocator.Error!ToolArgumentIntegrity {
        const integrity = try classifySerialized(alloc, serialized);
        if (integrity != .valid) return integrity;
        // A complete JSON root is nonempty; only an object can start with '{'.
        return if (std.mem.trimStart(u8, serialized, " \t\r\n")[0] == '{') .valid else .non_object_json;
    }
};

/// Explains why raw function arguments were `malformed_json`, captured before
/// tx replaces them with `{}`. It carries positions only: rejected argument
/// bytes never leave the parse step.
pub const ToolArgumentDiagnostic = struct {
    pub const Failure = enum {
        /// The input ended before the JSON value was complete.
        truncated,
        /// The scanner rejected the input at `error_offset`.
        syntax_error,
        /// The syntax was complete, but the parsed value was refused, such as
        /// an object that repeats a key.
        rejected_value,
    };

    failure: Failure,
    input_bytes: usize,
    /// Byte offset where scanning stopped; null when no single byte is at fault.
    error_offset: ?usize,

    /// Diagnoses raw input that failed `ToolArgumentIntegrity` classification.
    /// `scratch` backs only the scanner's nesting stack, released before return.
    pub fn diagnose(scratch: std.mem.Allocator, raw: []const u8) std.mem.Allocator.Error!ToolArgumentDiagnostic {
        var scanner = std.json.Scanner.initCompleteInput(scratch, raw);
        defer scanner.deinit();
        var position: std.json.Diagnostics = .{};
        scanner.enableDiagnostics(&position);
        while (true) {
            const token = scanner.next() catch |err| return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                // Complete input cannot underrun; treat it as the same missing tail.
                error.UnexpectedEndOfInput, error.BufferUnderrun => .{
                    .failure = .truncated,
                    .input_bytes = raw.len,
                    .error_offset = raw.len,
                },
                error.SyntaxError => .{
                    .failure = .syntax_error,
                    .input_bytes = raw.len,
                    .error_offset = @min(raw.len, std.math.cast(usize, position.getByteOffset()) orelse raw.len),
                },
            };
            if (token == .end_of_document) return .{
                .failure = .rejected_value,
                .input_bytes = raw.len,
                .error_offset = null,
            };
        }
    }
};

pub const ToolResultMemory = struct {
    /// Host review feedback is retained for the agent, not security evidence.
    review_feedback: bool = false,
    tool_images: []const ToolImage = &.{},
    tool_image_handle: ?[]const u8 = null,
    output_handle: ?[]const u8 = null,
    preview: ?[]const u8 = null,
    output_bytes: usize = 0,
    stored_output_bytes: usize = 0,
    truncated: bool = false,
    model_view_covers_full_file: ?bool = null,
    committed_file_presentation: ?CommittedFilePresentation = null,
    command_output_replay: ?CommandOutputReplay = null,
    command_process_presentation: ?CommandProcessPresentation = null,
    terminal_action_presentation: ?TerminalActionPresentation = null,
};

pub const FinalToolIdentity = enum {
    valid,
    absent,
    empty,
    wrong_type,
};

/// Image bytes returned by a tool; never a grant to read a user file.
pub const ToolImage = struct {
    /// Owned encoded bytes; empty only when a valid source_ref is present, or
    /// when the session dropped the image (`droppedFromSession`).
    data: []u8,
    mime_type: []u8,
    /// Owned opaque host reference, never filesystem or network authority.
    source_ref: ?[]u8 = null,
    /// The image's name in a libtx host's store, the lowercase hex SHA-256
    /// of its decoded bytes, when the host stored them before it sent the
    /// result. Writers that name stored images write this instead of `data`.
    name: ?[64]u8 = null,

    /// Whether the session no longer holds this image: a libtx session with
    /// an image store keeps only its newest images, and an older one keeps
    /// its name, without its bytes.
    pub fn droppedFromSession(self: ToolImage) bool {
        return self.data.len == 0 and self.name != null;
    }
};

pub const TurnFinished = struct {
    turn_id: u64,
    outcome: TurnPresentationOutcome,
};

pub const CommandOutputReplay = union(enum) {
    available: CommandOutputReplayDescriptor,
    unavailable,
};

pub const ToolExecutionProvenance = enum {
    fx_local,
    provider_executed,
};

pub const TurnPresentationOutcome = enum {
    completed,
    interrupted,
    failed,
    paused,
};

pub const CommandOutputReplayDescriptor = struct {
    handle: []const u8,
    framed_bytes: usize,
};

pub const CommandProcessPresentation = union(enum) {
    exit_code: i64,
    signal: u32,
    timed_out,
    output_capture_failed,
};

pub const TerminalActionPresentation = union(enum) {
    returned: TerminalReturnPresentation,
    failed: TerminalFailurePresentation,

    pub fn outcomeKind(self: TerminalActionPresentation) ToolOutcomeKind {
        return switch (self) {
            .returned => |returned| switch (returned) {
                .started, .condition_met, .safety_ceiling => .completed,
                .cancelled => .cancelled,
                .exited => |code| if (code == 0) .completed else .failed,
                .signal => .failed,
            },
            .failed => |failed| if (failed == .cancelled)
                .cancelled
            else
                .failed,
        };
    }
};

pub const TerminalReturnPresentation = union(enum) {
    started,
    condition_met,
    safety_ceiling,
    cancelled,
    exited: i32,
    signal: u32,
};

pub const TerminalFailurePresentation = enum {
    invalid_request,
    path_outside_workspace,
    unsupported_host,
    shell_unavailable,
    pty_unavailable,
    startup_failed,
    process_identity_unavailable,
    session_lost,
    session_not_found,
    invalid_lifecycle,
    authority_denied,
    authority_retired,
    lease_conflict,
    cursor_gap,
    screen_unavailable,
    protocol_incompatible,
    capacity_exceeded,
    cancelled,

    pub fn detail(self: TerminalFailurePresentation) []const u8 {
        return switch (self) {
            .invalid_request => "invalid request",
            .path_outside_workspace => "path is outside the workspace",
            .unsupported_host => "terminal host is unavailable",
            .shell_unavailable => "terminal shell is unavailable",
            .pty_unavailable => "terminal PTY is unavailable",
            .startup_failed => "terminal startup failed",
            .process_identity_unavailable => "terminal process identity is unavailable",
            .session_lost => "terminal session was lost",
            .session_not_found => "terminal session not found",
            .invalid_lifecycle => "terminal session is in an invalid lifecycle state",
            .authority_denied => "terminal authority denied",
            .authority_retired => "saved terminal authority is from an older tx version; start a new terminal",
            .lease_conflict => "terminal control lease conflict",
            .cursor_gap => "terminal output cursor gap",
            .screen_unavailable => "terminal screen is unavailable",
            .protocol_incompatible => "terminal protocol is incompatible",
            .capacity_exceeded => "terminal capacity exceeded",
            .cancelled => "terminal action was cancelled",
        };
    }
};

pub const TurnSummary = struct {
    started_at_ms: i64 = 0,
    completed_at_ms: i64 = 0,
    thinking_duration_ms: u64 = 0,
    turn_duration_ms: u64 = 0,
    token_progress: TurnTokenProgress = .{},
};

pub const FinishedPrompt = struct {
    turn: HistoryTurn,
    /// Owned display-only text; never serialized as conversation history.
    presentation_text: ?[]const u8 = null,
    summary: ?TurnSummary = null,
    terminal_projection: FinishedPromptProjection = .history_default,
    terminal_outcome: ?TurnPresentationOutcome = null,
    snapshot_file_ownership: ?SnapshotFileOwnership = null,
};

pub const FinishedPromptProjection = enum {
    history_default,
    assistant_text,
};

pub const HistoryTurn = union(enum) {
    compacted_summary: CompactedSummaryHistoryTurn,
    assistant: AssistantHistoryTurn,
    interrupted: InterruptedHistoryTurn,
};

pub fn dupeFinishedPrompt(alloc: std.mem.Allocator, finished: FinishedPrompt) !FinishedPrompt {
    const turn = try dupeHistoryTurn(alloc, finished.turn);
    errdefer freeHistoryTurn(alloc, turn);
    const presentation_text = if (finished.presentation_text) |text| try alloc.dupe(u8, text) else null;
    if (finished.snapshot_file_ownership) |ownership| ownership.retain();
    return .{
        .turn = turn,
        .presentation_text = presentation_text,
        .summary = finished.summary,
        .terminal_projection = finished.terminal_projection,
        .terminal_outcome = finished.terminal_outcome,
        .snapshot_file_ownership = finished.snapshot_file_ownership,
    };
}

pub fn freeFinishedPrompt(alloc: std.mem.Allocator, finished: FinishedPrompt) void {
    freeHistoryTurn(alloc, finished.turn);
    if (finished.presentation_text) |text| alloc.free(text);
    if (finished.snapshot_file_ownership) |ownership| ownership.release();
}

pub fn freeHistoryTurn(alloc: std.mem.Allocator, turn: HistoryTurn) void {
    switch (turn) {
        .compacted_summary => |entry| {
            alloc.free(entry.summary);
            freeCompletedToolNames(alloc, entry.root_user_messages);
            freePermissionFeedback(alloc, entry.permission_feedback);
        },
        .assistant => |entry| {
            freeUserTurn(alloc, entry.user);
            alloc.free(entry.assistant);
            if (entry.provider_replay) |replay| freeProviderReplay(alloc, replay);
            freeExecutionMemory(alloc, entry.execution);
        },
        .interrupted => |entry| {
            freeUserTurn(alloc, entry.user);
            if (entry.assistant) |assistant| alloc.free(assistant);
            if (entry.tool_call) |tool_call| freeToolCall(alloc, tool_call);
            freeCompletedToolNames(alloc, entry.completed_tool_names);
            freeExecutionMemory(alloc, entry.execution);
            if (entry.cancelled_command) |presentation| {
                freeCancelledCommandPresentation(alloc, presentation);
            }
        },
    }
}

pub const SnapshotFileOwnership = struct {
    /// Shared lifetime for snapshot files after worker completion. Copies must
    /// retain/release; accepted history transfers deletion responsibility.
    ctx: *anyopaque,
    retain_fn: *const fn (*anyopaque) void,
    release_fn: *const fn (*anyopaque) void,
    transfer_fn: *const fn (*anyopaque) void,

    pub fn retain(self: SnapshotFileOwnership) void {
        self.retain_fn(self.ctx);
    }

    pub fn release(self: SnapshotFileOwnership) void {
        self.release_fn(self.ctx);
    }

    pub fn transfer(self: SnapshotFileOwnership) void {
        self.transfer_fn(self.ctx);
    }
};

pub const CompactedSummaryHistoryTurn = struct {
    summary: []u8,
    removed_turn_count: usize,
    compaction_count: usize,
    /// Legacy compacted root text retained for storage compatibility. It is
    /// model context only and never permission authority.
    root_user_messages: [][]u8 = &.{},
    /// Legacy completeness marker retained for storage compatibility.
    root_user_messages_complete: bool = true,
    /// Legacy compacted feedback retained for storage compatibility. It is not
    /// permission authority.
    permission_feedback: [][]u8 = &.{},
    /// Legacy completeness marker retained for storage compatibility.
    permission_feedback_complete: bool = true,
};

pub fn dupeHistoryTurn(alloc: std.mem.Allocator, turn: HistoryTurn) !HistoryTurn {
    return switch (turn) {
        .compacted_summary => |entry| blk: {
            const summary = try alloc.dupe(u8, entry.summary);
            errdefer alloc.free(summary);
            const root_user_messages = try dupeCompletedToolNames(
                alloc,
                entry.root_user_messages,
            );
            errdefer freeCompletedToolNames(alloc, root_user_messages);
            const permission_feedback = try dupePermissionFeedback(
                alloc,
                entry.permission_feedback,
            );
            break :blk .{ .compacted_summary = .{
                .summary = summary,
                .removed_turn_count = entry.removed_turn_count,
                .compaction_count = entry.compaction_count,
                .root_user_messages = root_user_messages,
                .root_user_messages_complete = entry.root_user_messages_complete,
                .permission_feedback = permission_feedback,
                .permission_feedback_complete = entry.permission_feedback_complete,
            } };
        },
        .assistant => |entry| blk: {
            const user = try dupeUserTurn(alloc, entry.user);
            errdefer freeUserTurn(alloc, user);

            const assistant = try alloc.dupe(u8, entry.assistant);
            errdefer alloc.free(assistant);

            const execution = try dupeExecutionMemory(alloc, entry.execution);
            errdefer freeExecutionMemory(alloc, execution);
            const replay = if (entry.provider_replay) |value| try dupeProviderReplay(alloc, value) else null;
            break :blk .{ .assistant = .{
                .user = user,
                .assistant = assistant,
                .execution = execution,
                .provider_replay = replay,
            } };
        },
        .interrupted => |entry| blk: {
            const user = try dupeUserTurn(alloc, entry.user);
            errdefer freeUserTurn(alloc, user);

            const assistant = if (entry.assistant) |text| try alloc.dupe(u8, text) else null;
            errdefer if (assistant) |text| alloc.free(text);

            const tool_call = if (entry.tool_call) |call| try dupeToolCall(alloc, call) else null;
            errdefer if (tool_call) |call| freeToolCall(alloc, call);

            const completed_tool_names = try dupeCompletedToolNames(alloc, entry.completed_tool_names);
            errdefer freeCompletedToolNames(alloc, completed_tool_names);

            const cancelled_command = if (entry.cancelled_command) |presentation|
                try dupeCancelledCommandPresentation(alloc, presentation)
            else
                null;
            errdefer if (cancelled_command) |presentation| {
                freeCancelledCommandPresentation(alloc, presentation);
            };

            const execution = try dupeExecutionMemory(alloc, entry.execution);

            break :blk .{ .interrupted = .{
                .user = user,
                .assistant = assistant,
                .tool_call = tool_call,
                .completed_tool_names = completed_tool_names,
                .execution = execution,
                .cancelled_command = cancelled_command,
                .terminal_reason = entry.terminal_reason,
                .cancellation_origin = entry.cancellation_origin,
            } };
        },
    };
}

pub fn freeCompletedToolNames(alloc: std.mem.Allocator, items: [][]u8) void {
    for (items) |item| alloc.free(item);
    if (items.len > 0) alloc.free(items);
}

pub const AssistantHistoryTurn = struct {
    user: UserTurn,
    assistant: []u8,
    execution: ExecutionMemory = .{},
    provider_replay: ?ProviderReplay = null,
};

pub fn freePermissionFeedback(alloc: std.mem.Allocator, feedback: [][]u8) void {
    for (feedback) |text| alloc.free(text);
    if (feedback.len > 0) alloc.free(feedback);
}

pub fn dupeCompletedToolNames(alloc: std.mem.Allocator, items: []const []u8) ![][]u8 {
    if (items.len == 0) return &.{};

    const copy = try alloc.alloc([]u8, items.len);
    errdefer alloc.free(copy);

    var copied: usize = 0;
    errdefer {
        var i: usize = 0;
        while (i < copied) : (i += 1) {
            alloc.free(copy[i]);
        }
    }

    for (items, 0..) |item, i| {
        copy[i] = try alloc.dupe(u8, item);
        copied += 1;
    }
    return copy;
}

pub const InterruptedHistoryTurn = struct {
    user: UserTurn,
    assistant: ?[]u8 = null,
    tool_call: ?ToolCall = null,
    completed_tool_names: [][]u8 = &.{},
    execution: ExecutionMemory = .{},
    cancelled_command: ?CancelledCommandPresentation = null,
    terminal_reason: InterruptedTerminalReason = .cancelled,
    cancellation_origin: CancellationOrigin = .turn,
};

pub const UserTurn = struct {
    text: []u8,
    images: []ImageAttachment = &.{},
    /// Durable join key for manager-owned child work. This is metadata only;
    /// model projections continue to use `text` and `images` exclusively.
    work_id: ?[]u8 = null,
};

pub fn dupePermissionFeedback(
    alloc: std.mem.Allocator,
    feedback: []const []const u8,
) ![][]u8 {
    if (feedback.len == 0) return &.{};

    const copy = try alloc.alloc([]u8, feedback.len);
    errdefer alloc.free(copy);

    var copied: usize = 0;
    errdefer {
        for (copy[0..copied]) |text| alloc.free(text);
    }
    for (feedback, 0..) |text, i| {
        copy[i] = try alloc.dupe(u8, text);
        copied += 1;
    }
    return copy;
}

pub fn freeUserTurn(alloc: std.mem.Allocator, user: UserTurn) void {
    alloc.free(user.text);
    freeImageAttachmentSlice(alloc, user.images);
    if (user.work_id) |work_id| alloc.free(work_id);
}

pub const ExecutionMemory = struct {
    tool_steps: []ToolExecutionStep = &.{},
    files: []FileEvidence = &.{},
    /// User guidance consumed between model steps, with its chronological tool boundary.
    steering: []PersistedSteering = &.{},
    turn_summary: ?TurnSummary = null,

    pub fn isEmpty(self: ExecutionMemory) bool {
        return self.tool_steps.len == 0 and self.files.len == 0 and self.steering.len == 0;
    }
};

pub fn dupeUserTurn(alloc: std.mem.Allocator, user: UserTurn) !UserTurn {
    const text = try alloc.dupe(u8, user.text);
    errdefer alloc.free(text);

    const images = try dupeImageAttachmentSlice(alloc, user.images);
    errdefer freeImageAttachmentSlice(alloc, images);

    const work_id = if (user.work_id) |value| try alloc.dupe(u8, value) else null;

    return .{
        .text = text,
        .images = images,
        .work_id = work_id,
    };
}

pub fn freeProviderReplay(alloc: std.mem.Allocator, value: ProviderReplay) void {
    alloc.free(value.source.model);
    alloc.free(value.parts_json);
}

pub const CancelledCommandPresentation = struct {
    output_replay: ?CommandOutputReplay = null,
    command_artifact_handle: ?[]const u8 = null,
};

/// Borrows both strings; use dupeProviderReplay/freeProviderReplay for ownership.
pub const ProviderReplay = struct {
    pub const max_bytes: usize = 4 * 1024 * 1024;
    /// Joins distinct provider messages in assistant content. Replayed text
    /// spans exclude it, so each message returns to its provider unchanged.
    pub const message_separator = "\n\n";
    source: @import("../config/model_provider.zig").ProviderSelection,
    parts_json: []const u8,

    pub fn matches(self: ProviderReplay, source: @import("../config/model_provider.zig").ProviderSelection) bool {
        return self.source.provider.same_authority(source.provider) and std.mem.eql(u8, self.source.model, source.model);
    }
};

pub const ToolExecutionStep = struct {
    assistant: ?[]u8 = null,
    tool_calls: []ToolCall = &.{},
    tool_results: []PersistedToolResult = &.{},
    provider_replay: ?ProviderReplay = null,
};

pub fn dupeExecutionMemory(alloc: std.mem.Allocator, memory: ExecutionMemory) !ExecutionMemory {
    const tool_steps = try dupeToolExecutionSteps(alloc, memory.tool_steps);
    errdefer freeToolExecutionSteps(alloc, tool_steps);
    const files = try dupeFileEvidenceSlice(alloc, memory.files);
    errdefer freeFileEvidenceSlice(alloc, files);
    const steering = try dupePersistedSteering(alloc, memory.steering);
    return .{
        .tool_steps = tool_steps,
        .files = files,
        .steering = steering,
        .turn_summary = memory.turn_summary,
    };
}

pub fn freeExecutionMemory(alloc: std.mem.Allocator, memory: ExecutionMemory) void {
    freeToolExecutionSteps(alloc, memory.tool_steps);
    freeFileEvidenceSlice(alloc, memory.files);
    freePersistedSteering(alloc, memory.steering);
}

pub const FileEvidence = struct {
    path: []u8,
    new_path: ?[]u8 = null,
    tool_call_id: []u8,
    tool_name: []u8,
    action: FileEvidenceAction = .unknown,
    status: PersistedToolStatus = .success,
    model_view_covers_full_file: bool = false,
    stale: bool = false,
};

pub const InterruptedTerminalReason = enum {
    cancelled,
    failed,
};

pub const PersistedToolResult = struct {
    tool_images: []ToolImage = &.{},
    tool_image_handle: ?[]u8 = null,
    tool_call_id: []u8,
    tool_name: []u8,
    status: PersistedToolStatus,
    output: []u8,
    output_handle: ?[]u8 = null,
    preview: ?[]u8 = null,
    output_bytes: usize,
    stored_output_bytes: usize,
    truncated: bool = false,
    provider_native: bool = false,
    review_feedback: bool = false,
    created_at_ms: i64 = 0,
    permission_feedback: [][]u8 = &.{},
    committed_file_presentation: ?CommittedFilePresentation = null,
    command_output_replay: ?CommandOutputReplay = null,
    command_process_presentation: ?CommandProcessPresentation = null,
    terminal_action_presentation: ?TerminalActionPresentation = null,
};

pub fn dupeProviderReplay(alloc: std.mem.Allocator, value: ProviderReplay) !ProviderReplay {
    const model = try alloc.dupe(u8, value.source.model);
    errdefer alloc.free(model);
    const parts = try alloc.dupe(u8, value.parts_json);
    return .{ .source = .{ .provider = value.source.provider, .model = model }, .parts_json = parts };
}

pub fn dupeToolExecutionSteps(alloc: std.mem.Allocator, steps: []const ToolExecutionStep) ![]ToolExecutionStep {
    if (steps.len == 0) return &.{};

    const copy = try alloc.alloc(ToolExecutionStep, steps.len);
    errdefer alloc.free(copy);

    var copied: usize = 0;
    errdefer {
        var i: usize = 0;
        while (i < copied) : (i += 1) freeToolExecutionStep(alloc, copy[i]);
    }

    for (steps, 0..) |step, i| {
        copy[i] = try dupeToolExecutionStep(alloc, step);
        copied += 1;
    }
    return copy;
}

pub fn freeToolCall(alloc: std.mem.Allocator, call: ToolCall) void {
    alloc.free(call.id);
    alloc.free(call.name);
    alloc.free(call.arguments_json);
    if (call.provisional_id) |provisional_id| alloc.free(provisional_id);
    if (call.provider_result) |provider_result| alloc.free(provider_result);
}

test "dupeToolCall preserves argument integrity" {
    const source = ToolCall{
        .id = "call_1",
        .name = "ask_user_question",
        .arguments_json = "{}",
        .argument_integrity = .malformed_json,
    };

    const copy = try dupeToolCall(std.testing.allocator, source);
    defer freeToolCall(std.testing.allocator, copy);

    try std.testing.expectEqual(ToolArgumentIntegrity.malformed_json, copy.argument_integrity);
}

test "dupeToolCall drops action scoped bindings" {
    const skill: skill_contract.PreparedSkill = .{ .skill = .{ .name = "workflow", .description = "", .path = "/skills/workflow", .source = .global_fx } };
    const source: ToolCall = .{
        .id = "skill",
        .name = "skill",
        .arguments_json = "{\"location\":\"/skills/workflow\"}",
        .resolved_skill = &skill,
        .resolved_display_target = "more output from zig build test",
    };
    const copy = try dupeToolCall(std.testing.allocator, source);
    defer freeToolCall(std.testing.allocator, copy);
    try std.testing.expect(copy.resolved_skill == null);
    try std.testing.expect(copy.resolved_display_target == null);
    try std.testing.expectEqualStrings(source.arguments_json, copy.arguments_json);
}

test "function input classification distinguishes syntax from object shape" {
    const cases = [_]struct { input: []const u8, expected: ToolArgumentIntegrity }{
        .{ .input = "{}", .expected = .valid },
        .{ .input = " \n{\"nested\":[1,null,{}]}\t", .expected = .valid },
        .{ .input = "[]", .expected = .non_object_json },
        .{ .input = "42", .expected = .non_object_json },
        .{ .input = "null", .expected = .non_object_json },
        .{ .input = "true", .expected = .non_object_json },
        .{ .input = "\"text\"", .expected = .non_object_json },
        .{ .input = "", .expected = .malformed_json },
        .{ .input = "{} trailing", .expected = .malformed_json },
        .{ .input = "{\"a\":1,\"a\":2}", .expected = .malformed_json },
    };
    for (cases) |case| {
        try std.testing.expectEqual(case.expected, try ToolArgumentIntegrity.classifyFunctionInput(std.testing.allocator, case.input));
        try std.testing.expectEqual(case.expected, try ToolArgumentIntegrity.classifyFunctionInput(std.testing.allocator, case.input));
        if (case.expected == .non_object_json) {
            try std.testing.expectEqual(ToolArgumentIntegrity.valid, try ToolArgumentIntegrity.classifySerialized(std.testing.allocator, case.input));
        }
    }
    var failing = std.testing.FailingAllocator.init(testing_allocator.no_resize, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, ToolArgumentIntegrity.classifyFunctionInput(failing.allocator(), "{\"path\":\"file\"}"));
}

test "ToolArgumentIntegrity accepts complete serialized JSON roots" {
    const cases = [_][]const u8{
        "  {\"first\":1,\"second\":1e+02} \n",
        "[1,{\"nested\":true}]",
        "null",
        "true",
        "42",
        "\"text\"",
    };

    for (cases) |serialized| {
        try std.testing.expectEqual(
            ToolArgumentIntegrity.valid,
            try ToolArgumentIntegrity.classifySerialized(std.testing.allocator, serialized),
        );
    }
}

test "ToolArgumentIntegrity rejects malformed trailing and duplicate-key JSON" {
    const cases = [_][]const u8{
        "{]",
        "{} trailing",
        "{\"depth\":1,\"depth\":2}",
    };

    for (cases) |serialized| {
        try std.testing.expectEqual(
            ToolArgumentIntegrity.malformed_json,
            try ToolArgumentIntegrity.classifySerialized(std.testing.allocator, serialized),
        );
    }
}

test "ToolArgumentIntegrity preserves parser allocation failure" {
    var failing = std.testing.FailingAllocator.init(testing_allocator.no_resize, .{ .fail_index = 0 });
    try std.testing.expectError(
        error.OutOfMemory,
        ToolArgumentIntegrity.classifySerialized(failing.allocator(), "{\"path\":\"src/main.zig\"}"),
    );
}

test "tool argument diagnostic locates truncated, syntax, and rejected input" {
    const alloc = std.testing.allocator;
    const cut = "{\"request\":{\"action\":\"run\",\"task\":\"Investigate the \\\"slow exit\\\" path and report";
    try std.testing.expectEqual(
        ToolArgumentDiagnostic{ .failure = .truncated, .input_bytes = cut.len, .error_offset = cut.len },
        try ToolArgumentDiagnostic.diagnose(alloc, cut),
    );

    const unescaped = "{\"task\":\"say \"hi\" now\"}";
    try std.testing.expectEqual(
        ToolArgumentDiagnostic{ .failure = .syntax_error, .input_bytes = unescaped.len, .error_offset = std.mem.find(u8, unescaped, "hi").? },
        try ToolArgumentDiagnostic.diagnose(alloc, unescaped),
    );

    const trailing = "{\"path\":\"a\",}";
    try std.testing.expectEqual(
        ToolArgumentDiagnostic{ .failure = .syntax_error, .input_bytes = trailing.len, .error_offset = trailing.len - 1 },
        try ToolArgumentDiagnostic.diagnose(alloc, trailing),
    );

    const repeated = "{\"path\":\"a\",\"path\":\"b\"}";
    try std.testing.expectEqual(
        ToolArgumentDiagnostic{ .failure = .rejected_value, .input_bytes = repeated.len, .error_offset = null },
        try ToolArgumentDiagnostic.diagnose(alloc, repeated),
    );

    try std.testing.expectEqual(
        ToolArgumentDiagnostic{ .failure = .truncated, .input_bytes = 0, .error_offset = 0 },
        try ToolArgumentDiagnostic.diagnose(alloc, ""),
    );

    var failing = std.testing.FailingAllocator.init(testing_allocator.no_resize, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, ToolArgumentDiagnostic.diagnose(failing.allocator(), text_utils.repeat("[", 4096)));
}

test "dupeToolCall keeps the argument diagnostic" {
    const diagnostic = try ToolArgumentDiagnostic.diagnose(std.testing.allocator, "{\"path\":");
    const source: ToolCall = .{
        .id = "bad",
        .name = "read_file",
        .arguments_json = "{}",
        .argument_integrity = .malformed_json,
        .argument_diagnostic = diagnostic,
    };
    const copy = try dupeToolCall(std.testing.allocator, source);
    defer freeToolCall(std.testing.allocator, copy);
    try std.testing.expectEqual(diagnostic, copy.argument_diagnostic.?);
}

pub fn freeToolExecutionSteps(alloc: std.mem.Allocator, steps: []ToolExecutionStep) void {
    for (steps) |step| freeToolExecutionStep(alloc, step);
    if (steps.len > 0) alloc.free(steps);
}

pub const CancellationOrigin = enum {
    turn,
    compaction,
};

pub const FileEvidenceAction = enum {
    read,
    write,
    edit,
    delete,
    rename,
    copy,
    search,
    list,
    unknown,
};

pub const PersistedSteering = struct {
    text: []u8,
    assistant_prefix: ?[]u8 = null,
    after_tool_step_count: usize,
};

pub const PersistedToolStatus = enum {
    success,
    failure,
};

pub fn dupeFileEvidenceSlice(alloc: std.mem.Allocator, files: []const FileEvidence) ![]FileEvidence {
    if (files.len == 0) return &.{};

    const copy = try alloc.alloc(FileEvidence, files.len);
    errdefer alloc.free(copy);

    var copied: usize = 0;
    errdefer {
        var i: usize = 0;
        while (i < copied) : (i += 1) freeFileEvidence(alloc, copy[i]);
    }

    for (files, 0..) |file, i| {
        copy[i] = try dupeFileEvidence(alloc, file);
        copied += 1;
    }
    return copy;
}

pub fn dupeToolCall(alloc: std.mem.Allocator, call: ToolCall) !ToolCall {
    const id = try alloc.dupe(u8, call.id);
    errdefer alloc.free(id);
    const name = try alloc.dupe(u8, call.name);
    errdefer alloc.free(name);
    const arguments_json = try alloc.dupe(u8, call.arguments_json);
    errdefer alloc.free(arguments_json);
    const provisional_id = if (call.provisional_id) |value| try alloc.dupe(u8, value) else null;
    errdefer if (provisional_id) |value| alloc.free(value);
    const provider_result = if (call.provider_result) |result| try alloc.dupe(u8, result) else null;
    errdefer if (provider_result) |result| alloc.free(result);
    return .{
        .id = id,
        .name = name,
        .arguments_json = arguments_json,
        .argument_integrity = call.argument_integrity,
        .argument_diagnostic = call.argument_diagnostic,
        .provisional_id = provisional_id,
        .provider_result = provider_result,
        .final_identity = call.final_identity,
        .provenance = call.provenance,
    };
}

pub fn freeCancelledCommandPresentation(
    alloc: std.mem.Allocator,
    presentation: CancelledCommandPresentation,
) void {
    if (presentation.output_replay) |replay| freeCommandOutputReplay(alloc, replay);
    if (presentation.command_artifact_handle) |handle| alloc.free(@constCast(handle));
}

pub fn freeFileEvidenceSlice(alloc: std.mem.Allocator, files: []FileEvidence) void {
    for (files) |file| freeFileEvidence(alloc, file);
    if (files.len > 0) alloc.free(files);
}

fn freeToolExecutionStep(alloc: std.mem.Allocator, step: ToolExecutionStep) void {
    if (step.assistant) |assistant| alloc.free(assistant);
    if (step.provider_replay) |replay| freeProviderReplay(alloc, replay);
    freeToolCallSlice(alloc, step.tool_calls);
    freePersistedToolResults(alloc, step.tool_results);
}

const testing_allocator = @import("testing_allocator.zig");

pub fn dupeCancelledCommandPresentation(
    alloc: std.mem.Allocator,
    presentation: CancelledCommandPresentation,
) !CancelledCommandPresentation {
    const output_replay = if (presentation.output_replay) |replay|
        try dupeCommandOutputReplay(alloc, replay)
    else
        null;
    errdefer if (output_replay) |replay| freeCommandOutputReplay(alloc, replay);
    return .{
        .output_replay = output_replay,
        .command_artifact_handle = if (presentation.command_artifact_handle) |handle|
            try alloc.dupe(u8, handle)
        else
            null,
    };
}

pub fn dupePersistedSteering(
    alloc: std.mem.Allocator,
    steering: []const PersistedSteering,
) ![]PersistedSteering {
    if (steering.len == 0) return &.{};
    const copy = try alloc.alloc(PersistedSteering, steering.len);
    errdefer alloc.free(copy);
    var copied: usize = 0;
    errdefer for (copy[0..copied]) |item| {
        alloc.free(item.text);
        if (item.assistant_prefix) |prefix| alloc.free(prefix);
    };
    for (steering, copy) |item, *dest| {
        const text = try alloc.dupe(u8, item.text);
        errdefer alloc.free(text);
        const assistant_prefix = if (item.assistant_prefix) |prefix|
            try alloc.dupe(u8, prefix)
        else
            null;
        errdefer if (assistant_prefix) |prefix| alloc.free(prefix);
        dest.* = .{
            .text = text,
            .assistant_prefix = assistant_prefix,
            .after_tool_step_count = item.after_tool_step_count,
        };
        copied += 1;
    }
    return copy;
}

fn dupeToolExecutionStep(alloc: std.mem.Allocator, step: ToolExecutionStep) !ToolExecutionStep {
    const assistant = if (step.assistant) |text| try alloc.dupe(u8, text) else null;
    errdefer if (assistant) |text| alloc.free(text);
    const tool_calls = try dupeToolCallSlice(alloc, step.tool_calls);
    errdefer freeToolCallSlice(alloc, tool_calls);
    const tool_results = try dupePersistedToolResults(alloc, step.tool_results);
    errdefer freePersistedToolResults(alloc, tool_results);
    const replay = if (step.provider_replay) |value| try dupeProviderReplay(alloc, value) else null;

    return .{
        .assistant = assistant,
        .provider_replay = replay,
        .tool_calls = tool_calls,
        .tool_results = tool_results,
    };
}

pub fn freeCommandOutputReplay(
    alloc: std.mem.Allocator,
    replay: CommandOutputReplay,
) void {
    switch (replay) {
        .available => |descriptor| alloc.free(@constCast(descriptor.handle)),
        .unavailable => {},
    }
}

/// Frees one entry's owned strings, not its containing slice.
pub fn freeFileEvidence(alloc: std.mem.Allocator, file: FileEvidence) void {
    alloc.free(file.path);
    if (file.new_path) |new_path| alloc.free(new_path);
    alloc.free(file.tool_call_id);
    alloc.free(file.tool_name);
}

pub fn freePersistedSteering(alloc: std.mem.Allocator, steering: []PersistedSteering) void {
    for (steering) |item| {
        alloc.free(item.text);
        if (item.assistant_prefix) |prefix| alloc.free(prefix);
    }
    if (steering.len > 0) alloc.free(steering);
}

pub fn freeToolCallSlice(alloc: std.mem.Allocator, calls: []ToolCall) void {
    for (calls) |call| freeToolCall(alloc, call);
    if (calls.len > 0) alloc.free(calls);
}

const text_utils = @import("text_utils.zig");

pub fn dupeCommandOutputReplay(
    alloc: std.mem.Allocator,
    replay: CommandOutputReplay,
) !CommandOutputReplay {
    return switch (replay) {
        .available => |descriptor| .{ .available = .{
            .handle = try alloc.dupe(u8, descriptor.handle),
            .framed_bytes = descriptor.framed_bytes,
        } },
        .unavailable => .unavailable,
    };
}

fn dupeFileEvidence(alloc: std.mem.Allocator, file: FileEvidence) !FileEvidence {
    const path = try alloc.dupe(u8, file.path);
    errdefer alloc.free(path);
    const new_path = if (file.new_path) |value| try alloc.dupe(u8, value) else null;
    errdefer if (new_path) |value| alloc.free(value);
    const tool_call_id = try alloc.dupe(u8, file.tool_call_id);
    errdefer alloc.free(tool_call_id);
    const tool_name = try alloc.dupe(u8, file.tool_name);
    return .{
        .path = path,
        .new_path = new_path,
        .tool_call_id = tool_call_id,
        .tool_name = tool_name,
        .action = file.action,
        .status = file.status,
        .model_view_covers_full_file = file.model_view_covers_full_file,
        .stale = file.stale,
    };
}

pub fn dupeToolCallSlice(alloc: std.mem.Allocator, calls: []const ToolCall) ![]ToolCall {
    if (calls.len == 0) return &.{};

    const copy = try alloc.alloc(ToolCall, calls.len);
    errdefer alloc.free(copy);

    var copied: usize = 0;
    errdefer {
        var i: usize = 0;
        while (i < copied) : (i += 1) freeToolCall(alloc, copy[i]);
    }

    for (calls, 0..) |call, i| {
        copy[i] = try dupeToolCall(alloc, call);
        copied += 1;
    }
    return copy;
}

pub fn freePersistedToolResults(alloc: std.mem.Allocator, results: []PersistedToolResult) void {
    for (results) |result| freePersistedToolResult(alloc, result);
    if (results.len > 0) alloc.free(results);
}

pub fn dupePersistedToolResults(alloc: std.mem.Allocator, results: []const PersistedToolResult) ![]PersistedToolResult {
    if (results.len == 0) return &.{};

    const copy = try alloc.alloc(PersistedToolResult, results.len);
    errdefer alloc.free(copy);

    var copied: usize = 0;
    errdefer {
        var i: usize = 0;
        while (i < copied) : (i += 1) freePersistedToolResult(alloc, copy[i]);
    }

    for (results, 0..) |result, i| {
        copy[i] = try dupePersistedToolResult(alloc, result);
        copied += 1;
    }
    return copy;
}

pub fn freePersistedToolResult(alloc: std.mem.Allocator, result: PersistedToolResult) void {
    alloc.free(result.tool_call_id);
    alloc.free(result.tool_name);
    alloc.free(result.output);
    freeToolImages(alloc, result.tool_images);
    if (result.tool_image_handle) |handle| alloc.free(handle);
    if (result.output_handle) |handle| alloc.free(handle);
    if (result.preview) |preview| alloc.free(preview);
    freePermissionFeedback(alloc, result.permission_feedback);
    if (result.committed_file_presentation) |presentation| {
        freeCommittedFilePresentation(alloc, presentation);
    }
    if (result.command_output_replay) |replay| freeCommandOutputReplay(alloc, replay);
}

fn dupePersistedToolResult(alloc: std.mem.Allocator, result: PersistedToolResult) !PersistedToolResult {
    const tool_call_id = try alloc.dupe(u8, result.tool_call_id);
    errdefer alloc.free(tool_call_id);
    const tool_name = try alloc.dupe(u8, result.tool_name);
    errdefer alloc.free(tool_name);
    const output = try alloc.dupe(u8, result.output);
    errdefer alloc.free(output);
    const output_handle = if (result.output_handle) |handle| try alloc.dupe(u8, handle) else null;
    errdefer if (output_handle) |handle| alloc.free(handle);
    const preview = if (result.preview) |text| try alloc.dupe(u8, text) else null;
    errdefer if (preview) |text| alloc.free(text);
    const permission_feedback = try dupePermissionFeedback(alloc, result.permission_feedback);
    errdefer freePermissionFeedback(alloc, permission_feedback);
    const committed_file_presentation = if (result.committed_file_presentation) |presentation|
        try dupeCommittedFilePresentation(alloc, presentation)
    else
        null;
    errdefer if (committed_file_presentation) |presentation| freeCommittedFilePresentation(alloc, presentation);
    const command_output_replay = if (result.command_output_replay) |replay|
        try dupeCommandOutputReplay(alloc, replay)
    else
        null;
    errdefer if (command_output_replay) |replay| freeCommandOutputReplay(alloc, replay);
    const tool_image_handle = if (result.tool_image_handle) |handle| try alloc.dupe(u8, handle) else null;
    errdefer if (tool_image_handle) |handle| alloc.free(handle);
    const tool_images = try dupeToolImages(alloc, result.tool_images);
    return .{
        .tool_images = tool_images,
        .tool_image_handle = tool_image_handle,
        .tool_call_id = tool_call_id,
        .tool_name = tool_name,
        .status = result.status,
        .output = output,
        .output_handle = output_handle,
        .preview = preview,
        .output_bytes = result.output_bytes,
        .stored_output_bytes = result.stored_output_bytes,
        .truncated = result.truncated,
        .provider_native = result.provider_native,
        .review_feedback = result.review_feedback,
        .created_at_ms = result.created_at_ms,
        .permission_feedback = permission_feedback,
        .committed_file_presentation = committed_file_presentation,
        .command_output_replay = command_output_replay,
        .command_process_presentation = result.command_process_presentation,
        .terminal_action_presentation = result.terminal_action_presentation,
    };
}

pub fn freeToolImages(alloc: std.mem.Allocator, images: []const ToolImage) void {
    for (images) |image| {
        alloc.free(image.data);
        alloc.free(image.mime_type);
        if (image.source_ref) |source_ref| alloc.free(source_ref);
    }
    alloc.free(images);
}

pub fn dupeCommittedFilePresentation(
    alloc: std.mem.Allocator,
    presentation: CommittedFilePresentation,
) !CommittedFilePresentation {
    const path = try alloc.dupe(u8, presentation.path);
    errdefer alloc.free(path);
    const lines = try alloc.alloc(CommittedFilePresentationLine, presentation.lines.len);
    errdefer alloc.free(lines);
    var copied_lines: usize = 0;
    errdefer {
        for (lines[0..copied_lines]) |line| alloc.free(@constCast(line.text));
    }
    for (presentation.lines, 0..) |line, index| {
        lines[index] = .{
            .kind = line.kind,
            .old_line = line.old_line,
            .new_line = line.new_line,
            .text = try alloc.dupe(u8, line.text),
        };
        copied_lines += 1;
    }
    const previous_content = if (presentation.previous_content) |content|
        try alloc.dupe(u8, content)
    else
        null;
    errdefer if (previous_content) |content| alloc.free(content);
    const after_content = if (presentation.after_content) |content|
        try alloc.dupe(u8, content)
    else
        null;
    errdefer if (after_content) |content| alloc.free(content);
    const lifecycle_id: ?ToolLifecycleId = if (presentation.lifecycle_id) |id| .{
        .turn_id = id.turn_id,
        .call_id = try alloc.dupe(u8, id.call_id),
    } else null;
    errdefer if (lifecycle_id) |id| alloc.free(@constCast(id.call_id));
    const content_handle = if (presentation.content_handle) |handle|
        try alloc.dupe(u8, handle)
    else
        null;
    errdefer if (content_handle) |handle| alloc.free(handle);
    return .{
        .path = path,
        .kind = presentation.kind,
        .lines = lines,
        .additions = presentation.additions,
        .deletions = presentation.deletions,
        .truncated = presentation.truncated,
        .previous_content = previous_content,
        .after_content = after_content,
        .lifecycle_id = lifecycle_id,
        .content_handle = content_handle,
    };
}

pub fn freeCommittedFilePresentation(
    alloc: std.mem.Allocator,
    presentation: CommittedFilePresentation,
) void {
    alloc.free(@constCast(presentation.path));
    for (presentation.lines) |line| alloc.free(@constCast(line.text));
    if (presentation.lines.len > 0) alloc.free(@constCast(presentation.lines));
    if (presentation.previous_content) |content| alloc.free(@constCast(content));
    if (presentation.after_content) |content| alloc.free(@constCast(content));
    if (presentation.lifecycle_id) |id| alloc.free(@constCast(id.call_id));
    if (presentation.content_handle) |handle| alloc.free(@constCast(handle));
}

pub fn dupeToolImages(alloc: std.mem.Allocator, images: []const ToolImage) ![]ToolImage {
    const copies = try alloc.alloc(ToolImage, images.len);
    var initialized: usize = 0;
    errdefer {
        for (copies[0..initialized]) |image| {
            alloc.free(image.data);
            alloc.free(image.mime_type);
            if (image.source_ref) |source_ref| alloc.free(source_ref);
        }
        alloc.free(copies);
    }
    for (images, 0..) |image, index| {
        const data = try alloc.dupe(u8, image.data);
        errdefer alloc.free(data);
        const mime_type = try alloc.dupe(u8, image.mime_type);
        errdefer alloc.free(mime_type);
        copies[index] = .{
            .data = data,
            .mime_type = mime_type,
            .source_ref = if (image.source_ref) |source_ref| try alloc.dupe(u8, source_ref) else null,
            .name = image.name,
        };
        initialized += 1;
    }
    return copies;
}

pub const CredentialSource = enum {
    vercel_oidc_token,
    ai_gateway_api_key,
    fx_login,
    stored_key,
    chatgpt_subscription,
    grok_subscription,
    host_managed,
    configured,
};

pub const ReasoningEffort = union(enum) {
    auto,
    named: Name,

    pub const max_name_bytes = 64;
    pub const max_options = 16;

    pub const Name = struct {
        bytes: [max_name_bytes]u8,
        len: u8,

        fn parse(raw: []const u8) ?Name {
            if (raw.len == 0 or raw.len > max_name_bytes) return null;
            for (raw) |byte| {
                if (!std.ascii.isAlphanumeric(byte) and byte != '-' and byte != '_' and byte != '.') return null;
            }

            var name = Name{
                .bytes = @as([max_name_bytes]u8, @splat(0)),
                .len = @intCast(raw.len),
            };
            @memcpy(name.bytes[0..raw.len], raw);
            return name;
        }

        fn literal(comptime raw: []const u8) Name {
            const parsed = comptime Name.parse(raw);
            if (parsed) |name| return name;
            @compileError("invalid reasoning effort literal: " ++ raw);
        }

        fn view(self: *const Name) []const u8 {
            return self.bytes[0..self.len];
        }
    };

    pub fn literal(comptime raw: []const u8) ReasoningEffort {
        return .{ .named = Name.literal(raw) };
    }

    pub fn label(self: *const ReasoningEffort) []const u8 {
        return switch (self.*) {
            .auto => "auto",
            .named => |*name| name.view(),
        };
    }

    pub fn displayLabel(self: *const ReasoningEffort) []const u8 {
        return switch (self.*) {
            .auto => "default",
            .named => self.label(),
        };
    }

    pub fn gatewayValue(self: *const ReasoningEffort) ?[]const u8 {
        return switch (self.*) {
            .auto => null,
            .named => self.label(),
        };
    }

    pub fn parse(raw: []const u8) ?ReasoningEffort {
        if (std.ascii.eqlIgnoreCase(raw, "auto") or
            std.ascii.eqlIgnoreCase(raw, "adaptive") or
            std.ascii.eqlIgnoreCase(raw, "default")) return .auto;
        return .{ .named = Name.parse(raw) orelse return null };
    }

    pub fn parseDisplayLabel(raw: []const u8) ?ReasoningEffort {
        return parse(raw);
    }

    pub fn eql(a: ReasoningEffort, b: ReasoningEffort) bool {
        return switch (a) {
            .auto => b == .auto,
            .named => |a_name| switch (b) {
                .auto => false,
                .named => |b_name| std.mem.eql(u8, a_name.view(), b_name.view()),
            },
        };
    }

    pub fn isDefault(self: ReasoningEffort) bool {
        return self == .auto;
    }
};

pub const SemanticNotice = struct {
    topic: []const u8,
    tone: NoticeTone,
    body: []const u8,
    visibility: NoticeVisibility = .compact_and_full,
};

pub const NoticeTone = enum {
    information,
    success,
    warning,
    @"error",
    cancelled,
    // Renders in the neutral body color so the line reads like a normal response.
    neutral,
};

pub const NoticeVisibility = enum {
    compact_and_full,
    full_only,
};

/// Status glyph leading every semantic notice, keyed by tone. Tool activity
/// owns "●"; notices deliberately use distinct git-style status glyphs so the
/// two channels never read as the same raw marker. The neutral marker "*"
/// avoids the middot, which the footer already uses as a separator.
pub fn noticeGlyph(tone: NoticeTone) []const u8 {
    return switch (tone) {
        .information => "i",
        .success => "✓",
        .warning => "!",
        .@"error" => "✗",
        .cancelled => "⊘",
        .neutral => "*",
    };
}

/// Returns a duplicate with owned topic and body bytes. The caller frees it
/// with `freeSemanticNotice` using the same allocator.
pub fn dupeSemanticNotice(alloc: std.mem.Allocator, notice: SemanticNotice) std.mem.Allocator.Error!SemanticNotice {
    const topic = try alloc.dupe(u8, notice.topic);
    errdefer alloc.free(topic);
    return .{
        .topic = topic,
        .tone = notice.tone,
        .body = try alloc.dupe(u8, notice.body),
        .visibility = notice.visibility,
    };
}

pub fn freeSemanticNotice(alloc: std.mem.Allocator, notice: SemanticNotice) void {
    alloc.free(notice.topic);
    alloc.free(notice.body);
}

pub const RouteRecoveryStatus = struct {
    pub const label_max_bytes: usize = 512;

    pub const Kind = enum {
        auto_retry,
        auto_recovered,
        manual_retry_without_fast,
        manual_recovered_without_fast,
        terminal_provider_error,
        unsafe_assistant_output,
        unsafe_tool_start,
        content_filter,
    };

    kind: Kind,
    failed_attempt: usize = 0,
    succeeded_attempt: usize = 0,
    attempt_limit: usize = 0,
    cause: ?ModelRecoveryCause = null,
    action: ?ModelRecoveryAction = null,
    required_action: ModelRecoveryRequiredAction = .none,
    delay_seconds: u64 = 0,
    retry_deadline: ?std.Io.Clock.Timestamp = null,
    diagnostic: ?ModelFailureDiagnostic = null,

    pub fn tone(self: RouteRecoveryStatus) RouteRecoveryStatusTone {
        return switch (self.kind) {
            .auto_recovered,
            .manual_recovered_without_fast,
            => .success,
            .terminal_provider_error,
            .unsafe_assistant_output,
            .unsafe_tool_start,
            .content_filter,
            => .danger,
            .auto_retry,
            .manual_retry_without_fast,
            => .warning,
        };
    }

    pub fn isRecovered(self: RouteRecoveryStatus) bool {
        return switch (self.kind) {
            .auto_recovered,
            .manual_recovered_without_fast,
            => true,
            else => false,
        };
    }

    pub fn reportedAttempt(self: RouteRecoveryStatus) usize {
        if (self.isRecovered() and self.succeeded_attempt != 0) {
            return self.succeeded_attempt;
        }
        return self.failed_attempt;
    }

    pub fn label(self: RouteRecoveryStatus, buf: []u8) []const u8 {
        return switch (self.kind) {
            .auto_retry => self.recoveryLabel(buf),
            .auto_recovered => std.mem.print(
                buf,
                "✓ recovered · succeeded on attempt {d}",
                .{self.succeeded_attempt},
            ) catch "✓ recovered",
            .manual_retry_without_fast => self.manualRetryLabel(buf),
            .manual_recovered_without_fast => "✓ recovered · Fast disabled",
            .terminal_provider_error => self.pausedLabel(buf),
            .unsafe_assistant_output => self.fixedFailureLabel(
                buf,
                "Response interrupted",
                "partial output preserved",
            ),
            .unsafe_tool_start => self.fixedFailureLabel(
                buf,
                "Tool state needs review",
                "context preserved",
            ),
            .content_filter => self.fixedFailureLabel(buf, "blocked", "content filter"),
        };
    }

    fn manualRetryLabel(self: RouteRecoveryStatus, buf: []u8) []const u8 {
        if (self.diagnostic) |diagnostic| {
            return std.mem.print(
                buf,
                "⚠ Provider route unavailable · {s} · continuing without Fast",
                .{diagnostic.view()},
            ) catch "⚠ Provider route unavailable · continuing without Fast";
        }
        return "⚠ Provider route unavailable · continuing without Fast";
    }

    fn fixedFailureLabel(
        self: RouteRecoveryStatus,
        buf: []u8,
        cause: []const u8,
        action: []const u8,
    ) []const u8 {
        if (self.diagnostic) |diagnostic| {
            return std.mem.print(
                buf,
                "⚠ {s} · {s} · {s}",
                .{ cause, diagnostic.view(), action },
            ) catch "⚠ Model response failed";
        }
        return std.mem.print(buf, "⚠ {s} · {s}", .{ cause, action }) catch "⚠ Model response failed";
    }

    fn recoveryLabel(self: RouteRecoveryStatus, buf: []u8) []const u8 {
        const cause = switch (self.cause orelse .provider_unavailable) {
            .network_interrupted => "Network interrupted",
            .connectivity_lost => "Connection lost",
            .response_interrupted => "Response ended early",
            .provider_stream_timeout => "Gateway stream timed out",
            .provider_unavailable => "Provider unavailable",
            .rate_limited => "Rate limited",
            .system_resumed => "Mac woke from sleep",
            .authentication => "Authentication refreshed",
            .request_limit_reached => "Provider request limit reached",
            .compaction_prepared => "Resuming saved compaction",
        };
        const action_value = self.action orelse .retrying_request;
        const action = switch (action_value) {
            .retrying_request => "retrying request",
            .continuing_response => "restarting response",
            .regenerating_tool => "regenerating unstarted tool",
            .continuing_after_tool => "continuing after confirmed tool",
            .reconciling_tool => "checking uncertain tool state",
            .waiting_for_connectivity => "waiting for connection",
            .checking_liveness => "checking the connection",
            .paused => "recovery paused",
            .delivering_response => "delivering saved response",
        };
        // Connectivity waits and liveness probes are un-budgeted: no attempt
        // counter and no raw error names, just the honest current state.
        if (action_value == .waiting_for_connectivity or action_value == .checking_liveness) {
            if (self.delay_seconds > 0) {
                return std.mem.print(
                    buf,
                    "⚠ {s} · {s} · {d}s",
                    .{ cause, action, self.delay_seconds },
                ) catch "⚠ Recovering model response";
            }
            return std.mem.print(
                buf,
                "⚠ {s} · {s}",
                .{ cause, action },
            ) catch "⚠ Recovering model response";
        }
        if (self.delay_seconds > 0) {
            if (self.diagnostic) |diagnostic| {
                return std.mem.print(
                    buf,
                    "⚠ {s} · {s} · {s} in {d}s",
                    .{ cause, diagnostic.humanText(), action, self.delay_seconds },
                ) catch "⚠ Recovering model response";
            }
            return std.mem.print(
                buf,
                "⚠ {s} · {s} in {d}s",
                .{ cause, action, self.delay_seconds },
            ) catch "⚠ Recovering model response";
        }
        if (self.diagnostic) |diagnostic| {
            return std.mem.print(
                buf,
                "⚠ {s} · {s} · {s}",
                .{ cause, diagnostic.humanText(), action },
            ) catch "⚠ Recovering model response";
        }
        return std.mem.print(
            buf,
            "⚠ {s} · {s}",
            .{ cause, action },
        ) catch "⚠ Recovering model response";
    }

    // Display names for paused and terminal recovery states; single source so
    // the stall and generic branches cannot drift. In-progress resume copy
    // stays in recoveryLabel, where the wording reads differently mid-flight.
    fn pausedCauseDisplayName(cause: ModelRecoveryCause) []const u8 {
        return switch (cause) {
            .network_interrupted => "Network interrupted",
            .connectivity_lost => "Connection lost",
            .response_interrupted => "Response ended early",
            .provider_stream_timeout => "Gateway stream timed out",
            .provider_unavailable => "Provider unavailable",
            .rate_limited => "Rate limited",
            .system_resumed => "Mac woke from sleep",
            .authentication => "Authentication expired",
            .request_limit_reached => "Provider request limit reached",
            .compaction_prepared => "Saved compaction",
        };
    }

    fn pausedLabel(self: RouteRecoveryStatus, buf: []u8) []const u8 {
        if (self.required_action == .surface_stall) {
            const cause_text: []const u8 = if (self.cause) |cause|
                pausedCauseDisplayName(cause)
            else
                "Response failed";
            if (self.diagnostic) |diagnostic| {
                return std.mem.print(
                    buf,
                    "⚠ {s} · {s} · kept failing at the same point · stopped",
                    .{ cause_text, diagnostic.humanText() },
                ) catch "⚠ Response kept failing at the same point";
            }
            return std.mem.print(
                buf,
                "⚠ {s} · kept failing at the same point · stopped",
                .{cause_text},
            ) catch "⚠ Response kept failing at the same point";
        }
        const cause = self.cause orelse return self.pausedCauseLabel(buf, "Provider unavailable");
        if (cause == .rate_limited) {
            if (self.diagnostic) |diagnostic| {
                return std.mem.print(
                    buf,
                    "⚠ Rate limited · {s} · server requested a longer wait · recovery paused · attempt {d}",
                    .{ diagnostic.view(), self.failed_attempt },
                ) catch "⚠ Rate limited · recovery paused";
            }
            return std.mem.print(
                buf,
                "⚠ Rate limited · server requested a longer wait · recovery paused · attempt {d}",
                .{self.failed_attempt},
            ) catch "⚠ Rate limited · recovery paused";
        }
        if (cause == .system_resumed) {
            if (self.diagnostic) |diagnostic| {
                return std.mem.print(
                    buf,
                    "⚠ Mac woke from sleep · {s} · connection still unavailable · recovery paused · attempt {d}",
                    .{ diagnostic.view(), self.failed_attempt },
                ) catch "⚠ Connection unavailable · recovery paused";
            }
            return std.mem.print(
                buf,
                "⚠ Mac woke from sleep · connection still unavailable · recovery paused · attempt {d}",
                .{self.failed_attempt},
            ) catch "⚠ Connection unavailable · recovery paused";
        }
        if (cause == .provider_stream_timeout) {
            if (self.diagnostic) |diagnostic| {
                return std.mem.print(
                    buf,
                    "⚠ Gateway stream timed out · {s} · automatic retry paused · attempt {d}",
                    .{ diagnostic.view(), self.failed_attempt },
                ) catch "⚠ Gateway stream timed out · automatic retry paused";
            }
            return std.mem.print(
                buf,
                "⚠ Gateway stream timed out · automatic retry paused · attempt {d}",
                .{self.failed_attempt},
            ) catch "⚠ Gateway stream timed out · automatic retry paused";
        }
        if (cause == .request_limit_reached) {
            if (self.diagnostic) |diagnostic| {
                return std.mem.print(
                    buf,
                    "⚠ Response paused · {s} · {d}/{d} provider-request safety limit reached",
                    .{ diagnostic.view(), self.failed_attempt, self.attempt_limit },
                ) catch "⚠ Response paused · provider-request safety limit reached";
            }
            return std.mem.print(
                buf,
                "⚠ Response paused · {d}/{d} provider-request safety limit reached",
                .{ self.failed_attempt, self.attempt_limit },
            ) catch "⚠ Response paused · provider-request safety limit reached";
        }
        return self.pausedCauseLabel(buf, pausedCauseDisplayName(cause));
    }

    fn pausedCauseLabel(
        self: RouteRecoveryStatus,
        buf: []u8,
        name: []const u8,
    ) []const u8 {
        // A lifecycle/safety pause (.paused action) can resume; a terminal
        // stop (no action) is honest about ending.
        const state_text: []const u8 = if (self.action == .paused)
            "recovery paused"
        else
            "stopped";
        const plural: []const u8 = if (self.failed_attempt == 1) "" else "s";
        if (self.diagnostic) |diagnostic| {
            return std.mem.print(
                buf,
                "⚠ {s} · {s} · {s} after {d} attempt{s}",
                .{ name, diagnostic.humanText(), state_text, self.failed_attempt, plural },
            ) catch "⚠ Model response recovery ended";
        }
        return std.mem.print(
            buf,
            "⚠ {s} · {s} after {d} attempt{s}",
            .{ name, state_text, self.failed_attempt, plural },
        ) catch "⚠ Model response recovery ended";
    }
};

test "route recovery reports the attempt owned by its state" {
    try std.testing.expectEqual(@as(usize, 3), (RouteRecoveryStatus{
        .kind = .auto_retry,
        .failed_attempt = 3,
        .attempt_limit = 10,
    }).reportedAttempt());
    try std.testing.expectEqual(@as(usize, 4), (RouteRecoveryStatus{
        .kind = .auto_recovered,
        .failed_attempt = 3,
        .succeeded_attempt = 4,
        .attempt_limit = 10,
    }).reportedAttempt());
}

test "route recovery label includes a value-owned diagnostic" {
    var status = RouteRecoveryStatus{
        .kind = .auto_retry,
        .failed_attempt = 4,
        .attempt_limit = 10,
        .cause = .provider_unavailable,
        .action = .retrying_request,
        .delay_seconds = 4,
        .diagnostic = ModelFailureDiagnostic.init(
            "HTTP 503 · no_available_providers: No providers are currently available",
        ),
    };
    const copied = status;
    status.diagnostic = null;

    var label_buf: [RouteRecoveryStatus.label_max_bytes]u8 = undefined;
    try std.testing.expectEqualStrings(
        "⚠ Provider unavailable · HTTP 503 · no_available_providers: No providers are currently available · retrying request in 4s",
        copied.label(&label_buf),
    );
}

test "route recovery labels drop counters and raw error names for connectivity waits" {
    var status = RouteRecoveryStatus{
        .kind = .auto_retry,
        .failed_attempt = 6,
        .attempt_limit = 10,
        .cause = .connectivity_lost,
        .action = .waiting_for_connectivity,
        .delay_seconds = 32,
        .diagnostic = ModelFailureDiagnostic.init("ConnectionRefused"),
    };
    var label_buf: [RouteRecoveryStatus.label_max_bytes]u8 = undefined;
    try std.testing.expectEqualStrings(
        "⚠ Connection lost · waiting for connection · 32s",
        status.label(&label_buf),
    );
}

test "model failure diagnostic translates known transport names only" {
    try std.testing.expectEqualStrings(
        "connection dropped",
        ModelFailureDiagnostic.init("ReadFailed").humanText(),
    );
    try std.testing.expectEqualStrings(
        "HTTP 503 · no_available_providers: No providers are currently available",
        ModelFailureDiagnostic.init("HTTP 503 · no_available_providers: No providers are currently available").humanText(),
    );
}

test "stalled recovery surfaces as a terminal stop with plain wording" {
    var status = RouteRecoveryStatus{
        .kind = .terminal_provider_error,
        .failed_attempt = 4,
        .attempt_limit = 10,
        .cause = .response_interrupted,
        .required_action = .surface_stall,
        .diagnostic = ModelFailureDiagnostic.init("StreamInterrupted"),
    };
    var label_buf: [RouteRecoveryStatus.label_max_bytes]u8 = undefined;
    try std.testing.expectEqualStrings(
        "⚠ Response ended early · stream interrupted · kept failing at the same point · stopped",
        status.label(&label_buf),
    );
}

test "model failure diagnostic truncation is bounded and utf8 safe" {
    const long = "provider_error: " ++ text_utils.repeat("é", 200);
    const diagnostic = ModelFailureDiagnostic.init(long);

    try std.testing.expect(diagnostic.view().len <= ModelFailureDiagnostic.max_bytes);
    try std.testing.expect(std.unicode.utf8ValidateSlice(diagnostic.view()));
    try std.testing.expect(std.mem.endsWith(u8, diagnostic.view(), "..."));
}

pub const RouteRecoveryStatusTone = enum {
    warning,
    success,
    danger,
};

pub const ModelRecoveryCause = enum {
    network_interrupted,
    /// The network path is provably down; nothing was sent and the turn is
    /// waiting for connectivity instead of spending retry budget.
    connectivity_lost,
    response_interrupted,
    provider_stream_timeout,
    provider_unavailable,
    rate_limited,
    system_resumed,
    authentication,
    request_limit_reached,
    compaction_prepared,
};

pub const ModelRecoveryAction = enum {
    retrying_request,
    continuing_response,
    regenerating_tool,
    continuing_after_tool,
    reconciling_tool,
    waiting_for_connectivity,
    /// Silence detected; checking liveness before doing anything else.
    checking_liveness,
    paused,
    /// The final reply finished before its turn was saved as done; recovery
    /// delivers that saved reply without another model request.
    delivering_response,
};

pub const ModelRecoveryRequiredAction = enum {
    none,
    continue_later,
    inspect_uncertain_tool,
    change_request,
    /// The same failure repeated at the same progress point; surfaced as a
    /// broken response instead of an endless restart loop.
    surface_stall,
};

pub const ModelFailureDiagnostic = struct {
    pub const max_bytes: usize = 256;

    bytes: [max_bytes]u8 = @splat(0),
    len: u16 = 0,

    pub fn defaultTextForCause(cause: ModelRecoveryCause) []const u8 {
        return switch (cause) {
            .network_interrupted => "NetworkInterrupted",
            .connectivity_lost => "ConnectionUnavailable",
            .response_interrupted => "StreamInterrupted",
            .provider_stream_timeout => "gateway_stream_timeout",
            .provider_unavailable => "provider_error",
            .rate_limited => "HTTP 429",
            .system_resumed => "SystemResumed",
            .authentication => "AuthenticationExpired",
            .request_limit_reached => "ProviderRequestLimitReached",
            .compaction_prepared => "CompactionPrepared",
        };
    }

    pub fn forCause(cause: ModelRecoveryCause) ModelFailureDiagnostic {
        return init(defaultTextForCause(cause));
    }

    pub fn init(text: []const u8) ModelFailureDiagnostic {
        var diagnostic: ModelFailureDiagnostic = .{};
        if (text.len <= max_bytes) {
            @memcpy(diagnostic.bytes[0..text.len], text);
            diagnostic.len = @intCast(text.len);
            return diagnostic;
        }

        const marker = "...";
        const prefix = text_utils.utf8PrefixByBytes(text, max_bytes - marker.len);
        @memcpy(diagnostic.bytes[0..prefix.len], prefix);
        @memcpy(diagnostic.bytes[prefix.len .. prefix.len + marker.len], marker);
        diagnostic.len = @intCast(prefix.len + marker.len);
        return diagnostic;
    }

    pub fn view(self: *const ModelFailureDiagnostic) []const u8 {
        return self.bytes[0..self.len];
    }

    /// User-facing phrasing for machine error names. Provider-supplied text
    /// passes through unchanged; only known transport error identifiers are
    /// translated. Raw names stay available in trace logs.
    fn humanText(self: *const ModelFailureDiagnostic) []const u8 {
        const raw = self.view();
        const pairs = .{
            .{ "ReadFailed", "connection dropped" },
            .{ "WriteFailed", "connection dropped" },
            .{ "HttpConnectionClosing", "connection closed" },
            .{ "ConnectionResetByPeer", "connection reset" },
            .{ "ConnectionRefused", "connection refused" },
            .{ "ConnectionTimedOut", "connection timed out" },
            .{ "Timeout", "timed out" },
            .{ "StreamStalled", "stream stalled" },
            .{ "UnknownHostName", "cannot resolve host" },
            .{ "NameServerFailure", "DNS lookup failed" },
            .{ "NetworkUnreachable", "network unreachable" },
            .{ "NetworkDown", "network is down" },
            .{ "HostUnreachable", "host unreachable" },
            .{ "NetworkInterrupted", "network interrupted" },
            .{ "StreamInterrupted", "stream interrupted" },
        };
        inline for (pairs) |pair| {
            if (std.mem.eql(u8, raw, pair[0])) return pair[1];
        }
        return raw;
    }
};

pub const context_deferred_tool_result_output = "Scoped project instructions were added before execution. Review them and reissue this tool call if it is still appropriate.";

/// A context-deferred result may carry the scoped instructions that caused
/// the deferral after its fixed text, so it matches by prefix.
pub fn isContextDeferredToolResult(result: PersistedToolResult) bool {
    return result.status == .failure and
        std.mem.startsWith(u8, result.output, context_deferred_tool_result_output);
}

pub fn isDeferredToolResult(result: PersistedToolResult) bool {
    return result.status == .failure and
        (std.mem.eql(u8, result.output, deferred_tool_result_output) or
            std.mem.startsWith(u8, result.output, context_deferred_tool_result_output));
}

test "persisted deferred tool result classifier is exact" {
    var result = PersistedToolResult{
        .tool_call_id = @constCast("call_deferred"),
        .tool_name = @constCast("read_file"),
        .status = .failure,
        .output = @constCast(deferred_tool_result_output),
        .output_bytes = deferred_tool_result_output.len,
        .stored_output_bytes = deferred_tool_result_output.len,
    };

    try std.testing.expect(isDeferredToolResult(result));
    try std.testing.expect(!isContextDeferredToolResult(result));

    result.status = .success;
    try std.testing.expect(!isDeferredToolResult(result));
    try std.testing.expect(!isContextDeferredToolResult(result));

    result.status = .failure;
    result.output = @constCast("Not executed\n");
    try std.testing.expect(!isDeferredToolResult(result));

    result.output = @constCast("not executed");
    try std.testing.expect(!isDeferredToolResult(result));

    result.output = @constCast("tool failed");
    try std.testing.expect(!isDeferredToolResult(result));

    result.output = @constCast(context_deferred_tool_result_output);
    try std.testing.expect(isDeferredToolResult(result));
    try std.testing.expect(isContextDeferredToolResult(result));
}

pub const deferred_tool_result_output = "Not executed";

/// One persisted answer from an interactive question batch. The strings are
/// borrowed from the short-lived arena that decodes the completed tool result.
pub const QuestionAnswer = struct {
    question: []const u8,
    answer: []const u8,
};

/// Team identifiers reach the gateway as a query value, so reject anything that
/// would need percent-encoding rather than build a malformed URL. Accepts both
/// the `team_` id form and the slug form.
pub fn validGatewayTeam(team: []const u8) bool {
    if (team.len == 0 or team.len > 128) return false;
    for (team) |char| switch (char) {
        'a'...'z', 'A'...'Z', '0'...'9', '-', '_' => {},
        else => return false,
    };
    return true;
}

pub const ConversationLanguage = struct {
    pub const max_len: usize = 24;

    bytes: [max_len]u8 = @splat(0),
    len: u8 = 0,

    pub fn default() ConversationLanguage {
        return literal("und");
    }

    pub fn literal(comptime tag: []const u8) ConversationLanguage {
        if (tag.len == 0 or tag.len > max_len) @compileError("invalid conversation language literal");

        var value: ConversationLanguage = .{};
        value.len = @intCast(tag.len);
        @memcpy(value.bytes[0..tag.len], tag);
        return value;
    }

    pub fn fromSlice(tag: []const u8) !ConversationLanguage {
        const trimmed = std.mem.trim(u8, tag, " \t\r\n");
        if (trimmed.len == 0 or trimmed.len > max_len) return error.InvalidConversationLanguage;

        var value: ConversationLanguage = .{};
        value.len = @intCast(trimmed.len);
        @memcpy(value.bytes[0..trimmed.len], trimmed);
        return value;
    }

    pub fn view(self: *const ConversationLanguage) []const u8 {
        return self.bytes[0..self.len];
    }
};
