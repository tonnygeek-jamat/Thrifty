//! CONTRATO e2e:binaries — aliases de los entry points de pyproject.toml
//! (`mini-swe-agent` = mini, `mini-e` = mini-extra) y superficie del CLI de
//! `mini-hello-world` (run/hello_world.py: -t/--task y -m/--model).
const std = @import("std");
const helpers = @import("test_helpers");

test "mini-swe-agent es un alias del CLI mini (--help idéntico)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    var env = try helpers.processEnv(a);
    try env.put("MSWEA_GLOBAL_CONFIG_DIR", dir);
    try env.put("MSWEA_SILENT_STARTUP", "1");
    try env.put("MSWEA_CONFIGURED", "true");
    const argv = [_][]const u8{ "zig-out/bin/mini-swe-agent", "--help" };
    const res = try helpers.runChild(a, &argv, &env);
    try std.testing.expectEqual(@as(u8, 0), res.code);
    try std.testing.expect(std.mem.indexOf(u8, res.stdout, "Run mini-SWE-agent in your local environment.") != null);
}

test "mini-e es un alias de mini-extra (lista los subcomandos)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    var env = try helpers.processEnv(a);
    try env.put("MSWEA_GLOBAL_CONFIG_DIR", dir);
    try env.put("MSWEA_SILENT_STARTUP", "1");
    const argv = [_][]const u8{"zig-out/bin/mini-e"};
    const res = try helpers.runChild(a, &argv, &env);
    try std.testing.expectEqual(@as(u8, 0), res.code);
    try std.testing.expect(std.mem.indexOf(u8, res.stdout, "central entry point for all extra commands") != null);
    for ([_][]const u8{ "config", "inspect", "swebench", "programbench" }) |sub| {
        try std.testing.expect(std.mem.indexOf(u8, res.stdout, sub) != null);
    }
}

test "mini-hello-world --help expone -t/--task y -m/--model (run/hello_world.py)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    var env = try helpers.processEnv(a);
    try env.put("MSWEA_GLOBAL_CONFIG_DIR", dir);
    try env.put("MSWEA_SILENT_STARTUP", "1");
    const argv = [_][]const u8{ "zig-out/bin/mini-hello-world", "--help" };
    const res = try helpers.runChild(a, &argv, &env);
    try std.testing.expectEqual(@as(u8, 0), res.code);
    try std.testing.expect(std.mem.indexOf(u8, res.stdout, "--task") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.stdout, "--model") != null);
}
