//! CONTRATO unit:inspector — clon de minisweagent/run/utilities/inspector.py,
//! SOLO las partes puras y de datos (el TUI textual queda simplificado por
//! diseño, ver PLAN.md): _messages_to_steps (agrupación en pasos con el quirk
//! del primer step vacío), carga de trayectorias en los dos formatos
//! reconocidos (lista | dict con "messages"), y descubrimiento de archivos
//! *.traj.json (recursivo, ordenado, con los mensajes BadParameter exactos).
//! Espejo de tests/run/test_inspector.py (test_trajectory_inspector_load_trajectory_formats,
//! test_trajectory_inspector_unrecognized_format, test_main_*).
const std = @import("std");
const miniswe = @import("miniswe");
const helpers = @import("test_helpers");
const inspector = miniswe.run.inspector;

fn msg(a: std.mem.Allocator, role: []const u8, content: []const u8) !std.json.Value {
    var o: std.json.ObjectMap = .empty;
    try o.put(a, "role", .{ .string = role });
    try o.put(a, "content", .{ .string = content });
    return .{ .object = o };
}

fn fiveMessageTrajectory(a: std.mem.Allocator) !std.json.Value {
    var arr = std.json.Array.init(a);
    try arr.append(try msg(a, "system", "You are a helpful assistant."));
    try arr.append(try msg(a, "user", "Hello, solve this problem."));
    try arr.append(try msg(a, "assistant", "I'll help you solve this.\n\n```mswea_bash_command\nls -la\n```"));
    try arr.append(try msg(a, "user", "Command output here."));
    try arr.append(try msg(a, "assistant", "Now I'll finish.\n\n```mswea_bash_command\necho COMPLETE_TASK_AND_SUBMIT_FINAL_OUTPUT\n```"));
    return .{ .array = arr };
}

// ---------- _messages_to_steps ----------

test "messagesToSteps: trayectoria de texto simple -> 3 pasos agrupados" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const traj = try fiveMessageTrajectory(a);
    const steps = try inspector.messagesToSteps(a, traj.array.items);
    // upstream test_trajectory_inspector_load_trajectory_formats: len(steps) == 3
    try std.testing.expectEqual(@as(usize, 3), steps.len);
    // paso 1: system + user inicial
    try std.testing.expectEqual(@as(usize, 2), steps[0].len);
    try std.testing.expectEqualStrings("system", helpers.str(steps[0][0].object.get("role").?));
    // paso 2: assistant + observación
    try std.testing.expectEqual(@as(usize, 2), steps[1].len);
    try std.testing.expectEqualStrings("assistant", helpers.str(steps[1][0].object.get("role").?));
    // paso 3: assistant final solo
    try std.testing.expectEqual(@as(usize, 1), steps[2].len);
    try std.testing.expectEqualStrings("assistant", helpers.str(steps[2][0].object.get("role").?));
}

test "messagesToSteps: QUIRK primer mensaje assistant -> primer paso vacío" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const items = [_]std.json.Value{
        try msg(a, "assistant", "primero"),
        try msg(a, "user", "salida"),
    };
    const steps = try inspector.messagesToSteps(a, &items);
    // inspector.py:31-33: el assistant abre paso nuevo ANTES de tener contenido
    // -> steps = [[], [assistant, user]]
    try std.testing.expectEqual(@as(usize, 2), steps.len);
    try std.testing.expectEqual(@as(usize, 0), steps[0].len);
    try std.testing.expectEqual(@as(usize, 2), steps[1].len);
}

test "messagesToSteps: user con extra.actions también abre paso (tool_calls)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const with_actions = try helpers.parseJson(a,
        \\{"role":"assistant","content":null,
        \\ "tool_calls":[{"id":"1","function":{"name":"bash","arguments":"{\"command\": \"ls -la\"}"}}],
        \\ "extra":{"actions":[{"command":"ls -la","tool_call_id":"1"}]}}
    );
    const tool_out = try helpers.parseJson(a,
        \\{"role":"tool","tool_call_id":"1","content":"{\"returncode\": 0, \"output\": \"file.txt\"}"}
    );
    const items = [_]std.json.Value{
        try msg(a, "system", "sys"),
        try msg(a, "user", "List files."),
        with_actions,
        tool_out,
    };
    const steps = try inspector.messagesToSteps(a, &items);
    // upstream: toolcalls traj (4 mensajes) -> 2 pasos
    try std.testing.expectEqual(@as(usize, 2), steps.len);
    try std.testing.expectEqual(@as(usize, 2), steps[0].len);
    try std.testing.expectEqual(@as(usize, 2), steps[1].len);
}

test "messagesToSteps: formato Responses API (sin role) -> un solo paso" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const items = [_]std.json.Value{
        try msg(a, "system", "You are a helpful assistant."),
        try msg(a, "user", "List files."),
        try helpers.parseJson(a,
            \\{"type":"assistant","output":[
            \\  {"type":"message","content":[{"type":"text","text":"Let me check."}]},
            \\  {"type":"function_call","name":"bash","arguments":"{\"command\": \"ls\"}"}
            \\]}
        ),
    };
    const steps = try inspector.messagesToSteps(a, &items);
    // upstream: el split usa 'role', no 'type' -> 1 paso (quirk documentado)
    try std.testing.expectEqual(@as(usize, 1), steps.len);
    try std.testing.expectEqual(@as(usize, 3), steps[0].len);
}

test "messagesToSteps: lista vacía -> cero pasos" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const steps = try inspector.messagesToSteps(a, &[_]std.json.Value{});
    try std.testing.expectEqual(@as(usize, 0), steps.len);
}

// ---------- carga de trayectorias ----------

const SIMPLE_TRAJ_JSON =
    \\[{"role":"system","content":"You are a helpful assistant."},
    \\ {"role":"user","content":"Hello, solve this problem."},
    \\ {"role":"assistant","content":"I'll help you solve this.\n\n```mswea_bash_command\nls -la\n```"},
    \\ {"role":"user","content":"Command output here."},
    \\ {"role":"assistant","content":"Now I'll finish.\n\n```mswea_bash_command\necho COMPLETE_TASK_AND_SUBMIT_FINAL_OUTPUT\n```"}]
;

const SWEBENCH_TRAJ_JSON =
    \\{"instance_id":"test-instance-1","messages":[
    \\ {"role":"system","content":"You are a helpful assistant."},
    \\ {"role":"user","content":"Hello, solve this problem."},
    \\ {"role":"assistant","content":"I'll help you solve this.\n\n```mswea_bash_command\nls -la\n```"},
    \\ {"role":"user","content":"Command output here."},
    \\ {"role":"assistant","content":"Now I'll finish.\n\n```mswea_bash_command\necho COMPLETE_TASK_AND_SUBMIT_FINAL_OUTPUT\n```"}]}
;

test "loadTrajectory: formato lista y formato dict con messages" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_abs = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});

    // lista simple
    const p1 = try std.fmt.allocPrint(a, "{s}/simple.traj.json", .{tmp_abs});
    try helpers.writeFile(a, p1, SIMPLE_TRAJ_JSON);
    const l1 = try inspector.loadTrajectory(a, p1);
    try std.testing.expectEqual(@as(usize, 5), l1.messages.len);
    try std.testing.expectEqual(@as(usize, 3), l1.steps.len);

    // formato swebench: dict con "messages"
    const p2 = try std.fmt.allocPrint(a, "{s}/swebench.traj.json", .{tmp_abs});
    try helpers.writeFile(a, p2, SWEBENCH_TRAJ_JSON);
    const l2 = try inspector.loadTrajectory(a, p2);
    try std.testing.expectEqual(@as(usize, 5), l2.messages.len);
    try std.testing.expectEqual(@as(usize, 3), l2.steps.len);
}

test "loadTrajectory: JSON inválido y formato no reconocido son errores" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_abs = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});

    const bad = try std.fmt.allocPrint(a, "{s}/invalid.traj.json", .{tmp_abs});
    try helpers.writeFile(a, bad, "invalid json content");
    try std.testing.expectError(error.InvalidTrajectoryJson, inspector.loadTrajectory(a, bad));

    const weird = try std.fmt.allocPrint(a, "{s}/unrecognized.traj.json", .{tmp_abs});
    try helpers.writeFile(a, weird, "{\"some\": \"other\", \"format\": true}");
    try std.testing.expectError(error.UnrecognizedTrajectoryFormat, inspector.loadTrajectory(a, weird));
}

// ---------- descubrimiento de archivos (CLI) ----------

test "discoverTrajectoryFiles: archivo directo, dir recursivo ordenado, vacío e inexistente" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_abs = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});

    // archivo directo -> [ese archivo]
    const p1 = try std.fmt.allocPrint(a, "{s}/a.traj.json", .{tmp_abs});
    try helpers.writeFile(a, p1, "[]");
    const single = try inspector.discoverTrajectoryFiles(a, p1);
    try std.testing.expectEqual(@as(usize, 1), single.len);

    // dir: recursivo (subdir) y ordenado; ignora los que no terminan en .traj.json
    try helpers.writeFile(a, try std.fmt.allocPrint(a, "{s}/nope.json", .{tmp_abs}), "[]");
    try helpers.makeDir(a, try std.fmt.allocPrint(a, "{s}/sub", .{tmp_abs}));
    try helpers.writeFile(a, try std.fmt.allocPrint(a, "{s}/sub/b.traj.json", .{tmp_abs}), "[]");
    const found = try inspector.discoverTrajectoryFiles(a, tmp_abs);
    try std.testing.expectEqual(@as(usize, 2), found.len);
    try std.testing.expect(std.mem.endsWith(u8, found[0], "a.traj.json"));
    try std.testing.expect(std.mem.endsWith(u8, found[1], "sub/b.traj.json"));

    // dir vacío -> BadParameter "No trajectory files found in '<path>'"
    var empty_tmp = std.testing.tmpDir(.{});
    defer empty_tmp.cleanup();
    const empty_abs = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{empty_tmp.sub_path[0..]});
    try std.testing.expectError(error.NoTrajectoryFiles, inspector.discoverTrajectoryFiles(a, empty_abs));
    try std.testing.expectEqualStrings(
        try std.fmt.allocPrint(a, "No trajectory files found in '{s}'", .{empty_abs}),
        try inspector.noTrajectoryFilesText(a, empty_abs),
    );

    // path inexistente -> BadParameter "Error: Path '<path>' does not exist"
    const missing = try std.fmt.allocPrint(a, "{s}/no-existe", .{tmp_abs});
    try std.testing.expectError(error.PathDoesNotExist, inspector.discoverTrajectoryFiles(a, missing));
    try std.testing.expectEqualStrings(
        try std.fmt.allocPrint(a, "Error: Path '{s}' does not exist", .{missing}),
        try inspector.pathDoesNotExistText(a, missing),
    );
}
