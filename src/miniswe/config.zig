//! Clon de minisweagent/config/__init__.py: resolución de specs de config
//! (kv anidados, archivos YAML, configs builtin embebidos).
const std = @import("std");
const Value = std.json.Value;
const EnvMap = std.process.Environ.Map;
const yaml = @import("yaml.zig");
const fsutil = @import("fsutil.zig");

const Builtin = struct { name: []const u8, src: []const u8 };

const builtins = [_]Builtin{
    .{ .name = "default.yaml", .src = @embedFile("config/default.yaml") },
    .{ .name = "mini.yaml", .src = @embedFile("config/mini.yaml") },
    .{ .name = "mini_textbased.yaml", .src = @embedFile("config/mini_textbased.yaml") },
    .{ .name = "benchmarks/programbench.yaml", .src = @embedFile("config/benchmarks/programbench.yaml") },
    .{ .name = "benchmarks/swebench.yaml", .src = @embedFile("config/benchmarks/swebench.yaml") },
    .{ .name = "benchmarks/swebench_backticks.yaml", .src = @embedFile("config/benchmarks/swebench_backticks.yaml") },
    .{ .name = "benchmarks/swebench_modal.yaml", .src = @embedFile("config/benchmarks/swebench_modal.yaml") },
    .{ .name = "benchmarks/swebench_xml.yaml", .src = @embedFile("config/benchmarks/swebench_xml.yaml") },
};

pub fn builtinConfigNames() []const []const u8 {
    return &[_][]const u8{
        "default.yaml",
        "mini.yaml",
        "mini_textbased.yaml",
        "benchmarks/programbench.yaml",
        "benchmarks/swebench.yaml",
        "benchmarks/swebench_backticks.yaml",
        "benchmarks/swebench_modal.yaml",
        "benchmarks/swebench_xml.yaml",
    };
}

pub fn builtinConfigSource(name: []const u8) ?[]const u8 {
    for (builtins) |b| {
        if (std.mem.eql(u8, b.name, name)) return b.src;
    }
    return null;
}

// ---------- _key_value_spec_to_nested_dict ----------

pub fn keyValueSpecProblem(spec: []const u8) ?[]const u8 {
    const eq_at = std.mem.indexOfScalar(u8, spec, '=') orelse
        return "invalid config spec (missing '='): expected key=value";
    const key = spec[0..eq_at];
    if (key.len == 0) return "empty config key in spec";
    var it = std.mem.splitScalar(u8, key, '.');
    while (it.next()) |seg| {
        if (seg.len == 0) return "empty config key in spec";
    }
    return null;
}

pub fn keyValueSpecToNestedDict(alloc: std.mem.Allocator, spec: []const u8) !Value {
    if (keyValueSpecProblem(spec)) |msg| {
        _ = msg;
        return error.InvalidConfigSpec;
    }
    const eq_at = std.mem.indexOfScalar(u8, spec, '=').?;
    const key = spec[0..eq_at];
    const leaf = try yaml.parseValue(alloc, spec[eq_at + 1 ..]);
    var segments: std.ArrayList([]const u8) = .empty;
    defer segments.deinit(alloc);
    var it = std.mem.splitScalar(u8, key, '.');
    while (it.next()) |seg| try segments.append(alloc, seg);
    return buildNested(alloc, segments.items, 0, leaf);
}

fn buildNested(alloc: std.mem.Allocator, segments: []const []const u8, i: usize, leaf: Value) std.mem.Allocator.Error!Value {
    var m: std.json.ObjectMap = .empty;
    if (i + 1 == segments.len) {
        try m.put(alloc, segments[i], leaf);
    } else {
        try m.put(alloc, segments[i], try buildNested(alloc, segments, i + 1, leaf));
    }
    return .{ .object = m };
}

// ---------- get_config_path ----------

pub fn getConfigPath(alloc: std.mem.Allocator, spec: []const u8, env: ?*EnvMap) ![]const u8 {
    const base = if (std.mem.endsWith(u8, spec, ".yaml"))
        try alloc.dupe(u8, spec)
    else
        try std.fmt.allocPrint(alloc, "{s}.yaml", .{spec});

    // 1) tal cual (ruta absoluta o relativa al cwd)
    if (fsutil.fileExists(alloc, base)) return base;

    // 2) MSWEA_CONFIG_DIR
    if (env) |e| {
        if (e.get("MSWEA_CONFIG_DIR")) |dir| {
            const p = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ dir, base });
            if (fsutil.fileExists(alloc, p)) return p;
        }
    }

    // 3) builtin con el nombre directo
    if (builtinConfigSource(base)) |_| {
        return try std.fmt.allocPrint(alloc, "builtin:{s}", .{base});
    }

    // 4) builtin bajo benchmarks/
    const bp = try std.fmt.allocPrint(alloc, "benchmarks/{s}", .{base});
    if (builtinConfigSource(bp)) |_| {
        return try std.fmt.allocPrint(alloc, "builtin:{s}", .{bp});
    }

    return error.ConfigFileNotFound;
}

pub fn describeConfigSearch(alloc: std.mem.Allocator, spec: []const u8, env: ?*EnvMap) ![]const u8 {
    const base = if (std.mem.endsWith(u8, spec, ".yaml"))
        try alloc.dupe(u8, spec)
    else
        try std.fmt.allocPrint(alloc, "{s}.yaml", .{spec});
    const cwd = fsutil.getCwd(alloc) catch try alloc.dupe(u8, ".");
    var buf: std.ArrayList(u8) = .empty;
    try buf.appendSlice(alloc, "Could not find config file for ");
    try buf.appendSlice(alloc, spec);
    try buf.appendSlice(alloc, ". Searched in:");
    try buf.appendSlice(alloc, "\n  ");
    try buf.appendSlice(alloc, cwd);
    try buf.appendSlice(alloc, "/");
    try buf.appendSlice(alloc, base);
    if (env) |e| {
        if (e.get("MSWEA_CONFIG_DIR")) |dir| {
            try buf.appendSlice(alloc, "\n  ");
            try buf.appendSlice(alloc, dir);
            try buf.appendSlice(alloc, "/");
            try buf.appendSlice(alloc, base);
        }
    }
    try buf.appendSlice(alloc, "\n  builtin:");
    try buf.appendSlice(alloc, base);
    try buf.appendSlice(alloc, "\n  builtin:benchmarks/");
    try buf.appendSlice(alloc, base);
    return buf.items;
}

// ---------- get_config_from_spec ----------

pub fn getConfigFromSpec(alloc: std.mem.Allocator, spec: []const u8, env: ?*EnvMap) !Value {
    if (std.mem.indexOfScalar(u8, spec, '=') != null) {
        return keyValueSpecToNestedDict(alloc, spec);
    }
    if (std.mem.startsWith(u8, spec, "builtin:")) {
        const src = builtinConfigSource(spec["builtin:".len..]) orelse return error.ConfigFileNotFound;
        return yaml.parse(alloc, src);
    }
    const path = try getConfigPath(alloc, spec, env);
    if (std.mem.startsWith(u8, path, "builtin:")) {
        const src = builtinConfigSource(path["builtin:".len..]) orelse return error.ConfigFileNotFound;
        return yaml.parse(alloc, src);
    }
    const src = try fsutil.readFileAlloc(alloc, path);
    return yaml.parse(alloc, src);
}
