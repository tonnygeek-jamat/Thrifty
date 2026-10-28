//! CONTRATO integration:session-resume — sesiones con id, guardadas paso a
//! paso en SQLite y restaurables, con piezas reales: ThriftyApp +
//! LitellmModel con transporte HTTP de verdad (servidor falso de OpenAI) +
//! entorno local que corre /bin/sh + la base `sessions.db` en disco.
//!
//! Cada escenario simula "cerrar la terminal" destruyendo la app y abriendo
//! otra sobre la misma base, como hará el usuario al día siguiente.
const std = @import("std");
const builtin = @import("builtin");
const helpers = @import("test_helpers");
const miniswe = @import("miniswe");
const tui = miniswe.tui;
const history = tui.session_history;
const litellm = miniswe.models.litellm;
const testing = std.testing;

/// "PASO" en la petición → un comando bash con título; si no, respuesta final.
const SERVER_SCRIPT =
    \\import http.server, json, sys
    \\port, log = int(sys.argv[1]), sys.argv[2]
    \\def reply(msg):
    \\    return {"id": "x", "object": "chat.completion", "created": 0, "model": "fake",
    \\            "choices": [{"index": 0, "message": msg, "finish_reason": "stop"}],
    \\            "usage": {"prompt_tokens": 10, "completion_tokens": 5}}
    \\class H(http.server.BaseHTTPRequestHandler):
    \\    def log_message(self, *a): pass
    \\    def do_GET(self):
    \\        self.send_response(200); self.send_header("Content-Length", "2"); self.end_headers(); self.wfile.write(b"ok")
    \\    def do_POST(self):
    \\        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))))
    \\        with open(log, "a") as f: f.write(json.dumps(body) + "\n")
    \\        last = body["messages"][-1]
    \\        lt = last.get("content") if isinstance(last.get("content"), str) else ""
    \\        if last.get("role") == "user" and "PASO" in lt:
    \\            args = json.dumps({"command": "echo PASO-HECHO", "description": "Echo the marker"})
    \\            resp = reply({"role": "assistant", "content": None, "tool_calls": [
    \\                {"id": "c1", "type": "function", "function": {"name": "bash", "arguments": args}}]})
    \\        else:
    \\            resp = reply({"role": "assistant", "content": "RESPUESTA-FINAL"})
    \\        data = json.dumps(resp).encode()
    \\        self.send_response(200); self.send_header("Content-Type", "application/json")
    \\        self.send_header("Content-Length", str(len(data))); self.end_headers(); self.wfile.write(data)
    \\http.server.ThreadingHTTPServer(("127.0.0.1", port), H).serve_forever()
;

const Server = struct {
    alloc: std.mem.Allocator,
    threaded: std.Io.Threaded,
    child: std.process.Child,
    dir: []const u8,
    sessions: []const u8,
    log: []const u8,
    base: []const u8,

    fn start(alloc: std.mem.Allocator, tmp: *std.testing.TmpDir, port: u16) !Server {
        var threaded = std.Io.Threaded.init(alloc, .{});
        const io = threaded.io();
        const repo = try std.process.currentPathAlloc(io, alloc);
        const dir = try std.fmt.allocPrint(alloc, "{s}/.zig-cache/tmp/{s}", .{ repo, tmp.sub_path[0..] });
        const script = try std.fmt.allocPrint(alloc, "{s}/srv_sessions.py", .{dir});
        const log = try std.fmt.allocPrint(alloc, "{s}/bodies.jsonl", .{dir});
        try helpers.writeFile(alloc, script, SERVER_SCRIPT);
        for ([_][]const u8{ "a", "b" }) |sub| try helpers.makeDir(alloc, try std.fmt.allocPrint(alloc, "{s}/{s}", .{ dir, sub }));
        const port_str = try std.fmt.allocPrint(alloc, "{d}", .{port});
        var child = try std.process.spawn(io, .{
            .argv = &.{ "python3", script, port_str, log },
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
        });
        errdefer child.kill(io);
        const base = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}", .{port});
        var ready = false;
        var tries: usize = 0;
        while (tries < 200 and !ready) : (tries += 1) {
            if (miniswe.httpclient.get(alloc, try std.fmt.allocPrint(alloc, "{s}/ok", .{base}), .{})) |r| {
                ready = r.status == 200;
            } else |_| std.Io.sleep(io, std.Io.Duration.fromMilliseconds(50), .awake) catch {};
        }
        if (!ready) return error.ServerNotReady;
        return .{
            .alloc = alloc,
            .threaded = threaded,
            .child = child,
            .dir = dir,
            .sessions = try std.fmt.allocPrint(alloc, "{s}/sessions", .{dir}),
            .log = log,
            .base = base,
        };
    }

    fn deinit(self: *Server) void {
        self.child.kill(self.threaded.io());
        self.threaded.deinit();
    }

    /// Cuerpo del ÚLTIMO request que recibió el modelo.
    fn lastBody(self: *Server) ![]const u8 {
        const all = try helpers.readFileAlloc(self.alloc, self.log);
        const trimmed = std.mem.trimEnd(u8, all, "\n");
        const at = std.mem.lastIndexOfScalar(u8, trimmed, '\n') orelse return trimmed;
        return trimmed[at + 1 ..];
    }

    fn cwd(self: *Server, sub: []const u8) ![]const u8 {
        return std.fmt.allocPrint(self.alloc, "{s}/{s}", .{ self.dir, sub });
    }

    const AppOptions = struct {
        sub: []const u8 = "a",
        system: []const u8 = "SYSTEM-A",
        lock: bool = false,
        sessions: bool = true,
    };

    /// Una "terminal" nueva: app fresca sobre la misma base.
    fn app(self: *Server, opts: AppOptions) !*tui.app.ThriftyApp {
        const alloc = self.alloc;
        const env = try alloc.create(helpers.EnvMap);
        env.* = try helpers.makeEnv(alloc, &.{
            .{ "OPENAI_API_BASE", try std.fmt.allocPrint(alloc, "{s}/v1", .{self.base}) },
            .{ "OPENAI_API_KEY", "fake-key" },
        });
        const model = try litellm.LitellmModel.init(alloc, .{
            .model_name = "openai/gpt-sessions",
            .cost_tracking = "ignore_errors",
            .describe_commands = true,
        }, env, litellm.defaultRuntime());
        const cwd_path = try self.cwd(opts.sub);
        return tui.app.ThriftyApp.init(alloc, .{
            .model = model.interface(),
            .model_label = "openai/gpt-sessions",
            .tool_rows = .detailed,
            .cwd = cwd_path,
            .system_prompt = opts.system,
            .sessions_dir = if (opts.sessions) self.sessions else "",
            .lock_sessions = opts.lock,
            .env = .{ .local = try miniswe.environments.local.LocalEnvironment.init(alloc, .{ .cwd = cwd_path, .timeout = 30 }) },
            .rows = 30,
            .cols = 110,
        });
    }

    fn store(self: *Server) !history.Store {
        return history.Store.open(self.alloc, self.sessions);
    }
};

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

fn transcript(alloc: std.mem.Allocator, app: *tui.app.ThriftyApp) ![]const u8 {
    return stripSgr(alloc, try app.transcriptTextForTesting(alloc));
}

/// Filas del footer sin estilos, para ver el picker de /resume.
fn footer(alloc: std.mem.Allocator, app: *tui.app.ThriftyApp) ![]const u8 {
    var frame = try app.renderFooter();
    defer frame.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    for (frame.rows.items) |row| {
        try out.appendSlice(alloc, try stripSgr(alloc, row.text.items));
        try out.append(alloc, '\n');
    }
    return out.items;
}

fn expectContains(haystack: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, haystack, needle) == null) {
        std.debug.print("\n--- no se encontró: «{s}»\n--- en:\n{s}\n", .{ needle, haystack });
        return error.TestExpectedContains;
    }
}

fn expectMissing(haystack: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, haystack, needle) != null) {
        std.debug.print("\n--- sobra: «{s}»\n--- en:\n{s}\n", .{ needle, haystack });
        return error.TestUnexpectedContains;
    }
}

fn submit(app: *tui.app.ThriftyApp, text: []const u8) !void {
    for (text) |b| try app.ingestByte(b);
    try app.ingestByte('\r');
}

const supports_shell = switch (builtin.target.os.tag) {
    .linux, .macos => true,
    else => false,
};

test "cada paso y el cierre del turno quedan en la base con el id de la sesión" {
    if (!supports_shell) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var srv = try Server.start(alloc, &tmp, 18801);
    defer srv.deinit();

    const app = try srv.app(.{});
    defer app.deinit();
    // Abrir y no escribir nada no deja sesiones vacías.
    try testing.expect(app.savedSessionId() == null);
    try submit(app, "PASO uno");
    const id = app.savedSessionId().?;
    try testing.expect(history.looksLikeId(id));

    var store = try srv.store();
    defer store.close(alloc);
    const loaded = (try store.load(alloc, id)).?;
    // system + petición + tool call + salida + respuesta final.
    try testing.expectEqual(app.messages.items.len, loaded.bodies.len);
    try testing.expectEqual(@as(usize, 5), loaded.bodies.len);
    try expectContains(loaded.bodies[3], "PASO-HECHO");
    try expectContains(loaded.bodies[4], "RESPUESTA-FINAL");
    try testing.expectEqual(@as(usize, 1), loaded.meta.user_turns);
    try testing.expectEqualStrings("PASO uno", loaded.meta.title.?);
    try testing.expectEqualStrings(try srv.cwd("a"), loaded.meta.cwd);
    try testing.expectEqualStrings("openai/gpt-sessions", loaded.meta.model);
}

test "restaurar por prefijo en otra terminal: pantalla, contexto del modelo y la misma sesión" {
    if (!supports_shell) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var srv = try Server.start(alloc, &tmp, 18802);
    defer srv.deinit();

    var id: []const u8 = undefined;
    {
        const first = try srv.app(.{ .system = "SYSTEM-VIEJO" });
        defer first.deinit();
        try submit(first, "PASO uno");
        id = try alloc.dupe(u8, first.savedSessionId().?);
    }

    // Terminal nueva (otro system prompt: el binario pudo actualizarse).
    const app = try srv.app(.{ .system = "SYSTEM-NUEVO" });
    defer app.deinit();
    try app.resumeAtStartup(.{ .id = id[0..5] }, true);
    try testing.expectEqualStrings(id, app.sessionIdForTesting());

    const t = try transcript(alloc, app);
    try expectContains(t, "PASO uno");
    try expectContains(t, "Echo the marker");
    try expectContains(t, "PASO-HECHO");
    try expectContains(t, "RESPUESTA-FINAL");
    try expectContains(t, try std.fmt.allocPrint(alloc, "sesión {s} restaurada · 1 turno", .{id}));
    // Repintar no re-ejecuta: el modelo no recibió nada todavía.
    const before = try helpers.readFileAlloc(alloc, srv.log);

    // Seguir trabajando: el modelo recibe la conversación vieja con el
    // system prompt vigente, y todo sigue en la MISMA sesión.
    try submit(app, "y ahora qué");
    const after = try helpers.readFileAlloc(alloc, srv.log);
    try testing.expect(after.len > before.len);
    const body = try srv.lastBody();
    try expectContains(body, "PASO uno");
    try expectContains(body, "PASO-HECHO");
    try expectContains(body, "SYSTEM-NUEVO");
    try expectMissing(body, "SYSTEM-VIEJO");
    try testing.expectEqualStrings(id, app.savedSessionId().?);

    var store = try srv.store();
    defer store.close(alloc);
    try testing.expectEqual(@as(usize, 1), try store.count(null));
    const loaded = (try store.load(alloc, id)).?;
    try testing.expectEqual(@as(usize, 2), loaded.meta.user_turns);
    try testing.expectEqual(app.messages.items.len, loaded.bodies.len);
    try expectContains(loaded.bodies[0], "SYSTEM-NUEVO");
}

test "-c: la sesión más reciente de ESTE directorio" {
    if (!supports_shell) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var srv = try Server.start(alloc, &tmp, 18803);
    defer srv.deinit();

    var ids: [3][]const u8 = undefined;
    for ([_][]const u8{ "hola uno", "hola dos", "hola tres" }, [_][]const u8{ "a", "a", "b" }, 0..) |prompt, sub, i| {
        const app = try srv.app(.{ .sub = sub });
        defer app.deinit();
        try submit(app, prompt);
        ids[i] = try alloc.dupe(u8, app.savedSessionId().?);
        // Recencia distinta aunque el reloj sea rápido.
        std.Io.sleep(srv.threaded.io(), std.Io.Duration.fromMilliseconds(5), .awake) catch {};
    }

    const app = try srv.app(.{ .sub = "a" });
    defer app.deinit();
    try app.resumeAtStartup(.latest, true);
    // "hola tres" es más nueva, pero de otro directorio.
    try testing.expectEqualStrings(ids[1], app.sessionIdForTesting());
    try expectContains(try transcript(alloc, app), "hola dos");

    // Un directorio sin sesiones lo dice y arranca una nueva.
    try helpers.makeDir(alloc, try srv.cwd("c"));
    const empty = try srv.app(.{ .sub = "c" });
    defer empty.deinit();
    try empty.resumeAtStartup(.latest, true);
    try expectContains(try transcript(alloc, empty), "no hay sesiones anteriores en este directorio");
    try testing.expect(empty.savedSessionId() == null);
}

test "/clear y /new empiezan otra sesión y la anterior queda intacta" {
    if (!supports_shell) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var srv = try Server.start(alloc, &tmp, 18804);
    defer srv.deinit();

    const app = try srv.app(.{});
    defer app.deinit();
    try submit(app, "hola uno");
    const first = try alloc.dupe(u8, app.savedSessionId().?);
    try submit(app, "/clear");
    try testing.expect(app.savedSessionId() == null);
    try submit(app, "hola dos");
    const second = try alloc.dupe(u8, app.savedSessionId().?);
    try submit(app, "/new");
    try submit(app, "hola tres");
    const third = try alloc.dupe(u8, app.savedSessionId().?);
    try testing.expect(!std.mem.eql(u8, first, second));
    try testing.expect(!std.mem.eql(u8, second, third));

    var store = try srv.store();
    defer store.close(alloc);
    try testing.expectEqual(@as(usize, 3), try store.count(null));
    const old = (try store.load(alloc, first)).?;
    try testing.expectEqual(@as(usize, 1), old.meta.user_turns);
    try testing.expectEqualStrings("hola uno", old.meta.title.?);
    const newer = (try store.load(alloc, second)).?;
    try testing.expectEqualStrings("hola dos", newer.meta.title.?);
    // La nueva no arrastra la conversación anterior.
    for (newer.bodies) |body| try expectMissing(body, "hola uno");
}

test "/rename: el título con el que la sesión aparece en /resume" {
    if (!supports_shell) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var srv = try Server.start(alloc, &tmp, 18805);
    defer srv.deinit();

    var id: []const u8 = undefined;
    {
        const app = try srv.app(.{});
        defer app.deinit();
        try submit(app, "hola");
        try submit(app, "/rename Refactor del parser");
        id = try alloc.dupe(u8, app.savedSessionId().?);
        try expectContains(try transcript(alloc, app), try std.fmt.allocPrint(alloc, "sesión {s} · Refactor del parser", .{id}));
    }
    var store = try srv.store();
    defer store.close(alloc);
    const meta = (try store.loadMeta(alloc, id)).?;
    try testing.expectEqualStrings("Refactor del parser", meta.title.?);

    const app = try srv.app(.{});
    defer app.deinit();
    try submit(app, "/resume");
    const f = try footer(alloc, app);
    try expectContains(f, "Sessions 1");
    try expectContains(f, try std.fmt.allocPrint(alloc, "{s}  Refactor del parser", .{id}));
}

test "picker: Tab alterna el alcance, lo tecleado filtra y enter restaura" {
    if (!supports_shell) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var srv = try Server.start(alloc, &tmp, 18806);
    defer srv.deinit();

    var beta: []const u8 = undefined;
    for ([_][]const u8{ "alfa tarea", "beta tarea" }, [_][]const u8{ "a", "b" }) |prompt, sub| {
        const app = try srv.app(.{ .sub = sub });
        defer app.deinit();
        try submit(app, prompt);
        beta = try alloc.dupe(u8, app.savedSessionId().?);
    }

    const app = try srv.app(.{ .sub = "a" });
    defer app.deinit();
    try submit(app, "/resume");
    var f = try footer(alloc, app);
    try expectContains(f, "Sessions 1");
    try expectContains(f, "[Current workspace]");
    try expectContains(f, "alfa tarea");

    try app.ingestByte('\t');
    f = try footer(alloc, app);
    try expectContains(f, "Sessions 2");
    try expectContains(f, "[All workspaces]");

    for ("beta") |b| try app.ingestByte(b);
    f = try footer(alloc, app);
    try expectContains(f, "Sessions 1");
    try expectMissing(f, "alfa tarea");

    try app.ingestByte('\r');
    try testing.expectEqualStrings(beta, app.sessionIdForTesting());
    try testing.expectEqualStrings("", app.composerTextForTesting());
    try expectContains(try transcript(alloc, app), "beta tarea");
    // Esc cierra el picker (y su filtro) sin restaurar nada. El decoder
    // espera su timeout para separar un ESC desnudo de una secuencia; el
    // tick del frame lo resuelve.
    try submit(app, "/resume");
    for ("alfa") |b| try app.ingestByte(b);
    try app.ingestByte(0x1b);
    const start = tui.app.ThriftyApp.nowMillisForTesting();
    while (tui.app.ThriftyApp.nowMillisForTesting() - start < 40) {}
    var should_exit = false;
    const cb = app.callbacks(&should_exit);
    try cb.commit_frame(cb.ctx);
    try expectMissing(try footer(alloc, app), "Sessions");
    try testing.expectEqualStrings("", app.composerTextForTesting());
    try testing.expectEqualStrings(beta, app.sessionIdForTesting());
}

test "candado: una sesión abierta en otra terminal se continúa en una copia" {
    if (!supports_shell) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var srv = try Server.start(alloc, &tmp, 18807);
    defer srv.deinit();

    const owner = try srv.app(.{ .lock = true });
    try submit(owner, "hola original");
    const id = try alloc.dupe(u8, owner.savedSessionId().?);

    {
        const other = try srv.app(.{ .lock = true });
        defer other.deinit();
        try other.resumeAtStartup(.{ .id = id }, true);
        try testing.expect(!std.mem.eql(u8, id, other.sessionIdForTesting()));
        try expectContains(try transcript(alloc, other), "está abierta en otra terminal");
        try submit(other, "seguimos aparte");
        var store = try srv.store();
        defer store.close(alloc);
        try testing.expectEqual(@as(usize, 2), try store.count(null));
        const original = (try store.load(alloc, id)).?;
        try testing.expectEqual(@as(usize, 1), original.meta.user_turns);
        const copy = (try store.load(alloc, other.savedSessionId().?)).?;
        try testing.expectEqual(@as(usize, 2), copy.meta.user_turns);
    }

    // Cerrada la terminal dueña, la sesión se retoma en su propio id.
    owner.deinit();
    const back = try srv.app(.{ .lock = true });
    defer back.deinit();
    try back.resumeAtStartup(.{ .id = id }, true);
    try testing.expectEqualStrings(id, back.sessionIdForTesting());
}

test "sin directorio de sesiones no se guarda nada y /resume lo dice" {
    if (!supports_shell) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var srv = try Server.start(alloc, &tmp, 18808);
    defer srv.deinit();

    const app = try srv.app(.{ .sessions = false });
    defer app.deinit();
    try submit(app, "hola");
    try testing.expect(app.savedSessionId() == null);
    try submit(app, "/resume");
    try expectContains(try transcript(alloc, app), "el historial de sesiones está apagado");
}

test "id desconocido o ambiguo avisa sin tocar la conversación" {
    if (!supports_shell) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var srv = try Server.start(alloc, &tmp, 18809);
    defer srv.deinit();

    const app = try srv.app(.{});
    defer app.deinit();
    try submit(app, "hola");
    const id = try alloc.dupe(u8, app.savedSessionId().?);
    const before = app.messages.items.len;
    try submit(app, "/resume zzzzzzzz");
    try expectContains(try transcript(alloc, app), "no hay ninguna sesión «zzzzzzzz»");
    try testing.expectEqual(before, app.messages.items.len);
    try testing.expectEqualStrings(id, app.sessionIdForTesting());
    // /resume <n> fuera de rango tampoco cambia nada.
    try submit(app, "/resume 9");
    try expectContains(try transcript(alloc, app), "no hay una sesión con ese número");
    try testing.expectEqualStrings(id, app.sessionIdForTesting());
}

test "la compactación vigente se guarda y vuelve con la sesión" {
    if (!supports_shell) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var srv = try Server.start(alloc, &tmp, 18810);
    defer srv.deinit();

    var id: []const u8 = undefined;
    {
        const app = try srv.app(.{});
        defer app.deinit();
        try submit(app, "hola uno");
        try submit(app, "hola dos");
        try app.compaction_state.set(app.alloc, "## Objetivo\nresumen guardado", 3, 900, 300, app.messages.items.len);
        try submit(app, "hola tres");
        id = try alloc.dupe(u8, app.savedSessionId().?);
    }
    const app = try srv.app(.{});
    defer app.deinit();
    try app.resumeAtStartup(.{ .id = id }, true);
    try testing.expect(app.compaction_state.active());
    try testing.expectEqualStrings("## Objetivo\nresumen guardado", app.compaction_state.summary);
    try testing.expectEqual(@as(usize, 3), app.compaction_state.first_kept);
    // El request siguiente viaja compactado: el resumen va, el turno viejo no.
    try submit(app, "hola cuatro");
    const body = try srv.lastBody();
    try expectContains(body, "resumen guardado");
    try expectMissing(body, "hola uno");
}
