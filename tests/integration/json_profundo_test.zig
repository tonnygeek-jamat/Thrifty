//! CONTRATO integration:json-profundo — el guard corta una respuesta anidada
//! antes de que el historial y la sesión la serialicen.
const std = @import("std");
const miniswe = @import("miniswe");

const tui = miniswe.tui;
const litellm = miniswe.models.litellm;

const FakeTransport = struct {
    body: []const u8,

    fn call(ctx: *anyopaque, alloc: std.mem.Allocator, req: litellm.Request) anyerror!litellm.Response {
        _ = req;
        const self: *FakeTransport = @ptrCast(@alignCast(ctx));
        return .{ .status = 200, .body = try alloc.dupe(u8, self.body) };
    }

    fn transport(self: *FakeTransport) litellm.Transport {
        return .{ .ctx = self, .call = call };
    }
};

fn noopSleep(ctx: ?*anyopaque, seconds: f64) void {
    _ = ctx;
    _ = seconds;
}

test "una respuesta demasiado profunda cierra el turno y persiste sin panic" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const sessions_dir = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}/sessions", .{tmp.sub_path[0..]});

    var body: std.ArrayList(u8) = .empty;
    try body.appendSlice(alloc, "{\"deep\":");
    for (0..300) |_| try body.append(alloc, '[');
    for (0..300) |_| try body.append(alloc, ']');
    try body.appendSlice(alloc, "}");

    const transport = try alloc.create(FakeTransport);
    transport.* = .{ .body = body.items };
    const model = try litellm.LitellmModel.init(alloc, .{
        .model_name = "openai/fake",
        .cost_tracking = "ignore_errors",
        .search_tool = .bash,
    }, null, .{ .transport = transport.transport(), .sleep_fn = noopSleep });

    var app = try tui.app.ThriftyApp.init(alloc, .{
        .cwd = "/tmp",
        .cols = 120,
        .rows = 24,
        .sessions_dir = sessions_dir,
        .model = model.interface(),
    });
    defer app.deinit();

    for ("hola") |b| try app.ingestByte(b);
    try app.ingestByte('\r');

    try std.testing.expect(std.mem.indexOf(u8, model.lastProviderErrorText(), "more than 64 nesting levels") != null);
    var frame = try app.renderFooter();
    defer frame.deinit(alloc);
    for (frame.rows.items) |row| try std.testing.expect(std.mem.indexOf(u8, row.text.items, "panic:") == null);
}
