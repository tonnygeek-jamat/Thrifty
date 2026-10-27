//! CONTRATO e2e:exit-statuses — el binario `mini` con modelo deterministic:
//! Submitted con submission, LimitsExceeded, RepeatedFormatError y TimeExceeded.
const std = @import("std");
const helpers = @import("test_helpers");

const Outcome = struct { code: u8, stdout: []const u8, stderr: []const u8 };

fn runChild(alloc: std.mem.Allocator, argv: []const []const u8, env: *helpers.EnvMap) !Outcome {
    const r = try helpers.runChild(alloc, argv, env);
    return .{ .code = r.code, .stdout = r.stdout, .stderr = r.stderr };
}

fn baseEnv(alloc: std.mem.Allocator, global_dir: []const u8) !helpers.EnvMap {
    var env = try helpers.processEnv(alloc);
    try env.put("MSWEA_CONFIGURED", "true");
    try env.put("MSWEA_GLOBAL_CONFIG_DIR", global_dir);
    try env.put("MSWEA_SILENT_STARTUP", "1");
    return env;
}

fn runMini(a: std.mem.Allocator, mini_bin: []const u8, global_dir: []const u8, extra: []const []const u8) !Outcome {
    var env = try baseEnv(a, global_dir);
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.append(a, mini_bin);
    try argv.appendSlice(a, &[_][]const u8{
        "--agent-class", "default",
        "-m",            "test-model",
        "-c",            "model.model_class=deterministic",
        "-c",            "agent.system_template=S",
        "-c",            "agent.instance_template=T",
        "-t",            "task",
    });
    try argv.appendSlice(a, extra);
    return runChild(a, argv.items, &env);
}

test "exit status Submitted con submission no vacía" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_abs = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    const out = try std.fmt.allocPrint(a, "{s}/s.traj.json", .{tmp_abs});

    const outputs = "[{\"role\":\"assistant\",\"content\":\"fin\",\"extra\":{\"actions\":[{\"command\":\"echo 'COMPLETE_TASK_AND_SUBMIT_FINAL_OUTPUT'\\necho 'all done'\"}],\"cost\":1.0}}]";
    const res = try runMini(a, "zig-out/bin/mini", try std.fmt.allocPrint(a, "{s}/g", .{tmp_abs}), &.{
        "-c", try std.fmt.allocPrint(a, "model.outputs={s}", .{outputs}),
        "-o", out,
    });
    try std.testing.expectEqual(@as(u8, 0), res.code);
    const data = try helpers.parseJson(a, try helpers.readFileAlloc(a, out));
    const info = data.object.get("info").?;
    try std.testing.expectEqualStrings("Submitted", helpers.str(info.object.get("exit_status").?));
    try std.testing.expectEqualStrings("all done\n", helpers.str(info.object.get("submission").?));
    try std.testing.expectEqual(@as(i64, 1), helpers.i64v(info.object.get("model_stats").?.object.get("api_calls").?));
}

test "exit status LimitsExceeded con -l" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_abs = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    const out = try std.fmt.allocPrint(a, "{s}/l.traj.json", .{tmp_abs});

    const outputs = "[{\"role\":\"assistant\",\"content\":\"a\",\"extra\":{\"actions\":[{\"command\":\"echo 1\"}],\"cost\":1.0}},{\"role\":\"assistant\",\"content\":\"b\",\"extra\":{\"actions\":[{\"command\":\"echo 2\"}],\"cost\":1.0}}]";
    const res = try runMini(a, "zig-out/bin/mini", try std.fmt.allocPrint(a, "{s}/g", .{tmp_abs}), &.{
        "-c", try std.fmt.allocPrint(a, "model.outputs={s}", .{outputs}),
        "-l", "0.5",
        "-o", out,
    });
    try std.testing.expectEqual(@as(u8, 0), res.code);
    const data = try helpers.parseJson(a, try helpers.readFileAlloc(a, out));
    const info = data.object.get("info").?;
    try std.testing.expectEqualStrings("LimitsExceeded", helpers.str(info.object.get("exit_status").?));
    try std.testing.expectEqual(@as(i64, 1), helpers.i64v(info.object.get("model_stats").?.object.get("api_calls").?));
}

test "exit status RepeatedFormatError con max_consecutive_format_errors=2" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_abs = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    const out = try std.fmt.allocPrint(a, "{s}/r.traj.json", .{tmp_abs});

    const block = "{\"role\":\"assistant\",\"content\":\"x\",\"extra\":{\"actions\":[{\"raise\":{\"error\":\"FormatError\",\"messages\":[{\"role\":\"user\",\"content\":\"no calls\",\"extra\":{\"interrupt_type\":\"FormatError\",\"cost\":1.0}}]}}],\"cost\":1.0}}";
    var buf: std.ArrayList(u8) = .empty;
    try buf.append(a, '[');
    for (0..5) |i| {
        if (i > 0) try buf.append(a, ',');
        try buf.appendSlice(a, block);
    }
    try buf.append(a, ']');
    const outputs = try std.fmt.allocPrint(a, "model.outputs={s}", .{buf.items});

    const res = try runMini(a, "zig-out/bin/mini", try std.fmt.allocPrint(a, "{s}/g", .{tmp_abs}), &.{
        "-c", outputs,
        "-c", "agent.max_consecutive_format_errors=2",
        "-c", "agent.step_limit=0",
        "-o", out,
    });
    try std.testing.expectEqual(@as(u8, 0), res.code);
    const data = try helpers.parseJson(a, try helpers.readFileAlloc(a, out));
    const info = data.object.get("info").?;
    try std.testing.expectEqualStrings("RepeatedFormatError", helpers.str(info.object.get("exit_status").?));
    try std.testing.expectEqual(@as(i64, 2), helpers.i64v(info.object.get("model_stats").?.object.get("api_calls").?));
}

test "exit status TimeExceeded con wall_time_limit_seconds=1" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_abs = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    const out = try std.fmt.allocPrint(a, "{s}/t.traj.json", .{tmp_abs});

    const outputs = "[{\"role\":\"assistant\",\"content\":\"lento\",\"extra\":{\"actions\":[{\"command\":\"sleep 3\"}],\"cost\":1.0}},{\"role\":\"assistant\",\"content\":\"nunca\",\"extra\":{\"actions\":[{\"command\":\"echo x\"}],\"cost\":1.0}}]";
    const res = try runMini(a, "zig-out/bin/mini", try std.fmt.allocPrint(a, "{s}/g", .{tmp_abs}), &.{
        "-c", try std.fmt.allocPrint(a, "model.outputs={s}", .{outputs}),
        "-c", "agent.wall_time_limit_seconds=1",
        "-o", out,
    });
    try std.testing.expectEqual(@as(u8, 0), res.code);
    const data = try helpers.parseJson(a, try helpers.readFileAlloc(a, out));
    const info = data.object.get("info").?;
    try std.testing.expectEqualStrings("TimeExceeded", helpers.str(info.object.get("exit_status").?));
    try std.testing.expectEqual(@as(i64, 1), helpers.i64v(info.object.get("model_stats").?.object.get("api_calls").?));
}
