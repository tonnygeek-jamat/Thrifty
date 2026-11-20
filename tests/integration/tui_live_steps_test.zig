//! CONTRATO integration:tui-live-steps — Esc, steering y pasos detallados con
//! piezas reales: ThriftyApp + LitellmModel con el transporte HTTP de verdad
//! contra un servidor local + entorno local que corre bash en un directorio
//! temporal. Las teclas entran por el hook de sondeo en el momento exacto
//! (request en vuelo, comando corriendo), como las teclearía el usuario.
//!
//! Escenarios:
//! 1. Pasos detallados: el schema de bash viaja con `description`, el título
//!    del modelo encabeza cada paso, una edición real se ve como Update con
//!    su diff y un comando que falla enseña su exit.
//! 2. Esc con el request HTTP en vuelo: el turno cierra en segundos aunque el
//!    servidor tarde 30.
//! 3. Esc con un comando corriendo: el proceso muere y el paso dice
//!    Interrupted; el historial sigue válido.
//! 4. Steer con el request en vuelo: se corta y se vuelve a pedir con el
//!    mensaje envuelto en <user_steering>.
const std = @import("std");
const builtin = @import("builtin");
const helpers = @import("test_helpers");
const miniswe = @import("miniswe");
const tui = miniswe.tui;
const litellm = miniswe.models.litellm;
const testing = std.testing;

/// Servidor guionado por el último mensaje. Guarda cada body (una línea JSON)
/// en `log` para que el contrato vea lo que realmente viajó.
const SERVER_SCRIPT =
    \\import http.server, json, sys, time
    \\port, log = int(sys.argv[1]), sys.argv[2]
    \\def text_of(m):
    \\    c = m.get("content")
    \\    if isinstance(c, list):
    \\        return " ".join(p.get("text", "") for p in c if isinstance(p, dict))
    \\    return c or ""
    \\def calls(steps):
    \\    out = []
    \\    for i, (cmd, desc) in enumerate(steps):
    \\        args = {"command": cmd}
    \\        if desc: args["description"] = desc
    \\        out.append({"id": "c%d_%d" % (int(time.time() * 1000), i), "type": "function",
    \\                    "function": {"name": "bash", "arguments": json.dumps(args)}})
    \\    return {"role": "assistant", "content": None, "tool_calls": out}
    \\def reply(msg):
    \\    return {"id": "x", "object": "chat.completion", "created": 0, "model": "fake",
    \\            "choices": [{"index": 0, "message": msg, "finish_reason": "stop"}],
    \\            "usage": {"prompt_tokens": 10, "completion_tokens": 5}}
    \\def final(text):
    \\    return reply({"role": "assistant", "content": text})
    \\class H(http.server.BaseHTTPRequestHandler):
    \\    def log_message(self, *a): pass
    \\    def do_GET(self):
    \\        self.send_response(200); self.send_header("Content-Length", "2"); self.end_headers(); self.wfile.write(b"ok")
    \\    def do_POST(self):
    \\        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))))
    \\        with open(log, "a") as f: f.write(json.dumps(body) + "\n")
    \\        msgs = body["messages"]; last = msgs[-1]; lt = text_of(last)
    \\        everything = json.dumps(msgs)
    \\        if last.get("role") == "user" and "user_steering" in lt:
    \\            resp = final("FIN-CON-STEER")
    \\        elif last.get("role") == "user" and ("ESPERA_LARGA" in lt):
    \\            time.sleep(30); resp = final("TARDE")
    \\        elif last.get("role") == "user" and "PASOS" in lt:
    \\            resp = reply(calls([
    \\                ("cat notes.txt", "Read the notes file"),
    \\                ("python3 -c \"import pathlib; p = pathlib.Path('notes.txt'); p.write_text(p.read_text().replace('teh', 'the'))\"", "Fix the typo"),
    \\                ("ls carpeta-que-no-existe", "Check the archive folder"),
    \\            ]))
    \\        elif last.get("role") == "user" and "COMANDO_LARGO" in lt:
    \\            resp = reply(calls([("sleep 30; echo nunca", "Wait for the slow job")]))
    \\        else:
    \\            resp = final("FIN-PASOS" if "carpeta-que-no-existe" in everything else "FIN")
    \\        data = json.dumps(resp).encode()
    \\        try:
    \\            self.send_response(200); self.send_header("Content-Type", "application/json")
    \\            self.send_header("Content-Length", str(len(data))); self.end_headers(); self.wfile.write(data)
    \\        except OSError:
    \\            pass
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

    fn bodies(self: *Fixture) ![]const u8 {
        return helpers.readFileAlloc(self.alloc, self.log) catch "";
    }

    fn transcript(self: *Fixture) ![]const u8 {
        return stripSgr(self.alloc, try self.app.transcriptTextForTesting(self.alloc));
    }
};

/// App con modelo litellm de transporte real apuntando al servidor local.
fn setup(alloc: std.mem.Allocator, tmp: *std.testing.TmpDir, port: u16) !Fixture {
    var threaded = std.Io.Threaded.init(alloc, .{});
    const io = threaded.io();
    const dir = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    const script = try std.fmt.allocPrint(alloc, "{s}/srv_live.py", .{dir});
    const log = try std.fmt.allocPrint(alloc, "{s}/bodies.jsonl", .{dir});
    try helpers.writeFile(alloc, script, SERVER_SCRIPT);
    try helpers.writeFile(alloc, try std.fmt.allocPrint(alloc, "{s}/notes.txt", .{dir}), "Notas\nteh cancel flow\nfin\n");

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
        .model_name = "openai/gpt-live",
        .cost_tracking = "ignore_errors",
        .search_tool = .bash,
        .describe_commands = true,
    }, env, litellm.defaultRuntime());
    const app = try tui.app.ThriftyApp.init(alloc, .{
        .model = model.interface(),
        .tool_rows = .detailed,
        .cwd = dir,
        .env = .{ .local = try miniswe.environments.local.LocalEnvironment.init(alloc, .{ .cwd = dir, .timeout = 60 }) },
        .cols = 100,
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

fn nowMs() i64 {
    var t = std.Io.Threaded.init(std.heap.page_allocator, .{});
    const ts = std.Io.Clock.awake.now(t.io());
    return @intCast(@divTrunc(ts.nanoseconds, std.time.ns_per_ms));
}

fn submit(app: *tui.app.ThriftyApp, text: []const u8) !void {
    for (text) |b| try app.ingestByte(b);
    try app.ingestByte('\r');
}

/// Teclea `bytes` cuando el trabajo indicado lleva unos sondeos en vuelo (el
/// request ya salió por la red / el proceso ya arrancó).
const TypeWhen = struct {
    app: *tui.app.ThriftyApp = undefined,
    bytes: []const u8,
    during: enum { request, command },
    polls: usize = 0,
    sent: bool = false,
    fn poll(ctx: *anyopaque) bool {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        if (self.sent) return false;
        const busy = switch (self.during) {
            .request => self.app.query_pending.load(.acquire),
            .command => self.app.command_pending.load(.acquire),
        };
        if (!busy) return false;
        self.polls += 1;
        if (self.polls < 4) return false;
        self.sent = true;
        self.app.handleTurnInput(self.bytes);
        return false;
    }
};

const supports_shell = switch (builtin.target.os.tag) {
    .linux, .macos => true,
    else => false,
};

test "pasos detallados con transporte real: título, comando, diff de la edición y exit" {
    if (!supports_shell) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var fx = try setup(alloc, &tmp, 18781);
    defer fx.deinit();

    try submit(fx.app, "PASOS corrige el typo");
    const t = try fx.transcript();
    try expectContains(t, "⏺ Read the notes file\n  ⎿  $ cat notes.txt\n     Notas\n     teh cancel flow\n     fin\n");
    try expectContains(t, "⏺ Update(notes.txt)\n  ⎿  Added 1 line, removed 1 line\n");
    try expectContains(t, "2 - teh cancel flow");
    try expectContains(t, "2 + the cancel flow");
    try expectContains(t, "⏺ Check the archive folder\n  ⎿  $ ls carpeta-que-no-existe\n");
    try expectContains(t, "Exited ");
    try expectContains(t, "⏺ FIN-PASOS");
    // La edición fue real.
    const notes = try helpers.readFileAlloc(alloc, try std.fmt.allocPrint(alloc, "{s}/notes.txt", .{fx.dir}));
    try testing.expectEqualStrings("Notas\nthe cancel flow\nfin\n", notes);
    // El schema que viajó pide la descripción.
    const sent = try fx.bodies();
    try expectContains(sent, "Short title of what this command does");
}

test "Esc con el request HTTP en vuelo cierra el turno en segundos" {
    if (!supports_shell) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var fx = try setup(alloc, &tmp, 18782);
    defer fx.deinit();
    var hook = TypeWhen{ .app = fx.app, .bytes = "\x1b", .during = .request };
    fx.app.opts.cancel_hook = TypeWhen.poll;
    fx.app.opts.cancel_ctx = &hook;

    const start = nowMs();
    try submit(fx.app, "ESPERA_LARGA");
    const elapsed = nowMs() - start;
    try testing.expect(hook.sent);
    // El servidor tarda 30 s: volver en < 5 s prueba el corte en vuelo.
    try testing.expect(elapsed < 5_000);
    const t = try fx.transcript();
    try expectContains(t, "■ Cancelled");
    try testing.expect(std.mem.indexOf(u8, t, "TARDE") == null);

    // La conversación sigue con un turno normal.
    fx.app.opts.cancel_hook = null;
    try submit(fx.app, "hola de nuevo");
    try expectContains(try fx.transcript(), "⏺ FIN");
}

test "Esc con un comando corriendo lo mata y el paso dice Interrupted" {
    if (!supports_shell) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var fx = try setup(alloc, &tmp, 18783);
    defer fx.deinit();
    var hook = TypeWhen{ .app = fx.app, .bytes = "\x1b", .during = .command };
    fx.app.opts.cancel_hook = TypeWhen.poll;
    fx.app.opts.cancel_ctx = &hook;

    const start = nowMs();
    try submit(fx.app, "COMANDO_LARGO");
    const elapsed = nowMs() - start;
    try testing.expect(hook.sent);
    try testing.expect(elapsed < 8_000);
    const t = try fx.transcript();
    try expectContains(t, "⏺ Wait for the slow job\n  ⎿  $ sleep 30; echo nunca\n");
    try expectContains(t, "Interrupted · esc");
    try expectContains(t, "■ Cancelled");
    // El echo de después del sleep nunca corrió: no hay fila de salida "nunca".
    try testing.expect(std.mem.indexOf(u8, t, "\n     nunca\n") == null);

    // El siguiente request lleva el resultado del tool call interrumpido.
    fx.app.opts.cancel_hook = null;
    try submit(fx.app, "sigue");
    const sent = try fx.bodies();
    try expectContains(sent, "interrupted by the user");
}

test "steer con el request en vuelo: se corta y se vuelve a pedir con el mensaje" {
    if (!supports_shell) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var fx = try setup(alloc, &tmp, 18784);
    defer fx.deinit();
    // Enter encola; el segundo, con el composer vacío, es «enviar ya» (#59).
    var hook = TypeWhen{ .app = fx.app, .bytes = "mejor en rust\r\r", .during = .request };
    fx.app.opts.cancel_hook = TypeWhen.poll;
    fx.app.opts.cancel_ctx = &hook;

    const start = nowMs();
    try submit(fx.app, "ESPERA_LARGA");
    const elapsed = nowMs() - start;
    try testing.expect(hook.sent);
    try testing.expect(elapsed < 5_000);
    const t = try fx.transcript();
    try expectContains(t, "mejor en rust");
    try expectContains(t, "⏺ FIN-CON-STEER");
    try testing.expect(std.mem.indexOf(u8, t, "■ Cancelled") == null);
    const sent = try fx.bodies();
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, sent, "\n"));
    try expectContains(sent, "<user_steering>");
}
