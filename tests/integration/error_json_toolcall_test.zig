//! CONTRATO integration:error-json-toolcall — el diagnóstico con línea y
//! columna llega al historial real que la TUI realimenta al modelo.
const std = @import("std");
const miniswe = @import("miniswe");

const tui = miniswe.tui;
const litellm = miniswe.models.litellm;

const BrokenArgsChat =
    \\{"id":"chatcmpl-broken","object":"chat.completion","created":0,"model":"fake",
    \\ "choices":[{"index":0,"message":{"role":"assistant","content":"corro",
    \\   "tool_calls":[{"id":"c1","type":"function","function":{"name":"bash",
    \\     "arguments":"{\"command\": \"echo broken"}}]},
    \\   "finish_reason":"tool_calls"}]}
;

const FakeTransport = struct {
    fn call(ctx: *anyopaque, alloc: std.mem.Allocator, req: litellm.Request) anyerror!litellm.Response {
        _ = req;
        const self: *FakeTransport = @ptrCast(@alignCast(ctx));
        return .{ .status = 200, .body = try alloc.dupe(u8, self.body) };
    }

    body: []const u8 = BrokenArgsChat,

    fn transport(self: *FakeTransport) litellm.Transport {
        return .{ .ctx = self, .call = call };
    }
};

fn noopSleep(ctx: ?*anyopaque, seconds: f64) void {
    _ = ctx;
    _ = seconds;
}

test "el FormatError realimentado conserva línea y columna del JSON roto" {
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
        .cols = 120,
        .rows = 24,
        .format_error_limit = 1,
        .model = model.interface(),
    });
    defer app.deinit();

    for ("hola") |b| try app.ingestByte(b);
    try app.ingestByte('\r');

    var found = false;
    for (app.messages.items) |m| {
        if (m != .object) continue;
        const content = m.object.get("content") orelse continue;
        if (content != .string) continue;
        if (std.mem.indexOf(u8, content.string, "line 1 column 25 (char 24)") != null) {
            found = true;
            break;
        }
    }
    try std.testing.expect(found);

    var frame = try app.renderFooter();
    defer frame.deinit(alloc);
    for (frame.rows.items) |row| try std.testing.expect(std.mem.indexOf(u8, row.text.items, "panic:") == null);
}
