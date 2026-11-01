//! CONTRATO integration:tui-system-prompt — prompt de la TUI y grafo de
//! Grepy con piezas reales: ThriftyApp + LitellmModel con transporte HTTP de
//! verdad contra un servidor local + entorno local que corre /bin/sh.
//!
//! Escenarios:
//! 1. El prompt rendido con las variables del entorno real es el que viaja,
//!    junto al schema de Grepy que explica el grafo; un saludo se contesta en
//!    UNA llamada, sin herramientas.
//! 2. El tool call que manda el modelo con el schema nuevo ({query, graph_op}
//!    sin mode) ejecuta codegraph de verdad (un codegraph falso en el PATH
//!    deja ver los argumentos) y el paso se pinta como Grepy(graph impact …).
const std = @import("std");
const builtin = @import("builtin");
const helpers = @import("test_helpers");
const miniswe = @import("miniswe");
const tui = miniswe.tui;
const litellm = miniswe.models.litellm;
const testing = std.testing;

/// Servidor guionado por el último mensaje; guarda cada body en `log`.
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
    \\        if last.get("role") == "user" and "RADIO" in lt:
    \\            args = json.dumps({"graph_op": "impact", "query": "load_unified"})
    \\            resp = reply({"role": "assistant", "content": None, "tool_calls": [
    \\                {"id": "c1", "type": "function", "function": {"name": "Grepy", "arguments": args}}]})
    \\        elif last.get("role") == "user":
    \\            resp = reply({"role": "assistant", "content": "QUE-ONDA-RESPUESTA"})
    \\        else:
    \\            resp = reply({"role": "assistant", "content": "FIN-RADIO"})
    \\        data = json.dumps(resp).encode()
    \\        self.send_response(200); self.send_header("Content-Type", "application/json")
    \\        self.send_header("Content-Length", str(len(data))); self.end_headers(); self.wfile.write(data)
    \\http.server.ThreadingHTTPServer(("127.0.0.1", port), H).serve_forever()
;

/// codegraph falso: deja ver con qué argumentos lo llamó Grepy.
const FAKE_CODEGRAPH =
    \\#!/bin/sh
    \\echo "RADIO-FALSO $*"
    \\
;

const Fixture = struct {
    alloc: std.mem.Allocator,
    threaded: std.Io.Threaded,
    server: std.process.Child,
    dir: []const u8,
    log: []const u8,
    prompt: []const u8,
    app: *tui.app.ThriftyApp,

    fn deinit(self: *Fixture) void {
        self.app.deinit();
        self.server.kill(self.threaded.io());
        self.threaded.deinit();
    }

    /// Cada request que viajó, en orden.
    fn requests(self: *Fixture) ![]const std.json.Value {
        const raw = helpers.readFileAlloc(self.alloc, self.log) catch "";
        var out: std.ArrayList(std.json.Value) = .empty;
        var lines = std.mem.splitScalar(u8, raw, '\n');
        while (lines.next()) |line| {
            if (line.len == 0) continue;
            try out.append(self.alloc, try helpers.parseJson(self.alloc, line));
        }
        return out.items;
    }

    fn transcript(self: *Fixture) ![]const u8 {
        return stripSgr(self.alloc, try self.app.transcriptTextForTesting(self.alloc));
    }
};

fn setup(alloc: std.mem.Allocator, tmp: *std.testing.TmpDir, port: u16) !Fixture {
    var threaded = std.Io.Threaded.init(alloc, .{});
    const io = threaded.io();
    const repo = try std.process.currentPathAlloc(io, alloc);
    const dir = try std.fmt.allocPrint(alloc, "{s}/.zig-cache/tmp/{s}", .{ repo, tmp.sub_path[0..] });
    const script = try std.fmt.allocPrint(alloc, "{s}/srv_prompt.py", .{dir});
    const log = try std.fmt.allocPrint(alloc, "{s}/bodies.jsonl", .{dir});
    try helpers.writeFile(alloc, script, SERVER_SCRIPT);
    const bin_dir = try std.fmt.allocPrint(alloc, "{s}/bin", .{dir});
    try helpers.makeDir(alloc, bin_dir);
    const fake = try std.fmt.allocPrint(alloc, "{s}/codegraph", .{bin_dir});
    try helpers.writeFile(alloc, fake, FAKE_CODEGRAPH);
    _ = try helpers.runChild(alloc, &.{ "chmod", "+x", fake }, null);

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
        .model_name = "openai/gpt-prompt",
        .cost_tracking = "ignore_errors",
        .search_tool = .grepy,
        .describe_commands = true,
    }, env, litellm.defaultRuntime());

    // PATH con el codegraph falso primero: el comando que arma Grepy corre
    // tal cual, sin tocar el codegraph real.
    var proc_env = try helpers.processEnv(alloc);
    const path = try std.fmt.allocPrint(alloc, "{s}:{s}", .{ bin_dir, proc_env.get("PATH") orelse "/usr/bin:/bin" });
    var shell_env: std.json.ObjectMap = .empty;
    try shell_env.put(alloc, "PATH", .{ .string = path });
    const local_env = try miniswe.environments.local.LocalEnvironment.init(alloc, .{
        .cwd = dir,
        .timeout = 30,
        .env = .{ .object = shell_env },
    });
    // Mismo armado que el binario: variables del entorno real → prompt.
    const prompt = try tui.system_prompt.render(alloc, null, try local_env.getTemplateVars(alloc));
    // Mismo armado que el binario: el entorno real como nota del primer turno
    // (el cwd vive FUERA del system prompt para no romper el cache).
    const note = try tui.system_prompt.environmentNote(alloc, try local_env.getTemplateVars(alloc));
    const app = try tui.app.ThriftyApp.init(alloc, .{
        .model = model.interface(),
        .tool_rows = .detailed,
        .cwd = dir,
        .env = .{ .local = local_env },
        .system_prompt = prompt,
        .initial_harness_note = note,
        .cols = 100,
    });
    return .{ .alloc = alloc, .threaded = threaded, .server = server, .dir = dir, .log = log, .prompt = prompt, .app = app };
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

fn grepyFunction(body: std.json.Value) !std.json.ObjectMap {
    for (body.object.get("tools").?.array.items) |t| {
        const f = t.object.get("function").?.object;
        if (std.mem.eql(u8, helpers.str(f.get("name").?), "Grepy")) return f;
    }
    return error.TestExpectedGrepyTool;
}

const supports_shell = switch (builtin.target.os.tag) {
    .linux, .macos => true,
    else => false,
};

test "el prompt real viaja con el schema del grafo y un saludo cierra en una llamada" {
    if (!supports_shell) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var fx = try setup(alloc, &tmp, 18785);
    defer fx.deinit();

    try submit(fx.app, "kiovole");
    const reqs = try fx.requests();
    // Charla: una sola llamada, sin herramientas ejecutadas.
    try testing.expectEqual(@as(usize, 1), reqs.len);
    const msgs = reqs[0].object.get("messages").?.array.items;
    try testing.expectEqualStrings("system", helpers.str(msgs[0].object.get("role").?));
    const sys = helpers.str(msgs[0].object.get("content").?);
    try testing.expectEqualStrings(fx.prompt, sys);
    // El system prompt ya no depende del proyecto: el cwd NO viaja ahí.
    try testing.expect(std.mem.indexOf(u8, sys, fx.dir) == null);
    // El entorno real viaja como nota de harness del primer turno del usuario.
    try testing.expectEqualStrings("user", helpers.str(msgs[1].object.get("role").?));
    const user = helpers.str(msgs[1].object.get("content").?);
    try expectContains(user, try std.fmt.allocPrint(alloc, "Working directory: {s} (system: ", .{fx.dir}));
    try expectContains(user, "killed after 30 s.");
    try expectContains(sys, "reply briefly and directly, without tools.");
    // El schema de Grepy que viajó explica el grafo.
    const grepy_fn = try grepyFunction(reqs[0]);
    // Contrato #45 (v6d): el radio se pide antes de renombrar, borrar o
    // cambiar la firma.
    try expectContains(helpers.str(grepy_fn.get("description").?), "before renaming, deleting or changing its signature");
    const op = grepy_fn.get("parameters").?.object.get("properties").?.object.get("graph_op").?.object;
    try expectContains(helpers.str(op.get("description").?), "default impact");
    try expectContains(try fx.transcript(), "QUE-ONDA-RESPUESTA");
}

test "graph_op sin mode corre codegraph de verdad y se pinta como Grepy(graph impact …)" {
    if (!supports_shell) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var fx = try setup(alloc, &tmp, 18786);
    defer fx.deinit();

    try submit(fx.app, "RADIO ¿qué se rompe si cambio load_unified?");
    const t = try fx.transcript();
    try expectContains(t, "Grepy(graph impact 'load_unified')");
    try expectContains(t, "RADIO-FALSO impact load_unified");
    try expectContains(t, "FIN-RADIO");
    // La observación que volvió al modelo es la salida de codegraph.
    const reqs = try fx.requests();
    try testing.expectEqual(@as(usize, 2), reqs.len);
    const second = try std.json.Stringify.valueAlloc(alloc, reqs[1].object.get("messages").?, .{});
    try expectContains(second, "RADIO-FALSO impact load_unified");
}
