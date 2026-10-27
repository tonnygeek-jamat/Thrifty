//! CONTRATO unit:roulette-model — clon de minisweagent/models/extra/roulette.py:
//! RouletteModel (elige un sub-modelo al azar en cada llamada vía get_model)
//! e InterleavingModel (alterna por secuencia o round-robin). Ambos agregan
//! la clave "model_name" del modelo elegido al mensaje de respuesta,
//! cuentan n_calls, y serializan con model_type exacto.
const std = @import("std");
const miniswe = @import("miniswe");
const helpers = @import("test_helpers");
const exceptions = miniswe.exceptions;
const roulette = miniswe.models.roulette;

fn deterministicConfig(a: std.mem.Allocator, name: []const u8, content: []const u8, n: usize) !std.json.Value {
    var outs = std.json.Array.init(a);
    var i: usize = 0;
    while (i < n) : (i += 1) {
        try outs.append(try helpers.parseJson(
            a,
            try std.fmt.allocPrint(
                a,
                "{{\"role\":\"assistant\",\"content\":\"{s}\",\"extra\":{{\"actions\":[{{\"command\":\"echo {s}\"}}],\"cost\":0.0}}}}",
                .{ content, name },
            ),
        ));
    }
    var o: std.json.ObjectMap = .empty;
    try o.put(a, "model_class", .{ .string = "deterministic" });
    try o.put(a, "model_name", .{ .string = name });
    try o.put(a, "outputs", .{ .array = outs });
    return .{ .object = o };
}

fn twoModels(a: std.mem.Allocator, n: usize) !std.json.Value {
    var arr = std.json.Array.init(a);
    try arr.append(try deterministicConfig(a, "m1", "soy-m1", n));
    try arr.append(try deterministicConfig(a, "m2", "soy-m2", n));
    return .{ .array = arr };
}

// ---------- RouletteModel ----------

test "RouletteModel: model_name default 'roulette' y submodelos construidos" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const m = try roulette.RouletteModel.init(a, try twoModels(a, 1), null);
    const s = try m.serialize(a);
    try std.testing.expectEqualStrings(
        "minisweagent.models.extra.roulette.RouletteModel",
        helpers.str(s.object.get("info").?.object.get("config").?.object.get("model_type").?),
    );
    const cfg = s.object.get("info").?.object.get("config").?.object.get("model").?;
    try std.testing.expectEqualStrings("roulette", helpers.str(cfg.object.get("model_name").?));
    try std.testing.expectEqual(@as(usize, 2), cfg.object.get("model_kwargs").?.array.items.len);
}

test "RouletteModel: la respuesta lleva model_name del modelo elegido y n_calls cuenta" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const m = try roulette.RouletteModel.init(a, try twoModels(a, 10), null);
    var ib = exceptions.InterruptBuffer{};

    // cada respuesta viene de uno de los submodelos, con content coherente;
    // no se pinea CUÁL (elección aleatoria, no reproducible del upstream)
    var i: usize = 0;
    while (i < 10) : (i += 1) {
        const msg = try m.query(a, &[_]std.json.Value{}, &ib);
        const chosen = helpers.str(msg.object.get("model_name").?);
        if (std.mem.eql(u8, chosen, "m1")) {
            try std.testing.expectEqualStrings("soy-m1", helpers.str(msg.object.get("content").?));
        } else if (std.mem.eql(u8, chosen, "m2")) {
            try std.testing.expectEqualStrings("soy-m2", helpers.str(msg.object.get("content").?));
        } else {
            return error.UnexpectedModel;
        }
    }
    try std.testing.expectEqual(@as(u64, 10), m.nCalls());
}

test "RouletteModel: con un solo modelo la elección es siempre ese modelo" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var arr = std.json.Array.init(a);
    try arr.append(try deterministicConfig(a, "unico", "siempre", 3));
    const m = try roulette.RouletteModel.init(a, .{ .array = arr }, null);
    var ib = exceptions.InterruptBuffer{};
    var i: usize = 0;
    while (i < 3) : (i += 1) {
        const msg = try m.query(a, &[_]std.json.Value{}, &ib);
        try std.testing.expectEqualStrings("unico", helpers.str(msg.object.get("model_name").?));
    }
}

// ---------- InterleavingModel ----------

test "InterleavingModel: sequence null -> round-robin 0,1,0,1" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const m = try roulette.InterleavingModel.init(a, try twoModels(a, 4), null, null);
    var ib = exceptions.InterruptBuffer{};
    const expected = [_][]const u8{ "m1", "m2", "m1", "m2" };
    for (expected) |want| {
        const msg = try m.query(a, &[_]std.json.Value{}, &ib);
        try std.testing.expectEqualStrings(want, helpers.str(msg.object.get("model_name").?));
    }
    const s = try m.serialize(a);
    try std.testing.expectEqualStrings(
        "minisweagent.models.extra.roulette.InterleavingModel",
        helpers.str(s.object.get("info").?.object.get("config").?.object.get("model_type").?),
    );
    try std.testing.expectEqualStrings(
        "interleaving",
        helpers.str(s.object.get("info").?.object.get("config").?.object.get("model").?.object.get("model_name").?),
    );
}

test "InterleavingModel: sequence [1,1,0] cicla el patrón completo" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const seq = [_]i64{ 1, 1, 0 };
    const m = try roulette.InterleavingModel.init(a, try twoModels(a, 6), null, &seq);
    var ib = exceptions.InterruptBuffer{};
    // n_calls % len(sequence): 0,1,2,3,4,5 -> seq 1,1,0,1,1,0
    const expected = [_][]const u8{ "m2", "m2", "m1", "m2", "m2", "m1" };
    for (expected) |want| {
        const msg = try m.query(a, &[_]std.json.Value{}, &ib);
        try std.testing.expectEqualStrings(want, helpers.str(msg.object.get("model_name").?));
    }
}

// ---------- interface para el agente ----------

test "interface() expone el protocolo Model y template vars del config" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const m = try roulette.RouletteModel.init(a, try twoModels(a, 1), null);
    const iface = m.interface();
    const vars = try iface.getTemplateVars(a);
    try std.testing.expectEqualStrings("roulette", helpers.str(vars.object.get("model_name").?));
    try std.testing.expectEqual(@as(usize, 2), vars.object.get("model_kwargs").?.array.items.len);
}
