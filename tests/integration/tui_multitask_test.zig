//! CONTRATO integration:tui-multitask — un paso con varias lecturas, con
//! piezas reales: ThriftyApp + modelo HTTP + bash local, contra un servidor
//! falso que pide tres lecturas en una sola respuesta.
//!
//! - Con multitask las lecturas corren A LA VEZ. Dos de ellas leen FIFOs que
//!   el test solo escribe cuando ambos tienen lector abierto al mismo tiempo:
//!   en serie eso no pasa nunca (la compuerta se rinde a los 5 s y lo dice).
//! - Cada resultado vuelve a su tool_call, en el orden del modelo.
//! - El request no lleva `parallel_tool_calls` (como fx, solo xAI lo recibe).
//! - Con multitask apagado las mismas lecturas van en serie.
const std = @import("std");
const builtin = @import("builtin");
const helpers = @import("test_helpers");
const miniswe = @import("miniswe");
const tui = miniswe.tui;
const litellm = miniswe.models.litellm;
const testing = std.testing;

/// argv: puerto, log de requests, JSON con los comandos de la 1ª respuesta.
const SERVER_SCRIPT =
    \\import http.server, json, sys
    \\port, log, cmds_path = int(sys.argv[1]), sys.argv[2], sys.argv[3]
    \\CMDS = json.load(open(cmds_path))
    \\class H(http.server.BaseHTTPRequestHandler):
    \\    protocol_version = "HTTP/1.1"
    \\    def log_message(self, *a): pass
    \\    def do_GET(self):
    \\        self.send_response(200); self.send_header("Content-Length", "2"); self.end_headers(); self.wfile.write(b"ok")
    \\    def reply(self, msg, finish):
    \\        data = json.dumps({"id": "x", "object": "chat.completion", "created": 0, "model": "fake",
    \\            "choices": [{"index": 0, "message": msg, "finish_reason": finish}],
    \\            "usage": {"prompt_tokens": 10, "completion_tokens": 5}}).encode()
    \\        self.send_response(200); self.send_header("Content-Type", "application/json")
    \\        self.send_header("Content-Length", str(len(data))); self.end_headers(); self.wfile.write(data)
    \\    def do_POST(self):
    \\        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))))
    \\        with open(log, "a") as f:
    \\            f.write(json.dumps(body) + "\n")
    \\        if body["messages"][-1].get("role") == "tool":
    \\            return self.reply({"role": "assistant", "content": "listo-multitask"}, "stop")
    \\        calls = [{"id": "c%d" % i, "type": "function",
    \\                  "function": {"name": "bash", "arguments": json.dumps({"command": c})}}
    \\                 for i, c in enumerate(CMDS)]
    \\        return self.reply({"role": "assistant", "content": "", "tool_calls": calls}, "tool_calls")
    \\http.server.ThreadingHTTPServer(("127.0.0.1", port), H).serve_forever()
;

const supports_shell = switch (builtin.target.os.tag) {
    .linux, .macos => true,
    else => false,
};

fn neverCancel(_: *anyopaque) bool {
    return false;
}

fn submit(app: *tui.app.ThriftyApp, text: []const u8) !void {
    for (text) |b| try app.ingestByte(b);
    try app.ingestByte('\r');
}

fn expectContains(haystack: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, haystack, needle) == null) {
        std.debug.print("\n--- no se encontró: «{s}»\n--- en:\n{s}\n", .{ needle, haystack[haystack.len -| 6000..] });
        return error.TestExpectedContains;
    }
}

fn sleepMs(ms: i64) void {
    var t = std.Io.Threaded.init(std.heap.page_allocator, .{});
    std.Io.sleep(t.io(), std.Io.Duration.fromMilliseconds(ms), .awake) catch {};
}

extern "c" fn mkfifo(path: [*:0]const u8, mode: std.c.mode_t) c_int;

fn nowMs() i64 {
    const ts = std.Io.Clock.awake.now(std.testing.io);
    return @intCast(@divTrunc(ts.nanoseconds, std.time.ns_per_ms));
}

/// Compuerta de dos FIFOs. Abre cada uno para escribir apenas tiene lector
/// (con O_NONBLOCK falla si no hay) y lo RETIENE sin escribir: su lector
/// sigue esperando. Si llega a retener los dos, los dos lectores estaban
/// abiertos a la vez; entonces los suelta. Si en 5 s no pasa (una corrida en
/// serie), se rinde: suelta cada lector en cuanto aparece.
const FifoGate = struct {
    paths: [2][:0]const u8,
    both_open: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    const waiting: c_int = -1;
    const released: c_int = -2;

    fn run(self: *FifoGate) void {
        var fds = [2]c_int{ waiting, waiting };
        const start = nowMs();
        var gave_up = false;
        while (fds[0] != released or fds[1] != released) {
            for (&fds, self.paths) |*fd, path| {
                if (fd.* != waiting) continue;
                const opened = std.c.open(path.ptr, .{ .ACCMODE = .WRONLY, .NONBLOCK = true });
                if (opened >= 0) fd.* = opened;
            }
            const holding_both = fds[0] >= 0 and fds[1] >= 0;
            if (holding_both and !gave_up) self.both_open.store(true, .release);
            if (holding_both or gave_up) {
                for (&fds, 0..) |*fd, i| {
                    if (fd.* < 0) continue;
                    _ = std.c.write(fd.*, if (i == 0) "A-FIFO\n" else "B-FIFO\n", 7);
                    _ = std.c.close(fd.*);
                    fd.* = released;
                }
            }
            if (!gave_up and nowMs() - start > 5000) gave_up = true;
            sleepMs(5);
        }
    }
};

const Fixture = struct {
    alloc: std.mem.Allocator,
    threaded: std.Io.Threaded,
    dir: []const u8,
    log: []const u8,
    server: std.process.Child,
    gate: FifoGate,

    fn init(alloc: std.mem.Allocator, sub_path: []const u8, port: []const u8) !*Fixture {
        const self = try alloc.create(Fixture);
        self.alloc = alloc;
        self.threaded = std.Io.Threaded.init(alloc, .{});
        const io = self.threaded.io();
        const repo = try std.process.currentPathAlloc(io, alloc);
        self.dir = try std.fmt.allocPrint(alloc, "{s}/.zig-cache/tmp/{s}", .{ repo, sub_path });
        try helpers.makeDir(alloc, self.dir);
        self.log = try std.fmt.allocPrint(alloc, "{s}/requests.log", .{self.dir});
        try helpers.writeFile(alloc, try std.fmt.allocPrint(alloc, "{s}/nota.txt", .{self.dir}), "NOTA-UNO\nNOTA-DOS\n");
        const fifo_a = try std.fmt.allocPrintSentinel(alloc, "{s}/a.fifo", .{self.dir}, 0);
        const fifo_b = try std.fmt.allocPrintSentinel(alloc, "{s}/b.fifo", .{self.dir}, 0);
        for ([_][:0]const u8{ fifo_a, fifo_b }) |p| {
            if (mkfifo(p.ptr, 0o600) != 0) return error.MkfifoFailed;
        }
        self.gate = .{ .paths = .{ fifo_a, fifo_b } };
        // Las tres lecturas que el modelo pide en UNA respuesta.
        const cmds = try std.fmt.allocPrint(alloc,
            \\["cat a.fifo", "cd {s} && cat b.fifo", "sed -n '2p' nota.txt"]
        , .{self.dir});
        const cmds_path = try std.fmt.allocPrint(alloc, "{s}/cmds.json", .{self.dir});
        try helpers.writeFile(alloc, cmds_path, cmds);
        const script = try std.fmt.allocPrint(alloc, "{s}/srv_multitask.py", .{self.dir});
        try helpers.writeFile(alloc, script, SERVER_SCRIPT);
        self.server = try std.process.spawn(io, .{
            .argv = &.{ "python3", script, port, self.log, cmds_path },
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
        });
        const base = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{s}", .{port});
        var ready = false;
        var tries: usize = 0;
        while (tries < 200 and !ready) : (tries += 1) {
            if (miniswe.httpclient.get(alloc, try std.fmt.allocPrint(alloc, "{s}/ok", .{base}), .{})) |r| {
                ready = r.status == 200;
            } else |_| sleepMs(50);
        }
        if (!ready) return error.ServerNotReady;
        return self;
    }

    fn deinit(self: *Fixture) void {
        self.server.kill(self.threaded.io());
        self.threaded.deinit();
    }

    fn app(self: *Fixture, port: []const u8, multitask: bool) !*tui.app.ThriftyApp {
        const alloc = self.alloc;
        var env = try helpers.makeEnv(alloc, &.{
            .{ "OPENAI_API_BASE", try std.fmt.allocPrint(alloc, "http://127.0.0.1:{s}", .{port}) },
            .{ "OPENAI_API_KEY", "fake-key" },
        });
        var base_cfg: std.json.ObjectMap = .empty;
        try base_cfg.put(alloc, "cost_tracking", .{ .string = "ignore_errors" });
        const cfg: std.json.Value = .{ .object = base_cfg };
        const model = try miniswe.models.getModel(alloc, "openai/fake", &cfg, &env, .{ .multitask = multitask });
        switch (model) {
            .litellm => |m| m.runtime = litellm.defaultRuntime(),
            else => {},
        }
        return tui.app.ThriftyApp.init(alloc, .{
            .model = model,
            .model_name = "openai/fake",
            .model_label = "openai/fake",
            .env = .{ .local = try miniswe.environments.local.LocalEnvironment.init(alloc, .{ .cwd = self.dir, .timeout = 30 }) },
            .cwd = self.dir,
            .rows = 30,
            .cols = 100,
            .step_limit = 0,
            .multitask = multitask,
            .cancel_hook = neverCancel,
        });
    }

    /// Cada request que recibió el servidor, completo.
    fn requests(self: *Fixture) ![]std.json.Value {
        const raw = try helpers.readFileAlloc(self.alloc, self.log);
        var out: std.ArrayList(std.json.Value) = .empty;
        var it = std.mem.tokenizeScalar(u8, raw, '\n');
        while (it.next()) |line| try out.append(self.alloc, try helpers.parseJson(self.alloc, line));
        return out.items;
    }
};

fn str(v: std.json.Value, key: []const u8) []const u8 {
    const f = v.object.get(key) orelse return "";
    return if (f == .string) f.string else "";
}

/// Los mensajes `tool` del request, en orden.
fn toolMessages(alloc: std.mem.Allocator, req: std.json.Value) ![]std.json.Value {
    var out: std.ArrayList(std.json.Value) = .empty;
    for (req.object.get("messages").?.array.items) |m| {
        if (std.mem.eql(u8, str(m, "role"), "tool")) try out.append(alloc, m);
    }
    return out.items;
}

fn runScenario(port: []const u8, multitask: bool) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const fx = try Fixture.init(alloc, tmp.sub_path[0..], port);
    defer fx.deinit();
    const gate_thread = try std.Thread.spawn(.{}, FifoGate.run, .{&fx.gate});

    const app = try fx.app(port, multitask);
    defer app.deinit();
    try submit(app, "lee las tres cosas");
    gate_thread.join();

    try expectContains(try app.transcriptTextForTesting(alloc), "listo-multitask");
    // En grupo los dos lectores estuvieron abiertos a la vez; en serie, no.
    try testing.expectEqual(multitask, fx.gate.both_open.load(.acquire));

    const reqs = try fx.requests();
    try testing.expectEqual(@as(usize, 2), reqs.len);
    // Como fx: el request no pide paralelo (los modelos ya devuelven varias).
    for (reqs) |r| try testing.expect(r.object.get("parallel_tool_calls") == null);
    // Cada resultado en su tool_call y en el orden del modelo.
    const tools = try toolMessages(alloc, reqs[1]);
    try testing.expectEqual(@as(usize, 3), tools.len);
    const expected = [_][]const u8{ "A-FIFO", "B-FIFO", "NOTA-DOS" };
    for (tools, 0..) |t, i| {
        try testing.expectEqualStrings(try std.fmt.allocPrint(alloc, "c{d}", .{i}), str(t, "tool_call_id"));
        try expectContains(str(t, "content"), expected[i]);
    }
}

test "multitask: tres lecturas de una respuesta corren a la vez y cada una vuelve a su tool_call" {
    if (!supports_shell) return error.SkipZigTest;
    try runScenario("20972", true);
}

test "sin multitask: las mismas lecturas corren en serie y vuelven igual de ordenadas" {
    if (!supports_shell) return error.SkipZigTest;
    try runScenario("20973", false);
}
