//! CONTRATO integration:usage-rango — un `usage` absurdo atraviesa modelo,
//! historial, agregación y footer sin panic.
const std = @import("std");
const miniswe = @import("miniswe");
const helpers = @import("test_helpers");

const tui = miniswe.tui;
const litellm = miniswe.models.litellm;

const HugeUsage =
    \\{"id":"chatcmpl-range","object":"chat.completion","created":0,"model":"fake",
    \\ "choices":[{"index":0,"message":{"role":"assistant","content":"corro",
    \\   "tool_calls":[{"id":"c1","type":"function","function":{"name":"bash",
    \\     "arguments":"{\"command\":\"true\"}"}}]},
    \\   "finish_reason":"tool_calls"}],
    \\ "usage":{"prompt_tokens":1e19,"completion_tokens":10000000000000000000,
    \\   "prompt_tokens_details":{"cached_tokens":1e18}}}
;

const FakeTransport = struct {
    fn call(ctx: *anyopaque, alloc: std.mem.Allocator, req: litellm.Request) anyerror!litellm.Response {
        _ = req;
        const self: *FakeTransport = @ptrCast(@alignCast(ctx));
        return .{ .status = 200, .body = try alloc.dupe(u8, self.body) };
    }

    body: []const u8 = HugeUsage,

    fn transport(self: *FakeTransport) litellm.Transport {
        return .{ .ctx = self, .call = call };
    }
};

fn noopSleep(ctx: ?*anyopaque, seconds: f64) void {
    _ = ctx;
    _ = seconds;
}

test "usage fuera de rango termina el turno y se pinta sin panic" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const transport = try alloc.create(FakeTransport);
    transport.* = .{};
    const model = try litellm.LitellmModel.init(alloc, .{
        .model_name = "openai/fake",
        .cost_tracking = "ignore_errors",
        .search_tool = .bash,
    }, null, .{ .transport = transport.transport(), .sleep_fn = noopSleep });

    var app = try tui.app.ThriftyApp.init(alloc, .{
        .cwd = "/tmp",
        .step_limit = 1,
        .cols = 120,
        .rows = 24,
        .context_window = 1_000_000,
        .model = model.interface(),
        .env = .{ .local = try miniswe.environments.local.LocalEnvironment.init(alloc, .{ .cwd = "/tmp" }) },
    });
    defer app.deinit();

    for ("hola") |b| try app.ingestByte(b);
    try app.ingestByte('\r');

    const totals = app.cumulativeTokens();
    try std.testing.expectEqual(@as(u64, 1_000_000_000_000), totals.prompt);
    try std.testing.expectEqual(@as(u64, 1_000_000_000_000), totals.completion);
    try std.testing.expectEqual(@as(u64, 1_000_000_000_000), totals.cached);

    var frame = try app.renderFooter();
    defer frame.deinit(alloc);
    for (frame.rows.items) |row| {
        try std.testing.expect(std.mem.indexOf(u8, row.text.items, "panic:") == null);
    }
}
