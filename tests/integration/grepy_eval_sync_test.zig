//! CONTRATO integration:grepy-eval-sync — los harness de evaluación de
//! Grepy (tools/grepy-eval, pendiente #11 de Grepy.md) miden lo que el
//! código manda de verdad.
//!
//! 1. El brazo vigente del eval de primera llamada (`current_arm`: v8a,
//!    adoptado el 2026-11-06 con la puerta `results/v8_gate_glm.json`)
//!    produce el MISMO tool Grepy que `actions_toolcall.grepyTool`
//!    (descripción, schema, enum, required). Si alguien cambia la
//!    descripción sin medirla, este test lo frena.
//! 2. El bloque `v6r_blk_new` es el `search_template` del mini.yaml builtin.
//! 3. Los harness corren sin red: `--dry`, `report` sobre sus fixtures.
const std = @import("std");
const helpers = @import("test_helpers");
const miniswe = @import("miniswe");
const testing = std.testing;

fn hostEnv(a: std.mem.Allocator) !?helpers.EnvMap {
    const host_path = if (std.c.getenv("PATH")) |p| std.mem.span(p) else return null;
    var env = try helpers.makeEnv(a, &.{.{ "PATH", host_path }});
    const probe = helpers.runChild(a, &.{ "/bin/sh", "-c", "command -v python3" }, &env) catch return null;
    if (probe.code != 0) return null;
    return env;
}

fn jsonEqual(a: std.json.Value, b: std.json.Value) bool {
    switch (a) {
        .object => |oa| {
            if (b != .object or oa.count() != b.object.count()) return false;
            var it = oa.iterator();
            while (it.next()) |e| {
                const other = b.object.get(e.key_ptr.*) orelse return false;
                if (!jsonEqual(e.value_ptr.*, other)) return false;
            }
            return true;
        },
        .array => |xa| {
            if (b != .array or xa.items.len != b.array.items.len) return false;
            for (xa.items, b.array.items) |x, y| if (!jsonEqual(x, y)) return false;
            return true;
        },
        .string => |s| return b == .string and std.mem.eql(u8, s, b.string),
        .bool => |v| return b == .bool and v == b.bool,
        .integer => |v| return (b == .integer and v == b.integer) or (b == .float and @as(f64, @floatFromInt(v)) == b.float),
        .float => |v| return (b == .float and v == b.float) or (b == .integer and v == @as(f64, @floatFromInt(b.integer))),
        .null => return b == .null,
        .number_string => |s| return b == .number_string and std.mem.eql(u8, s, b.number_string),
    }
}

/// El brazo de `variants.json` que es la descripción vigente del código.
const current_arm = "v8a";

test "el brazo vigente del harness es el tool Grepy que manda el código" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = (try hostEnv(a)) orelse return error.SkipZigTest;
    defer env.deinit();
    const res = try helpers.runChild(a, &.{ "python3", "-I", "tools/grepy-eval/first_call/eval.py", "--emit-tool", current_arm }, &env);
    if (res.code != 0) std.debug.print("\n--- stderr:\n{s}\n", .{res.stderr});
    try testing.expectEqual(@as(u8, 0), res.code);
    const from_harness = try std.json.parseFromSliceLeaky(std.json.Value, a, res.stdout, .{});
    const from_code = try miniswe.models.actions_toolcall.grepyTool(a);
    if (!jsonEqual(from_code, from_harness)) {
        var w: std.Io.Writer.Allocating = .init(a);
        try std.json.Stringify.value(from_code, .{}, &w.writer);
        std.debug.print("\n--- código:\n{s}\n--- harness v6r:\n{s}\n", .{ w.written(), res.stdout });
        return error.HarnessOutOfSync;
    }
}

test "el bloque v6r_blk_new del harness es el search_template del mini.yaml builtin" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const variants = try helpers.readFileAlloc(a, "tools/grepy-eval/first_call/variants.json");
    const v = try std.json.parseFromSliceLeaky(std.json.Value, a, variants, .{});
    const blk = v.object.get("v6r_blk_new").?.object.get("system_append").?.string;
    const full = try miniswe.config.getConfigFromSpec(a, "mini", null);
    const agent = try miniswe.agents.default.AgentConfig.fromValue(a, full.object.get("agent").?);
    const tpl = agent.search_template orelse return error.TestExpectedSearchTemplate;
    // mini_tui lo anexa como "\n" + bloque.
    try testing.expectEqualStrings(try std.fmt.allocPrint(a, "\n{s}", .{tpl}), blk);
}

test "los harness corren sin red sobre sus fixtures" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = (try hostEnv(a)) orelse return error.SkipZigTest;
    defer env.deinit();
    const cmds = [_][]const []const u8{
        &.{ "python3", "-I", "tools/grepy-eval/first_call/eval.py", "--arms", "v6r", "--dry" },
        &.{ "python3", "-I", "tools/grepy-eval/first_call/analyze.py", "tools/grepy-eval/first_call/fixtures/results_sample.jsonl", "--arms", "v6r,v6d" },
        &.{ "python3", "-I", "tools/grepy-eval/graph/run_graph.py", "report", "tools/grepy-eval/graph/fixtures/codegraph_oxi-gui_sample.json" },
        &.{ "python3", "-I", "tools/grepy-eval/concept/run_concept.py", "report", "tools/grepy-eval/concept/fixtures/concept_semble-k30_thrifty_sample.json" },
        // Sin escribir en el árbol (por defecto deja gate.json junto al input).
        &.{ "python3", "-I", "tools/grepy-eval/exact_shaping/gate.py", "tools/grepy-eval/exact_shaping/fixtures/ab_sample.jsonl", "--json-out", "/dev/null" },
        &.{ "python3", "-I", "tools/grepy-eval/usage/analyze.py", "--selftest" },
        // PLAN_CONCEPT_SEMBLE 0.3: la decisión n-ésima (historial de llamadas
        // previas) con los mismos brazos y el mismo clasificador.
        &.{ "python3", "-I", "tools/grepy-eval/next_call/eval.py", "--selftest" },
        &.{ "python3", "-I", "tools/grepy-eval/next_call/eval.py", "--arms", "v6r,v8a", "--dry", "--only", "M1" },
    };
    for (cmds) |argv| {
        const res = try helpers.runChild(a, argv, &env);
        if (res.code != 0) {
            std.debug.print("\n--- {s}\n{s}\n", .{ argv[2], res.stderr });
            return error.HarnessFailed;
        }
        try testing.expect(res.stdout.len > 0);
    }
}
