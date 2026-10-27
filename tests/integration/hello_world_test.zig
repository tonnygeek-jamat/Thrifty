//! CONTRATO integration:hello-world — clon de minisweagent/run/hello_world.py:
//! DefaultAgent + LocalEnvironment + LitellmModel con default.yaml builtin.
//! El proveedor HTTP se simula con un Transport falso (sin red).
const std = @import("std");
const miniswe = @import("miniswe");
const helpers = @import("test_helpers");
const litellm = miniswe.models.litellm;
const hello_world = miniswe.run.hello_world;

const RESP_SUBMIT =
    \\{"id":"chatcmpl-1","object":"chat.completion","created":0,"model":"fake",
    \\ "choices":[{"index":0,"message":{"role":"assistant","content":null,
    \\   "tool_calls":[{"id":"call_1","type":"function","function":{"name":"bash","arguments":"{\"command\": \"echo 'COMPLETE_TASK_AND_SUBMIT_FINAL_OUTPUT'\\necho 'hecho'\"}"}}]},
    \\   "finish_reason":"tool_calls"}],
    \\ "usage":{"prompt_tokens":10,"completion_tokens":5}}
;

const FakeTransport = struct {
    calls: usize = 0,
    bodies: std.ArrayList([]const u8) = .empty,
    alloc: std.mem.Allocator,

    fn call(ctx: *anyopaque, alloc: std.mem.Allocator, req: litellm.Request) anyerror!litellm.Response {
        const self: *FakeTransport = @ptrCast(@alignCast(ctx));
        self.calls += 1;
        try self.bodies.append(alloc, try alloc.dupe(u8, req.body));
        return .{ .status = 200, .body = RESP_SUBMIT };
    }

    fn transport(self: *FakeTransport) litellm.Transport {
        return .{ .ctx = self, .call = call };
    }
};

fn noopSleep(ctx: ?*anyopaque, seconds: f64) void {
    _ = ctx;
    _ = seconds;
}

test "helloWorld: flujo completo con default.yaml y LitellmModel falso" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    litellm.clearRegisteredCostsForTests();
    var env = try helpers.makeEnv(a, &[_][2][]const u8{
        .{ "MSWEA_COST_TRACKING", "ignore_errors" },
        .{ "MSWEA_SILENT_STARTUP", "1" },
    });
    var fr = FakeTransport{ .alloc = a };

    const agent = try hello_world.helloWorld(a, "Fix the bug", "openai/fake-model", &env, .{
        .transport = fr.transport(),
        .sleep_fn = noopSleep,
    });

    // exit con submit
    const info = agent.messages.items[agent.messages.items.len - 1].object.get("extra").?;
    try std.testing.expectEqualStrings("Submitted", helpers.str(info.object.get("exit_status").?));
    try std.testing.expectEqualStrings("hecho\n", helpers.str(info.object.get("submission").?));
    try std.testing.expectEqual(@as(u64, 1), agent.n_calls);

    // system/instance templates de default.yaml
    try std.testing.expect(std.mem.startsWith(
        u8,
        helpers.msgText(agent.messages.items[0]),
        "You are a helpful assistant that can interact with a computer.",
    ));
    try std.testing.expect(std.mem.indexOf(u8, helpers.msgText(agent.messages.items[1]), "Please solve this issue: Fix the bug") != null);

    // una llamada al proveedor con el body correcto (model + tools)
    try std.testing.expectEqual(@as(usize, 1), fr.calls);
    const body = try helpers.parseJson(a, fr.bodies.items[0]);
    try std.testing.expectEqualStrings("fake-model", helpers.str(body.object.get("model").?));
    try std.testing.expectEqualStrings(
        "bash",
        helpers.str(body.object.get("tools").?.array.items[0].object.get("function").?.object.get("name").?),
    );
    litellm.clearRegisteredCostsForTests();
}

test "helloWorld: el costo se ignora con ignore_errors y queda en 0" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    litellm.clearRegisteredCostsForTests();
    var env = try helpers.makeEnv(a, &[_][2][]const u8{
        .{ "MSWEA_COST_TRACKING", "ignore_errors" },
        .{ "MSWEA_SILENT_STARTUP", "1" },
    });
    var fr = FakeTransport{ .alloc = a };
    const agent = try hello_world.helloWorld(a, "Otra tarea", "openai/fake-model", &env, .{
        .transport = fr.transport(),
        .sleep_fn = noopSleep,
    });
    try std.testing.expectEqual(@as(f64, 0), agent.cost);
    litellm.clearRegisteredCostsForTests();
}

// ---------- defaults del CLI (hello_world.py:22-29) ----------

test "CLI: textos de prompt exactos (-t prompt=True, -m con prompt propio)" {
    // task es requerido: typer usa el help como texto del prompt
    try std.testing.expectEqualStrings("Task/problem statement", hello_world.TASK_PROMPT_TEXT);
    // model: default desde MSWEA_MODEL_NAME, prompt explícito si falta
    try std.testing.expectEqualStrings("What model do you want to use?", hello_world.MODEL_PROMPT_TEXT);
}

test "CLI: resolveModelName lee MSWEA_MODEL_NAME; sin ella es null (hay prompt)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = try helpers.makeEnv(a, &[_][2][]const u8{.{ "MSWEA_MODEL_NAME", "cli/model" }});
    try std.testing.expectEqualStrings("cli/model", hello_world.resolveModelName(&env).?);
    var empty_env = try helpers.makeEnv(a, &[_][2][]const u8{});
    try std.testing.expect(hello_world.resolveModelName(&empty_env) == null);
}

test "CLI: el model_name resuelto del env llega al request" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    litellm.clearRegisteredCostsForTests();
    var env = try helpers.makeEnv(a, &[_][2][]const u8{
        .{ "MSWEA_MODEL_NAME", "del/env/model" },
        .{ "MSWEA_COST_TRACKING", "ignore_errors" },
        .{ "MSWEA_SILENT_STARTUP", "1" },
    });
    var fr = FakeTransport{ .alloc = a };
    // el CLI pasa al constructor lo resuelto: -m explícito > env
    const resolved = hello_world.resolveModelName(&env).?;
    _ = try hello_world.helloWorld(a, "Tarea", resolved, &env, .{
        .transport = fr.transport(),
        .sleep_fn = noopSleep,
    });
    const body = try helpers.parseJson(a, fr.bodies.items[0]);
    try std.testing.expectEqualStrings("del/env/model", helpers.str(body.object.get("model").?));
    litellm.clearRegisteredCostsForTests();
}
