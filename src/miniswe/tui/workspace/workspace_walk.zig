//! Walk determinista y consciente de los .gitignore INTERNOS al workspace.
const std = @import("std");
const ignore = @import("ignore.zig");
const io_mod = @import("../shared/io.zig");

pub const Result = struct {
    paths: [][]u8,
    truncated: bool,
};

const Queue = struct {
    path: []const u8,
    rules: ignore.Set,
};

const Named = struct {
    name: []const u8,
    kind: std.Io.File.Kind,
};

pub const excluded_directories = [_][]const u8{
    ".git",       ".zig-cache", "zig-out", "node_modules", "target",
    "dist",       "build",      ".venv",   ".cache",       ".next",
    ".Trash",     ".npm",       ".cargo",  "Library",      ".zvec-grep",
    ".codegraph",
};

pub fn excludedDirectory(name: []const u8) bool {
    for (excluded_directories) |excluded| {
        if (std.mem.eql(u8, name, excluded)) return true;
    }
    return false;
}

pub fn walk(alloc: std.mem.Allocator, root: []const u8, max_files: usize) !Result {
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = io_mod.getIo();

    var queue: std.ArrayList(Queue) = .empty;
    defer queue.deinit(arena);
    try queue.append(arena, .{ .path = "", .rules = &.{} });
    var found: std.ArrayList([]const u8) = .empty;
    defer found.deinit(arena);
    var truncated = false;

    var head: usize = 0;
    while (head < queue.items.len) : (head += 1) {
        const current = queue.items[head];
        const open_path = if (current.path.len == 0)
            root
        else
            try std.fmt.allocPrint(arena, "{s}/{s}", .{ root, current.path });
        var dir = std.Io.Dir.cwd().openDir(io, open_path, .{ .iterate = true }) catch continue;
        defer dir.close(io);

        var rules: std.ArrayList(ignore.Rule) = .empty;
        try rules.appendSlice(arena, current.rules);
        if (dir.readFileAlloc(io, ".gitignore", arena, .limited(1 << 20))) |text| {
            ignore.appendFromText(arena, &rules, current.path, text) catch {};
        } else |_| {}

        var entries: std.ArrayList(Named) = .empty;
        var it = dir.iterate();
        while (it.next(io) catch null) |entry| {
            if (std.mem.eql(u8, entry.name, ".gitignore")) continue;
            try entries.append(arena, .{ .name = try arena.dupe(u8, entry.name), .kind = entry.kind });
        }
        std.mem.sort(Named, entries.items, {}, lessByName);

        for (entries.items) |entry| {
            const relative = try join(arena, current.path, entry.name);
            const is_dir = entry.kind == .directory;
            if (ignore.ignored(rules.items, relative, is_dir)) continue;
            if (is_dir) {
                if (excludedDirectory(entry.name)) continue;
                try queue.append(arena, .{
                    .path = relative,
                    .rules = try arena.dupe(ignore.Rule, rules.items),
                });
            } else if (entry.kind == .file) {
                if (found.items.len >= max_files) {
                    truncated = true;
                    break;
                }
                try found.append(arena, relative);
            }
        }
        if (truncated) break;
    }

    const paths = try alloc.alloc([]u8, found.items.len);
    var initialized: usize = 0;
    errdefer {
        for (paths[0..initialized]) |path| alloc.free(path);
        alloc.free(paths);
    }
    for (found.items, paths) |source, *destination| {
        destination.* = try alloc.dupe(u8, source);
        initialized += 1;
    }
    return .{ .paths = paths, .truncated = truncated };
}

fn lessByName(_: void, a: Named, b: Named) bool {
    return std.mem.lessThan(u8, a.name, b.name);
}

fn join(alloc: std.mem.Allocator, base: []const u8, name: []const u8) ![]const u8 {
    if (base.len == 0) return name;
    return std.fmt.allocPrint(alloc, "{s}/{s}", .{ base, name });
}

pub fn freeResult(alloc: std.mem.Allocator, result: Result) void {
    for (result.paths) |path| alloc.free(path);
    alloc.free(result.paths);
}
