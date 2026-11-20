//! CONTRATO integration:prompt-queue — la cola de mensajes con piezas reales:
//! ThriftyApp + LitellmModel con el transporte HTTP de verdad contra un
//! servidor local + entorno local que corre bash. Las teclas entran por el
//! hook de sondeo con el request en vuelo o el comando corriendo, como las
//! teclearía el usuario.
//!
//! Regla (2026-11-13): lo que se envía mientras el turno trabaja queda en
//! cola, a la vista, y sale cuando el turno termina, un mensaje por turno y
//! en su orden. Mientras espera se puede editar o quitar. «Enviar ya» (Enter
//! con el composer vacío) lo mete en el siguiente paso del turno en curso,
//! envuelto como steering. Si el turno no termina (error, límite, Esc), lo
//! encolado vuelve al composer en vez de mandarse solo.
//!
//! Antes: el mensaje entraba a media tarea (o cortaba la respuesta que el
//! modelo estaba generando) sin haberse visto nunca en espera.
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

/// Servidor guionado por el último mensaje; guarda cada body en `log`.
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
    \\        out.append({"id": "c%d_%d" % (int(time.time() * 1000), i), "type": "function",
    \\                    "function": {"name": "bash", "arguments": json.dumps({"command": cmd, "description": desc})}})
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
    \\        msgs = body["messages"]; last = msgs[-1]; lt = text_of(last)
    \\        with open(log, "a") as f: f.write(json.dumps({"role": last.get("role"), "text": lt, "n": len(msgs)}) + "\n")
    \\        status = 200
    \\        if last.get("role") == "user" and "user_steering" in lt:
    \\            resp = final("FIN-CON-STEER")
    \\        elif last.get("role") == "user" and "ESPERA_LARGA" in lt:
    \\            time.sleep(30); resp = final("TARDE")
    \\        elif last.get("role") == "user" and "PIENSA" in lt:
    \\            time.sleep(1.2); resp = final("FIN-PENSADO")
    \\        elif last.get("role") == "user" and "FALLA" in lt:
    \\            time.sleep(1.2); status = 401
    \\            resp = {"error": {"message": "invalid api key", "type": "authentication_error"}}
    \\        elif last.get("role") == "user" and "LARGO" in lt:
    \\            resp = reply(calls([("sleep 2; echo paso1", "Wait for the slow job")]))
    \\        elif last.get("role") == "tool" and "paso1" in lt:
    \\            resp = reply(calls([("echo paso2", "Second step")]))
    \\        elif last.get("role") == "tool" and "paso2" in lt:
    \\            resp = final("FIN-TAREA")
    \\        else:
    \\            resp = final("RESPUESTA[" + lt.strip()[-40:] + "]")
    \\        data = json.dumps(resp).encode()
    \\        try:
    \\            self.send_response(status); self.send_header("Content-Type", "application/json")
    \\            self.send_header("Content-Length", str(len(data))); self.end_headers(); self.wfile.write(data)
    \\        except OSError:
    \\            pass
    \\http.server.ThreadingHTTPServer(("127.0.0.1", port), H).serve_forever()
;

/// Un request que llegó al servidor: quién habla al final y qué dice.
const Sent = struct {
    role: []const u8,
    text: []const u8,
};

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

    /// Los requests que llegaron al servidor, en orden.
    fn requests(self: *Fixture) ![]const Sent {
        const raw = helpers.readFileAlloc(self.alloc, self.log) catch return &.{};
        var out: std.ArrayList(Sent) = .empty;
        var lines = std.mem.splitScalar(u8, raw, '\n');
        while (lines.next()) |line| {
            if (line.len == 0) continue;
            const parsed = try std.json.parseFromSliceLeaky(std.json.Value, self.alloc, line, .{});
            try out.append(self.alloc, .{
                .role = parsed.object.get("role").?.string,
                .text = parsed.object.get("text").?.string,
            });
        }
        return out.items;
    }

    fn transcript(self: *Fixture) ![]const u8 {
        return stripSgr(self.alloc, try self.app.transcriptTextForTesting(self.alloc));
    }

    /// Un tick del event loop en reposo: aquí sale lo que quedó en cola.
    fn tick(self: *Fixture) !void {
        var should_exit = false;
        const cb = self.app.callbacks(&should_exit);
        try cb.commit_frame(cb.ctx);
    }
};

fn noSleep(ctx: ?*anyopaque, seconds: f64) void {
    _ = ctx;
    _ = seconds;
}

fn setup(alloc: std.mem.Allocator, tmp: *std.testing.TmpDir, port: u16, step_limit: usize) !Fixture {
    var threaded = std.Io.Threaded.init(alloc, .{});
    const io = threaded.io();
    const dir = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    const script = try std.fmt.allocPrint(alloc, "{s}/srv_queue.py", .{dir});
    const log = try std.fmt.allocPrint(alloc, "{s}/requests.jsonl", .{dir});
    try helpers.writeFile(alloc, script, SERVER_SCRIPT);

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
    const runtime: litellm.Runtime = .{ .transport = litellm.defaultTransport(), .sleep_fn = noSleep };
    const model = try litellm.LitellmModel.init(alloc, .{
        .model_name = "openai/gpt-queue",
        .cost_tracking = "ignore_errors",
        .search_tool = .bash,
        .describe_commands = true,
    }, env, runtime);
    const app = try tui.app.ThriftyApp.init(alloc, .{
        .model = model.interface(),
        .tool_rows = .detailed,
        .cwd = dir,
        .env = .{ .local = try miniswe.environments.local.LocalEnvironment.init(alloc, .{ .cwd = dir, .timeout = 60 }) },
        .cols = 100,
        .step_limit = step_limit,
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

fn has(haystack: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, haystack, needle) != null;
}

fn expectContains(haystack: []const u8, needle: []const u8) !void {
    if (!has(haystack, needle)) {
        std.debug.print("\n--- no se encontró: «{s}»\n--- en:\n{s}\n", .{ needle, haystack });
        return error.TestExpectedContains;
    }
}

fn expectAbsent(haystack: []const u8, needle: []const u8) !void {
    if (has(haystack, needle)) {
        std.debug.print("\n--- no debía estar: «{s}»\n--- en:\n{s}\n", .{ needle, haystack });
        return error.TestExpectedAbsent;
    }
}

/// Ningún request llevó `needle`.
fn expectNeverSent(sent: []const Sent, needle: []const u8) !void {
    for (sent) |request| try expectAbsent(request.text, needle);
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

/// Teclea `strokes` (cada una como una lectura aparte del terminal) cuando
/// el trabajo indicado lleva unos sondeos en vuelo. Una sola vez.
const TypeWhen = struct {
    app: *tui.app.ThriftyApp = undefined,
    strokes: []const []const u8,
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
        if (self.polls < 3) return false;
        self.sent = true;
        for (self.strokes) |stroke| self.app.handleTurnInput(stroke);
        return false;
    }

    fn attach(self: *TypeWhen, app: *tui.app.ThriftyApp) void {
        self.app = app;
        app.opts.cancel_hook = TypeWhen.poll;
        app.opts.cancel_ctx = self;
    }
};

const up = "\x1b[A";
const backspace = "\x7f";
const esc = "\x1b";

test "lo encolado con un comando corriendo espera al cierre del turno y sale como prompt nuevo" {
    if (!supports_shell) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var fx = try setup(alloc, &tmp, 18481, 0);
    defer fx.deinit();
    var hook = TypeWhen{ .strokes = &.{"revisa el otro bug\r"}, .during = .command };
    hook.attach(fx.app);

    try submit(fx.app, "LARGO");
    try testing.expect(hook.sent);

    // El turno corrió entero sin enterarse del mensaje: tres requests (el
    // prompt y los dos resultados de comando) y ninguno lo lleva.
    var sent = try fx.requests();
    try testing.expectEqual(@as(usize, 3), sent.len);
    try expectNeverSent(sent, "revisa el otro bug");
    var t = try fx.transcript();
    try expectContains(t, "⏺ FIN-TAREA");
    try expectAbsent(t, "revisa el otro bug");
    try testing.expectEqual(@as(usize, 1), fx.app.steeringCountForTesting());
    try testing.expect(!fx.app.queueSendNowForTesting());

    // Al cerrar el turno sale como un prompt cualquiera: texto tal cual, sin
    // el envoltorio de steering, en un turno propio.
    try fx.tick();
    sent = try fx.requests();
    try testing.expectEqual(@as(usize, 4), sent.len);
    try testing.expectEqualStrings("user", sent[3].role);
    try testing.expectEqualStrings("revisa el otro bug", sent[3].text);
    try expectNeverSent(sent, "<user_steering>");
    t = try fx.transcript();
    try expectContains(t, "RESPUESTA[revisa el otro bug]");
    // La respuesta de la tarea anterior quedó antes que el mensaje encolado.
    try testing.expect(std.mem.indexOf(u8, t, "FIN-TAREA").? < std.mem.indexOf(u8, t, "revisa el otro bug").?);
    try testing.expectEqual(@as(usize, 0), fx.app.steeringCountForTesting());

    // Y nada más sale después.
    try fx.tick();
    try testing.expectEqual(@as(usize, 4), (try fx.requests()).len);
}

test "lo encolado con el modelo pensando no le corta la respuesta" {
    if (!supports_shell) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var fx = try setup(alloc, &tmp, 18482, 0);
    defer fx.deinit();
    var hook = TypeWhen{ .strokes = &.{"y después explícalo\r"}, .during = .request };
    hook.attach(fx.app);

    const start = nowMs();
    try submit(fx.app, "PIENSA");
    const elapsed = nowMs() - start;
    try testing.expect(hook.sent);
    // El servidor tarda 1.2 s: la respuesta llegó entera, nadie la cortó.
    try testing.expect(elapsed >= 1_000);
    var sent = try fx.requests();
    try testing.expectEqual(@as(usize, 1), sent.len);
    const t = try fx.transcript();
    try expectContains(t, "⏺ FIN-PENSADO");
    try expectAbsent(t, "abortada");
    try testing.expectEqual(@as(usize, 1), fx.app.steeringCountForTesting());

    try fx.tick();
    sent = try fx.requests();
    try testing.expectEqual(@as(usize, 2), sent.len);
    try testing.expectEqualStrings("y después explícalo", sent[1].text);
}

test "varios encolados salen en orden, uno por turno; los demás siguen en cola" {
    if (!supports_shell) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var fx = try setup(alloc, &tmp, 18483, 0);
    defer fx.deinit();
    var hook = TypeWhen{ .strokes = &.{ "MSG-UNO\r", "MSG-DOS\r", "MSG-TRES\r" }, .during = .command };
    hook.attach(fx.app);

    try submit(fx.app, "LARGO");
    try testing.expectEqual(@as(usize, 3), fx.app.steeringCountForTesting());

    try fx.tick();
    try testing.expectEqual(@as(usize, 2), fx.app.steeringCountForTesting());
    try testing.expectEqualStrings("MSG-DOS", fx.app.queuedTextForTesting(0));
    try fx.tick();
    try testing.expectEqual(@as(usize, 1), fx.app.steeringCountForTesting());
    try fx.tick();
    try testing.expectEqual(@as(usize, 0), fx.app.steeringCountForTesting());

    const sent = try fx.requests();
    try testing.expectEqual(@as(usize, 6), sent.len);
    try testing.expectEqualStrings("MSG-UNO", sent[3].text);
    try testing.expectEqualStrings("MSG-DOS", sent[4].text);
    try testing.expectEqualStrings("MSG-TRES", sent[5].text);
    const t = try fx.transcript();
    const one = std.mem.indexOf(u8, t, "RESPUESTA[MSG-UNO]").?;
    const two = std.mem.indexOf(u8, t, "RESPUESTA[MSG-DOS]").?;
    const three = std.mem.indexOf(u8, t, "RESPUESTA[MSG-TRES]").?;
    try testing.expect(one < two and two < three);
}

test "editar y quitar en la cola: sale lo editado, en su lugar, y lo quitado no sale" {
    if (!supports_shell) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var fx = try setup(alloc, &tmp, 18484, 0);
    defer fx.deinit();
    var hook = TypeWhen{
        .strokes = &.{
            "MSG-UNO\r", "MSG-DOS\r",  "MSG-TRES\r",
            // ↑↑ elige MSG-DOS y Backspace lo quita; Esc vuelve al composer.
            up,          up,           backspace,
            esc,
            // ↑↑ elige MSG-UNO; Enter lo sube al composer; se corrige y vuelve.
                    up,           up,
            "\r",        "-EDITADO\r",
        },
        .during = .command,
    };
    hook.attach(fx.app);

    try submit(fx.app, "LARGO");
    // Esc dentro de la cola no cortó el turno.
    try expectContains(try fx.transcript(), "⏺ FIN-TAREA");
    try expectAbsent(try fx.transcript(), "■ Cancelled");
    try testing.expectEqual(@as(usize, 2), fx.app.steeringCountForTesting());
    try testing.expectEqualStrings("MSG-UNO-EDITADO", fx.app.queuedTextForTesting(0));
    try testing.expectEqualStrings("MSG-TRES", fx.app.queuedTextForTesting(1));

    try fx.tick();
    try fx.tick();
    try fx.tick();
    const sent = try fx.requests();
    try testing.expectEqual(@as(usize, 5), sent.len);
    try testing.expectEqualStrings("MSG-UNO-EDITADO", sent[3].text);
    try testing.expectEqualStrings("MSG-TRES", sent[4].text);
    try expectNeverSent(sent, "MSG-DOS");
}

test "enviar ya con un comando corriendo: entra en el siguiente paso como steering y el turno sigue" {
    if (!supports_shell) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var fx = try setup(alloc, &tmp, 18485, 0);
    defer fx.deinit();
    var hook = TypeWhen{ .strokes = &.{ "usa python mejor\r", "\r" }, .during = .command };
    hook.attach(fx.app);

    try submit(fx.app, "LARGO");
    const sent = try fx.requests();
    // El prompt y, tras el resultado del comando, el mensaje del usuario.
    try testing.expectEqual(@as(usize, 2), sent.len);
    try testing.expectEqualStrings("user", sent[1].role);
    try expectContains(sent[1].text, "<user_steering>");
    try expectContains(sent[1].text, "usa python mejor");
    const t = try fx.transcript();
    // El comando en curso terminó antes de que entrara el mensaje.
    try expectContains(t, "paso1");
    try expectContains(t, "usa python mejor");
    try expectContains(t, "⏺ FIN-CON-STEER");
    try expectAbsent(t, "<user_steering>");
    try testing.expectEqual(@as(usize, 0), fx.app.steeringCountForTesting());
    try testing.expect(!fx.app.queueSendNowForTesting());

    // Ya salió: al cerrar el turno no vuelve a mandarse.
    try fx.tick();
    try testing.expectEqual(@as(usize, 2), (try fx.requests()).len);
}

test "enviar ya con el modelo pensando: corta esa respuesta y la vuelve a pedir con el mensaje" {
    if (!supports_shell) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var fx = try setup(alloc, &tmp, 18486, 0);
    defer fx.deinit();
    var hook = TypeWhen{ .strokes = &.{ "mejor en rust\r", "\r" }, .during = .request };
    hook.attach(fx.app);

    const start = nowMs();
    try submit(fx.app, "ESPERA_LARGA");
    const elapsed = nowMs() - start;
    try testing.expect(hook.sent);
    // El servidor tarda 30 s: volver en < 5 s prueba el corte.
    try testing.expect(elapsed < 5_000);
    const t = try fx.transcript();
    try expectContains(t, "mejor en rust");
    try expectContains(t, "⏺ FIN-CON-STEER");
    try expectAbsent(t, "■ Cancelled");
    const sent = try fx.requests();
    try testing.expectEqual(@as(usize, 2), sent.len);
    try expectContains(sent[1].text, "<user_steering>");
}

test "enviar ya sólo adelanta lo que es para el modelo: un comando / espera al cierre del turno" {
    if (!supports_shell) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var fx = try setup(alloc, &tmp, 18487, 0);
    defer fx.deinit();
    var hook = TypeWhen{ .strokes = &.{ "/usage\r", "usa python mejor\r", "\r" }, .during = .command };
    hook.attach(fx.app);

    try submit(fx.app, "LARGO");
    var sent = try fx.requests();
    try expectContains(sent[1].text, "usa python mejor");
    try expectNeverSent(sent, "/usage");
    // El comando sigue en cola hasta que el turno cierra.
    try testing.expectEqual(@as(usize, 1), fx.app.steeringCountForTesting());
    try testing.expectEqualStrings("/usage", fx.app.queuedTextForTesting(0));

    const before = (try fx.requests()).len;
    try fx.tick();
    try testing.expectEqual(@as(usize, 0), fx.app.steeringCountForTesting());
    sent = try fx.requests();
    try testing.expectEqual(before, sent.len);
    try expectNeverSent(sent, "/usage");
}

test "el turno falla: lo encolado vuelve al composer y no se manda solo" {
    if (!supports_shell) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var fx = try setup(alloc, &tmp, 18488, 0);
    defer fx.deinit();
    var hook = TypeWhen{ .strokes = &.{ "esto no debe salir\r", "esto tampoco\r" }, .during = .request };
    hook.attach(fx.app);

    try submit(fx.app, "FALLA");
    try testing.expect(hook.sent);
    const t = try fx.transcript();
    try expectContains(t, "el turno se cerró");
    try expectContains(t, "cola: el turno no terminó · los mensajes encolados volvieron al composer; Enter los envía juntos");
    try testing.expectEqual(@as(usize, 0), fx.app.steeringCountForTesting());
    try testing.expectEqualStrings("esto no debe salir\n\nesto tampoco", fx.app.composerTextForTesting());
    try testing.expect(fx.app.renderContext().queue_panel == null);

    const before = (try fx.requests()).len;
    try fx.tick();
    try fx.tick();
    const sent = try fx.requests();
    try testing.expectEqual(before, sent.len);
    try expectNeverSent(sent, "esto no debe salir");
    // El composer conserva lo que volvió: el usuario decide.
    try testing.expectEqualStrings("esto no debe salir\n\nesto tampoco", fx.app.composerTextForTesting());
}

test "el turno se cierra por el límite de pasos: lo encolado vuelve al composer" {
    if (!supports_shell) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var fx = try setup(alloc, &tmp, 18489, 1);
    defer fx.deinit();
    var hook = TypeWhen{ .strokes = &.{"sigue con lo otro\r"}, .during = .command };
    hook.attach(fx.app);

    try submit(fx.app, "LARGO");
    const t = try fx.transcript();
    try expectContains(t, "LimitsExceeded");
    try expectContains(t, "cola: el turno no terminó · el mensaje encolado volvió al composer; Enter lo envía");
    try testing.expectEqual(@as(usize, 0), fx.app.steeringCountForTesting());
    try testing.expectEqualStrings("sigue con lo otro", fx.app.composerTextForTesting());

    const before = (try fx.requests()).len;
    try fx.tick();
    try testing.expectEqual(before, (try fx.requests()).len);
}

test "Esc con mensajes en cola: el turno se corta, vuelven al composer y nada sale solo" {
    if (!supports_shell) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var fx = try setup(alloc, &tmp, 18490, 0);
    defer fx.deinit();
    var hook = TypeWhen{ .strokes = &.{ "para después\r", esc }, .during = .command };
    hook.attach(fx.app);

    try submit(fx.app, "LARGO");
    try expectContains(try fx.transcript(), "■ Cancelled");
    try testing.expectEqual(@as(usize, 0), fx.app.steeringCountForTesting());
    try testing.expectEqualStrings("para después", fx.app.composerTextForTesting());

    const before = (try fx.requests()).len;
    try fx.tick();
    const sent = try fx.requests();
    try testing.expectEqual(before, sent.len);
    try expectNeverSent(sent, "para después");
}

test "el turno encolado vuelve a mostrar la cola con lo que queda" {
    if (!supports_shell) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var fx = try setup(alloc, &tmp, 18491, 0);
    defer fx.deinit();
    var hook = TypeWhen{ .strokes = &.{ "PIENSA primero\r", "segundo\r" }, .during = .command };
    hook.attach(fx.app);
    try submit(fx.app, "LARGO");

    // Mientras corre el primer encolado (el servidor piensa 1.2 s), el
    // segundo sigue en el panel.
    var watch = PanelWatch{ .app = fx.app };
    fx.app.opts.cancel_hook = PanelWatch.poll;
    fx.app.opts.cancel_ctx = &watch;
    try fx.tick();
    try testing.expect(watch.seen_during_request);
    try testing.expectEqual(@as(usize, 1), watch.queued_during_request);
    try testing.expectEqual(@as(usize, 1), fx.app.steeringCountForTesting());
}

/// Mira el panel de la cola mientras hay un request en vuelo.
const PanelWatch = struct {
    app: *tui.app.ThriftyApp,
    seen_during_request: bool = false,
    queued_during_request: usize = 0,

    fn poll(ctx: *anyopaque) bool {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        if (!self.app.query_pending.load(.acquire)) return false;
        if (self.app.renderContext().queue_panel != null) {
            self.seen_during_request = true;
            self.queued_during_request = self.app.steeringCountForTesting();
        }
        return false;
    }
};
