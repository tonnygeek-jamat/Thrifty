//! CONTRATO unit:grepy-graph — que el grafo de Grepy (codegraph) se use.
//!
//! Medido contra el modelo real: con el schema anterior el modelo casi nunca
//! elegía graph (auto jamás enruta allí y graph_op no explicaba nada), y
//! cuando la descripción le explica las ops, pide `graph_op` sin `mode`. Este
//! contrato fija las tres piezas:
//! 1. `graph_op` sin modo (o con auto) es una pregunta de grafo.
//! 2. graph sin op corre `impact` (el radio, ~1 KB), no `explore` (~20 KB).
//! 3. El schema dice cuándo mirar el radio y qué hace cada op, sin perder el
//!    veto ni los cuatro modos.
const std = @import("std");
const miniswe = @import("miniswe");
const helpers = @import("test_helpers");
const grepy = miniswe.grepy;
const actions_toolcall = miniswe.models.actions_toolcall;
const testing = std.testing;

fn tc(alloc: std.mem.Allocator, args: []const u8) !std.json.Value {
    var fnv: std.json.ObjectMap = .empty;
    try fnv.put(alloc, "name", .{ .string = "Grepy" });
    try fnv.put(alloc, "arguments", .{ .string = args });
    var o: std.json.ObjectMap = .empty;
    try o.put(alloc, "id", .{ .string = "call_1" });
    try o.put(alloc, "type", .{ .string = "function" });
    try o.put(alloc, "function", .{ .object = fnv });
    return .{ .object = o };
}

fn parsedAction(alloc: std.mem.Allocator, args: []const u8) !std.json.ObjectMap {
    const calls = [_]std.json.Value{try tc(alloc, args)};
    const res = try actions_toolcall.parseToolcallActions(alloc, &calls, "err={{error}}", null);
    return switch (res) {
        .actions => |acts| acts[0].object,
        .format_error => error.TestUnexpectedResult,
    };
}

test "graph sin op corre el radio (impact), no explore" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqual(grepy.GraphOp.impact, grepy.default_graph_op);
    const args: grepy.Args = .{ .query = "load_unified", .mode = .graph };
    try testing.expectEqualStrings("codegraph impact 'load_unified'", try grepy.buildCommand(a, args));
    try testing.expectEqualStrings("graph impact 'load_unified'", try grepy.displayLabel(a, args));
}

test "graph_op sin modo es una pregunta de grafo" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const args: grepy.Args = .{ .query = "run_provider_loop", .graph_op = .callers };
    try testing.expectEqual(grepy.Mode.graph, grepy.resolveMode(args));
    try testing.expectEqualStrings("codegraph callers 'run_provider_loop'", try grepy.buildCommand(a, args));
    try testing.expectEqualStrings("graph callers 'run_provider_loop'", try grepy.displayLabel(a, args));
    // auto explícito + graph_op: igual.
    const auto_args: grepy.Args = .{ .query = "run_provider_loop", .mode = .auto, .graph_op = .impact };
    try testing.expectEqualStrings("codegraph impact 'run_provider_loop'", try grepy.buildCommand(a, auto_args));
}

test "un modo explícito manda sobre graph_op" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const exact: grepy.Args = .{ .query = "load_unified", .mode = .exact, .graph_op = .impact };
    try testing.expectEqualStrings(
        "rg -n --hidden --max-columns=4096 --glob='!node_modules/**' --glob='!.git/**' -- 'load_unified'",
        try grepy.buildCommand(a, exact),
    );
    const concept: grepy.Args = .{ .query = "secret storage", .mode = .concept, .graph_op = .callers };
    try testing.expectEqualStrings("zg query 'secret storage'", try grepy.buildCommand(a, concept));
}

test "auto sin graph_op no cambia: identificador a exact, frase a concept" {
    try testing.expectEqual(grepy.Mode.exact, grepy.resolveMode(.{ .query = "usageOf" }));
    try testing.expectEqual(grepy.Mode.concept, grepy.resolveMode(.{ .query = "where tokens are counted" }));
}

test "parse: el tool call que manda el modelo ({query, graph_op} sin mode) corre codegraph" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Forma literal observada contra glm-5.3-flash con el schema nuevo.
    const act = try parsedAction(a,
        \\{"graph_op":"impact","query":"load_workspace_sessions"}
    );
    try testing.expectEqualStrings("codegraph impact 'load_workspace_sessions'", helpers.str(act.get("command").?));
    try testing.expectEqualStrings("graph impact 'load_workspace_sessions'", helpers.str(act.get("grepy").?));
}

test "parse: graph con op desconocida cae al radio; sin modo, una op desconocida no inventa grafo" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const graph = try parsedAction(a,
        \\{"query":"load_unified","mode":"graph","graph_op":"blast"}
    );
    try testing.expectEqualStrings("codegraph impact 'load_unified'", helpers.str(graph.get("command").?));
    const plain = try parsedAction(a,
        \\{"query":"load_unified","graph_op":"blast"}
    );
    try testing.expectEqualStrings(
        "rg -n --hidden --max-columns=4096 --glob='!node_modules/**' --glob='!.git/**' -- 'load_unified'",
        helpers.str(plain.get("command").?),
    );
}

test "schema: cuándo mirar el radio, qué hace cada op, y el veto intacto" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const tool = try actions_toolcall.grepyTool(a);
    const fnv = tool.object.get("function").?.object;
    const desc = helpers.str(fnv.get("description").?);
    try testing.expect(std.mem.indexOf(u8, desc, "ONLY way to search") != null);
    // Contrato #45 (v6d): el radio se pide antes de renombrar, borrar o
    // cambiar la firma; cada op se explica en la descripción, no en el enum.
    try testing.expect(std.mem.indexOf(u8, desc, "before renaming, deleting or changing its signature") != null);
    for ([_][]const u8{ "- node:", "- impact:", "- callers:", "callees:", "- affected:" }) |op| {
        try testing.expect(std.mem.indexOf(u8, desc, op) != null);
    }
    const props = fnv.get("parameters").?.object.get("properties").?.object;
    const op_desc = helpers.str(props.get("graph_op").?.object.get("description").?);
    try testing.expect(std.mem.indexOf(u8, op_desc, "default impact") != null);
    // explore (20 KB de volcado, 0 usos reales) sale del enum; el parser lo
    // sigue aceptando (test de abajo).
    const ops = props.get("graph_op").?.object.get("enum").?.array.items;
    try testing.expectEqual(@as(usize, 5), ops.len);
    for (ops) |op| try testing.expect(!std.mem.eql(u8, op.string, "explore"));
}

test "parse: explore sigue aceptado aunque salió del schema" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const act = try parsedAction(a,
        \\{"query":"load_unified","mode":"graph","graph_op":"explore"}
    );
    try testing.expectEqualStrings("codegraph explore 'load_unified'", helpers.str(act.get("command").?));
}
