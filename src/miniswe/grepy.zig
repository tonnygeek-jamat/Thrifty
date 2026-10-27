//! Grepy: el buscador unificado del arnes.
//!
//! Modulo PURO: convierte los argumentos validados en el comando de shell que
//! ejecuta el environment. Cada valor del modelo se cita con comillas simples
//! (y las comillas internas se escapan), asi que un patron hostil queda
//! inerte: no hay interpolacion cruda en ningun camino.
//!
//! Rutas: exact -> ripgrep; concept -> zg; graph -> codegraph. `auto` decide
//! por la forma del query: con metacaracteres de regex o forma de identificador
//! gana exact; una frase en lenguaje natural va a concept.
const std = @import("std");

pub const Mode = enum { exact, concept, graph, auto, unknown };
pub const GraphOp = enum { callers, callees, impact, explore, node, affected };

pub const Args = struct {
    query: []const u8,
    mode: Mode = .auto,
    graph_op: GraphOp = .explore,
    path: ?[]const u8 = null,
    include: ?[]const u8 = null,
    ignore_case: bool = false,
    word: bool = false,
    fixed: bool = false,
    context: ?u32 = null,
    file_type: ?[]const u8 = null,
    count: bool = false,
    files: bool = false,
    only_match: bool = false,
    limit: ?u32 = null,
};

pub fn parseMode(s: []const u8) ?Mode {
    if (std.mem.eql(u8, s, "exact")) return .exact;
    if (std.mem.eql(u8, s, "concept")) return .concept;
    if (std.mem.eql(u8, s, "graph")) return .graph;
    if (std.mem.eql(u8, s, "auto")) return .auto;
    return null;
}

pub fn parseGraphOp(s: []const u8) ?GraphOp {
    if (std.mem.eql(u8, s, "callers")) return .callers;
    if (std.mem.eql(u8, s, "callees")) return .callees;
    if (std.mem.eql(u8, s, "impact")) return .impact;
    if (std.mem.eql(u8, s, "explore")) return .explore;
    if (std.mem.eql(u8, s, "node")) return .node;
    if (std.mem.eql(u8, s, "affected")) return .affected;
    return null;
}

fn opName(op: GraphOp) []const u8 {
    return switch (op) {
        .callers => "callers",
        .callees => "callees",
        .impact => "impact",
        .explore => "explore",
        .node => "node",
        .affected => "affected",
    };
}

/// Cita un valor para /bin/sh: comillas simples, y cada comilla interna se
/// cierra, se escapa y se reabre ('\\'').
fn quoted(alloc: std.mem.Allocator, s: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.append(alloc, '\'');
    for (s) |ch| {
        if (ch == '\'') {
            try out.appendSlice(alloc, "'\\''");
        } else {
            try out.append(alloc, ch);
        }
    }
    try out.append(alloc, '\'');
    return out.items;
}

fn looksLikeExact(q: []const u8) bool {
    const meta = "\\^$.*+?()[]{}|";
    for (q) |ch| {
        if (std.mem.indexOfScalar(u8, meta, ch) != null) return true;
    }
    // Una sola palabra sin espacios es casi siempre un identificador.
    return std.mem.indexOfScalar(u8, q, ' ') == null;
}

pub fn resolveMode(args: Args) Mode {
    return switch (args.mode) {
        .auto => if (looksLikeExact(args.query)) .exact else .concept,
        else => args.mode,
    };
}

pub fn buildCommand(alloc: std.mem.Allocator, args: Args) ![]const u8 {
    if (args.query.len == 0) return error.InvalidArgs;
    if (args.mode == .unknown) return error.InvalidMode;
    var out: std.ArrayList(u8) = .empty;
    switch (resolveMode(args)) {
        .exact => {
            try out.appendSlice(alloc, "rg");
            const plain = !(args.count or args.files or args.only_match);
            if (plain) try out.appendSlice(alloc, " -n");
            if (args.count) try out.appendSlice(alloc, " -c");
            if (args.files) try out.appendSlice(alloc, " -l");
            if (args.only_match) try out.appendSlice(alloc, " -o");
            if (args.ignore_case) try out.appendSlice(alloc, " -i");
            if (args.word) try out.appendSlice(alloc, " -w");
            if (args.fixed) try out.appendSlice(alloc, " -F");
            if (args.context) |n| {
                const b = try std.fmt.allocPrint(alloc, " -C {d}", .{n});
                try out.appendSlice(alloc, b);
            }
            if (args.file_type) |t| {
                try out.appendSlice(alloc, " -t ");
                try out.appendSlice(alloc, try quoted(alloc, t));
            }
            if (args.include) |g| {
                try out.appendSlice(alloc, " --glob=");
                try out.appendSlice(alloc, try quoted(alloc, g));
            }
            if (args.limit) |n| {
                const b = try std.fmt.allocPrint(alloc, " --max-count={d}", .{n});
                try out.appendSlice(alloc, b);
            }
            try out.appendSlice(alloc, " -- ");
            try out.appendSlice(alloc, try quoted(alloc, args.query));
            if (args.path) |p| {
                try out.append(alloc, ' ');
                try out.appendSlice(alloc, try quoted(alloc, p));
            }
        },
        .concept => {
            try out.appendSlice(alloc, "zg query ");
            try out.appendSlice(alloc, try quoted(alloc, args.query));
            if (args.include) |g| {
                try out.appendSlice(alloc, " -g ");
                try out.appendSlice(alloc, try quoted(alloc, g));
            }
        },
        .graph => {
            try out.appendSlice(alloc, "codegraph ");
            try out.appendSlice(alloc, opName(args.graph_op));
            try out.append(alloc, ' ');
            try out.appendSlice(alloc, try quoted(alloc, args.query));
        },
        .auto, .unknown => return error.InvalidMode,
    }
    return out.items;
}
