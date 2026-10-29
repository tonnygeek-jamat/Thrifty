//! Re-flow de la respuesta del asistente al ancho vigente.
const std = @import("std");
const assistant_presentation = @import("../agent/assistant_presentation.zig");
const assistant_wrap = @import("../render_engine/assistant_wrap.zig");
const block_spacing = @import("block_spacing.zig");

pub const anchor_len = 64;

/// Respuesta viva y su posición en el caché inline por contenido (no por un
/// offset absoluto: el caché puede compactar por delante).
pub const State = struct {
    raw: ?[]u8 = null,
    anchor: [anchor_len]u8 = undefined,
    anchor_used: usize = 0,
    span_len: usize = 0,
    cols: u16 = 0,
    detailed: bool = false,

    pub fn begin(
        self: *State,
        alloc: std.mem.Allocator,
        raw: []const u8,
        transcript_at: []const u8,
        cols: u16,
        detailed: bool,
    ) !void {
        self.clear(alloc);
        self.raw = try alloc.dupe(u8, raw);
        const n = @min(anchor_len, transcript_at.len);
        @memcpy(self.anchor[0..n], transcript_at[0..n]);
        self.anchor_used = n;
        self.span_len = 0;
        self.cols = cols;
        self.detailed = detailed;
    }

    pub fn clear(self: *State, alloc: std.mem.Allocator) void {
        if (self.raw) |text| alloc.free(text);
        self.raw = null;
        self.anchor_used = 0;
        self.span_len = 0;
        self.cols = 0;
    }

    pub fn active(self: *const State) bool {
        return self.raw != null;
    }

    /// Posición actual del inicio; null si el caché compactó y el ancla se
    /// perdió (entonces ya no se puede reflow sin romper el documento).
    pub fn start(self: *const State, doc: []const u8) ?usize {
        if (!self.active() or self.anchor_used == 0) return null;
        const needle = self.anchor[0..self.anchor_used];
        return std.mem.lastIndexOf(u8, doc, needle) orelse null;
    }
};

/// Pipeline puro markdown -> spacing -> estilo -> envoltorio. Extraído para
/// que el resize pueda re-renderizar desde el texto original, no desde las
/// filas ya cortadas al ancho anterior.
pub fn renderAnswerRows(
    alloc: std.mem.Allocator,
    content: []const u8,
    cols: u16,
    detailed: bool,
) ![]u8 {
    var md: assistant_presentation.MarkdownProcessor = .{ .terminal_width = cols };
    defer md.deinit(alloc);
    const spaced = try block_spacing.normalize(alloc, content);
    defer alloc.free(spaced);
    var styled: std.ArrayList(u8) = .empty;
    defer styled.deinit(alloc);
    try md.push(alloc, spaced, &styled);
    try md.flush(alloc, &styled);
    if (styled.items.len == 0) return alloc.dupe(u8, "");

    const wrapped = try assistant_wrap.wrapTranscriptAssistantTextInterruptible(
        alloc,
        styled.items,
        cols,
        null,
    );
    if (!detailed) return wrapped;
    defer alloc.free(wrapped);
    const marked = try markAnswerLead(alloc, wrapped);
    return marked orelse alloc.dupe(u8, wrapped);
}

fn markAnswerLead(alloc: std.mem.Allocator, wrapped: []const u8) !?[]u8 {
    var i: usize = 0;
    while (i < wrapped.len) {
        if (wrapped[i] == 0x1b) {
            i = @max(ansiSequenceEnd(wrapped, i), i + 1);
            continue;
        }
        if (wrapped[i] == '\n') {
            i += 1;
            continue;
        }
        break;
    }
    if (i + 2 > wrapped.len or !std.mem.eql(u8, wrapped[i .. i + 2], "  ")) return null;
    if (i + 2 < wrapped.len and wrapped[i + 2] == ' ') return null;
    return try std.fmt.allocPrint(alloc, "{s}  ⏺ {s}", .{ wrapped[0..i], wrapped[i + 2 ..] });
}

fn ansiSequenceEnd(text: []const u8, start: usize) usize {
    var i = start + 1;
    if (i >= text.len or text[i] != '[') return i;
    i += 1;
    while (i < text.len) : (i += 1) {
        if (text[i] >= 0x40 and text[i] <= 0x7e) return i + 1;
    }
    return text.len;
}
