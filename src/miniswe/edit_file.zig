//! Herramienta nativa `edit_file`: edición exacta de texto y creación de
//! archivos sin pasar por subshell ni sufrir escapes de `sed -i` / heredocs.
//!
//! Entrega `before` y `after` exactos en memoria para que la TUI pinte el diff,
//! `/revert` (`undo_journal`) lo deshaga de forma atómica, `<edit_radius>`
//! calcule el impacto de firmas y `<edit_check>` valide sintaxis al instante.
const std = @import("std");
const utf8safe = @import("utf8safe.zig");

const Allocator = std.mem.Allocator;

pub const max_edit_bytes: usize = 4 << 20;

pub const Args = struct {
    path: []const u8,
    old_string: []const u8,
    new_string: []const u8,
    replace_all: bool = false,
};

pub const ApplyResult = struct {
    ok: bool,
    returncode: i64,
    output: []u8,
    display_path: []u8,
    before: ?[]u8 = null,
    after: ?[]u8 = null,

    pub fn deinit(self: *ApplyResult, alloc: Allocator) void {
        alloc.free(self.output);
        alloc.free(self.display_path);
        if (self.before) |b| alloc.free(b);
        if (self.after) |a| alloc.free(a);
        self.* = undefined;
    }
};

fn resolvePaths(alloc: Allocator, cwd_raw: []const u8, target: []const u8) !struct { abs: []u8, display: []u8 } {
    var threaded: std.Io.Threaded = .init_single_threaded;
    const io = threaded.io();
    const base_cwd = if (cwd_raw.len > 0)
        try alloc.dupe(u8, cwd_raw)
    else
        try std.process.currentPathAlloc(io, alloc);
    defer alloc.free(base_cwd);

    const abs = if (std.fs.path.isAbsolute(target))
        try std.fs.path.resolve(alloc, &.{target})
    else
        try std.fs.path.resolve(alloc, &.{ base_cwd, target });
    errdefer alloc.free(abs);

    const clean_cwd = std.mem.trimEnd(u8, base_cwd, "/");
    const display = if (clean_cwd.len > 0 and std.mem.startsWith(u8, abs, clean_cwd) and abs.len > clean_cwd.len + 1 and abs[clean_cwd.len] == '/')
        try alloc.dupe(u8, abs[clean_cwd.len + 1 ..])
    else
        try alloc.dupe(u8, target);
    return .{ .abs = abs, .display = display };
}

fn countNewlines(s: []const u8) usize {
    if (s.len == 0) return 0;
    const n = std.mem.count(u8, s, "\n");
    return if (s[s.len - 1] == '\n') n else n + 1;
}

fn failResult(alloc: Allocator, display: []u8, comptime fmt: []const u8, fmt_args: anytype) !ApplyResult {
    errdefer alloc.free(display);
    const msg = try std.fmt.allocPrint(alloc, fmt, fmt_args);
    return .{
        .ok = false,
        .returncode = 1,
        .output = msg,
        .display_path = display,
    };
}

pub fn apply(alloc: Allocator, cwd: []const u8, args: Args) !ApplyResult {
    const trimmed_path = std.mem.trim(u8, args.path, " \t\r\n");
    if (trimmed_path.len == 0 or std.mem.indexOfScalar(u8, trimmed_path, 0) != null) {
        return .{
            .ok = false,
            .returncode = 1,
            .output = try alloc.dupe(u8, "edit_file error: 'path' must be a non-empty file path."),
            .display_path = try alloc.dupe(u8, ""),
        };
    }

    const resolved = try resolvePaths(alloc, cwd, trimmed_path);
    defer alloc.free(resolved.abs);
    const display = resolved.display;

    var threaded: std.Io.Threaded = .init_single_threaded;
    const io = threaded.io();

    // Modo creación (`old_string == ""`): crea archivo nuevo (y carpetas padre)
    // o escribe sobre un archivo vacío existente; nunca pisa contenido previo.
    if (args.old_string.len == 0) {
        if (args.new_string.len > max_edit_bytes) {
            return failResult(alloc, display, "edit_file error: new_string exceeds the 4 MiB limit ({d} bytes).", .{args.new_string.len});
        }
        var existed_empty = false;
        if (std.Io.Dir.cwd().statFile(io, resolved.abs, .{})) |st| {
            if (st.kind != .file) {
                return failResult(alloc, display, "edit_file error: '{s}' exists and is not a regular file.", .{display});
            }
            if (st.size > 0) {
                return failResult(alloc, display, "edit_file error: '{s}' already exists and is non-empty ({d} bytes). Provide a non-empty old_string to edit it.", .{ display, st.size });
            }
            existed_empty = true;
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => return failResult(alloc, display, "edit_file error: cannot stat '{s}' ({s}).", .{ display, @errorName(err) }),
        }

        if (std.fs.path.dirname(resolved.abs)) |parent| {
            if (parent.len > 0) {
                std.Io.Dir.cwd().createDirPath(io, parent) catch |err| {
                    return failResult(alloc, display, "edit_file error: could not create parent directory for '{s}' ({s}).", .{ display, @errorName(err) });
                };
            }
        }
        std.Io.Dir.cwd().writeFile(io, .{ .sub_path = resolved.abs, .data = args.new_string }) catch |err| {
            return failResult(alloc, display, "edit_file error: failed to write '{s}' ({s}).", .{ display, @errorName(err) });
        };

        const before_val: ?[]u8 = if (existed_empty) try alloc.dupe(u8, "") else null;
        errdefer if (before_val) |b| alloc.free(b);
        const after_val = try alloc.dupe(u8, args.new_string);
        errdefer alloc.free(after_val);
        const msg = try std.fmt.allocPrint(alloc, "Created {s} ({d} lines, {d} bytes).", .{
            display,
            countNewlines(args.new_string),
            args.new_string.len,
        });
        return .{
            .ok = true,
            .returncode = 0,
            .output = msg,
            .display_path = display,
            .before = before_val,
            .after = after_val,
        };
    }

    // Modo edición (`old_string.len > 0`).
    if (std.mem.eql(u8, args.old_string, args.new_string)) {
        return failResult(alloc, display, "edit_file error: old_string and new_string are identical (no changes made to '{s}').", .{display});
    }

    const st = std.Io.Dir.cwd().statFile(io, resolved.abs, .{}) catch |err| return switch (err) {
        error.FileNotFound => failResult(alloc, display, "edit_file error: file '{s}' does not exist (use old_string: \"\" to create a new file).", .{display}),
        else => failResult(alloc, display, "edit_file error: cannot access '{s}' ({s}).", .{ display, @errorName(err) }),
    };
    if (st.kind != .file) {
        return failResult(alloc, display, "edit_file error: '{s}' is not a regular file.", .{display});
    }
    if (st.size > max_edit_bytes) {
        return failResult(alloc, display, "edit_file error: '{s}' exceeds the 4 MiB limit ({d} bytes).", .{ display, st.size });
    }

    const before = std.Io.Dir.cwd().readFileAlloc(io, resolved.abs, alloc, .limited(max_edit_bytes)) catch |err| {
        return failResult(alloc, display, "edit_file error: could not read '{s}' ({s}).", .{ display, @errorName(err) });
    };
    if (std.mem.indexOfScalar(u8, before[0..@min(before.len, 8192)], 0) != null) {
        alloc.free(before);
        return failResult(alloc, display, "edit_file error: '{s}' appears to be a binary file.", .{display});
    }

    // Contar ocurrencias no solapadas y ubicar líneas para diagnósticos útiles.
    var matches: usize = 0;
    var match_lines: [5]usize = undefined;
    var line_no: usize = 1;
    var cursor: usize = 0;
    while (std.mem.indexOfPos(u8, before, cursor, args.old_string)) |at| {
        line_no += std.mem.count(u8, before[cursor..at], "\n");
        if (matches < match_lines.len) match_lines[matches] = line_no;
        matches += 1;
        line_no += std.mem.count(u8, args.old_string, "\n");
        cursor = at + args.old_string.len;
    }

    if (matches == 0) {
        alloc.free(before);
        return failResult(
            alloc,
            display,
            "edit_file error: old_string was not found in '{s}'. Read the target section with `sed -n` first and copy exact indentation and lines.",
            .{display},
        );
    }

    if (matches > 1 and !args.replace_all) {
        alloc.free(before);
        var locs: std.ArrayList(u8) = .empty;
        defer locs.deinit(alloc);
        const shown = @min(matches, match_lines.len);
        for (match_lines[0..shown], 0..) |ln, idx| {
            if (idx > 0) try locs.appendSlice(alloc, ", ");
            try locs.print(alloc, "{d}", .{ln});
        }
        if (matches > shown) try locs.appendSlice(alloc, ", ...");
        return failResult(
            alloc,
            display,
            "edit_file error: old_string matched {d} locations in '{s}' (lines {s}). Include more surrounding lines in old_string to make it unique, or set replace_all: true.",
            .{ matches, display, locs.items },
        );
    }

    const after = try std.mem.replaceOwned(u8, alloc, before, args.old_string, args.new_string);
    errdefer alloc.free(after);
    if (after.len > max_edit_bytes) {
        alloc.free(before);
        alloc.free(after);
        return failResult(alloc, display, "edit_file error: resulting file '{s}' exceeds the 4 MiB limit.", .{display});
    }

    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = resolved.abs, .data = after }) catch |err| {
        alloc.free(before);
        alloc.free(after);
        return failResult(alloc, display, "edit_file error: failed to write '{s}' ({s}).", .{ display, @errorName(err) });
    };

    const safe_disp = try utf8safe.sanitizeDupe(alloc, display);
    defer alloc.free(safe_disp);
    const msg = if (matches == 1)
        try std.fmt.allocPrint(alloc, "Updated {s} (line {d}).", .{ safe_disp, match_lines[0] })
    else
        try std.fmt.allocPrint(alloc, "Updated {s} ({d} replacements).", .{ safe_disp, matches });

    return .{
        .ok = true,
        .returncode = 0,
        .output = msg,
        .display_path = display,
        .before = before,
        .after = after,
    };
}

test "edit_file: crea archivos nuevos, edita con unicidad, soporta replace_all y rechaza ambiguos" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});

    // 1) Crear archivo en subcarpeta nueva.
    var created = try apply(a, root, .{
        .path = "sub/hello.zig",
        .old_string = "",
        .new_string = "const a = 1;\nconst b = 1;\n",
    });
    defer created.deinit(a);
    try std.testing.expect(created.ok);
    try std.testing.expectEqualStrings("sub/hello.zig", created.display_path);
    try std.testing.expect(created.before == null);

    // 2) No sobrescribe con old_string vacío si ya tiene contenido.
    var dup_create = try apply(a, root, .{
        .path = "sub/hello.zig",
        .old_string = "",
        .new_string = "otro",
    });
    defer dup_create.deinit(a);
    try std.testing.expect(!dup_create.ok);

    // 3) Rechaza reemplazo ambiguo indicando líneas.
    var amb = try apply(a, root, .{
        .path = "sub/hello.zig",
        .old_string = "= 1;",
        .new_string = "= 2;",
    });
    defer amb.deinit(a);
    try std.testing.expect(!amb.ok);
    try std.testing.expect(std.mem.indexOf(u8, amb.output, "matched 2 locations") != null);
    try std.testing.expect(std.mem.indexOf(u8, amb.output, "1, 2") != null);

    // 4) Reemplazo único exitoso entrega before y after exactos.
    var uniq = try apply(a, root, .{
        .path = "sub/hello.zig",
        .old_string = "const b = 1;",
        .new_string = "const b = 42;",
    });
    defer uniq.deinit(a);
    try std.testing.expect(uniq.ok);
    try std.testing.expectEqualStrings("const a = 1;\nconst b = 1;\n", uniq.before.?);
    try std.testing.expectEqualStrings("const a = 1;\nconst b = 42;\n", uniq.after.?);

    // 5) replace_all reemplaza múltiples coincidencias.
    var all = try apply(a, root, .{
        .path = "sub/hello.zig",
        .old_string = "const ",
        .new_string = "pub const ",
        .replace_all = true,
    });
    defer all.deinit(a);
    try std.testing.expect(all.ok);
    try std.testing.expectEqualStrings("pub const a = 1;\npub const b = 42;\n", all.after.?);
}
