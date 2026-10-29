//! CONTRATO e2e:jinja-subset — el binario rechaza antes de la TUI un template
//! fuera del subconjunto soportado.
const std = @import("std");
const helpers = @import("test_helpers");

const BAD_CONFIG =
    \\agent:
    \\  system_template: "You are a helpful assistant."
    \\  step_limit: 1
    \\model:
    \\  cost_tracking: ignore_errors
    \\  observation_template: |
    \\    {%- for item in output.items -%}{{ item }}{%- endfor -%}
;

test "jinja-subset: template no soportado falla de arranque con línea y clave" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try std.process.currentPathAlloc(io, alloc);
    const dir = try std.fmt.allocPrint(alloc, "{s}/.zig-cache/tmp/{s}", .{ repo, tmp.sub_path[0..] });
    try helpers.writeFile(alloc, try std.fmt.allocPrint(alloc, "{s}/mini.yaml", .{dir}), BAD_CONFIG);
    const out_path = try std.fmt.allocPrint(alloc, "{s}/out", .{dir});
    const err_path = try std.fmt.allocPrint(alloc, "{s}/err", .{dir});
    const out_f = try std.Io.Dir.cwd().createFile(io, out_path, .{});
    const err_f = try std.Io.Dir.cwd().createFile(io, err_path, .{});

    var env = try helpers.processEnv(alloc);
    try env.put("HOME", dir);
    try env.put("MSWEA_CONFIG_DIR", dir);
    try env.put("MSWEA_GLOBAL_CONFIG_DIR", dir);
    try env.put("MSWEA_CONFIGURED", "true");
    try env.put("MSWEA_SEARCH_TOOL", "bash");

    var child = try std.process.spawn(io, .{
        .argv = &.{"zig-out/bin/mini-tui"},
        .environ_map = &env,
        .stdin = .ignore,
        .stdout = .{ .file = out_f },
        .stderr = .{ .file = err_f },
    });
    const term = try child.wait(io);
    out_f.close(io);
    err_f.close(io);
    const code: u8 = switch (term) {
        .exited => |status| status,
        else => 255,
    };
    const stderr = try std.Io.Dir.cwd().readFileAlloc(io, err_path, alloc, .limited(1 << 20));
    try std.testing.expectEqual(@as(u8, 1), code);
    try std.testing.expect(std.mem.indexOf(u8, stderr, "observation_template") != null);
    try std.testing.expect(std.mem.indexOf(u8, stderr, "line 1") != null);
    try std.testing.expect(std.mem.indexOf(u8, stderr, "for") != null);
    try std.testing.expect(std.mem.indexOf(u8, stderr, "\x1b[?1049h") == null);
}
