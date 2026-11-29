//! CONTRATO integration:todo-write — checklist de subtareas (`todo_write`) de
//! punta a punta con ThriftyApp, LitellmModel, transporte HTTP real y bash real.
//!
//! Verifica:
//! 1. El request HTTP envía la herramienta `todo_write` con su schema.
//! 2. Mientras el agente avanza paso por paso, el panel vivo sobre el composer
//!    (`todo_panel`) se proyecta en tiempo real y actualiza sus estados.
//! 3. En el transcript quedan las tarjetas detalladas `⏺ Tasks (...)` con ✓/●/○,
//!    y al completarse el 100% de las tareas al cerrar el turno, el panel sobre
//!    el composer se recoge automáticamente dejando limpio el composer.
//! 4. Si un turno termina con tareas aún pendientes, el panel permanece visible
//!    en reposo hasta el siguiente turno o `/clear`.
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
    \\def text_of(m):
    \\    c = m.get("content")
    \\    if isinstance(c, list):
    \\        return " ".join(p.get("text", "") for p in c if isinstance(p, dict))
    \\    return c or ""
    \\def reply(msg):
    \\    return {"id": "x", "object": "chat.completion", "created": 0, "model": "fake",
    \\            "choices": [{"index": 0, "message": msg, "finish_reason": "stop"}],
    \\            "usage": {"prompt_tokens": 20, "completion_tokens": 10}}
    \\def tool_msg(calls):
    \\    out = []
    \\    for i, (name, args) in enumerate(calls):
    \\        out.append({"id": "c_%d_%d" % (int(time.time() * 1000), i), "type": "function",
    \\                    "function": {"name": name, "arguments": json.dumps(args)}})
    \\    return reply({"role": "assistant", "content": None, "tool_calls": out})
    \\class H(http.server.BaseHTTPRequestHandler):
    \\    def log_message(self, *a): pass
    \\    def do_GET(self):
    \\        self.send_response(200); self.send_header("Content-Length", "2"); self.end_headers(); self.wfile.write(b"ok")
    \\    def do_POST(self):
    \\        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))))
    \\        with open(log, "a") as f: f.write(json.dumps(body) + "\n")
    \\        msgs = body["messages"]
    \\        whole = json.dumps(msgs)
    \\        last = msgs[-1]
    \\        lt = text_of(last)
    \\        if last.get("role") == "user" and "COMPLETA_TAREA" in lt:
    \\            resp = tool_msg([
    \\                ("todo_write", {"todos": [
    \\                    {"content": "Inspect existing module", "status": "in_progress"},
    \\                    {"content": "Verify build output", "status": "pending"},
    \\                ]}),
    \\                ("bash", {"command": "sleep 0.15; cat sample.txt", "description": "Read sample.txt"}),
    \\            ])
    \\        elif "Updated todo list: 1 pending, 1 in progress, 0 completed." in whole and "2 completed" not in whole:
    \\            resp = tool_msg([
    \\                ("todo_write", {"todos": [
    \\                    {"content": "Inspect existing module", "status": "completed"},
    \\                    {"content": "Verify build output", "status": "completed"},
    \\                ]}),
    \\            ])
    \\        elif "Updated todo list: 0 pending, 0 in progress, 2 completed." in whole:
    \\            resp = reply({"role": "assistant", "content": "Todo completado con éxito."})
    \\        elif last.get("role") == "user" and "PAUSA_MITAD" in lt:
    \\            resp = tool_msg([
    \\                ("todo_write", {"todos": [
    \\                    {"content": "Analyze config", "status": "completed"},
    \\                    {"content": "Apply migration", "status": "pending"},
    \\                ]}),
    \\            ])
    \\        elif "Updated todo list: 1 pending, 0 in progress, 1 completed." in whole and "NUEVO_TURNO" not in whole:
    \\            resp = reply({"role": "assistant", "content": "¿Confirmas aplicar la migración?"})
    \\        else:
    \\            resp = reply({"role": "assistant", "content": "Respuesta simple."})
    \\        data = json.dumps(resp).encode()
    \\        self.send_response(200); self.send_header("Content-Type", "application/json")
    \\        self.send_header("Content-Length", str(len(data))); self.end_headers(); self.wfile.write(data)
    \\http.server.ThreadingHTTPServer(("127.0.0.1", port), H).serve_forever()
;

const Fixture = struct {
    alloc: std.mem.Allocator,
    threaded: std.Io.Threaded,
    server: std.process.Child,
    dir: []const u8,
    log: []const u8,
    app: *tui.app.ThriftyApp,

    fn deinit(self: *Fixture) void {
        self.app.deinit();
        self.server.kill(self.threaded.io());
        self.threaded.deinit();
    }

    fn transcript(self: *Fixture) ![]const u8 {
        return stripSgr(self.alloc, try self.app.transcriptTextForTesting(self.alloc));
    }

    fn logContent(self: *Fixture) ![]const u8 {
        return helpers.readFileAlloc(self.alloc, self.log) catch "";
    }
};

fn setup(alloc: std.mem.Allocator, tmp: *std.testing.TmpDir, port: u16) !Fixture {
    var threaded = std.Io.Threaded.init(alloc, .{});
    const io = threaded.io();
    const dir = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    const script = try std.fmt.allocPrint(alloc, "{s}/srv_todo.py", .{dir});
    const log = try std.fmt.allocPrint(alloc, "{s}/bodies.jsonl", .{dir});
    try helpers.writeFile(alloc, script, SERVER_SCRIPT);
    try helpers.writeFile(alloc, try std.fmt.allocPrint(alloc, "{s}/sample.txt", .{dir}), "hola mundo\n");

    const port_str = try std.fmt.allocPrint(alloc, "{d}", .{port});
    var server = try std.process.spawn(io, .{
        .argv = &.{ "python3", script, port_str, log },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    errdefer server.kill(io);

    const base = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}", .{port});
    var ready = false;
    var tries: usize = 0;
    while (tries < 200 and !ready) : (tries += 1) {
        if (miniswe.httpclient.get(alloc, try std.fmt.allocPrint(alloc, "{s}/ok", .{base}), .{})) |r| {
            ready = r.status == 200;
        } else |_| std.Io.sleep(io, std.Io.Duration.fromMilliseconds(50), .awake) catch {};
    }
    if (!ready) return error.ServerNotReady;

    const env = try alloc.create(helpers.EnvMap);
    env.* = try helpers.makeEnv(alloc, &.{
        .{ "OPENAI_API_BASE", try std.fmt.allocPrint(alloc, "{s}/v1", .{base}) },
        .{ "OPENAI_API_KEY", "fake-key" },
    });
    const model = try litellm.LitellmModel.init(alloc, .{
        .model_name = "openai/gpt-todo",
        .cost_tracking = "ignore_errors",
        .search_tool = .bash,
        .describe_commands = true,
        .todo_tool = true,
    }, env, litellm.defaultRuntime());
    const app = try tui.app.ThriftyApp.init(alloc, .{
        .model = model.interface(),
        .tool_rows = .detailed,
        .cwd = dir,
        .env = .{ .local = try miniswe.environments.local.LocalEnvironment.init(alloc, .{ .cwd = dir, .timeout = 60 }) },
        .cols = 100,
        .rows = 30,
    });
    return .{ .alloc = alloc, .threaded = threaded, .server = server, .dir = dir, .log = log, .app = app };
}

fn stripSgr(alloc: std.mem.Allocator, text: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] == 0x1b and i + 1 < text.len and text[i + 1] == '[') {
            i += 2;
            while (i < text.len and !(text[i] >= 0x40 and text[i] <= 0x7e)) i += 1;
            if (i < text.len) i += 1;
            continue;
        }
        try out.append(alloc, text[i]);
        i += 1;
    }
    return out.toOwnedSlice(alloc);
}

fn expectContains(haystack: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, haystack, needle) == null) {
        std.debug.print("\n--- no se encontró: «{s}»\n--- en:\n{s}\n", .{ needle, haystack });
        return error.TestExpectedContains;
    }
}

fn submit(app: *tui.app.ThriftyApp, text: []const u8) !void {
    for (text) |b| try app.ingestByte(b);
    try app.ingestByte('\r');
}

const LiveTodoWatch = struct {
    app: *tui.app.ThriftyApp,
    saw_live_panel: bool = false,
    saw_in_progress: bool = false,

    fn poll(ctx: *anyopaque) bool {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        if (self.app.renderContext().todo_panel) |panel_view| {
            if (panel_view.items.len == 2) {
                self.saw_live_panel = true;
                if (panel_view.items[0].status == .in_progress) {
                    self.saw_in_progress = true;
                }
            }
        }
        return false;
    }
};

test "flujo completo: todo_write proyecta panel vivo durante el turno, deja bloques en transcript y se recoge al terminar 100%" {
    if (!supports_shell) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var fx = try setup(alloc, &tmp, 18871);
    defer fx.deinit();

    var watch = LiveTodoWatch{ .app = fx.app };
    fx.app.opts.cancel_hook = LiveTodoWatch.poll;
    fx.app.opts.cancel_ctx = &watch;

    try submit(fx.app, "COMPLETA_TAREA");

    // 1. El schema de todo_write viajó en el request HTTP.
    const raw_logs = try fx.logContent();
    try expectContains(raw_logs, "\"name\": \"todo_write\"");
    try expectContains(raw_logs, "Updated todo list: 1 pending, 1 in progress, 0 completed.");
    try expectContains(raw_logs, "Updated todo list: 0 pending, 0 in progress, 2 completed.");

    // 2. Durante la ejecución del comando en vivo, el panel estuvo activo con el ítem in_progress.
    try testing.expect(watch.saw_live_panel);
    try testing.expect(watch.saw_in_progress);

    // 3. Al terminar el turno con 2/2 completadas, el panel vivo sobre el composer se recoge.
    try testing.expect(!fx.app.todoPanelVisible());
    try testing.expect(fx.app.renderContext().todo_panel == null);

    // 4. El transcript conserva el historial detallado con ✓/●/○ y la respuesta final.
    const tr = try fx.transcript();
    try expectContains(tr, "⏺ Tasks (0/2 completed · Inspect existing module)");
    try expectContains(tr, "● Inspect existing module");
    try expectContains(tr, "⏺ Tasks (2/2 completed)");
    try expectContains(tr, "✓ Inspect existing module");
    try expectContains(tr, "✓ Verify build output");
    try expectContains(tr, "Todo completado con éxito.");
}

test "si un turno pausa con subtareas pendientes, el panel permanece visible y se limpia al nuevo turno" {
    if (!supports_shell) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var fx = try setup(alloc, &tmp, 18872);
    defer fx.deinit();

    try submit(fx.app, "PAUSA_MITAD");

    // Quedó 1/2 completada y 1 pendiente: el panel sigue visible en reposo.
    try testing.expect(fx.app.todoPanelVisible());
    try testing.expect(fx.app.renderContext().todo_panel != null);
    const footer = try fx.app.renderFooter();
    defer {
        var f = footer;
        f.deinit(alloc);
    }
    var footer_plain: std.ArrayList(u8) = .empty;
    for (footer.rows.items) |r| {
        const line = try stripSgr(alloc, r.text.items);
        try footer_plain.appendSlice(alloc, line);
        try footer_plain.append(alloc, '\n');
    }
    try expectContains(footer_plain.items, "╭ Tasks");
    try expectContains(footer_plain.items, "1/2");
    try expectContains(footer_plain.items, "○ Apply migration");

    // Al enviar un nuevo turno simple sin todo_write, la lista previa se limpia.
    try submit(fx.app, "NUEVO_TURNO");
    try testing.expect(!fx.app.todoPanelVisible());
    try testing.expect(fx.app.renderContext().todo_panel == null);
}
