//! Subconjunto de .gitignore suficiente para el picker `@`.
const std = @import("std");
const wildmatch = @import("wildmatch.zig");

pub const Rule = struct {
    base: []const u8,
    pattern: []const u8,
    negated: bool = false,
    directory_only: bool = false,
    anchored: bool = false,
};

pub const Set = []const Rule;

pub fn appendFromText(
    alloc: std.mem.Allocator,
    rules: *std.ArrayList(Rule),
    base: []const u8,
    text: []const u8,
) !void {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw_line| {
        var line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        if (std.mem.startsWith(u8, line, "\\#") or std.mem.startsWith(u8, line, "\\!")) {
            line = line[1..];
        }
        var negated = false;
        if (line[0] == '!') {
            negated = true;
            line = line[1..];
        }
        var directory_only = false;
        if (line.len > 0 and line[line.len - 1] == '/') {
            directory_only = true;
            line = std.mem.trim(u8, line, "/");
        }
        var anchored = false;
        if (line.len > 0 and line[0] == '/') {
            anchored = true;
            line = line[1..];
        }
        if (std.mem.indexOfScalar(u8, line, '/') != null) anchored = true;
        if (line.len == 0) continue;
        try rules.append(alloc, .{
            .base = try alloc.dupe(u8, base),
            .pattern = try alloc.dupe(u8, line),
            .negated = negated,
            .directory_only = directory_only,
            .anchored = anchored,
        });
    }
}

pub fn ignored(rules: Set, relative_path: []const u8, is_directory: bool) bool {
    var result = false;
    for (rules) |rule| {
        if (rule.directory_only and !is_directory) continue;
        var candidate = relative_path;
        if (rule.base.len > 0) {
            if (!std.mem.startsWith(u8, candidate, rule.base)) continue;
            candidate = candidate[rule.base.len..];
            if (candidate.len > 0 and candidate[0] == '/') candidate = candidate[1..];
        }
        if (!rule.anchored) {
            candidate = std.fs.path.basename(candidate);
        }
        if (wildmatch.matches(rule.pattern, candidate)) result = !rule.negated;
    }
    return result;
}
