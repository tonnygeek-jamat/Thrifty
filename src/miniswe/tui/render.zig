//! Estilos de render del cascarón: SGR de fx_dark, welcome, título del
//! terminal, filas del hint. TALLADO desde fx: src/ui/render.zig (archivo
//! fx completo: 1510 líneas, tests in-file incluidos). PLAN_CARCASA C3.
//!
//! Únicas ediciones (documentadas):
//!   - fx:2: "@import(\"build_options\")" pasa a "@import(\"build_options.zig\")"
//!     (valores estáticos locales del cascarón; ver ese archivo).
//!   - los imports "../core/X" de fx (render.zig vive en ui/ raíz) se
//!     reescriben sin el prefijo (el espejo funde ui/ y core/ bajo tui/).
//!   - "../core/hosts/host.zig" resuelve contra el TALLADO de TerminalTitle.
//!   - "../core/upgrade/update_target.zig" resuelve contra el TALLADO de
//!     Channel.
//! El resto del archivo es VERBATIM de fx.
const std = @import("std");
const build_options = @import("build_options.zig");
const io_mod = @import("shared/io.zig");
const host = @import("hosts/host.zig");
const display_width = @import("shared/display_width.zig");
const text_utils = @import("shared/text_utils.zig");
const types = @import("shared/types.zig");
const cache_meter = @import("cache_meter.zig");
const image_attachments = @import("images/image_attachments.zig");
const assistant_presentation = @import("agent/assistant_presentation.zig");
const theme_detection = @import("terminal/theme_detection.zig");
const theme_protocol = @import("terminal/theme_protocol.zig");
const shared_theme = @import("shared/theme.zig");
const visual_layout = @import("input/visual_layout.zig");
const update_target = @import("upgrade/update_target.zig");

pub const TerminalRgb = user_message_card.Rgb;
pub const reset_style = "\x1b[0m";
pub const bold_style = "\x1b[1m";
pub const ask_activity_label = "⏺ Asking";

const user_message_card = @import("assistant/user_message_card.zig");
const legacy_theme = @import("theme.zig");

pub const welcome_message_reserved_rows: u16 = 11;

pub var is_light: bool = false;
pub var divider_style: []const u8 = shared_theme.fx_dark.divider_style;
pub var hint_style: []const u8 = shared_theme.fx_dark.hint_style;
pub var statusline_style: []const u8 = shared_theme.fx_dark.statusline_style;
pub var tag_style: []const u8 = shared_theme.fx_dark.tag_style;
pub var subtitle_style: []const u8 = shared_theme.fx_dark.subtitle_style;
pub var system_notice_label_style: []const u8 = shared_theme.fx_dark.system_notice_label_style;
pub var system_notice_text_style: []const u8 = shared_theme.fx_dark.system_notice_text_style;
pub var dim_style: []const u8 = shared_theme.fx_dark.dim_style;
pub var warning_style: []const u8 = shared_theme.fx_dark.warning_style;
pub var green_style: []const u8 = shared_theme.fx_dark.green_style;
pub var red_style: []const u8 = shared_theme.fx_dark.red_style;
pub var diff_added_style: []const u8 = shared_theme.fx_dark.diff_added_style;
pub var diff_removed_style: []const u8 = shared_theme.fx_dark.diff_removed_style;
pub var diff_added_marker_style: []const u8 = "";
pub var diff_removed_marker_style: []const u8 = "";
pub var approval_button_active_style: []const u8 = shared_theme.fx_dark.approval_button_active_style;
pub var approval_button_inactive_style: []const u8 = shared_theme.fx_dark.approval_button_inactive_style;
pub var selected_completion_style: []const u8 = shared_theme.fx_dark.selected_completion_style;
// Statusbar permissions "auto": a step brighter than the statusline gray.
pub var permission_auto_style: []const u8 = shared_theme.fx_dark.permission_auto_style;
pub var user_card_marker_style: []const u8 = shared_theme.fx_dark.user_card_marker_style;
pub var user_card_accent_style: []const u8 = shared_theme.fx_dark.user_card_accent_style;
pub var tool_stderr_style: []const u8 = shared_theme.fx_dark.tool_stderr_style;
pub var link_style: []const u8 = shared_theme.fx_dark.link_style;
pub var thrifty_theme_active: bool = false;
var active_terminal_background: ?TerminalRgb = null;

var truecolor_enabled: bool = true;
pub var color_profile: theme_protocol.ColorProfile = .truecolor;

pub fn setColorProfile(profile: theme_protocol.ColorProfile) void {
    color_profile = profile;
    truecolor_enabled = (profile == .truecolor);
}

pub fn colorEnabled() bool {
    return color_profile != .none;
}

pub fn setTruecolorSupport(enabled: bool) void {
    truecolor_enabled = enabled;
    if (color_profile != .none) {
        color_profile = if (enabled) .truecolor else .ansi256;
    }
}

fn plainThemeFrom(theme: shared_theme.Theme) shared_theme.Theme {
    var plain = theme;
    plain.divider_style = "";
    plain.hint_style = "";
    plain.statusline_style = "";
    plain.tag_style = "";
    plain.subtitle_style = "";
    plain.system_notice_label_style = "";
    plain.system_notice_text_style = "";
    plain.dim_style = "";
    plain.warning_style = "";
    plain.green_style = "";
    plain.red_style = "";
    plain.diff_added_style = "";
    plain.diff_removed_style = "";
    plain.diff_added_marker_truecolor = "";
    plain.diff_removed_marker_truecolor = "";
    plain.diff_added_marker_fallback = "";
    plain.diff_removed_marker_fallback = "";
    plain.approval_button_active_style = "";
    plain.approval_button_inactive_style = "";
    plain.selected_completion_style = "";
    plain.permission_auto_style = "";
    plain.user_card_marker_style = "";
    plain.user_card_accent_style = "";
    plain.inline_code_open = "";
    plain.link_style = "";
    plain.task_completed_open = "";
    plain.tool_stdout_style = "";
    plain.tool_stderr_style = "";
    plain.syntax = .{
        .enabled = false,
        .keyword_style = "",
        .string_style = "",
        .number_style = "",
        .comment_style = "",
        .function_style = "",
        .variable_style = "",
        .operator_style = "",
    };
    return plain;
}

// A configured light|dark pin (TX_THEME or the settings "theme" key) locks the
// variant. Custom themes keep the live monitor so terminal mode flips
// re-resolve the theme pair without a restart.
pub fn themeInputLocked() bool {
    return explicitThemeOverride() != null or shared_theme.variantPinned();
}

pub fn truecolorIsEnabled() bool {
    return truecolor_enabled;
}

pub fn initTheme(light: bool, terminal_bg: ?TerminalRgb) void {
    applyTheme(shared_theme.builtin(light), terminal_bg);
}

pub fn applyTheme(theme: shared_theme.Theme, terminal_bg: ?TerminalRgb) void {
    const resolved = if (color_profile == .none) plainThemeFrom(theme) else theme;
    shared_theme.activate(resolved);
    is_light = resolved.light;
    active_terminal_background = terminal_bg;
    assistant_presentation.applyTheme(resolved);
    divider_style = resolved.divider_style;
    hint_style = resolved.hint_style;
    statusline_style = resolved.statusline_style;
    tag_style = resolved.tag_style;
    subtitle_style = resolved.subtitle_style;
    system_notice_label_style = resolved.system_notice_label_style;
    system_notice_text_style = resolved.system_notice_text_style;
    dim_style = resolved.dim_style;
    warning_style = resolved.warning_style;
    green_style = resolved.green_style;
    red_style = resolved.red_style;
    diff_added_style = resolved.diff_added_style;
    diff_removed_style = resolved.diff_removed_style;
    approval_button_active_style = resolved.approval_button_active_style;
    approval_button_inactive_style = resolved.approval_button_inactive_style;
    selected_completion_style = resolved.selected_completion_style;
    permission_auto_style = resolved.permission_auto_style;
    user_card_marker_style = resolved.user_card_marker_style;
    user_card_accent_style = resolved.user_card_accent_style;
    tool_stderr_style = resolved.tool_stderr_style;
    link_style = resolved.link_style;
    thrifty_theme_active = std.mem.startsWith(u8, resolved.name, "thrifty-");

    // Terminal-following defaults keep diff markers monochrome. An explicit
    // light/dark pin or named theme enables its green/red marker colors.
    const theme_selected = shared_theme.variantPinned() or shared_theme.sourceName() != null or std.mem.startsWith(u8, resolved.name, "thrifty-");
    if (color_profile == .none or !theme_selected) {
        diff_added_marker_style = "";
        diff_removed_marker_style = "";
    } else if (truecolor_enabled) {
        diff_added_marker_style = resolved.diff_added_marker_truecolor;
        diff_removed_marker_style = resolved.diff_removed_marker_truecolor;
    } else {
        diff_added_marker_style = resolved.diff_added_marker_fallback;
        diff_removed_marker_style = resolved.diff_removed_marker_fallback;
    }

    user_message_card.applyTheme(resolved, terminal_bg);
    legacy_theme.applyPalette(resolved);
}

pub fn themeNeedsUpdate(light: bool, terminal_bg: ?TerminalRgb) bool {
    if (light != is_light) return true;
    const background = terminal_bg orelse return false;
    const current = active_terminal_background orelse return true;
    return current.r != background.r or current.g != background.g or current.b != background.b;
}

// Explicit theme overrides skip OSC 11, leaving `rgb` null for fallback shading.
pub const explicitThemeOverride = theme_detection.explicitThemeOverride;
pub const explicitThemeName = theme_detection.explicitThemeName;
pub const detectTheme = theme_detection.detectTheme;
pub const parseOsc11Response = theme_protocol.parseOsc11Response;
pub const truecolorSupportedForValues = theme_protocol.truecolorSupportedForValues;
pub const ColorProfile = theme_protocol.ColorProfile;
pub const colorProfileForValues = theme_protocol.colorProfileForValues;

pub const InputLineView = struct {
    line: []const u8,
    cursor_col: u16,
};

pub const MultilineInfo = struct {
    total_lines: u16,
    cursor_line: u16,
};

pub fn countMultilineInfo(input: []const u8, cursor: usize, width: u16) MultilineInfo {
    const summary = visual_layout.summarize(.{ .input = input, .cursor = cursor, .terminal_cols = width }, null);
    return .{
        .total_lines = @intCast(@min(summary.total_rows, std.math.maxInt(u16))),
        .cursor_line = @intCast(@min(summary.cursor.row_index, std.math.maxInt(u16))),
    };
}

pub fn buildInputLineForRow(input: []const u8, cursor: usize, line_index: usize, total_lines: usize, width: u16, out: []u8) InputLineView {
    if (width == 0 or out.len == 0) return .{ .line = "", .cursor_col = 1 };

    const source = visual_layout.Source{ .input = input, .cursor = cursor, .terminal_cols = width };
    const summary = visual_layout.summarize(source, null);
    const visible_rows = @max(total_lines, 1);
    const window = visual_layout.visibleWindow(summary.cursor.row_index, summary.total_rows, visible_rows);
    const actual_row = window.first_row + line_index;
    const line = copyVisualRowToBuffer(source, actual_row, out);
    return .{
        .line = line,
        .cursor_col = if (summary.cursor.row_index == actual_row) visual_layout.terminalColumn(summary.cursor, width) else 0,
    };
}

const build_channel = update_target.Channel.parse(build_options.update_channel) orelse .stable;
const welcome_build_label_bytes: usize = 96;
const dev_revision_bytes: usize = 7;

/// Dev builds ship on every merged PR, so the version alone cannot identify the
/// binary: the header carries the commit and a brighter `[dev]` tag.
fn writeBuildLabel(
    out: []u8,
    channel: update_target.Channel,
    version_text: []const u8,
    revision: []const u8,
) ![]const u8 {
    if (channel != .dev) return std.mem.print(out, "v{s}", .{version_text});
    if (revision.len < dev_revision_bytes or std.mem.eql(u8, revision, "unknown")) {
        return std.mem.print(out, "v{s} {s}[dev]{s}", .{ version_text, hint_style, dim_style });
    }
    return std.mem.print(out, "v{s}-{s} {s}[dev]{s}", .{
        version_text,
        revision[0..dev_revision_bytes],
        hint_style,
        dim_style,
    });
}

pub fn welcomeMessage(alloc: std.mem.Allocator) ![]u8 {
    var label_buf: [welcome_build_label_bytes]u8 = undefined;
    const build_label = try writeBuildLabel(
        &label_buf,
        build_channel,
        build_options.app_version,
        build_options.git_commit,
    );
    return alloc.print(
        "{s}𝒕x{s}{s} {s} · Run /help for commands" ++ reset_style ++ "\n\n",
        .{ subtitle_style, reset_style, dim_style, build_label },
    );
}

pub const StatuslineItems = struct {
    ultrafast_indicator_active: bool = false,
    workspace_label: []const u8 = "",
    git_branch: ?[]const u8 = null,
    context_used: u64 = 0,
    context_total: ?u32 = null,
    /// Whether the left statusline repeats the context numbers. The footer's
    /// usage badge always shows them in its own compact form, so a session
    /// that never enabled `statusline context` still sees the window.
    context_in_statusline: bool = false,
    /// Session token usage split the way a bill reads it: what the provider's
    /// cache served, what was paid as uncached input, and what was paid as
    /// output. The two input figures always sum to the prompt total.
    cached_tokens: u64 = 0,
    uncached_tokens: u64 = 0,
    /// Escrituras de cache (Claude, Responses): entrada que no fue hit ni
    /// fresca. Cero = el badge no cambia (sin banda `write`).
    cache_write_tokens: u64 = 0,
    output_tokens: u64 = 0,
    /// Compactaciones de contexto en la sesión. Cero = el badge no cambia
    /// una sola coma respecto al contrato anterior.
    compaction_count: u32 = 0,
    session_title: ?[]const u8 = null,
    indexing_label: ?[]const u8 = null,
};

/// Cell budget for the session title segment. The title is capped at 8 words
/// upstream, so this only bounds pathological single-word titles.
const max_session_title_cells: usize = 32;

fn compactModelLabel(model: []const u8, out: []u8) []const u8 {
    var start: usize = 0;
    for (model, 0..) |byte, i| {
        if (byte == '/') start = i + 1;
    }
    const bare = model[start..];

    const claude_prefix = "claude-";
    if (!std.mem.startsWith(u8, bare, claude_prefix)) return bare;
    const claude_name = bare[claude_prefix.len..];

    inline for (&.{
        .{ "opus-", "opus " },
        .{ "sonnet-", "sonnet " },
        .{ "haiku-", "haiku " },
    }) |mapping| {
        const prefix = mapping[0];
        const label = mapping[1];
        if (std.mem.startsWith(u8, claude_name, prefix)) {
            return std.mem.print(out, "{s}{s}", .{ label, claude_name[prefix.len..] }) catch bare;
        }
    }

    return claude_name;
}

fn permissionModeStatusLabel(mode: types.PermissionMode, out: []u8) []const u8 {
    return switch (mode) {
        .ask => "ask",
        .auto => std.mem.print(out, "{s}auto{s}", .{ permission_auto_style, statusline_style }) catch "auto",
        .yolo => std.mem.print(out, "{s}full access{s}", .{ permission_auto_style, statusline_style }) catch "full access",
    };
}

fn appendStatusSegment(out: []u8, end: *usize, segment: []const u8) void {
    if (segment.len == 0) return;
    const sep = " · ";
    const sep_len = if (end.* > 0) sep.len else 0;
    if (end.* + sep_len + segment.len > out.len) return;

    if (sep_len > 0) {
        @memcpy(out[end.* .. end.* + sep.len], sep);
        end.* += sep.len;
    }
    @memcpy(out[end.* .. end.* + segment.len], segment);
    end.* += segment.len;
}

const statusline_separator = " · ";

fn leadingPermissionModeFits(
    limit: usize,
    permission_label: []const u8,
    model_label: []const u8,
) bool {
    if (limit == 0) return false;
    return display_width.visibleWidthIgnoringAnsi(permission_label) +
        display_width.visibleWidth(statusline_separator) +
        display_width.visibleWidth(model_label) <= limit;
}

const ClippedSegment = struct {
    bytes: []const u8,
    marker_before: bool = false,
    marker_after: bool = false,
};

fn clippedWorkspaceSuffix(encoded: []const u8, max_width: usize) ClippedSegment {
    if (display_width.visibleWidth(encoded) <= max_width) return .{ .bytes = encoded };
    if (max_width <= 1) return .{ .bytes = "", .marker_before = max_width == 1 };
    return .{
        .bytes = text_utils.suffixTerminalSafeByWidth(encoded, max_width - 1),
        .marker_before = true,
    };
}

fn clippedBranchPrefix(encoded: []const u8, max_width: usize) ClippedSegment {
    if (display_width.visibleWidth(encoded) <= max_width) return .{ .bytes = encoded };
    if (max_width <= 1) return .{ .bytes = "", .marker_after = max_width == 1 };
    return .{
        .bytes = text_utils.prefixTerminalSafeByWidth(encoded, max_width - 1),
        .marker_after = true,
    };
}

fn appendIdentityBytes(out: []u8, end: *usize, bytes: []const u8) bool {
    if (end.* + bytes.len > out.len) return false;
    @memcpy(out[end.* .. end.* + bytes.len], bytes);
    end.* += bytes.len;
    return true;
}

fn appendClippedIdentityPart(
    out: []u8,
    end: *usize,
    clipped: ClippedSegment,
) bool {
    if (clipped.marker_before and !appendIdentityBytes(out, end, "…")) return false;
    if (!appendIdentityBytes(out, end, clipped.bytes)) return false;
    if (clipped.marker_after and !appendIdentityBytes(out, end, "…")) return false;
    return true;
}

fn composeWorkspaceIdentity(
    statusline: StatuslineItems,
    max_width: usize,
    out: []u8,
) ?[]const u8 {
    if (statusline.workspace_label.len == 0 or max_width == 0) return null;

    var width_budget = @min(max_width, out.len);
    while (width_budget > 0) : (width_budget -= 1) {
        var end: usize = 0;
        if (statusline.git_branch) |branch| {
            if (branch.len > 0) {
                // Below seven cells, showing fragments of both values is less
                // useful than retaining the working-directory tail alone.
                if (width_budget >= 7) {
                    const branch_width = display_width.visibleWidth(branch);
                    const max_branch_width = width_budget - 4;
                    const branch_budget = @min(
                        branch_width,
                        @min(max_branch_width, @max(@as(usize, 4), width_budget / 2)),
                    );
                    const path_budget = width_budget - 3 - branch_budget;
                    const path = clippedWorkspaceSuffix(statusline.workspace_label, path_budget);
                    const branch_label = clippedBranchPrefix(branch, branch_budget);
                    if (appendClippedIdentityPart(out, &end, path) and
                        appendIdentityBytes(out, &end, " (") and
                        appendClippedIdentityPart(out, &end, branch_label) and
                        appendIdentityBytes(out, &end, ")"))
                    {
                        return out[0..end];
                    }
                    continue;
                }
            }
        }

        const path = clippedWorkspaceSuffix(statusline.workspace_label, width_budget);
        if (appendClippedIdentityPart(out, &end, path)) return out[0..end];
    }
    return null;
}

fn appendWorkspaceIdentity(
    out: []u8,
    end: *usize,
    status_limit: usize,
    statusline: StatuslineItems,
) void {
    if (statusline.workspace_label.len == 0) return;
    const used_width = display_width.visibleWidthIgnoringAnsi(out[0..end.*]);
    const separator_width = if (end.* > 0)
        display_width.visibleWidth(statusline_separator)
    else
        0;
    if (used_width + separator_width >= status_limit) return;

    const separator_bytes = if (end.* > 0) statusline_separator.len else 0;
    if (end.* + separator_bytes >= out.len) return;
    const available_width = status_limit - used_width - separator_width;
    const available_bytes = out.len - end.* - separator_bytes;
    var identity_buf: [512]u8 = undefined;
    const identity = composeWorkspaceIdentity(
        statusline,
        available_width,
        identity_buf[0..@min(identity_buf.len, available_bytes)],
    ) orelse return;
    appendStatusSegment(out, end, identity);
}

fn appendSessionStatusSegments(
    out: []u8,
    end: *usize,
    status_limit: usize,
    model: []const u8,
    effort: types.ReasoningEffort,
    model_supports_effort: bool,
    fast_indicator_active: bool,
    statusline: StatuslineItems,
) void {
    var model_buf: [96]u8 = undefined;
    appendStatusSegment(out, end, compactModelLabel(model, &model_buf));
    if (model_supports_effort and !effort.isDefault()) {
        appendStatusSegment(out, end, effort.displayLabel());
    }
    if (statusline.ultrafast_indicator_active) {
        if (color_profile == .none) {
            appendStatusSegment(out, end, "⚡︎");
        } else {
            const marker_style = if (truecolor_enabled) "\x1b[38;2;255;204;0m" else "\x1b[38;5;220m";
            var marker_buf: [64]u8 = undefined;
            const marker = std.mem.print(&marker_buf, "{s}⚡︎{s}", .{ marker_style, statusline_style }) catch "⚡︎";
            appendStatusSegment(out, end, marker);
        }
    } else if (fast_indicator_active) {
        appendStatusSegment(out, end, "⚡︎");
    }
    if (statusline.session_title) |title| {
        appendStatusSegment(out, end, display_width.prefixByWidth(title, max_session_title_cells));
    }
    if (statusline.context_in_statusline and statusline.context_used > 0) {
        if (statusline.context_total) |total| {
            const used_k = statusline.context_used / 1000;
            const total_k: u64 = @as(u64, total) / 1000;
            const pct = if (total > 0) (statusline.context_used *| 100) / @as(u64, total) else 0;
            var ctx_buf: [48]u8 = undefined;
            appendStatusSegment(out, end, std.mem.print(&ctx_buf, "{d}k/{d}k {d}%", .{ used_k, total_k, pct }) catch "");
        } else {
            const used_k = statusline.context_used / 1000;
            var ctx_buf: [32]u8 = undefined;
            appendStatusSegment(out, end, std.mem.print(&ctx_buf, "{d}k", .{used_k}) catch "");
        }
    }
    appendWorkspaceIdentity(out, end, status_limit, statusline);
    if (statusline.indexing_label) |lbl| {
        if (lbl.len > 0) {
            const used_w = display_width.visibleWidthIgnoringAnsi(out[0..end.*]);
            const lbl_w = display_width.visibleWidth(lbl);
            if (used_w + 3 + lbl_w <= status_limit) {
                var ibuf: [96]u8 = undefined;
                const styled = std.mem.print(&ibuf, "{s}{s}{s}", .{ user_card_accent_style, lbl, statusline_style }) catch lbl;
                appendStatusSegment(out, end, styled);
            }
        }
    }
}

pub const subagent_status_width: u16 = 200;

/// Compact token counts for the footer: `999`, `4.3k`, `12k`, `1.2M`. One
/// decimal at the order of magnitude the number is in, dropped when it is a
/// zero.
pub fn compactTokenCount(value: u64, out: []u8) []const u8 {
    // 999 950 redondea a 1000.0k: ya es un millón (antes `1000k`).
    if (value >= 999_950) {
        const tenths = (value +| 50_000) / 100_000;
        if (tenths % 10 == 0) return std.mem.print(out, "{d}M", .{tenths / 10}) catch "?";
        return std.mem.print(out, "{d}.{d}M", .{ tenths / 10, tenths % 10 }) catch "?";
    }
    if (value >= 1_000) {
        const tenths = (value +| 50) / 100;
        if (tenths % 10 == 0) return std.mem.print(out, "{d}k", .{tenths / 10}) catch "?";
        return std.mem.print(out, "{d}.{d}k", .{ tenths / 10, tenths % 10 }) catch "?";
    }
    return std.mem.print(out, "{d}", .{value}) catch "?";
}

fn joinUsageBadgeParts(out: []u8, parts: []const []const u8) []const u8 {
    var end: usize = 0;
    for (parts) |part| {
        if (part.len == 0) continue;
        const separator: []const u8 = if (end > 0) " · " else "";
        if (end + separator.len + part.len > out.len) return "";
        @memcpy(out[end .. end + separator.len], separator);
        end += separator.len;
        @memcpy(out[end .. end + part.len], part);
        end += part.len;
    }
    return out[0..end];
}

/// The cached band's share of the input: the same formatter `/usage` and
/// the turn line use (DSH `formatCacheHitPercent`: half-up, a partial hit is
/// never `100%`). A band that exists but rounds to zero says `<1%`.
fn bandPercent(band: u64, total: u64, out: []u8) []const u8 {
    if (total == 0) return "";
    var digits: [24]u8 = undefined;
    const text = cache_meter.hitPercentText(&digits, band, total, .whole) orelse return "";
    if (band > 0 and std.mem.eql(u8, text, "0")) return "<1%";
    return std.mem.print(out, "{s}%", .{text}) catch "";
}

/// The footer's bottom-right usage badge: the session's metered tokens split
/// the way a bill reads them, each with its share of the total, then how full
/// the context window is.
///
/// `cached 12.4k 76% · uncached 3.1k 19% · out 800 4% · ctx 43k/200k 21%`
///
/// The three token bands come first because they are what the session costs;
/// the window follows because it is what changes next. Each shorter form
/// keeps a whole band rather than clipping one, and a form that would leave
/// the hint beside it less than a quarter of the row is not offered at all.
pub fn buildUsageBadge(statusline: StatuslineItems, width: u16, out: []u8) []const u8 {
    if (width == 0 or out.len == 0) return "";
    // Whatever the left statusline already prints stays out of the badge, so
    // a session that turned that preference on is not told twice.
    const has_used = statusline.context_used > 0 and !statusline.context_in_statusline;
    const total_tokens: ?u32 = statusline.context_total;
    const has_total = statusline.context_total != null and statusline.context_total.? > 0;

    var cached_buf: [24]u8 = undefined;
    var uncached_buf: [24]u8 = undefined;
    var output_buf: [24]u8 = undefined;
    var used_buf: [24]u8 = undefined;
    var total_buf: [24]u8 = undefined;
    var pct_buf: [16]u8 = undefined;
    var cached_pct_buf: [32]u8 = undefined;
    var write_buf: [24]u8 = undefined;
    const has_write = statusline.cache_write_tokens > 0;
    const write_text = if (has_write) compactTokenCount(statusline.cache_write_tokens, &write_buf) else "";
    const has_input = statusline.cached_tokens > 0 or statusline.uncached_tokens > 0 or has_write;
    const has_output = statusline.output_tokens > 0;
    const cached_text = if (has_input) compactTokenCount(statusline.cached_tokens, &cached_buf) else "";
    const uncached_text = if (has_input) compactTokenCount(statusline.uncached_tokens, &uncached_buf) else "";
    const output_text = if (has_output) compactTokenCount(statusline.output_tokens, &output_buf) else "";
    const used_text = if (has_used) compactTokenCount(statusline.context_used, &used_buf) else "";
    const total_text = if (has_total) compactTokenCount(@as(u64, total_tokens.?), &total_buf) else "";
    const pct_text = if (has_used and has_total) blk: {
        const pct = @min((statusline.context_used *| 100) / @as(u64, total_tokens.?), 100);
        // A big window reads `0%` for a long time; `<1%` says the same thing
        // without claiming the context is empty.
        if (pct == 0) break :blk "<1%";
        break :blk std.mem.print(&pct_buf, "{d}%", .{pct}) catch "";
    } else "";

    // Bands in the order a bill reads: what the cache served, what was paid
    // as fresh input, what was paid as output. A session that only knows its
    // output still says so rather than falling silent.
    // The write band only exists when the provider reported writes, so a
    // session without them reads exactly as before.
    var write_seg_buf: [40]u8 = undefined;
    const write_seg = if (has_write) std.mem.print(&write_seg_buf, " · write {s}", .{write_text}) catch "" else "";
    var tokens_plain_buf: [128]u8 = undefined;
    const tokens_plain = if (has_input)
        std.mem.print(&tokens_plain_buf, "cached {s} · uncached {s}{s} · out {s}", .{
            cached_text,
            uncached_text,
            write_seg,
            if (has_output) output_text else "0",
        }) catch ""
    else if (has_output)
        std.mem.print(&tokens_plain_buf, "out {s}", .{output_text}) catch ""
    else
        "";
    // Only the cached band carries a share: it answers how much of the input
    // the provider served from cache, which is the number a reader acts on.
    // A sole output count does not need a 100% label.
    const input_total = statusline.cached_tokens +| statusline.uncached_tokens +| statusline.cache_write_tokens;
    const cached_share = bandPercent(statusline.cached_tokens, input_total, &cached_pct_buf);
    var tokens_pct_buf: [160]u8 = undefined;
    const tokens_pct = if (has_input)
        std.mem.print(&tokens_pct_buf, "cached {s} {s} · uncached {s}{s} · out {s}", .{
            cached_text,
            cached_share,
            uncached_text,
            write_seg,
            if (has_output) output_text else "0",
        }) catch ""
    else
        tokens_plain;
    // Narrow rows keep the hit before the band detail: it is the number a
    // reader acts on (PLAN_PARIDAD_CACHE_DSH T9: under ~79 columns the hit
    // used to be the first thing dropped).
    var hit_short_buf: [64]u8 = undefined;
    const hit_short = if (has_input and cached_share.len > 0)
        std.mem.print(&hit_short_buf, "hit {s} · out {s}", .{
            cached_share,
            if (has_output) output_text else "0",
        }) catch tokens_pct
    else
        // Without a share there is no hit form: repeating the full form
        // keeps the candidate order exactly as before.
        tokens_pct;
    // Two bands for very narrow rows: the input total as fresh+cached, then
    // the output.
    var tokens_short_buf: [48]u8 = undefined;
    const tokens_short = if (has_input)
        std.mem.print(&tokens_short_buf, "in {s}+{s} · out {s}", .{
            uncached_text,
            cached_text,
            if (has_output) output_text else "0",
        }) catch ""
    else
        tokens_plain;
    var context_seg_buf: [64]u8 = undefined;
    const context_seg = if (!has_used)
        ""
    else if (has_total)
        std.mem.print(&context_seg_buf, "ctx {s}/{s} {s}", .{ used_text, total_text, pct_text }) catch ""
    else
        std.mem.print(&context_seg_buf, "ctx {s}", .{used_text}) catch "";
    var context_compact_buf: [96]u8 = undefined;
    const context_seg_final = if (statusline.compaction_count > 0)
        std.mem.print(&context_compact_buf, "{s} ·×{d}", .{ context_seg, statusline.compaction_count }) catch context_seg
    else
        context_seg;
    var context_short_buf: [32]u8 = undefined;
    const context_short = if (!has_used)
        ""
    else if (has_total)
        std.mem.print(&context_short_buf, "ctx {s}", .{pct_text}) catch ""
    else
        context_seg_final;

    const candidates = [_][]const []const u8{
        &[_][]const u8{ tokens_pct, context_seg_final },
        &[_][]const u8{ tokens_pct, context_short },
        &[_][]const u8{ hit_short, context_short },
        &[_][]const u8{ tokens_plain, context_seg_final },
        &[_][]const u8{ tokens_plain, context_short },
        &[_][]const u8{ tokens_short, context_short },
        &[_][]const u8{tokens_pct},
        &[_][]const u8{hit_short},
        &[_][]const u8{tokens_plain},
        &[_][]const u8{tokens_short},
        &[_][]const u8{context_seg_final},
        &[_][]const u8{context_short},
    };
    const width_limit: usize = width;
    const min_hint: usize = @min(@as(usize, 24), width_limit / 2);
    for (candidates) |parts| {
        const joined = joinUsageBadgeParts(out, parts);
        if (joined.len == 0) continue;
        if (display_width.visibleWidth(joined) + min_hint > width_limit) continue;
        return joined;
    }
    return "";
}

pub fn buildSessionStatusLine(
    model: []const u8,
    effort: types.ReasoningEffort,
    model_supports_effort: bool,
    statusline: StatuslineItems,
    width: u16,
    out: []u8,
) []const u8 {
    var end: usize = 0;
    const status_limit = @min(@as(usize, width), out.len);
    appendSessionStatusSegments(out, &end, status_limit, model, effort, model_supports_effort, false, statusline);
    if (width == 0) return "";
    return display_width.prefixByWidthIgnoringAnsi(out[0..end], width);
}

pub fn buildHintLine(
    awaiting_permission: bool,
    has_api_key: bool,
    model: []const u8,
    permission_mode: types.PermissionMode,
    fast_indicator_active: bool,
    effort: types.ReasoningEffort,
    model_supports_effort: bool,
    statusline: StatuslineItems,
    width: u16,
    out: []u8,
) []const u8 {
    var model_buf: [96]u8 = undefined;
    const model_label = compactModelLabel(model, &model_buf);
    var permission_buf: [64]u8 = undefined;
    const permission_label = permissionModeStatusLabel(permission_mode, &permission_buf);

    var end: usize = 0;
    if (!awaiting_permission and !has_api_key) {
        appendStatusSegment(out, &end, "run /login");
    }
    const status_limit = @min(@as(usize, width), out.len);
    if (leadingPermissionModeFits(status_limit, permission_label, model_label)) {
        appendStatusSegment(out, &end, permission_label);
    }
    appendSessionStatusSegments(out, &end, status_limit, model, effort, model_supports_effort, fast_indicator_active, statusline);

    const width_usize: usize = width;
    if (width_usize == 0) return "";
    return display_width.prefixByWidthIgnoringAnsi(out[0..end], width_usize);
}

pub fn buildInputLine(input: []const u8, cursor: usize, width: u16, out: []u8) InputLineView {
    const ml = countMultilineInfo(input, cursor, width);
    return buildInputLineForRow(input, cursor, ml.cursor_line, ml.total_lines, width, out);
}

pub fn inputColumnForIndex(input: []const u8, cursor: usize, target: usize, width: u16) u16 {
    const summary = visual_layout.summarize(.{ .input = input, .cursor = cursor, .terminal_cols = width }, target);
    return visual_layout.projectedAnchorColumn(summary, width);
}

fn copyVisualRowToBuffer(source: visual_layout.Source, target_row: usize, out: []u8) []const u8 {
    if (source.terminal_cols == 0 or out.len == 0) return "";

    var len: usize = 0;
    var row_started = false;
    var remaining_cells: usize = 0;
    var omitted_positive_unit = false;
    var it = visual_layout.iterator(source);
    while (it.next()) |event| switch (event) {
        .unit => |unit| {
            if (unit.row_index < target_row) continue;
            if (unit.row_index > target_row) break;
            startVisualRow(source.terminal_cols, target_row, out, &len, &row_started, &remaining_cells);
            if (remaining_cells == 0) continue;
            switch (unit.kind) {
                .text => {
                    if (unit.cell_width == 0) {
                        if (!omitted_positive_unit) appendBytesToBuffer(out, &len, source.input[unit.raw_start..unit.raw_end]);
                    } else if (unit.cell_width <= remaining_cells) {
                        appendBytesToBuffer(out, &len, source.input[unit.raw_start..unit.raw_end]);
                        remaining_cells -= unit.cell_width;
                        omitted_positive_unit = false;
                    } else {
                        omitted_positive_unit = true;
                    }
                },
                .paste_placeholder => {
                    const visible = display_width.prefixByWidth(
                        source.input[unit.raw_start..unit.raw_end],
                        remaining_cells,
                    );
                    appendBytesToBuffer(out, &len, visible);
                    const emitted_width = display_width.visibleWidth(visible);
                    remaining_cells -= emitted_width;
                    omitted_positive_unit = emitted_width < unit.cell_width;
                },
                .tab => {
                    if (unit.cell_width > 0 and unit.cell_width <= remaining_cells) {
                        appendSpacesToBuffer(out, &len, unit.cell_width);
                        remaining_cells -= unit.cell_width;
                        omitted_positive_unit = false;
                    } else if (unit.cell_width > 0) {
                        omitted_positive_unit = true;
                    }
                },
                .skill_token => |token_index| {
                    const token = source.skill_tokens[token_index];
                    if (unit.cell_width <= remaining_cells) {
                        appendBytesToBuffer(out, &len, token.name);
                        remaining_cells -= unit.cell_width;
                        omitted_positive_unit = false;
                    } else {
                        omitted_positive_unit = true;
                    }
                },
                .image_badge => {},
            }
        },
        .row_end => |row| {
            if (row.index < target_row) continue;
            if (row.index == target_row) startVisualRow(source.terminal_cols, target_row, out, &len, &row_started, &remaining_cells);
            break;
        },
    };
    return out[0..len];
}

fn startVisualRow(width: u16, row_index: usize, out: []u8, len: *usize, started: *bool, remaining_cells: *usize) void {
    if (started.*) return;
    started.* = true;
    const prefix = visual_layout.inputPrefix(row_index);
    const clipped = display_width.prefixByWidth(prefix.bytes, width);
    appendBytesToBuffer(out, len, clipped);
    const width_usize: usize = width;
    remaining_cells.* = if (width_usize > prefix.cell_width) width_usize - prefix.cell_width else 0;
}

fn appendBytesToBuffer(out: []u8, len: *usize, bytes: []const u8) void {
    if (bytes.len > out.len - len.*) return;
    @memcpy(out[len.* .. len.* + bytes.len], bytes);
    len.* += bytes.len;
}

fn appendSpacesToBuffer(out: []u8, len: *usize, count: usize) void {
    var i: usize = 0;
    while (i < count and len.* < out.len) : (i += 1) {
        out[len.*] = ' ';
        len.* += 1;
    }
}

test "input line wraps to the cursor row" {
    var buf: [64]u8 = undefined;
    const view = buildInputLine("abcdefghijklmnopqrstuvwxyz", 26, 16, &buf);
    try std.testing.expectEqualStrings("  opqrstuvwxyz", view.line);
    try std.testing.expectEqual(@as(u16, 15), view.cursor_col);
}

test "input line wraps without cutting emoji bytes" {
    var buf: [64]u8 = undefined;
    const view = buildInputLine("a😀b", "a😀b".len, 5, &buf);
    try std.testing.expectEqualStrings("  b", view.line);
    try std.testing.expectEqual(@as(u16, 4), view.cursor_col);
}

test "wrapped input row builder exposes all visual rows" {
    var buf: [64]u8 = undefined;
    const input = "abcdefgh";
    const ml = countMultilineInfo(input, input.len, 6);
    try std.testing.expectEqual(@as(u16, 2), ml.total_lines);
    try std.testing.expectEqual(@as(u16, 1), ml.cursor_line);

    const first = buildInputLineForRow(input, input.len, 0, ml.total_lines, 6, &buf);
    try std.testing.expectEqualStrings("❯ abcd", first.line);
    try std.testing.expectEqual(@as(u16, 0), first.cursor_col);

    const second = buildInputLineForRow(input, input.len, 1, ml.total_lines, 6, &buf);
    try std.testing.expectEqualStrings("  efgh", second.line);
    try std.testing.expectEqual(@as(u16, 6), second.cursor_col);
}

test "hard newline keeps cursor at end of previous row" {
    var buf: [64]u8 = undefined;
    const input = "abc\ndef";
    const view = buildInputLine(input, 3, 20, &buf);
    try std.testing.expectEqualStrings("❯ abc", view.line);
    try std.testing.expectEqual(@as(u16, 6), view.cursor_col);
}

test "inputColumnForIndex aligns active token under input" {
    const input = "/model openai/gpt-5 high";
    const col = inputColumnForIndex(input, input.len, "/model openai/gpt-5 ".len, 80);
    try std.testing.expectEqual(@as(u16, 23), col);
}

test "render geometry wrappers match visual layout projections" {
    const input = "abc\ndefgh";
    const source = visual_layout.Source{ .input = input, .cursor = input.len, .terminal_cols = 6 };
    const summary = visual_layout.summarize(source, "abc\n".len + 1);
    const ml = countMultilineInfo(input, input.len, 6);
    try std.testing.expectEqual(@as(u16, @intCast(summary.total_rows)), ml.total_lines);
    try std.testing.expectEqual(@as(u16, @intCast(summary.cursor.row_index)), ml.cursor_line);
    try std.testing.expectEqual(visual_layout.projectedAnchorColumn(summary, 6), inputColumnForIndex(input, input.len, "abc\n".len + 1, 6));

    try std.testing.expectEqual(@as(u16, 3), visual_layout.terminalColumn(.{ .raw_offset = 0, .row_index = 0, .content_column = 0 }, 80));
    try std.testing.expectEqual(@as(u16, 3), visual_layout.terminalColumn(.{ .raw_offset = 0, .row_index = 1, .content_column = 0 }, 80));
    try std.testing.expectEqual(@as(u16, 6), visual_layout.terminalColumn(.{ .raw_offset = 3, .row_index = 0, .content_column = 3 }, 80));
}

test "render row window stays cursor-containing for direct and restored input" {
    var buf: [128]u8 = undefined;
    inline for (.{ text_utils.repeat("x", 4096), text_utils.repeat("y", 5000) }) |input| {
        const summary = visual_layout.summarize(.{ .input = input, .cursor = input.len, .terminal_cols = 80 }, null);
        const window = visual_layout.visibleWindow(summary.cursor.row_index, summary.total_rows, 4);
        try std.testing.expect(window.first_row <= summary.cursor.row_index);
        try std.testing.expect(summary.cursor.row_index < window.first_row + window.row_count);

        const view = buildInputLineForRow(input, input.len, 3, 4, 80, &buf);
        try std.testing.expect(std.mem.startsWith(u8, view.line, "  "));
        try std.testing.expect(view.cursor_col > 0);
    }
}

test "render soft-wrap boundary and earlier anchors use cursor row columns" {
    var buf: [64]u8 = undefined;
    const input = "abcd";
    const view = buildInputLine(input, 3, 5, &buf);
    try std.testing.expectEqualStrings("  d", view.line);
    try std.testing.expectEqual(@as(u16, 3), view.cursor_col);

    const earlier_anchor_col = inputColumnForIndex("abcdef", 5, 1, 5);
    try std.testing.expectEqual(@as(u16, 3), earlier_anchor_col);
}

test "render tabs use visual layout absolute tab stops" {
    const input = "\tX";
    const summary = visual_layout.summarize(.{ .input = input, .cursor = 1, .terminal_cols = 10 }, 1);
    try std.testing.expectEqual(@as(u16, 9), visual_layout.projectedAnchorColumn(summary, 10));
    try std.testing.expectEqual(@as(u16, 9), inputColumnForIndex(input, 1, 1, 10));

    const wrapped = "aaaaaa\tXY";
    const wrapped_summary = visual_layout.summarize(.{ .input = wrapped, .cursor = wrapped.len, .terminal_cols = 10 }, wrapped.len - 1);
    try std.testing.expectEqual(visual_layout.projectedAnchorColumn(wrapped_summary, 10), inputColumnForIndex(wrapped, wrapped.len, wrapped.len - 1, 10));
}

test "render width zero emits no row bytes and first cursor column" {
    var buf: [8]u8 = undefined;
    const view = buildInputLine("abc", 3, 0, &buf);
    try std.testing.expectEqualStrings("", view.line);
    try std.testing.expectEqual(@as(u16, 1), view.cursor_col);
}

/// Writes the title to the same file the transcript renders to, so a host
/// that redirects its output keeps the escape sequence out of the real
/// stdout. `out` must outlive every call.
pub fn terminalTitleFor(out: *const std.Io.File) host.TerminalTitle {
    return .{
        .context = @constCast(out),
        .set_fn = setTerminalTitleLabel,
        .clear_fn = clearTerminalTitleProvider,
    };
}

fn titleOutput(raw: ?*anyopaque) std.Io.File {
    const out: *const std.Io.File = @ptrCast(@alignCast(raw.?));
    return out.*;
}

const terminal_title_osc_prefix = "\x1b]2;";
const terminal_title_max_content_bytes: usize = 128;
const terminal_title_max_label_bytes = terminal_title_max_content_bytes;
pub const terminal_title_max_osc_bytes: usize = terminal_title_osc_prefix.len + terminal_title_max_content_bytes + 1;

pub const TerminalProgressState = enum {
    idle,
    working,
    blocked,
};

pub const osc_progress_indeterminate = "\x1b]9;4;3\x07";
pub const osc_progress_paused = "\x1b]9;4;4\x07";
pub const osc_progress_clear = "\x1b]9;4;0\x07";

pub const osc_program_status_working = "\x1b]7501;state=working:app=thrifty\x1b\\";
pub const osc_program_status_blocked = "\x1b]7501;state=blocked:kind=permission:app=thrifty\x1b\\";
pub const osc_program_status_idle = "\x1b]7501;state=idle:app=thrifty\x1b\\";
pub const osc_program_status_clear = "\x1b]7501;state=clear\x1b\\";
pub const osc_title_clear = "\x1b]2;\x07";

pub const title_spinner_frames = [_][]const u8{ "◐", "◓", "◑", "◒" };

/// Returns the animated circle glyph used in the terminal title while active.
pub fn titleSpinnerGlyph(now_ms: i64) []const u8 {
    const step: usize = @intCast(@mod(@divFloor(@max(now_ms, 0), 160), title_spinner_frames.len));
    return title_spinner_frames[step];
}

fn appendSanitizedTitleBytes(
    raw: []const u8,
    buffer: *[terminal_title_max_label_bytes]u8,
    written: *usize,
    truncated: *bool,
) void {
    const marker = "...";
    var source_index: usize = 0;
    while (source_index < raw.len) {
        const sequence_len: usize = std.unicode.utf8ByteSequenceLength(raw[source_index]) catch {
            source_index += 1;
            continue;
        };
        if (raw.len - source_index < sequence_len) break;
        const sequence = raw[source_index .. source_index + sequence_len];
        const codepoint = display_width.decodeUtf8Sequence(sequence) catch {
            source_index += 1;
            continue;
        };
        source_index += sequence_len;
        if (codepoint < 0x20 or (codepoint >= 0x7f and codepoint <= 0x9f)) continue;
        if (written.* + sequence_len > buffer.len) {
            written.* = text_utils.utf8BackwardBoundary(buffer[0..written.*], buffer.len - marker.len);
            @memcpy(buffer[written.* .. written.* + marker.len], marker);
            written.* += marker.len;
            truncated.* = true;
            break;
        }
        @memcpy(buffer[written.* .. written.* + sequence_len], sequence);
        written.* += sequence_len;
    }
}

/// Formats an OSC 2 terminal title sequence with optional leading icon prefix.
pub fn formatTerminalTitleOsc(
    prefix: []const u8,
    raw: []const u8,
    out_buf: *[terminal_title_max_osc_bytes]u8,
) []const u8 {
    var label_buffer: [terminal_title_max_label_bytes]u8 = undefined;
    var written: usize = 0;
    var truncated = false;
    if (prefix.len > 0) {
        appendSanitizedTitleBytes(prefix, &label_buffer, &written, &truncated);
        if (!truncated and raw.len > 0) {
            appendSanitizedTitleBytes(" ", &label_buffer, &written, &truncated);
        }
    }
    if (!truncated and raw.len > 0) {
        appendSanitizedTitleBytes(raw, &label_buffer, &written, &truncated);
    }
    var sequence: std.Io.Writer = .fixed(out_buf);
    sequence.writeAll(terminal_title_osc_prefix) catch return "";
    sequence.writeAll(label_buffer[0..written]) catch return "";
    sequence.writeByte('\x07') catch return "";
    return sequence.buffered();
}

fn setTerminalTitleLabel(raw: ?*anyopaque, label: []const u8) void {
    const out = titleOutput(raw);
    var sequence_buffer: [terminal_title_max_osc_bytes]u8 = undefined;
    const sequence = formatTerminalTitleOsc("", label, &sequence_buffer);
    if (sequence.len == 0) return;
    out.writeStreamingAll(io_mod.getIo(), sequence) catch return;
}

fn clearTerminalTitleProvider(raw: ?*anyopaque) void {
    const out = titleOutput(raw);
    out.writeStreamingAll(io_mod.getIo(), osc_title_clear) catch return;
}

test "terminal title writes the label to the caller's output file" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var sink = try tmp.dir.createFile(std.testing.io, "terminal-title.log", .{});
    defer sink.close(io_mod.getIo());

    // A host that redirects its output keeps the escape sequence off the
    // real stdout, which the Zig test runner owns as its protocol channel.
    terminalTitleFor(&sink).set("tx v" ++ build_options.app_version ++ " | tx");

    var written_file = try tmp.dir.openFile(io_mod.getIo(), "terminal-title.log", .{});
    defer written_file.close(io_mod.getIo());
    const written = try io_mod.readFileToEnd(alloc, &written_file, 128);
    defer alloc.free(written);
    try std.testing.expectEqualStrings("\x1b]2;tx v" ++ build_options.app_version ++ " | tx\x07", written);
}

test "terminal title sanitizes and bounds untrusted labels" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var sink = try tmp.dir.createFile(std.testing.io, "terminal-title-hostile.log", .{});
    defer sink.close(io_mod.getIo());

    terminalTitleFor(&sink).set("safe\x07\x1b]2;owned\xc2\x9b" ++ text_utils.repeat("é", 80));

    var written_file = try tmp.dir.openFile(io_mod.getIo(), "terminal-title-hostile.log", .{});
    defer written_file.close(io_mod.getIo());
    const written = try io_mod.readFileToEnd(alloc, &written_file, 512);
    defer alloc.free(written);
    try std.testing.expect(written.len <= terminal_title_osc_prefix.len + terminal_title_max_content_bytes + 1);
    try std.testing.expect(std.mem.startsWith(u8, written, "\x1b]2;safe]2;owned"));
    try std.testing.expect(std.mem.endsWith(u8, written, "...\x07"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, written, "\x07"));
    try std.testing.expect(std.mem.find(u8, written[terminal_title_osc_prefix.len..], "\x1b") == null);
    try std.testing.expect(std.mem.find(u8, written, "\xc2\x9b") == null);
}

test "terminal title clear restores a predictable empty state" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var sink = try tmp.dir.createFile(std.testing.io, "terminal-title-clear.log", .{});
    defer sink.close(io_mod.getIo());

    terminalTitleFor(&sink).clear();

    var written_file = try tmp.dir.openFile(io_mod.getIo(), "terminal-title-clear.log", .{});
    defer written_file.close(io_mod.getIo());
    const written = try io_mod.readFileToEnd(alloc, &written_file, 32);
    defer alloc.free(written);
    try std.testing.expectEqualStrings("\x1b]2;\x07", written);
}

test "titleSpinnerGlyph cycles circle halves and formatTerminalTitleOsc prefixes safely" {
    try std.testing.expectEqualStrings("◐", titleSpinnerGlyph(0));
    try std.testing.expectEqualStrings("◓", titleSpinnerGlyph(160));
    try std.testing.expectEqualStrings("◑", titleSpinnerGlyph(320));
    try std.testing.expectEqualStrings("◒", titleSpinnerGlyph(480));
    try std.testing.expectEqualStrings("◐", titleSpinnerGlyph(640));

    var buf: [terminal_title_max_osc_bytes]u8 = undefined;
    const active = formatTerminalTitleOsc("◐", "Vinculación Smart Bebbia", &buf);
    try std.testing.expectEqualStrings("\x1b]2;◐ Vinculación Smart Bebbia\x07", active);

    const idle = formatTerminalTitleOsc("", "Vinculación Smart Bebbia", &buf);
    try std.testing.expectEqualStrings("\x1b]2;Vinculación Smart Bebbia\x07", idle);

    const hostile = formatTerminalTitleOsc("◑", "a\x07\x1b]2;b" ++ text_utils.repeat("é", 80), &buf);
    try std.testing.expect(hostile.len <= terminal_title_max_osc_bytes);
    try std.testing.expect(std.mem.startsWith(u8, hostile, "\x1b]2;◑ a]2;b"));
    try std.testing.expect(std.mem.endsWith(u8, hostile, "...\x07"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, hostile, "\x07"));
    try std.testing.expect(std.mem.find(u8, hostile[terminal_title_osc_prefix.len..], "\x1b") == null);
}

pub fn formatResumeHandoff(
    buffer: []u8,
    session_id: []const u8,
    terminal_cols: u16,
) ![]const u8 {
    const label = "Continue session with:";
    const command = "tx --resume ";
    const single_row_width = label.len + 1 + command.len + session_id.len;
    const separator = if (single_row_width <= terminal_cols) " " else "\n  ";
    return std.mem.print(
        buffer,
        "{s}{s}{s}{s}{s}{s}\n",
        .{ dim_style, label, separator, command, session_id, reset_style },
    );
}

test "diff markers are monochrome by default and colored for selected themes" {
    const saved_truecolor = truecolorIsEnabled();
    defer {
        shared_theme.setSource(null, false);
        setTruecolorSupport(saved_truecolor);
        initTheme(false, null);
    }

    shared_theme.setSource(null, false);
    setTruecolorSupport(true);
    initTheme(false, null);
    try std.testing.expectEqualStrings("", diff_added_marker_style);
    try std.testing.expectEqualStrings("", diff_removed_marker_style);
    initTheme(true, null);
    try std.testing.expectEqualStrings("", diff_added_marker_style);
    try std.testing.expectEqualStrings("", diff_removed_marker_style);

    // Explicit builtin pins are configured themes even though they use the
    // same palette as the terminal-following default.
    shared_theme.setSource(null, true);
    initTheme(false, null);
    try std.testing.expectEqualStrings(shared_theme.fx_dark.diff_added_marker_truecolor, diff_added_marker_style);
    try std.testing.expectEqualStrings(shared_theme.fx_dark.diff_removed_marker_truecolor, diff_removed_marker_style);
    setTruecolorSupport(false);
    initTheme(true, null);
    try std.testing.expectEqualStrings(shared_theme.fx_light.diff_added_marker_fallback, diff_added_marker_style);
    try std.testing.expectEqualStrings(shared_theme.fx_light.diff_removed_marker_fallback, diff_removed_marker_style);

    // A named theme remains explicitly selected when its file is missing and
    // startup falls back to the builtin variant.
    shared_theme.setSource("missing-light", false);
    initTheme(true, null);
    try std.testing.expectEqualStrings(shared_theme.fx_light.diff_added_marker_fallback, diff_added_marker_style);
    try std.testing.expectEqualStrings(shared_theme.fx_light.diff_removed_marker_fallback, diff_removed_marker_style);

    var custom = shared_theme.fx_dark;
    custom.diff_added_marker_fallback = "[custom-add]";
    custom.diff_removed_marker_fallback = "[custom-remove]";
    applyTheme(custom, null);
    try std.testing.expectEqualStrings("[custom-add]", diff_added_marker_style);
    try std.testing.expectEqualStrings("[custom-remove]", diff_removed_marker_style);
}

test "initTheme sets light mode styles" {
    initTheme(true, null);
    try std.testing.expect(is_light);
    try std.testing.expect(!std.mem.eql(u8, subtitle_style, "\x1b[1;38;5;255m"));

    initTheme(false, null);
    try std.testing.expect(!is_light);
    try std.testing.expectEqualStrings("\x1b[1;38;5;255m", subtitle_style);
}

test "resume handoff uses one row only when the full instruction fits" {
    initTheme(false, null);
    defer initTheme(false, null);

    const single_row = "Continue session with: tx --resume session-123";
    var exact_buffer: [128]u8 = undefined;
    const exact = try formatResumeHandoff(&exact_buffer, "session-123", single_row.len);
    try std.testing.expectEqualStrings(
        "\x1b[38;5;245mContinue session with: tx --resume session-123\x1b[0m\n",
        exact,
    );

    var narrow_buffer: [128]u8 = undefined;
    const narrow = try formatResumeHandoff(&narrow_buffer, "session-123", single_row.len - 1);
    try std.testing.expectEqualStrings(
        "\x1b[38;5;245mContinue session with:\n  tx --resume session-123\x1b[0m\n",
        narrow,
    );
}

test "resume handoff follows the active muted theme shade" {
    initTheme(true, null);
    defer initTheme(false, null);

    var buffer: [128]u8 = undefined;
    const message = try formatResumeHandoff(&buffer, "session-123", 80);
    try std.testing.expectEqualStrings(
        "\x1b[38;5;247mContinue session with: tx --resume session-123\x1b[0m\n",
        message,
    );
}

test "themeNeedsUpdate compares the active terminal background" {
    initTheme(false, .{ .r = 20, .g = 21, .b = 22 });
    defer initTheme(false, null);

    try std.testing.expect(!themeNeedsUpdate(false, null));
    try std.testing.expect(!themeNeedsUpdate(false, .{ .r = 20, .g = 21, .b = 22 }));
    try std.testing.expect(themeNeedsUpdate(false, .{ .r = 21, .g = 21, .b = 22 }));
    try std.testing.expect(themeNeedsUpdate(true, null));
}

test "initTheme selects the light inline code foreground" {
    const alloc = std.testing.allocator;
    assistant_presentation.setInlineCodeTheme(false);
    defer initTheme(false, null);

    initTheme(true, null);

    var processor = assistant_presentation.MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    try processor.push(alloc, "run `zig build` now\n", &out);
    try std.testing.expectEqualStrings("run \x1b[38;5;235mzig build\x1b[39m now\n", out.items);
}

test "welcomeMessage shows version and help hint" {
    const message = try welcomeMessage(std.testing.allocator);
    defer std.testing.allocator.free(message);

    try std.testing.expect(std.mem.find(u8, message, "𝒕x") != null);
    try std.testing.expect(std.mem.find(u8, message, build_options.app_version) != null);
    try std.testing.expect(std.mem.find(u8, message, "/help") != null);
}

test "welcomeMessage keeps only the app name bright" {
    initTheme(false, null);
    const message = try welcomeMessage(std.testing.allocator);
    defer std.testing.allocator.free(message);

    var label_buf: [welcome_build_label_bytes]u8 = undefined;
    const build_label = try writeBuildLabel(
        &label_buf,
        build_channel,
        build_options.app_version,
        build_options.git_commit,
    );
    const expected = try std.testing.allocator.print(
        "{s}𝒕x{s}{s} {s} · Run /help for commands" ++ reset_style ++ "\n\n",
        .{ subtitle_style, reset_style, dim_style, build_label },
    );
    defer std.testing.allocator.free(expected);

    try std.testing.expectEqualStrings(expected, message);
}

test "build label stays bare on the stable channel" {
    var buf: [welcome_build_label_bytes]u8 = undefined;
    const label = try writeBuildLabel(&buf, .stable, "0.0.4", "abcdef123456");
    try std.testing.expectEqualStrings("v0.0.4", label);
}

test "dev build label carries the commit and restores the dim run after the tag" {
    initTheme(false, null);

    var buf: [welcome_build_label_bytes]u8 = undefined;
    const label = try writeBuildLabel(&buf, .dev, "0.0.5", "abcdef123456");

    const expected = try std.testing.allocator.print(
        "v0.0.5-abcdef1 {s}[dev]{s}",
        .{ hint_style, dim_style },
    );
    defer std.testing.allocator.free(expected);

    try std.testing.expectEqualStrings(expected, label);
}

test "dev build label drops an unresolved revision" {
    initTheme(false, null);

    var buf: [welcome_build_label_bytes]u8 = undefined;
    const label = try writeBuildLabel(&buf, .dev, "0.0.5", "unknown");

    const expected = try std.testing.allocator.print(
        "v0.0.5 {s}[dev]{s}",
        .{ hint_style, dim_style },
    );
    defer std.testing.allocator.free(expected);

    try std.testing.expectEqualStrings(expected, label);
}

test "buildHintLine does not advertise queue or alternate steering shortcuts" {
    var buf: [128]u8 = undefined;
    const line = buildHintLine(false, true, "openai/gpt-5", .ask, false, .auto, false, .{}, 120, &buf);
    try std.testing.expect(std.mem.find(u8, line, "enter queue") == null);
    try std.testing.expect(std.mem.find(u8, line, "ctrl+enter steer") == null);
}

test "buildHintLine hides effort when it is auto" {
    var buf: [128]u8 = undefined;
    const line = buildHintLine(false, true, "anthropic/claude-opus-4.7", .ask, false, .auto, true, .{}, 80, &buf);
    try std.testing.expectEqualStrings("ask · opus 4.7", line);
}

test "buildHintLine hides effort for models without effort support" {
    var buf: [128]u8 = undefined;
    const line = buildHintLine(false, true, "openai/gpt-4o", .ask, false, .auto, false, .{}, 80, &buf);
    try std.testing.expectEqualStrings("ask · gpt-4o", line);
}

test "buildHintLine uses a monochrome lightning marker for fast mode" {
    initTheme(false, null);
    defer initTheme(false, null);

    var buf: [128]u8 = undefined;
    const line = buildHintLine(false, true, "anthropic/claude-opus-4.8", .ask, true, types.ReasoningEffort.literal("low"), true, .{}, 80, &buf);
    try std.testing.expectEqualStrings("ask · opus 4.8 · low · ⚡︎", line);
    try std.testing.expectEqual(@as(usize, 25), display_width.visibleWidthIgnoringAnsi(line));
}

test "buildHintLine uses one vivid yellow lightning marker for Ultrafast in both themes" {
    const terminal_engine = @import("terminal/engine.zig");
    defer initTheme(false, null);
    defer setTruecolorSupport(true);
    for ([_]bool{ false, true }) |light| {
        initTheme(light, null);
        for ([_]bool{ true, false }) |truecolor| {
            setTruecolorSupport(truecolor);
            var buf: [128]u8 = undefined;
            const line = buildHintLine(false, true, "openai/gpt-6-astra", .auto, true, types.ReasoningEffort.literal("xhigh"), true, .{ .ultrafast_indicator_active = true }, 80, &buf);
            var expected_buf: [128]u8 = undefined;
            const yellow = if (truecolor) "\x1b[38;2;255;204;0m" else "\x1b[38;5;220m";
            const expected = try std.mem.print(&expected_buf, "{s}auto{s} · gpt-6-astra · xhigh · {s}⚡︎{s}", .{ permission_auto_style, statusline_style, yellow, statusline_style });
            try std.testing.expectEqualStrings(expected, line);
            try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, line, "⚡︎"));
            try std.testing.expectEqual(@as(usize, 31), display_width.visibleWidthIgnoringAnsi(line));
            var grid = try terminal_engine.Grid.init(std.testing.allocator, 80, 1);
            defer grid.deinit();
            try grid.feed(line);
            const marker_color: terminal_engine.Color = if (truecolor) .{ .rgb = .{ .r = 255, .g = 204, .b = 0 } } else .{ .indexed = 220 };
            var markers: usize = 0;
            for (grid.cells) |cell| {
                if (cell.codepoint != 0x26a1) continue;
                markers += 1;
                try std.testing.expect(cell.style.fg.eql(marker_color));
                try std.testing.expect(!cell.style.flags.dim);
            }
            try std.testing.expectEqual(@as(usize, 1), markers);
            try std.testing.expect(grid.current_style.fg.eql(.{ .indexed = if (light) 241 else 245 }));
            for (0..32) |width| {
                const clipped = buildHintLine(false, true, "openai/gpt-6-astra", .auto, false, types.ReasoningEffort.literal("xhigh"), true, .{ .ultrafast_indicator_active = true }, @intCast(width), &buf);
                try std.testing.expect(display_width.visibleWidthIgnoringAnsi(clipped) <= width);
            }
        }
    }
}

test "buildHintLine shows effort when active" {
    var buf: [128]u8 = undefined;
    const line = buildHintLine(false, true, "openai/gpt-5", .ask, false, types.ReasoningEffort.literal("high"), true, .{}, 80, &buf);
    try std.testing.expectEqualStrings("ask · gpt-5 · high", line);
}

test "buildHintLine shows full context usage" {
    var buf: [128]u8 = undefined;
    const line = buildHintLine(false, true, "anthropic/claude-opus-4.8", .ask, false, .auto, true, .{
        .context_used = 43_000,
        .context_total = 1_000_000,
        .context_in_statusline = true,
    }, 80, &buf);
    try std.testing.expectEqualStrings("ask · opus 4.8 · 43k/1000k 4%", line);
}

test "buildHintLine shows context usage without a known total" {
    var buf: [128]u8 = undefined;
    const line = buildHintLine(false, true, "openai/gpt-5", .ask, false, .auto, false, .{
        .context_used = 163_000,
        .context_in_statusline = true,
    }, 80, &buf);
    try std.testing.expectEqualStrings("ask · gpt-5 · 163k", line);
}

test "buildHintLine shows the session title" {
    var buf: [256]u8 = undefined;
    const line = buildHintLine(false, true, "openai/gpt-5", .ask, false, .auto, false, .{
        .session_title = "add a session name display",
    }, 200, &buf);
    try std.testing.expectEqualStrings(
        "ask · gpt-5 · add a session name display",
        line,
    );
}

test "buildHintLine clips an overlong session title on a character boundary" {
    var buf: [256]u8 = undefined;
    const line = buildHintLine(false, true, "openai/gpt-5", .ask, false, .auto, false, .{
        .session_title = "ααααααααααααααααααααααααααααααααααααααααα",
    }, 200, &buf);
    try std.testing.expect(std.mem.startsWith(u8, line, "ask · gpt-5 · "));
    const title = line["ask · gpt-5 · ".len..];
    try std.testing.expect(std.unicode.utf8ValidateSlice(title));
    try std.testing.expectEqual(@as(usize, 32), display_width.visibleWidth(title));
}

test "buildHintLine omits the session segment when no title is cached" {
    var buf: [128]u8 = undefined;
    const line = buildHintLine(false, true, "openai/gpt-5", .ask, false, .auto, false, .{
        .session_title = null,
    }, 80, &buf);
    try std.testing.expectEqualStrings("ask · gpt-5", line);
}

test "buildHintLine shows the workspace and Git branch" {
    var buf: [256]u8 = undefined;
    const line = buildHintLine(false, true, "openai/gpt-5", .ask, false, .auto, false, .{
        .workspace_label = "/workspace/code/tx",
        .git_branch = "feature/statusline",
    }, 100, &buf);
    try std.testing.expectEqualStrings(
        "ask · gpt-5 · /workspace/code/tx (feature/statusline)",
        line,
    );
}

test "buildHintLine keeps workspace and branch readable at narrow widths" {
    var buf: [256]u8 = undefined;
    const line = buildHintLine(false, true, "openai/gpt-5", .ask, false, .auto, false, .{
        .workspace_label = "/a/very/long/path/to/tx-repo",
        .git_branch = "feature/statusline",
    }, 36, &buf);
    try std.testing.expectEqual(@as(usize, 36), display_width.visibleWidthIgnoringAnsi(line));
    try std.testing.expect(std.mem.startsWith(u8, line, "ask · gpt-5 · "));
    try std.testing.expect(std.mem.find(u8, line, "tx-repo") != null);
    try std.testing.expect(std.mem.find(u8, line, "feature/") != null);
    try std.testing.expect(std.mem.endsWith(u8, line, "…)"));
}

test "buildHintLine workspace identity does not displace existing status segments" {
    var buf: [256]u8 = undefined;
    const line = buildHintLine(false, true, "anthropic/claude-opus-4.8", .auto, true, types.ReasoningEffort.literal("xhigh"), true, .{
        .workspace_label = "/a/very/long/path/to/the/active/workspace",
        .git_branch = "feature/statusline",
        .context_used = 1_000,
        .context_total = 100_000,
        .context_in_statusline = true,
    }, 60, &buf);
    try std.testing.expect(std.mem.find(u8, line, "xhigh") != null);
    try std.testing.expect(std.mem.find(u8, line, "⚡︎") != null);
    try std.testing.expect(std.mem.find(u8, line, "1k/100k 1%") != null);
}

test "buildHintLine shows a non-Git workspace without branch punctuation" {
    var buf: [128]u8 = undefined;
    const line = buildHintLine(false, true, "openai/gpt-5", .ask, false, .auto, false, .{
        .workspace_label = "/tmp/plain-workspace",
    }, 80, &buf);
    try std.testing.expectEqualStrings(
        "ask · gpt-5 · /tmp/plain-workspace",
        line,
    );
}

test "buildHintLine labels detached HEAD" {
    var buf: [128]u8 = undefined;
    const line = buildHintLine(false, true, "openai/gpt-5", .ask, false, .auto, false, .{
        .workspace_label = "/tmp/tx",
        .git_branch = "detached:0123456789ab",
    }, 80, &buf);
    try std.testing.expectEqualStrings(
        "ask · gpt-5 · /tmp/tx (detached:0123456789ab)",
        line,
    );
}

test "buildHintLine keeps system labels and dot separators" {
    var buf: [256]u8 = undefined;
    const line = buildHintLine(false, false, "anthropic/claude-opus-4.8", .auto, true, types.ReasoningEffort.literal("low"), true, .{
        .context_used = 43_000,
        .context_total = 1_000_000,
        .context_in_statusline = true,
    }, 256, &buf);
    const expected = try std.testing.allocator.print(
        "run /login · {s}auto{s} · opus 4.8 · low · ⚡︎ · 43k/1000k 4%",
        .{ permission_auto_style, statusline_style },
    );
    defer std.testing.allocator.free(expected);
    try std.testing.expectEqualStrings(
        expected,
        line,
    );
}

test "buildHintLine skips an over-capacity segment without a dangling dot" {
    var buf: [16]u8 = undefined;
    const line = buildHintLine(false, true, "anthropic/claude-opus-4.7", .ask, true, .auto, true, .{}, 80, &buf);
    try std.testing.expectEqualStrings("ask · opus 4.7", line);
}

test "buildHintLine colors auto mode with theme accent" {
    initTheme(false, null);
    const dark_accent = permission_auto_style;
    const dark_status = statusline_style;
    var dark_buf: [128]u8 = undefined;
    const dark_line = buildHintLine(false, true, "openai/gpt-4o", .auto, false, .auto, false, .{}, 80, &dark_buf);
    const dark_expected = try std.testing.allocator.print("{s}auto{s} · gpt-4o", .{ dark_accent, dark_status });
    defer std.testing.allocator.free(dark_expected);
    try std.testing.expectEqualStrings(dark_expected, dark_line);

    initTheme(true, null);
    defer initTheme(false, null);
    try std.testing.expect(!std.mem.eql(u8, permission_auto_style, dark_accent));
    var light_buf: [128]u8 = undefined;
    const light_line = buildHintLine(false, true, "openai/gpt-4o", .auto, false, .auto, false, .{}, 80, &light_buf);
    const light_expected = try std.testing.allocator.print("{s}auto{s} · gpt-4o", .{ permission_auto_style, statusline_style });
    defer std.testing.allocator.free(light_expected);
    try std.testing.expectEqualStrings(light_expected, light_line);
}

test "buildHintLine renders full access with subdued permission styling" {
    initTheme(false, null);
    var buf: [128]u8 = undefined;
    const line = buildHintLine(false, true, "openai/gpt-4o", .yolo, false, .auto, false, .{}, 80, &buf);
    const expected = try std.testing.allocator.print(
        "{s}full access{s} · gpt-4o",
        .{ permission_auto_style, statusline_style },
    );
    defer std.testing.allocator.free(expected);

    try std.testing.expectEqualStrings(expected, line);
}

test "buildHintLine clips styled auto mode by visible width" {
    initTheme(false, null);
    defer initTheme(false, null);

    var buf: [128]u8 = undefined;
    const line = buildHintLine(false, true, "openai/gpt-4o", .auto, false, .auto, false, .{}, 13, &buf);
    const expected = try std.testing.allocator.print("{s}auto{s} · gpt-4o", .{ permission_auto_style, statusline_style });
    defer std.testing.allocator.free(expected);

    try std.testing.expectEqualStrings(expected, line);
    try std.testing.expectEqual(@as(usize, 13), display_width.visibleWidthIgnoringAnsi(line));
    try std.testing.expect(std.mem.endsWith(u8, line, "gpt-4o"));
}

test "buildSessionStatusLine reuses model effort and context formatting" {
    var buf: [128]u8 = undefined;
    const line = buildSessionStatusLine(
        "google/gemini-3.8-flash",
        types.ReasoningEffort.literal("high"),
        true,
        .{ .context_used = 12_000, .context_total = 100_000, .context_in_statusline = true },
        100,
        &buf,
    );
    try std.testing.expectEqualStrings("gemini-3.8-flash · high · 12k/100k 12%", line);
}

test "buildUsageBadge shows the token bands then the context window" {
    var buf: [160]u8 = undefined;
    const badge = buildUsageBadge(.{
        .cached_tokens = 12_400,
        .uncached_tokens = 3_100,
        .output_tokens = 800,
        .context_used = 43_000,
        .context_total = 200_000,
    }, 100, &buf);
    try std.testing.expectEqualStrings(
        "cached 12.4k 80% · uncached 3.1k · out 800 · ctx 43k/200k 21%",
        badge,
    );
}

test "buildUsageBadge drops the window size before it drops a band" {
    var buf: [160]u8 = undefined;
    const badge = buildUsageBadge(.{
        .cached_tokens = 12_400,
        .uncached_tokens = 3_100,
        .output_tokens = 800,
        .context_used = 43_000,
        .context_total = 200_000,
    }, 60, &buf);
    // PLAN_PARIDAD_CACHE_DSH T9 (contrato #42): en fila angosta se conserva
    // el hit antes que el detalle de bandas.
    try std.testing.expectEqualStrings("hit 80% · out 800 · ctx 21%", badge);
}

test "buildUsageBadge keeps the token bands when the window no longer fits" {
    var buf: [160]u8 = undefined;
    const badge = buildUsageBadge(.{
        .cached_tokens = 12_400,
        .uncached_tokens = 3_100,
        .output_tokens = 800,
        .context_used = 43_000,
        .context_total = 200_000,
    }, 50, &buf);
    try std.testing.expectEqualStrings("hit 80% · out 800", badge);
}

test "buildUsageBadge falls back to the window on a narrow row" {
    var buf: [160]u8 = undefined;
    try std.testing.expectEqualStrings("ctx 21%", buildUsageBadge(.{
        .cached_tokens = 12_400,
        .uncached_tokens = 3_100,
        .output_tokens = 800,
        .context_used = 43_000,
        .context_total = 200_000,
    }, 30, &buf));
    try std.testing.expectEqualStrings("", buildUsageBadge(.{
        .cached_tokens = 12_400,
        .uncached_tokens = 3_100,
        .output_tokens = 800,
        .context_used = 43_000,
        .context_total = 200_000,
    }, 8, &buf));
}

test "buildUsageBadge shows a context window without tokens or a total" {
    var buf: [160]u8 = undefined;
    const badge = buildUsageBadge(.{ .context_used = 163_000 }, 80, &buf);
    try std.testing.expectEqualStrings("ctx 163k", badge);
    try std.testing.expectEqualStrings("", buildUsageBadge(.{}, 80, &buf));
}

test "buildUsageBadge rounds a million" {
    var buf: [160]u8 = undefined;
    const badge = buildUsageBadge(.{ .output_tokens = 1_234_567 }, 80, &buf);
    try std.testing.expectEqualStrings("out 1.2M", badge);
}

test "buildUsageBadge says <1% instead of 0% in a large window" {
    var buf: [160]u8 = undefined;
    const badge = buildUsageBadge(.{
        .context_used = 7_700,
        .context_total = 1_048_576,
    }, 80, &buf);
    try std.testing.expectEqualStrings("ctx 7.7k/1M <1%", badge);
}

test "buildUsageBadge leaves the context to the statusline that shows it" {
    var buf: [160]u8 = undefined;
    const badge = buildUsageBadge(.{
        .cached_tokens = 12_400,
        .uncached_tokens = 3_100,
        .output_tokens = 800,
        .context_used = 43_000,
        .context_total = 200_000,
        .context_in_statusline = true,
    }, 80, &buf);
    try std.testing.expectEqualStrings("cached 12.4k 80% · uncached 3.1k · out 800", badge);
}
