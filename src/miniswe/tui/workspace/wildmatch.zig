//! Coincidencia de patrones estilo gitignore por segmentos de ruta.
const std = @import("std");

pub fn matches(pattern: []const u8, path: []const u8) bool {
    return matchSegments(pattern, path);
}

fn nextSegment(text: []const u8) struct { segment: []const u8, rest: []const u8, slash: bool } {
    if (std.mem.indexOfScalar(u8, text, '/')) |at| {
        return .{ .segment = text[0..at], .rest = text[at + 1 ..], .slash = true };
    }
    return .{ .segment = text, .rest = "", .slash = false };
}

fn matchSegments(pattern: []const u8, path: []const u8) bool {
    if (pattern.len == 0) return path.len == 0;
    const p = nextSegment(pattern);
    if (std.mem.eql(u8, p.segment, "**")) {
        if (!p.slash) return true;
        if (matchSegments(p.rest, path)) return true;
        var rest = path;
        while (true) {
            const part = nextSegment(rest);
            if (!part.slash) return false;
            rest = part.rest;
            if (matchSegments(p.rest, rest)) return true;
        }
    }
    const part = nextSegment(path);
    if (!matchOne(p.segment, part.segment)) return false;
    if (!p.slash and !part.slash) return true;
    if (p.slash and !part.slash) return false;
    if (!p.slash and part.slash) {
        // Un patrón sin barra describe cualquier descendiente con ese nombre.
        return matchSegments(pattern, part.rest);
    }
    return matchSegments(p.rest, part.rest);
}

fn matchOne(pattern: []const u8, text: []const u8) bool {
    var pi: usize = 0;
    var ti: usize = 0;
    var star: ?usize = null;
    var star_text: usize = 0;
    while (ti < text.len) {
        if (pi < pattern.len and (pattern[pi] == '?' or pattern[pi] == text[ti])) {
            pi += 1;
            ti += 1;
        } else if (pi < pattern.len and pattern[pi] == '*') {
            star = pi;
            star_text = ti;
            pi += 1;
        } else if (star) |at| {
            pi = at + 1;
            star_text += 1;
            ti = star_text;
        } else return false;
    }
    while (pi < pattern.len and pattern[pi] == '*') pi += 1;
    return pi == pattern.len;
}
