//! Puerto tallado del cascarón TUI de fx (PLAN_CARCASA C1).
//! Origen TALLADO: fx/src/core/shared/theme.zig (1213 líneas).
//! Se conservan VERBATIM: Rgb (fx:18), SyntaxPalette (fx:20-34), Theme
//! (fx:36-73), fx_dark (fx:75-116), fx_light (fx:118-159), builtin
//! (fx:161-163) y current/activate (fx:165-176); y los tests in-file
//! "builtin selects the variant matching the light flag", "every theme slot
//! is populated", "builtin themes pin the historical tx palette bytes",
//! "activate switches the current theme seen by core producers" (fx:843-914)
//! y "builtin themes pin the new slot bytes" (fx:1202-1213).
//! Se talla (arnés de fx, no carcasa): carga de temas JSON y esquema VS Code
//! (parse/parseNative/parseVsCode/loadNamed/resolveNamed/siblingName,
//! fx:178-841), selección por TX_THEME/settings (ThemeChoice, classifyValue,
//! setSource, sourceName, variantPinned) y el color-math de temas
//! personalizados (parseHexColor, blendOver, rgbToAnsi256, writeColorParam,
//! sgrHasParam, closingFor) — vuelve en la fase que lo consuma si hace falta.

const std = @import("std");
const debug_trace = @import("debug_trace.zig");

pub const Rgb = struct { r: u8, g: u8, b: u8 };

pub const SyntaxPalette = struct {
    /// `syntax: false` in a native theme turns syntax highlighting off; the
    /// style slots keep their defaults but the highlighter passes text through.
    enabled: bool = true,
    keyword_style: []const u8,
    string_style: []const u8,
    number_style: []const u8,
    comment_style: []const u8,
    /// Command words (the grammar's variable.function).
    function_style: []const u8,
    /// `$VAR`, `${VAR}`, and `~` references.
    variable_style: []const u8,
    /// `&&`, `|`, redirects, glob stars.
    operator_style: []const u8,
};

pub const Theme = struct {
    name: []const u8,
    light: bool,

    divider_style: []const u8,
    hint_style: []const u8,
    statusline_style: []const u8,
    tag_style: []const u8,
    subtitle_style: []const u8,
    system_notice_label_style: []const u8,
    system_notice_text_style: []const u8,
    dim_style: []const u8,
    warning_style: []const u8,
    green_style: []const u8,
    red_style: []const u8,
    diff_added_style: []const u8,
    diff_removed_style: []const u8,
    // When selected, the line number and +/- sign carry the diff color:
    // green for additions (#30A46C), red for deletions (#E5484D).
    // Unconfigured builtins keep markers monochrome. Both truecolor and
    // 256-color variants ship in each theme for terminal capability selection.
    diff_added_marker_truecolor: []const u8,
    diff_removed_marker_truecolor: []const u8,
    diff_added_marker_fallback: []const u8,
    diff_removed_marker_fallback: []const u8,
    approval_button_active_style: []const u8,
    approval_button_inactive_style: []const u8,
    selected_completion_style: []const u8,
    permission_auto_style: []const u8,
    user_card_marker_style: []const u8,
    user_card_accent_style: []const u8,
    inline_code_open: []const u8,
    task_completed_open: []const u8,
    tool_stdout_style: []const u8,
    tool_stderr_style: []const u8,
    link_style: []const u8,
    syntax: SyntaxPalette,
};

pub const fx_dark: Theme = .{
    .name = "tx-dark",
    .light = false,

    .divider_style = "\x1b[38;5;240m",
    .hint_style = "\x1b[38;5;255m",
    .statusline_style = "\x1b[38;5;245m",
    .tag_style = "\x1b[1;38;5;255m",
    .subtitle_style = "\x1b[1;38;5;255m",
    .system_notice_label_style = "\x1b[1;38;5;252m",
    .system_notice_text_style = "\x1b[38;5;250m",
    .dim_style = "\x1b[38;5;245m",
    .warning_style = "\x1b[38;5;252m",
    .green_style = "\x1b[38;5;252m",
    .red_style = "\x1b[38;5;252m",
    .diff_added_style = "\x1b[38;5;252m",
    .diff_removed_style = "\x1b[38;5;252m",
    .diff_added_marker_truecolor = "\x1b[38;2;48;164;108m",
    .diff_removed_marker_truecolor = "\x1b[38;2;229;72;77m",
    .diff_added_marker_fallback = "\x1b[38;5;71m",
    .diff_removed_marker_fallback = "\x1b[38;5;167m",
    .approval_button_active_style = "\x1b[48;5;255m\x1b[38;5;235m\x1b[1m",
    .approval_button_inactive_style = "\x1b[48;5;239m\x1b[38;5;255m",
    .selected_completion_style = "\x1b[1;38;5;255m",
    .permission_auto_style = "\x1b[38;5;252m",
    .user_card_marker_style = "\x1b[38;5;255m",
    .user_card_accent_style = "\x1b[38;5;252m",
    .inline_code_open = "\x1b[38;5;255m",
    .task_completed_open = "\x1b[38;5;252m",
    .tool_stdout_style = "\x1b[38;5;245m",
    .tool_stderr_style = "\x1b[38;5;252m",
    .link_style = "\x1b[38;5;75m",
    .syntax = .{
        .keyword_style = "\x1b[38;5;252m",
        .string_style = "\x1b[38;5;250m",
        .number_style = "\x1b[38;5;250m",
        .comment_style = "\x1b[38;5;245m",
        .function_style = "\x1b[38;5;252m",
        .variable_style = "\x1b[38;5;252m",
        .operator_style = "\x1b[38;5;252m",
    },
};

pub const fx_light: Theme = .{
    .name = "tx-light",
    .light = true,

    .divider_style = "\x1b[38;5;250m",
    .hint_style = "\x1b[38;5;235m",
    .statusline_style = "\x1b[38;5;241m",
    .tag_style = "\x1b[1;38;5;235m",
    .subtitle_style = "\x1b[1;38;5;235m",
    .system_notice_label_style = "\x1b[1;38;5;238m",
    .system_notice_text_style = "\x1b[38;5;241m",
    .dim_style = "\x1b[38;5;247m",
    .warning_style = "\x1b[38;5;238m",
    .green_style = "\x1b[38;5;238m",
    .red_style = "\x1b[38;5;238m",
    .diff_added_style = "\x1b[38;5;238m",
    .diff_removed_style = "\x1b[38;5;238m",
    .diff_added_marker_truecolor = "\x1b[38;2;48;164;108m",
    .diff_removed_marker_truecolor = "\x1b[38;2;229;72;77m",
    .diff_added_marker_fallback = "\x1b[38;5;71m",
    .diff_removed_marker_fallback = "\x1b[38;5;167m",
    .approval_button_active_style = "\x1b[48;5;236m\x1b[38;5;255m\x1b[1m",
    .approval_button_inactive_style = "\x1b[48;5;251m\x1b[38;5;237m",
    .selected_completion_style = "\x1b[1;38;5;235m",
    .permission_auto_style = "\x1b[38;5;238m",
    .user_card_marker_style = "\x1b[38;5;235m",
    .user_card_accent_style = "\x1b[38;5;238m",
    .inline_code_open = "\x1b[38;5;235m",
    .link_style = "\x1b[38;5;25m",
    .task_completed_open = "\x1b[38;5;238m",
    .tool_stdout_style = "\x1b[38;5;245m",
    .tool_stderr_style = "\x1b[38;5;252m",
    .syntax = .{
        .keyword_style = "\x1b[38;5;238m",
        .string_style = "\x1b[38;5;241m",
        .number_style = "\x1b[38;5;241m",
        .comment_style = "\x1b[38;5;243m",
        .function_style = "\x1b[38;5;238m",
        .variable_style = "\x1b[38;5;238m",
        .operator_style = "\x1b[38;5;238m",
    },
};

pub fn builtin(light: bool) Theme {
    return if (light) fx_light else fx_dark;
}

/// The theme currently applied to the process. Core producers that cannot
/// import ui state read their colors through `current()`; `activate` is called
/// by the ui layer whenever a theme is applied.
var active_theme: Theme = fx_dark;

pub fn current() Theme {
    return active_theme;
}

pub fn activate(theme: Theme) void {
    active_theme = theme;
}

test "builtin selects the variant matching the light flag" {
    try std.testing.expectEqualStrings("tx-dark", builtin(false).name);
    try std.testing.expectEqualStrings("tx-light", builtin(true).name);
    try std.testing.expect(!builtin(false).light);
    try std.testing.expect(builtin(true).light);
}

test "every theme slot is populated" {
    const info = @typeInfo(Theme).@"struct";
    inline for (info.field_names, info.field_types) |field_name, field_type| {
        if (field_type == []const u8) {
            try std.testing.expect(@field(fx_dark, field_name).len > 0);
            try std.testing.expect(@field(fx_light, field_name).len > 0);
        } else if (field_type == SyntaxPalette) {
            const syntax_info = @typeInfo(SyntaxPalette).@"struct";
            inline for (syntax_info.field_names, syntax_info.field_types) |syntax_name, syntax_type| {
                if (syntax_type != []const u8) continue;
                try std.testing.expect(@field(fx_dark.syntax, syntax_name).len > 0);
                try std.testing.expect(@field(fx_light.syntax, syntax_name).len > 0);
            }
        }
    }
}

test "builtin themes pin the historical tx palette bytes" {
    // Dark defaults.
    try std.testing.expectEqualStrings("\x1b[38;5;240m", fx_dark.divider_style);
    try std.testing.expectEqualStrings("\x1b[38;5;255m", fx_dark.hint_style);
    try std.testing.expectEqualStrings("\x1b[38;5;245m", fx_dark.statusline_style);
    try std.testing.expectEqualStrings("\x1b[38;5;255m", fx_dark.user_card_marker_style);
    try std.testing.expectEqualStrings("\x1b[38;5;252m", fx_dark.user_card_accent_style);
    try std.testing.expectEqualStrings("\x1b[38;5;255m", fx_dark.inline_code_open);
    try std.testing.expectEqualStrings("\x1b[38;5;252m", fx_dark.task_completed_open);
    try std.testing.expectEqualStrings("\x1b[38;5;245m", fx_dark.tool_stdout_style);
    try std.testing.expectEqualStrings("\x1b[38;5;252m", fx_dark.tool_stderr_style);
    try std.testing.expectEqualStrings("\x1b[38;5;252m", fx_dark.syntax.keyword_style);
    try std.testing.expectEqualStrings("\x1b[38;5;245m", fx_dark.syntax.comment_style);

    // Light defaults.
    try std.testing.expectEqualStrings("\x1b[38;5;250m", fx_light.divider_style);
    try std.testing.expectEqualStrings("\x1b[38;5;235m", fx_light.hint_style);
    try std.testing.expectEqualStrings("\x1b[38;5;241m", fx_light.statusline_style);
    try std.testing.expectEqualStrings("\x1b[38;5;235m", fx_light.user_card_marker_style);
    try std.testing.expectEqualStrings("\x1b[38;5;238m", fx_light.user_card_accent_style);
    try std.testing.expectEqualStrings("\x1b[38;5;235m", fx_light.inline_code_open);
    try std.testing.expectEqualStrings("\x1b[38;5;238m", fx_light.task_completed_open);
    // Tool text stays the pre-theme gray in both variants (parity guard).
    try std.testing.expectEqualStrings("\x1b[38;5;245m", fx_light.tool_stdout_style);
    try std.testing.expectEqualStrings("\x1b[38;5;252m", fx_light.tool_stderr_style);
    try std.testing.expectEqualStrings("\x1b[38;5;238m", fx_light.syntax.keyword_style);
    try std.testing.expectEqualStrings("\x1b[38;5;243m", fx_light.syntax.comment_style);

    // Diff markers read the same on light and dark in both capability modes.
    try std.testing.expectEqualStrings("\x1b[38;2;48;164;108m", fx_dark.diff_added_marker_truecolor);
    try std.testing.expectEqualStrings("\x1b[38;2;229;72;77m", fx_dark.diff_removed_marker_truecolor);
    try std.testing.expectEqualStrings("\x1b[38;5;71m", fx_dark.diff_added_marker_fallback);
    try std.testing.expectEqualStrings("\x1b[38;5;167m", fx_dark.diff_removed_marker_fallback);
    try std.testing.expectEqualStrings(fx_dark.diff_added_marker_truecolor, fx_light.diff_added_marker_truecolor);
    try std.testing.expectEqualStrings(fx_dark.diff_removed_marker_truecolor, fx_light.diff_removed_marker_truecolor);
    try std.testing.expectEqualStrings(fx_dark.diff_added_marker_fallback, fx_light.diff_added_marker_fallback);
    try std.testing.expectEqualStrings(fx_dark.diff_removed_marker_fallback, fx_light.diff_removed_marker_fallback);
}

test "activate switches the current theme seen by core producers" {
    const previous = current();
    defer activate(previous);
    activate(fx_light);
    try std.testing.expectEqualStrings("tx-light", current().name);
    activate(fx_dark);
    try std.testing.expectEqualStrings("tx-dark", current().name);
}

test "builtin themes pin the new slot bytes" {
    try std.testing.expectEqualStrings("\x1b[38;5;75m", fx_dark.link_style);
    try std.testing.expectEqualStrings("\x1b[38;5;25m", fx_light.link_style);
    // The split slots default to the keyword color so default rendering is
    // byte-identical to before the split.
    for ([_][]const u8{ fx_dark.syntax.function_style, fx_dark.syntax.variable_style, fx_dark.syntax.operator_style }) |style| {
        try std.testing.expectEqualStrings(fx_dark.syntax.keyword_style, style);
    }
    for ([_][]const u8{ fx_light.syntax.function_style, fx_light.syntax.variable_style, fx_light.syntax.operator_style }) |style| {
        try std.testing.expectEqualStrings(fx_light.syntax.keyword_style, style);
    }
}

// C3 (PLAN_CARCASA): VERBATIM de fx/src/core/shared/theme.zig:328-405.
// Los consumidores del presentador (code_highlight, inline_render) cierran
// secuencias SGR con closingFor.

/// True when an SGR open sets the given parameter ("1" bold, "3" italic, "48"
/// background), parsed from the parameter list rather than substring matched.
/// Handles slots built from multiple concatenated SGR escapes.
pub fn sgrHasParam(open: []const u8, param: []const u8) bool {
    var rest = open;
    while (std.mem.find(u8, rest, "\x1b[")) |start| {
        const after = rest[start + 2 ..];
        const end = std.mem.findScalar(u8, after, 'm') orelse return false;
        var it = std.mem.splitScalar(u8, after[0..end], ';');
        var skip: usize = 0;
        while (it.next()) |part| {
            if (skip > 0) {
                skip -= 1;
                continue;
            }
            if (std.mem.eql(u8, part, "38") or std.mem.eql(u8, part, "48")) {
                if (std.mem.eql(u8, part, param)) return true;
                // Color introducer: 5;n consumes one parameter, 2;r;g;b three.
                // Skipping keeps RGB triples from reading as bold/italic.
                const mode = it.next() orelse break;
                if (std.mem.eql(u8, mode, "2")) {
                    skip = 3;
                } else if (std.mem.eql(u8, mode, "5")) {
                    skip = 1;
                }
                continue;
            }
            if (std.mem.eql(u8, part, param)) return true;
        }
        rest = after[end + 1 ..];
    }
    return false;
}

/// The closing sequence that fully neutralizes an SGR open: always resets the
/// foreground, and resets background, bold, and italic only when the open set
/// them. Builtin fg-only slots keep their historical one-escape close.
pub fn closingFor(open: []const u8) []const u8 {
    const has_bg = sgrHasParam(open, "48");
    const has_bold = sgrHasParam(open, "1");
    const has_italic = sgrHasParam(open, "3");
    if (has_bg) {
        if (has_bold and has_italic) return "\x1b[39m\x1b[49m\x1b[22m\x1b[23m";
        if (has_bold) return "\x1b[39m\x1b[49m\x1b[22m";
        if (has_italic) return "\x1b[39m\x1b[49m\x1b[23m";
        return "\x1b[39m\x1b[49m";
    }
    if (has_bold and has_italic) return "\x1b[39m\x1b[22m\x1b[23m";
    if (has_bold) return "\x1b[39m\x1b[22m";
    if (has_italic) return "\x1b[39m\x1b[23m";
    return "\x1b[39m";
}

// --- Hex colors and terminal capability resolution ---

var source_name_buf: [64]u8 = undefined;
var source_name_len: usize = 0;

// --- Hex colors and terminal capability resolution ---

var source_name_set: bool = false;
var variant_pinned: bool = false;

pub fn setSource(name: ?[]const u8, pinned: bool) void {
    source_name_set = false;
    source_name_len = 0;
    if (name) |value| {
        if (value.len <= source_name_buf.len) {
            @memcpy(source_name_buf[0..value.len], value);
            source_name_len = value.len;
            source_name_set = true;
        } else {
            debug_trace.logf("theme", "theme_source_name_too_long len={d}", .{value.len});
        }
    }
    variant_pinned = pinned;
}

pub fn sourceName() ?[]const u8 {
    if (!source_name_set) return null;
    return source_name_buf[0..source_name_len];
}

pub fn variantPinned() bool {
    return variant_pinned;
}
