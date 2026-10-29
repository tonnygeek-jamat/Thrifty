//! CONTRATO unit:turn-aborted-marker — una cancelación deja contexto al modelo.
const std = @import("std");
const miniswe = @import("miniswe");
const litellm = miniswe.models.litellm;
const app_mod = miniswe.tui.app;
const testing = std.testing;

const SlowTransport = struct {
    in_flight: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    fn call(ctx: *anyopaque, alloc: std.mem.Allocator, req: litellm.Request) anyerror!litellm.Response {
        _ = alloc;
        const self: *@This() = @ptrCast(@alignCast(ctx));
        self.in_flight.store(true, .release);
        var waited: usize = 0;
        while (waited < 20_000) : (waited += 10) {
            if (req.cancel) |cancel| {
                if (cancel.load(.acquire)) return error.Aborted;
            }
            var threaded = std.Io.Threaded.init(std.heap.page_allocator, .{});
            std.Io.sleep(threaded.io(), std.Io.Duration.fromMilliseconds(10), .awake) catch {};
        }
        return error.Timeout;
    }
};

const CancelWhenInFlight = struct {
    transport: *SlowTransport,
    sent: bool = false,

    fn poll(ctx: *anyopaque) bool {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        if (self.transport.in_flight.load(.acquire)) {
            self.sent = true;
            return true;
        }
        return false;
    }
};

test "Esc durante el HTTP agrega el marcador de turno abortado" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var transport = SlowTransport{};
    const model = try litellm.LitellmModel.init(a, .{
        .model_name = "openai/fake",
        .cost_tracking = "ignore_errors",
    }, null, .{ .transport = .{ .ctx = &transport, .call = SlowTransport.call } });
    var hook = CancelWhenInFlight{ .transport = &transport };
    const app = try app_mod.ThriftyApp.init(a, .{
        .model = .{ .litellm = model },
        .cancel_hook = CancelWhenInFlight.poll,
    });
    defer app.deinit();
    app.opts.cancel_ctx = &hook;

    for ("espera") |byte| try app.ingestByte(byte);
    try app.ingestByte('\r');
    try testing.expect(hook.sent);

    const marker = app.messages.items[app.messages.items.len - 1];
    try testing.expectEqualStrings("user", marker.object.get("role").?.string);
    try testing.expectEqualStrings(app_mod.ThriftyApp.turn_aborted_context, marker.object.get("content").?.string);
    const extra = marker.object.get("extra").?.object;
    try testing.expectEqualStrings("UserInterruption", extra.get("interrupt_type").?.string);
}
