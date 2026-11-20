//! CONTRATO integration:tui-composer-turno — el composer activo durante un
//! request HTTP real edita con atajos y Enter produce steering, no un turno nuevo.
const std = @import("std");
const builtin = @import("builtin");
const helpers = @import("test_helpers");
const miniswe = @import("miniswe");
const tui = miniswe.tui;
const litellm = miniswe.models.litellm;
const testing = std.testing;

const supports_shell = switch (builtin.target.os.tag) {
    .linux, .macos => true,
    else => false,
};

const SERVER_SCRIPT =
    \\import http.server, json, sys, time
    \\port, log = int(sys.argv[1]), sys.argv[2]
    \\class H(http.server.BaseHTTPRequestHandler):
    \\    def log_message(self, *a): pass
    \\    def do_GET(self):
    \\        self.send_response(200); self.send_header("Content-Length", "2"); self.end_headers(); self.wfile.write(b"ok")
    \\    def do_POST(self):
    \\        raw = self.rfile.read(int(self.headers.get("Content-Length", 0)))
    \\        body = json.loads(raw)
    \\        with open(log, "a") as f: f.write(json.dumps(body) + "\n")
    \\        last = body["messages"][-1]
    \\        text = last.get("content") or ""
    \\        if "COMPOSER-TURNO" in text:
    \\            time.sleep(0.4)
    \\            msg = {"role":"assistant","content":None,"tool_calls":[{"id":"c1","type":"function",
    \\                "function":{"name":"bash","arguments":"{\"command\":\"echo hola\"}"}}]}
    \\            finish = "tool_calls"
    \\        elif "user_steering" in text:
    \\            msg, finish = {"role":"assistant","content":"FIN-STEER-COMPOSER"}, "stop"
    \\        else:
    \\            msg, finish = {"role":"assistant","content":"FIN"}, "stop"
    \\        resp = {"id":"x","object":"chat.completion","created":0,"model":"fake",
    \\            "choices":[{"index":0,"message":msg,"finish_reason":finish}],
    \\            "usage":{"prompt_tokens":10,"completion_tokens":5}}
    \\        data = json.dumps(resp).encode()
    \\        self.send_response(200); self.send_header("Content-Type","application/json")
    \\        self.send_header("Content-Length",str(len(data))); self.end_headers(); self.wfile.write(data)
    \\http.server.ThreadingHTTPServer(("127.0.0.1", port), H).serve_forever()
;

const TypeWhenRequest = struct {
    app: *tui.app.ThriftyApp = undefined,
    sent: bool = false,
    polls: usize = 0,

    fn poll(ctx: *anyopaque) bool {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        if (self.sent) return false;
        if (!self.app.query_pending.load(.acquire)) return false;
        self.polls += 1;
        if (self.polls < 4) return false;
        self.sent = true;
        // El último Enter, con el composer ya vacío, es «enviar ya» (#59).
        self.app.handleTurnInput("uno\x1b\rdos\x01X\r\r");
        return false;
    }
};

test "el composer en turno edita y su Enter viaja como steering real" {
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
    const script = try std.fmt.allocPrint(alloc, "{s}/srv.py", .{dir});
    const log = try std.fmt.allocPrint(alloc, "{s}/bodies.jsonl", .{dir});
    try helpers.writeFile(alloc, script, SERVER_SCRIPT);
    var server = try std.process.spawn(io, .{
        .argv = &.{ "python3", script, "20427", log },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    defer server.kill(io);
    var ready = false;
    var tries: usize = 0;
    while (tries < 200 and !ready) : (tries += 1) {
        if (miniswe.httpclient.get(alloc, "http://127.0.0.1:20427/ok", .{})) |r| {
            ready = r.status == 200;
        } else |_| std.Io.sleep(io, std.Io.Duration.fromMilliseconds(50), .awake) catch {};
    }
    if (!ready) return error.ServerNotReady;

    const env = try alloc.create(helpers.EnvMap);
    env.* = try helpers.makeEnv(alloc, &.{
        .{ "OPENAI_API_BASE", "http://127.0.0.1:20427/v1" },
        .{ "OPENAI_API_KEY", "fake-key" },
    });
    const model = try litellm.LitellmModel.init(alloc, .{
        .model_name = "openai/fake",
        .cost_tracking = "ignore_errors",
        .search_tool = .bash,
    }, env, litellm.defaultRuntime());
    const app = try tui.app.ThriftyApp.init(alloc, .{
        .model = model.interface(),
        .cwd = dir,
        .env = .{ .local = try miniswe.environments.local.LocalEnvironment.init(alloc, .{ .cwd = dir, .timeout = 30 }) },
        .rows = 30,
        .cols = 100,
    });
    defer app.deinit();
    var hook = TypeWhenRequest{ .app = app };
    app.opts.cancel_hook = TypeWhenRequest.poll;
    app.opts.cancel_ctx = &hook;

    for ("COMPOSER-TURNO") |byte| try app.ingestByte(byte);
    try app.ingestByte('\r');

    try testing.expect(hook.sent);
    const bodies = try helpers.readFileAlloc(alloc, log);
    try testing.expect(std.mem.indexOf(u8, bodies, "<user_steering>") != null);
    try testing.expect(std.mem.indexOf(u8, bodies, "uno\\n") != null);
    const transcript = try app.transcriptTextForTesting(alloc);
    try testing.expect(std.mem.indexOf(u8, transcript, "FIN-STEER-COMPOSER") != null);
}
