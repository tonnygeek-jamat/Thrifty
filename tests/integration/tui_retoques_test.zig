//! CONTRATO integration:tui-retoques — los tres retoques con piezas reales.
//!
//! ThriftyApp + modelo real por HTTP (servidor falso) + bash local: un turno
//! con un paso de herramienta y una respuesta final.
//! - Mientras el modelo piensa después de la herramienta, "• Thinking"
//!   tiene una fila en blanco encima (antes iba pegado a la salida).
//! - El header con el robot sale con el modelo y el cwd con `~`.
//! - /help lista la tabla del menú y "/q" + enter (el menú completa /quit)
//!   termina la sesión, sin pasar por "todavía no está cableado".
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
    \\        if turn[0] == 1:
    \\            msg = {"role": "assistant", "content": "Reviso el directorio.",
    \\                   "tool_calls": [{"id": "c1", "type": "function", "function": {
    \\                       "name": "bash", "arguments": json.dumps({"command": "echo salida-herramienta"})}}]}
    \\            finish = "tool_calls"
    \\        else:
    \\            msg = {"role": "assistant", "content": "listo-final"}
    \\            finish = "stop"
    \\        resp = {"id": "x", "object": "chat.completion", "created": 0, "model": "fake",
    \\                "choices": [{"index": 0, "message": msg, "finish_reason": finish}],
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

const ThinkingRow = struct { row: usize, gap: bool };

/// La primera fila "Thinking" que la banda pinta después de `from`, y si la
/// fila de encima salió vacía justo antes (CUP + EL sin texto).
fn thinkingRowAfter(wire: []const u8, from: usize) ?ThinkingRow {
    const at = std.mem.indexOfPos(u8, wire, from, "Thinking") orelse return null;
    const head_end = std.mem.lastIndexOf(u8, wire[0..at], ";1H\x1b[2K") orelse return null;
    const esc = std.mem.lastIndexOf(u8, wire[0..head_end], "\x1b[") orelse return null;
    const row = std.fmt.parseInt(usize, wire[esc + 2 .. head_end], 10) catch return null;
    var buf: [32]u8 = undefined;
    const gap_head = std.fmt.bufPrint(&buf, "\x1b[{d};1H\x1b[2K", .{row - 1}) catch return null;
    return .{ .row = row, .gap = std.mem.endsWith(u8, wire[0..esc], gap_head) };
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

test "turno con herramienta: aire sobre Thinking, header con robot, /help y /q" {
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
    const script = try std.fmt.allocPrint(alloc, "{s}/srv_retoques.py", .{dir});
    try helpers.writeFile(alloc, script, SERVER_SCRIPT);
    var server = try std.process.spawn(io, .{
        .argv = &.{ "python3", script, "18823" },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    defer server.kill(io);
    const base = "http://127.0.0.1:18823";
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
        .env = .{ .local = try miniswe.environments.local.LocalEnvironment.init(alloc, .{ .cwd = dir }) },
        .cwd = dir,
        .home = repo,
        .rows = 30,
        .cols = 100,
        .step_limit = 0,
        .tool_rows = .detailed,
        .welcome_art = true,
        .frame_sink = .{ .ctx = &wire_sink, .write = WireSink.write },
    });
    defer app.deinit();

    // Header: robot, modelo y el cwd relativo a `home` con ~.
    const header = try app.transcriptTextForTesting(alloc);
    try testing.expect(std.mem.indexOf(u8, header, "▗▄████▄▖") != null);
    try testing.expect(std.mem.indexOf(u8, header, "openai/fake") != null);
    try testing.expect(std.mem.indexOf(u8, header, "~/.zig-cache/tmp/") != null);

    try submit(app, "revisa");
    const wire = wire_sink.bytes.items;
    try testing.expect(std.mem.indexOf(u8, wire, "listo-final") != null);
    // Después de la salida de la herramienta, el label lleva su fila de aire.
    const out_at = std.mem.lastIndexOf(u8, wire, "salida-herramienta") orelse return error.NoToolOutput;
    const row = thinkingRowAfter(wire, out_at) orelse return error.NoThinkingAfterTool;
    try testing.expect(row.gap);

    // /help: la tabla del menú, sin consultar al modelo.
    try submit(app, "/help");
    const t = try app.transcriptTextForTesting(alloc);
    for (tui.slash_commands.thrifty_commands.slash_specs) |spec| {
        try testing.expect(std.mem.indexOf(u8, t, spec.help_entry.?) != null);
    }
    // "/q" + enter: el menú completa /quit y la sesión termina.
    try submit(app, "/q");
    try testing.expect(app.exitRequested());
    const after = try app.transcriptTextForTesting(alloc);
    try testing.expect(std.mem.indexOf(u8, after, "todavía no está cableado") == null);
}
