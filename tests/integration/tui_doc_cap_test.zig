//! CONTRATO integration:tui-doc-cap — una conversación que pasa el tope de
//! bytes del transcript sigue pintando bien.
//!
//! ThriftyApp + modelo real por HTTP contra un servidor falso que contesta
//! ~12 KiB por turno. El tope del documento baja a 48 KiB (mismo código,
//! números chicos: el unitario cubre el tope real) y doce turnos lo pasan
//! tres veces; es la ruta del panic real: submitText → paintFrame →
//! emitInlineAppend con `inline_doc_emitted` más allá del final. Cada
//! respuesta debe llegar al wire completa, una sola vez y en orden.
const std = @import("std");
const builtin = @import("builtin");
const helpers = @import("test_helpers");
const miniswe = @import("miniswe");
const tui = miniswe.tui;
const litellm = miniswe.models.litellm;
const testing = std.testing;

const SERVER_SCRIPT =
    \\import http.server, json, sys
    \\port = int(sys.argv[1])
    \\turn = [0]
    \\class H(http.server.BaseHTTPRequestHandler):
    \\    def log_message(self, *a): pass
    \\    def do_GET(self):
    \\        self.send_response(200); self.send_header("Content-Length", "2"); self.end_headers(); self.wfile.write(b"ok")
    \\    def do_POST(self):
    \\        self.rfile.read(int(self.headers.get("Content-Length", 0)))
    \\        turn[0] += 1
    \\        t = turn[0]
    \\        paras = ["r%02d-p%03d %s" % (t, i, "palabra " * 30) for i in range(40)]
    \\        content = "\n\n".join(paras) + "\n\nFIN-r%02d" % t
    \\        resp = {"id": "x", "object": "chat.completion", "created": 0, "model": "fake",
    \\                "choices": [{"index": 0, "message": {"role": "assistant", "content": content}, "finish_reason": "stop"}],
    \\                "usage": {"prompt_tokens": 10, "completion_tokens": 5}}
    \\        data = json.dumps(resp).encode()
    \\        self.send_response(200); self.send_header("Content-Type", "application/json")
    \\        self.send_header("Content-Length", str(len(data))); self.end_headers(); self.wfile.write(data)
    \\http.server.ThreadingHTTPServer(("127.0.0.1", port), H).serve_forever()
;

const supports_shell = switch (builtin.target.os.tag) {
    .linux, .macos => true,
    else => false,
};

const paragraphs: usize = 40;

/// Los marcadores "rTT-pPPP " en el orden en que aparecen en el wire (una
/// sola pasada: el wire pesa megas y el test corre en Debug).
fn paragraphMarkers(alloc: std.mem.Allocator, wire: []const u8) ![]const [2]usize {
    var out: std.ArrayList([2]usize) = .empty;
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, wire, i, "-p")) |at| {
        i = at + 2;
        if (at < 3 or at + 6 > wire.len or wire[at - 3] != 'r' or wire[at + 5] != ' ') continue;
        const t = std.fmt.parseInt(usize, wire[at - 2 .. at], 10) catch continue;
        const p = std.fmt.parseInt(usize, wire[at + 2 .. at + 5], 10) catch continue;
        try out.append(alloc, .{ t, p });
    }
    return out.items;
}

fn submit(app: *tui.app.ThriftyApp, text: []const u8) !void {
    for (text) |b| try app.ingestByte(b);
    try app.ingestByte('\r');
}

const WireSink = struct {
    bytes: std.ArrayList(u8) = .empty,

    fn write(ctx: *anyopaque, chunk: []const u8) void {
        const self: *WireSink = @ptrCast(@alignCast(ctx));
        self.bytes.appendSlice(testing.allocator, chunk) catch {};
    }
};

test "doce turnos grandes pasan el tope del documento sin panic ni líneas perdidas" {
    if (!supports_shell) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var threaded = std.Io.Threaded.init(alloc, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const repo = try std.process.currentPathAlloc(io, alloc);
    const dir = try std.fmt.allocPrint(alloc, "{s}/.zig-cache/tmp/{s}", .{ repo, tmp.sub_path[0..] });
    const script = try std.fmt.allocPrint(alloc, "{s}/srv_big.py", .{dir});
    try helpers.writeFile(alloc, script, SERVER_SCRIPT);
    var server = try std.process.spawn(io, .{
        .argv = &.{ "python3", script, "18821" },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    defer server.kill(io);
    const base = "http://127.0.0.1:18821";
    var ready = false;
    var tries: usize = 0;
    while (tries < 200 and !ready) : (tries += 1) {
        if (miniswe.httpclient.get(alloc, base ++ "/ok", .{})) |r| {
            ready = r.status == 200;
        } else |_| std.Io.sleep(io, std.Io.Duration.fromMilliseconds(50), .awake) catch {};
    }
    if (!ready) return error.ServerNotReady;

    var env = try helpers.makeEnv(alloc, &.{
        .{ "OPENAI_API_BASE", base },
        .{ "OPENAI_API_KEY", "fake-key" },
    });
    var base_cfg: std.json.ObjectMap = .empty;
    try base_cfg.put(alloc, "cost_tracking", .{ .string = "ignore_errors" });
    const cfg: std.json.Value = .{ .object = base_cfg };
    const model = try miniswe.models.getModel(alloc, "openai/fake", &cfg, &env, .{});
    switch (model) {
        .litellm => |m| m.runtime = litellm.defaultRuntime(),
        .litellm_textbased => |m| m.inner.runtime = litellm.defaultRuntime(),
        else => {},
    }
    var wire_sink = WireSink{};
    defer wire_sink.bytes.deinit(testing.allocator);
    const app = try tui.app.ThriftyApp.init(alloc, .{
        .model = model,
        .model_name = "openai/fake",
        .model_label = "openai/fake",
        .rows = 40,
        .cols = 110,
        // Sin tope de pasos: el default (10) cortaría antes del turno 11.
        .step_limit = 0,
        .frame_sink = .{ .ctx = &wire_sink, .write = WireSink.write },
    });
    defer app.deinit();
    app.shell.max_transcript_bytes = 48 * 1024;

    const turns: usize = 12;
    var t: usize = 1;
    while (t <= turns) : (t += 1) {
        try submit(app, try std.fmt.allocPrint(alloc, "turno {d}", .{t}));
        try testing.expect(app.inlineDocEmittedForTesting() <= app.shell.transcript.items.len);
        try testing.expect(app.shell.transcript.items.len <= app.shell.max_transcript_bytes);
    }

    // Cada párrafo de cada respuesta llegó al wire una vez y en orden.
    const wire = wire_sink.bytes.items;
    const seen = try paragraphMarkers(alloc, wire);
    try testing.expectEqual(turns * paragraphs, seen.len);
    for (seen, 0..) |m, k| {
        try testing.expectEqual(k / paragraphs + 1, m[0]);
        try testing.expectEqual(k % paragraphs, m[1]);
    }
    t = 1;
    while (t <= turns) : (t += 1) {
        const fin = try std.fmt.allocPrint(alloc, "FIN-r{d:0>2}", .{t});
        try testing.expectEqual(@as(usize, 1), std.mem.count(u8, wire, fin));
    }
}
