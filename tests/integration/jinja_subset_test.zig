//! CONTRATO integration:jinja-subset — comentarios/filtros y fallback cuando
//! una rama del template del usuario falla solo en runtime.
const std = @import("std");
const miniswe = @import("miniswe");

const tui = miniswe.tui;
const litellm = miniswe.models.litellm;

const ToolCallOk =
    \\{"id":"chatcmpl-tool","object":"chat.completion","created":0,"model":"fake",
    \\ "choices":[{"index":0,"message":{"role":"assistant","content":"",
    \\   "tool_calls":[{"id":"c1","type":"function","function":{"name":"bash",
    \\     "arguments":"{\"command\": \"echo hola\"}"}}]},
    \\   "finish_reason":"tool_calls"}]}
;

const Final =
    \\{"id":"chatcmpl-final","object":"chat.completion","created":0,"model":"fake",
    \\ "choices":[{"index":0,"message":{"role":"assistant","content":"LISTO"},
    \\   "finish_reason":"stop"}]}
;

const FakeTransport = struct {
    first: bool = true,
    calls: usize = 0,

    fn call(ctx: *anyopaque, alloc: std.mem.Allocator, req: litellm.Request) anyerror!litellm.Response {
        _ = req;
        const self: *FakeTransport = @ptrCast(@alignCast(ctx));
        self.calls += 1;
        const body = if (self.first) ToolCallOk else Final;
        self.first = false;
        return .{ .status = 200, .body = try alloc.dupe(u8, body) };
    }

    fn transport(self: *FakeTransport) litellm.Transport {
        return .{ .ctx = self, .call = call };
    }
};

fn noopSleep(ctx: ?*anyopaque, seconds: f64) void {
    _ = ctx;
    _ = seconds;
}

fn makeApp(alloc: std.mem.Allocator, transport: *FakeTransport, observation: []const u8) !*tui.app.ThriftyApp {
    const model = try litellm.LitellmModel.init(alloc, .{
        .model_name = "openai/fake",
        .cost_tracking = "ignore_errors",
        .search_tool = .bash,
        .observation_template = observation,
    }, null, .{ .transport = transport.transport(), .sleep_fn = noopSleep });
    return tui.app.ThriftyApp.init(alloc, .{
        .cwd = "/tmp",
        .cols = 120,
        .rows = 24,
        .env = .{ .local = try miniswe.environments.local.LocalEnvironment.init(alloc, .{}) },
        .model = model.interface(),
    });
}

fn runTurn(app: *tui.app.ThriftyApp) !void {
    for ("hola") |b| try app.ingestByte(b);
    try app.ingestByte('\r');
}

fn toolContents(alloc: std.mem.Allocator, app: *tui.app.ThriftyApp) ![]const []const u8 {
    var found: std.ArrayList([]const u8) = .empty;
    for (app.messages.items) |message| {
        if (message != .object) continue;
        const role = message.object.get("role") orelse continue;
        if (role != .string or !std.mem.eql(u8, role.string, "tool")) continue;
        const content = message.object.get("content") orelse continue;
        if (content != .string) continue;
        try found.append(alloc, content.string);
    }
    return found.items;
}

test "jinja-subset: comentarios y trim llegan limpios al mensaje tool" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var transport = FakeTransport{};
    var app = try makeApp(alloc, &transport, "{# nota #}<rc>{{ output.returncode }}</rc><output>{{ output.output | trim }}</output>");
    defer app.deinit();
    try runTurn(app);
    const contents = try toolContents(alloc, app);
    try std.testing.expectEqual(@as(usize, 1), contents.len);
    try std.testing.expectEqualStrings("<rc>0</rc><output>hola</output>", contents[0]);
    try std.testing.expect(std.mem.indexOf(u8, contents[0], "{#") == null);
}

test "jinja-subset: fallo runtime deja salida cruda sin tool call huérfano" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var transport = FakeTransport{};
    var app = try makeApp(
        alloc,
        &transport,
        "{{ output.nope }}",
    );
    defer app.deinit();
    try runTurn(app);

    var saw_fallback = false;
    for (app.messages.items) |message| {
        if (message != .object) continue;
        const role = message.object.get("role") orelse continue;
        if (role != .string) continue;
        if (std.mem.eql(u8, role.string, "tool")) {
            const id = message.object.get("tool_call_id") orelse continue;
            const content = message.object.get("content") orelse continue;
            saw_fallback = std.mem.eql(u8, id.string, "c1") and
                std.mem.indexOf(u8, content.string, "hola") != null and
                std.mem.indexOf(u8, content.string, "observation_template failed") != null;
        }
        if (std.mem.eql(u8, role.string, "assistant")) {
            const content = message.object.get("content") orelse continue;
            _ = content;
        }
    }
    try std.testing.expect(saw_fallback);
    try std.testing.expectEqual(@as(usize, 2), transport.calls);
    const transcript = try app.transcriptTextForTesting(alloc);
    try std.testing.expect(std.mem.indexOf(u8, transcript, "LISTO") != null);
}
