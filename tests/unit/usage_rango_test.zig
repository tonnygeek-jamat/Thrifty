//! CONTRATO unit:usage-rango — contadores absurdos de `usage` no tumban la
//! TUI ni el footer.
//!
//! El proveedor puede devolver un float enorme, un entero mayor que i64 o
//! sesiones viejas restauradas con contadores saturados. Ninguno de esos
//! valores es motivo para hacer `@intFromFloat`/`@intCast` fuera de rango.
const std = @import("std");
const miniswe = @import("miniswe");
const helpers = @import("test_helpers");

const litellm = miniswe.models.litellm;
const usage_tokens = miniswe.models.usage_tokens;
const render = miniswe.tui.render;
const app_mod = miniswe.tui.app;
const exceptions = miniswe.exceptions;
const testing = std.testing;

fn parse(a: std.mem.Allocator, src: []const u8) !std.json.Value {
    return helpers.parseJson(a, src);
}

fn userMessages(a: std.mem.Allocator) ![]const std.json.Value {
    var user: std.json.ObjectMap = .empty;
    try user.put(a, "role", .{ .string = "user" });
    try user.put(a, "content", .{ .string = "hola" });
    const out = try a.alloc(std.json.Value, 1);
    out[0] = .{ .object = user };
    return out;
}

const HugeUsageChat =
    \\{"id":"x","object":"chat.completion","choices":[{"index":0,
    \\ "message":{"role":"assistant","content":"hecho","tool_calls":[{"id":"c1","type":"function",
    \\ "function":{"name":"bash","arguments":"{\"command\":\"true\"}"}}]},
    \\ "finish_reason":"tool_calls"}],
    \\ "usage":{"prompt_tokens":1e19,"completion_tokens":10000000000000000000}}
;

const FakeTransport = struct {
    body: []const u8,

    fn call(ctx: *anyopaque, alloc: std.mem.Allocator, req: litellm.Request) anyerror!litellm.Response {
        _ = req;
        const self: *FakeTransport = @ptrCast(@alignCast(ctx));
        return .{ .status = 200, .body = try alloc.dupe(u8, self.body) };
    }

    fn runtime(self: *FakeTransport) litellm.Runtime {
        return .{ .transport = .{ .ctx = self, .call = call } };
    }
};

test "normalize clampa contadores fuera de rango y conserva los cordura" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const huge_float = usage_tokens.normalize(try parse(a, "{\"prompt_tokens\":1e19,\"completion_tokens\":1e19}"));
    try testing.expectEqual(usage_tokens.max_sane_tokens, huge_float.prompt);
    try testing.expectEqual(usage_tokens.max_sane_tokens, huge_float.completion);

    const huge_string = usage_tokens.normalize(try parse(a, "{\"prompt_tokens\":10000000000000000000}"));
    try testing.expectEqual(usage_tokens.max_sane_tokens, huge_string.prompt);

    const sane = usage_tokens.normalize(try parse(a, "{\"prompt_tokens\":200000000000}"));
    try testing.expectEqual(@as(u64, 200_000_000_000), sane.prompt);

    const negative = usage_tokens.normalize(try parse(a, "{\"prompt_tokens\":-5}"));
    try testing.expectEqual(@as(u64, 0), negative.prompt);
}

test "intOf satura floats en lugar de hacer undefined intFromFloat" {
    const huge = litellm.intOf(.{ .float = 1e19 });
    try testing.expect(huge != null);
    try testing.expectEqual(std.math.maxInt(i64), huge.?);

    const normal = litellm.intOf(.{ .float = 12 });
    try testing.expectEqual(@as(i64, 12), normal.?);
}

test "LitellmModel persiste usage enorme sin panic y con tope de cordura" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var ft = FakeTransport{ .body = HugeUsageChat };
    const m = try litellm.LitellmModel.init(a, .{
        .model_name = "openai/fake",
        .cost_tracking = "ignore_errors",
        .search_tool = .bash,
    }, null, ft.runtime());
    var ib = exceptions.InterruptBuffer{};
    const msg = try m.query(a, try userMessages(a), &ib);

    const extra = msg.object.get("extra") orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(i64, @intCast(usage_tokens.max_sane_tokens)), extra.object.get("prompt_tokens").?.integer);
    try testing.expectEqual(@as(i64, @intCast(usage_tokens.max_sane_tokens)), extra.object.get("completion_tokens").?.integer);
}

test "footer y porcentajes saturan aritmética en vez de desbordar" {
    var out: [128]u8 = undefined;
    const badge = render.buildUsageBadge(.{
        .context_used = std.math.maxInt(u64),
        .context_total = 1_000_000,
    }, 100, &out);
    try testing.expect(std.mem.indexOf(u8, badge, "100%") != null);

    var compact: [24]u8 = undefined;
    _ = render.compactTokenCount(std.math.maxInt(u64), &compact);

    const totals = app_mod.ThriftyApp.TokenTotals{
        .prompt = std.math.maxInt(u64),
        .completion = std.math.maxInt(u64),
        .cached = std.math.maxInt(u64),
        .cache_miss = std.math.maxInt(u64),
    };
    // Aquí `uncached` también está saturado, así que la mitad cacheada es
    // exactamente 50%; lo importante es que la división no desborda.
    try testing.expectEqual(@as(u8, 50), totals.hitPercent().?);
}
