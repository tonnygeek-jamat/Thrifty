//! CONTRATO integration:fix-utf8-plantillas — UTF-8 con piezas reales
//! (lote utf8-plantillas, parte 1).
//!
//! - tojson-utf8-invalido + plantillas-bytes-vs-chars: ThriftyApp + modelo
//!   real por HTTP + bash local, con el observation_template de la config
//!   builtin (`| tojson`). El servidor falso decodifica cada body en modo
//!   ESTRICTO (utf-8 + json) y responde 400 si falla: antes, un `printf` con
//!   bytes sueltos envenenaba la sesión, el recorte de 16 KB dejaba la cola a
//!   mitad de carácter y el head de 5000 bytes partía un '─'.
//! - plantillas-bytes-vs-chars: diferencial contra jinja2 (si está instalado)
//!   y LitellmModel.formatObservationMessages con 4000 '─'.
//! - repair-mojibake-panic: la entrega de COMPLETE_TASK con mojibake y un
//!   carácter truncado sigue el camino real Submitted → repairMojibake.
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

// Cada body se guarda en <dir>/bodyN.json; si no decodifica estricto, además
// <dir>/INVALID_N y la respuesta es 400 (lo que hace un proveedor estricto).
const SERVER_SCRIPT =
    \\import http.server, json, os, sys
    \\port = int(sys.argv[1]); outdir = sys.argv[2]
    \\CMDS = [
    \\    r"printf 'A\200B\377C\n'",
    \\    r"""python3 -c "import sys; sys.stdout.buffer.write(b'\xc3\xa9' * 20000 + b'\n')" """,
    \\    r"""python3 -c "import sys; sys.stdout.buffer.write(b'a' * 4999 + b'\xe2\x94\x80' + b'a' * 5500 + b'\n')" """,
    \\]
    \\turn = [0]
    \\class H(http.server.BaseHTTPRequestHandler):
    \\    def log_message(self, *a): pass
    \\    def do_GET(self):
    \\        self.send_response(200); self.send_header("Content-Length", "2"); self.end_headers(); self.wfile.write(b"ok")
    \\    def reply(self, code, obj):
    \\        data = json.dumps(obj).encode()
    \\        self.send_response(code); self.send_header("Content-Type", "application/json")
    \\        self.send_header("Content-Length", str(len(data))); self.end_headers(); self.wfile.write(data)
    \\    def do_POST(self):
    \\        raw = self.rfile.read(int(self.headers.get("Content-Length", 0)))
    \\        turn[0] += 1
    \\        n = turn[0]
    \\        with open(os.path.join(outdir, "body%d.json" % n), "wb") as f: f.write(raw)
    \\        try:
    \\            json.loads(raw.decode("utf-8"))
    \\        except Exception as e:
    \\            with open(os.path.join(outdir, "INVALID_%d" % n), "w") as f: f.write(str(e))
    \\            self.reply(400, {"error": {"message": "invalid utf-8 body"}})
    \\            return
    \\        if n <= len(CMDS):
    \\            msg = {"role": "assistant", "content": "",
    \\                   "tool_calls": [{"id": "c%d" % n, "type": "function", "function": {
    \\                       "name": "bash", "arguments": json.dumps({"command": CMDS[n - 1]})}}]}
    \\            finish = "tool_calls"
    \\        else:
    \\            msg = {"role": "assistant", "content": "listo-final"}
    \\            finish = "stop"
    \\        self.reply(200, {"id": "x", "object": "chat.completion", "created": 0, "model": "fake",
    \\                "choices": [{"index": 0, "message": msg, "finish_reason": finish}],
    \\                "usage": {"prompt_tokens": 10, "completion_tokens": 5}})
    \\http.server.ThreadingHTTPServer(("127.0.0.1", port), H).serve_forever()
;

// Renderiza cada caso con jinja2 (Template + StrictUndefined, como
// mini-swe-agent) y escribe la lista de resultados.
const JINJA_SCRIPT =
    \\import json, sys
    \\from jinja2 import StrictUndefined, Template
    \\cases = json.load(open(sys.argv[1], encoding="utf-8"))
    \\out = []
    \\for c in cases:
    \\    text = c["piece"] * c["count"]
    \\    out.append(Template(c["template"], undefined=StrictUndefined).render(
    \\        output={"output": text, "returncode": 0, "exception_info": ""}))
    \\json.dump(out, open(sys.argv[2], "w", encoding="utf-8"))
;

fn submit(app: *tui.app.ThriftyApp, text: []const u8) !void {
    for (text) |b| try app.ingestByte(b);
    try app.ingestByte('\r');
}

fn repeat(alloc: std.mem.Allocator, piece: []const u8, n: usize) ![]u8 {
    const out = try alloc.alloc(u8, piece.len * n);
    for (0..n) |i| @memcpy(out[i * piece.len ..][0..piece.len], piece);
    return out;
}

fn builtinObservationTemplate(alloc: std.mem.Allocator, name: []const u8) ![]const u8 {
    const spec = try std.fmt.allocPrint(alloc, "builtin:{s}", .{name});
    const cfg = try miniswe.config.getConfigFromSpec(alloc, spec, null);
    return cfg.object.get("model").?.object.get("observation_template").?.string;
}

/// Contenido del último mensaje `tool` de un body capturado.
fn lastToolContent(alloc: std.mem.Allocator, body: []const u8) ![]const u8 {
    const v = try std.json.parseFromSliceLeaky(std.json.Value, alloc, body, .{});
    const msgs = v.object.get("messages").?.array.items;
    var i = msgs.len;
    while (i > 0) {
        i -= 1;
        const role = msgs[i].object.get("role") orelse continue;
        if (role == .string and std.mem.eql(u8, role.string, "tool")) return helpers.msgText(msgs[i]);
    }
    return error.NoToolMessage;
}

fn expectContains(haystack: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, haystack, needle) == null) {
        const shown = haystack[0..@min(haystack.len, 600)];
        std.debug.print("\n--- no se encontró «{s}» en:\n{s}\n", .{ needle, shown });
        return error.TestExpectedContains;
    }
}

fn startServer(alloc: std.mem.Allocator, io: std.Io, dir: []const u8, port: []const u8) !std.process.Child {
    const script = try std.fmt.allocPrint(alloc, "{s}/srv_utf8.py", .{dir});
    try helpers.writeFile(alloc, script, SERVER_SCRIPT);
    const server = try std.process.spawn(io, .{
        .argv = &.{ "python3", script, port, dir },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    const base = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{s}", .{port});
    var tries: usize = 0;
    while (tries < 200) : (tries += 1) {
        const ok_url = try std.fmt.allocPrint(alloc, "{s}/ok", .{base});
        if (miniswe.httpclient.get(alloc, ok_url, .{})) |r| {
            if (r.status == 200) return server;
        } else |_| std.Io.sleep(io, std.Io.Duration.fromMilliseconds(50), .awake) catch {};
    }
    return error.ServerNotReady;
}

test "tojson-utf8-invalido + plantillas-bytes-vs-chars: bodies UTF-8 válidos con bytes sueltos y salidas multibyte" {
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
    var server = try startServer(alloc, io, dir, "20040");
    defer server.kill(io);

    var env = try helpers.makeEnv(alloc, &.{
        .{ "OPENAI_API_BASE", "http://127.0.0.1:20040" },
        .{ "OPENAI_API_KEY", "fake-key" },
    });
    var base_cfg: std.json.ObjectMap = .empty;
    try base_cfg.put(alloc, "cost_tracking", .{ .string = "ignore_errors" });
    try base_cfg.put(alloc, "observation_template", .{ .string = try builtinObservationTemplate(alloc, "mini.yaml") });
    const cfg: std.json.Value = .{ .object = base_cfg };
    const model = try miniswe.models.getModel(alloc, "openai/fake", &cfg, &env, .{});
    switch (model) {
        .litellm => |m| m.runtime = litellm.defaultRuntime(),
        .litellm_textbased => |m| m.inner.runtime = litellm.defaultRuntime(),
        else => {},
    }
    const app = try tui.app.ThriftyApp.init(alloc, .{
        .model = model,
        .model_name = "openai/fake",
        .model_label = "openai/fake",
        .env = .{ .local = try miniswe.environments.local.LocalEnvironment.init(alloc, .{ .cwd = dir }) },
        .cwd = dir,
        .rows = 30,
        .cols = 100,
        .step_limit = 0,
    });
    defer app.deinit();

    try submit(app, "revisa");
    try testing.expect(std.mem.indexOf(u8, app.frameBytes(), "listo-final") != null);

    // Ningún body inválido: antes el 2.º ya llevaba los bytes 0x80/0xff crudos.
    for (1..5) |n| {
        const bad = try std.fmt.allocPrint(alloc, "{s}/INVALID_{d}", .{ dir, n });
        if (helpers.fileExists(alloc, bad)) {
            std.debug.print("\n--- body {d} inválido: {s}\n", .{ n, try helpers.readFileAlloc(alloc, bad) });
            return error.InvalidBody;
        }
    }
    const body = struct {
        fn read(a: std.mem.Allocator, d: []const u8, n: usize) ![]const u8 {
            return helpers.readFileAlloc(a, try std.fmt.allocPrint(a, "{s}/body{d}.json", .{ d, n }));
        }
    };

    // Paso 1: la salida llega saneada como errors="replace".
    const obs1 = try lastToolContent(alloc, try body.read(alloc, dir, 2));
    try expectContains(obs1, "A\u{FFFD}B\u{FFFD}C");

    // Paso 2: 40001 B recortados a la cola de 16 KB; la cola empieza en una
    // 'é' completa (antes, en el segundo byte de una) y, con el largo en code
    // points, va entera por la rama corta.
    const obs2 = try lastToolContent(alloc, try body.read(alloc, dir, 3));
    try expectContains(obs2, "[output truncated: the first 24002 bytes were omitted] ...\\né");
    try testing.expect(std.mem.indexOf(u8, obs2, "output_head") == null);

    // Paso 3: 10501 caracteres (10503 B): rama larga; el head son 5000
    // caracteres y termina en el '─' completo, como en Python.
    const obs3 = try lastToolContent(alloc, try body.read(alloc, dir, 4));
    try expectContains(obs3, "a─\",\n  \"output_tail\": \"");
    try expectContains(obs3, "\"elided_chars\": 501,");
}

test "plantillas-bytes-vs-chars: diferencial contra jinja2 con salidas multibyte" {
    if (!supports_shell) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    // Los hijos no heredan el entorno: el python3 con jinja2 se busca en
    // el PATH real del proceso de tests. Sin jinja2, el diferencial se salta.
    const path = if (std.c.getenv("PATH")) |p| std.mem.span(p) else "/usr/bin:/bin";
    var py_env = try helpers.makeEnv(alloc, &.{.{ "PATH", path }});
    const probe = helpers.runChild(alloc, &.{ "/usr/bin/env", "python3", "-c", "import jinja2" }, &py_env) catch return error.SkipZigTest;
    if (probe.code != 0) return error.SkipZigTest;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var threaded = std.Io.Threaded.init(alloc, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const repo = try std.process.currentPathAlloc(io, alloc);
    const dir = try std.fmt.allocPrint(alloc, "{s}/.zig-cache/tmp/{s}", .{ repo, tmp.sub_path[0..] });

    const Tpl = struct { name: []const u8, json: bool };
    const templates = [_]Tpl{
        .{ .name = "mini.yaml", .json = true },
        .{ .name = "default.yaml", .json = false },
        .{ .name = "benchmarks/swebench.yaml", .json = false },
    };
    const Out = struct { piece: []const u8, count: usize };
    const outputs = [_]Out{
        .{ .piece = "─", .count = 3400 },
        .{ .piece = "─", .count = 4000 },
        .{ .piece = "─", .count = 12000 },
        .{ .piece = "é", .count = 6000 },
        .{ .piece = "漢", .count = 4000 },
        .{ .piece = "🎶", .count = 11000 },
        .{ .piece = "a", .count = 12000 },
        .{ .piece = "ab─", .count = 3500 },
    };

    var cases = std.json.Array.init(alloc);
    for (templates) |t| {
        const src = try builtinObservationTemplate(alloc, t.name);
        for (outputs) |o| {
            var c: std.json.ObjectMap = .empty;
            try c.put(alloc, "template", .{ .string = src });
            try c.put(alloc, "piece", .{ .string = o.piece });
            try c.put(alloc, "count", .{ .integer = @intCast(o.count) });
            try cases.append(.{ .object = c });
        }
    }
    const cases_path = try std.fmt.allocPrint(alloc, "{s}/cases.json", .{dir});
    const results_path = try std.fmt.allocPrint(alloc, "{s}/results.json", .{dir});
    const script = try std.fmt.allocPrint(alloc, "{s}/jinja_ref.py", .{dir});
    try helpers.writeFile(alloc, cases_path, try std.json.Stringify.valueAlloc(alloc, std.json.Value{ .array = cases }, .{}));
    try helpers.writeFile(alloc, script, JINJA_SCRIPT);
    const ran = try helpers.runChild(alloc, &.{ "/usr/bin/env", "python3", script, cases_path, results_path }, &py_env);
    if (ran.code != 0) {
        std.debug.print("\n--- jinja2 falló:\n{s}\n", .{ran.stderr});
        return error.JinjaFailed;
    }
    const expected = try std.json.parseFromSliceLeaky(std.json.Value, alloc, try helpers.readFileAlloc(alloc, results_path), .{});

    var index: usize = 0;
    for (templates) |t| {
        const src = try builtinObservationTemplate(alloc, t.name);
        for (outputs) |o| {
            defer index += 1;
            const text = try repeat(alloc, o.piece, o.count);
            var out: std.json.ObjectMap = .empty;
            try out.put(alloc, "output", .{ .string = text });
            try out.put(alloc, "returncode", .{ .integer = 0 });
            try out.put(alloc, "exception_info", .{ .string = "" });
            var vars: std.json.ObjectMap = .empty;
            try vars.put(alloc, "output", .{ .object = out });
            const got = try miniswe.template.render(alloc, src, .{ .object = vars });
            try testing.expect(std.unicode.utf8ValidateSlice(got));
            const want = expected.array.items[index].string;
            const same = if (t.json) same: {
                // jinja2 escapa todo lo no ASCII (\uXXXX); Thrifty lo manda
                // crudo: se comparan los valores JSON.
                const gv = try std.json.parseFromSliceLeaky(std.json.Value, alloc, got, .{});
                const wv = try std.json.parseFromSliceLeaky(std.json.Value, alloc, want, .{});
                break :same helpers.jsonEq(wv, gv);
            } else std.mem.eql(u8, std.mem.trimEnd(u8, got, "\n"), std.mem.trimEnd(u8, want, "\n"));
            if (!same) {
                std.debug.print("\n--- difiere de jinja2: {s} con {d} × «{s}»\n", .{ t.name, o.count, o.piece });
                return error.DiffersFromJinja;
            }
        }
    }
}

test "plantillas-bytes-vs-chars: LitellmModel manda entera una salida de 4000 '─'" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var env = try helpers.makeEnv(alloc, &.{.{ "OPENAI_API_KEY", "fake-key" }});
    var base_cfg: std.json.ObjectMap = .empty;
    try base_cfg.put(alloc, "cost_tracking", .{ .string = "ignore_errors" });
    try base_cfg.put(alloc, "observation_template", .{ .string = try builtinObservationTemplate(alloc, "mini.yaml") });
    const cfg: std.json.Value = .{ .object = base_cfg };
    const model = try miniswe.models.getModel(alloc, "openai/fake", &cfg, &env, .{});

    var action: std.json.ObjectMap = .empty;
    try action.put(alloc, "command", .{ .string = "python3 -c \"print('─' * 4000)\"" });
    try action.put(alloc, "tool_call_id", .{ .string = "c1" });
    var actions = std.json.Array.init(alloc);
    try actions.append(.{ .object = action });
    var extra: std.json.ObjectMap = .empty;
    try extra.put(alloc, "actions", .{ .array = actions });
    var msg: std.json.ObjectMap = .empty;
    try msg.put(alloc, "role", .{ .string = "assistant" });
    try msg.put(alloc, "content", .{ .string = "" });
    try msg.put(alloc, "extra", .{ .object = extra });

    const text = try std.mem.concat(alloc, u8, &.{ try repeat(alloc, "─", 4000), "\n" });
    var out: std.json.ObjectMap = .empty;
    try out.put(alloc, "output", .{ .string = text });
    try out.put(alloc, "returncode", .{ .integer = 0 });
    try out.put(alloc, "exception_info", .{ .string = "" });
    const obs = try model.formatObservationMessages(alloc, .{ .object = msg }, &.{.{ .object = out }}, null);
    const content = helpers.msgText(obs[0]);
    try testing.expect(std.unicode.utf8ValidateSlice(content));
    try testing.expect(std.mem.indexOf(u8, content, "elided") == null);
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, alloc, content, .{});
    try testing.expectEqualStrings(text, parsed.object.get("output").?.string);
}

/// Reply con un tool call bash (contrato de la entrega por COMPLETE_TASK).
fn bashReply(alloc: std.mem.Allocator, command: []const u8) !std.json.Value {
    var args: std.json.ObjectMap = .empty;
    try args.put(alloc, "command", .{ .string = command });
    var function: std.json.ObjectMap = .empty;
    try function.put(alloc, "name", .{ .string = "bash" });
    try function.put(alloc, "arguments", .{ .string = try std.json.Stringify.valueAlloc(alloc, std.json.Value{ .object = args }, .{}) });
    var call: std.json.ObjectMap = .empty;
    try call.put(alloc, "id", .{ .string = "call_0" });
    try call.put(alloc, "type", .{ .string = "function" });
    try call.put(alloc, "function", .{ .object = function });
    var calls = std.json.Array.init(alloc);
    try calls.append(.{ .object = call });
    var act: std.json.ObjectMap = .empty;
    try act.put(alloc, "command", .{ .string = command });
    try act.put(alloc, "tool_call_id", .{ .string = "call_0" });
    var actions = std.json.Array.init(alloc);
    try actions.append(.{ .object = act });
    var extra: std.json.ObjectMap = .empty;
    try extra.put(alloc, "actions", .{ .array = actions });
    var m: std.json.ObjectMap = .empty;
    try m.put(alloc, "role", .{ .string = "assistant" });
    try m.put(alloc, "content", .{ .string = "" });
    try m.put(alloc, "tool_calls", .{ .array = calls });
    try m.put(alloc, "extra", .{ .object = extra });
    return .{ .object = m };
}

test "repair-mojibake-panic: entrega COMPLETE_TASK con mojibake y un carácter truncado" {
    if (!supports_shell) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});

    const app = try tui.app.ThriftyApp.init(alloc, .{
        .cwd = dir,
        .rows = 30,
        .cols = 100,
        // "Ã©" en octal: el comando es ASCII y la reparación del comando no
        // lo toca; el mojibake (y la flecha truncada) sale solo en la salida.
        .reply_values = &.{
            try bashReply(alloc, "printf 'COMPLETE_TASK_AND_SUBMIT_FINAL_OUTPUT\\n\\303\\203\\302\\251 resumen \\342\\206'"),
        },
        .env = .{ .local = try miniswe.environments.local.LocalEnvironment.init(alloc, .{ .cwd = dir }) },
    });
    defer app.deinit();
    try submit(app, "entrega");
    const t = try app.transcriptTextForTesting(alloc);
    // La entrega se pinta reparada: el byte truncado llega como U+FFFD
    // (saneo en la fuente) y corta el tramo; antes, panic en utf8Decode2.
    try expectContains(t, "é resumen");
    try testing.expect(std.mem.indexOf(u8, t, "Ã©") == null);
}

// ---------- parte 2: servidor con guion ----------

// Responde según un guion JSON (una entrada por POST; la última se repite):
// {"kind": "text", "text": …}, {"kind": "empty"}, {"kind": "bash",
// "command": …} o {"kind": "raw_args", "args": …} (arguments tal cual, para
// una tool call malformada). Cada body se guarda en <dir>/bodyN.json.
const SCRIPTED_SERVER =
    \\import http.server, json, os, sys
    \\port = int(sys.argv[1]); outdir = sys.argv[2]
    \\steps = json.load(open(sys.argv[3], encoding="utf-8"))
    \\turn = [0]
    \\class H(http.server.BaseHTTPRequestHandler):
    \\    def log_message(self, *a): pass
    \\    def do_GET(self):
    \\        self.send_response(200); self.send_header("Content-Length", "2"); self.end_headers(); self.wfile.write(b"ok")
    \\    def do_POST(self):
    \\        raw = self.rfile.read(int(self.headers.get("Content-Length", 0)))
    \\        turn[0] += 1
    \\        n = turn[0]
    \\        with open(os.path.join(outdir, "body%d.json" % n), "wb") as f: f.write(raw)
    \\        step = steps[min(n, len(steps)) - 1]
    \\        kind = step["kind"]
    \\        if kind == "text":
    \\            msg = {"role": "assistant", "content": step["text"]}; finish = "stop"
    \\        elif kind == "empty":
    \\            msg = {"role": "assistant", "content": ""}; finish = "stop"
    \\        else:
    \\            args = step["args"] if kind == "raw_args" else json.dumps({"command": step["command"]})
    \\            msg = {"role": "assistant", "content": "",
    \\                   "tool_calls": [{"id": "c%d" % n, "type": "function", "function": {"name": "bash", "arguments": args}}]}
    \\            finish = "tool_calls"
    \\        data = json.dumps({"id": "x", "object": "chat.completion", "created": 0, "model": "fake",
    \\                "choices": [{"index": 0, "message": msg, "finish_reason": finish}],
    \\                "usage": {"prompt_tokens": 10, "completion_tokens": 5}}).encode()
    \\        self.send_response(200); self.send_header("Content-Type", "application/json")
    \\        self.send_header("Content-Length", str(len(data))); self.end_headers(); self.wfile.write(data)
    \\http.server.ThreadingHTTPServer(("127.0.0.1", port), H).serve_forever()
;

const Scripted = struct {
    alloc: std.mem.Allocator,
    io: std.Io,
    dir: []const u8,
    server: std.process.Child,

    fn start(alloc: std.mem.Allocator, io: std.Io, dir: []const u8, port: []const u8, steps_json: []const u8) !Scripted {
        const script = try std.fmt.allocPrint(alloc, "{s}/srv_script.py", .{dir});
        const steps = try std.fmt.allocPrint(alloc, "{s}/steps.json", .{dir});
        try helpers.writeFile(alloc, script, SCRIPTED_SERVER);
        try helpers.writeFile(alloc, steps, steps_json);
        const server = try std.process.spawn(io, .{
            .argv = &.{ "python3", script, port, dir, steps },
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
        });
        const ok_url = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{s}/ok", .{port});
        var tries: usize = 0;
        while (tries < 200) : (tries += 1) {
            if (miniswe.httpclient.get(alloc, ok_url, .{})) |r| {
                if (r.status == 200) return .{ .alloc = alloc, .io = io, .dir = dir, .server = server };
            } else |_| std.Io.sleep(io, std.Io.Duration.fromMilliseconds(50), .awake) catch {};
        }
        var s = server;
        s.kill(io);
        return error.ServerNotReady;
    }

    fn stop(self: *Scripted) void {
        self.server.kill(self.io);
    }

    fn body(self: *const Scripted, n: usize) ![]const u8 {
        return helpers.readFileAlloc(self.alloc, try std.fmt.allocPrint(self.alloc, "{s}/body{d}.json", .{ self.dir, n }));
    }
};

/// Modelo real por HTTP contra el servidor de `port`, con `cfg` como
/// sección `model:` del YAML.
fn httpModel(alloc: std.mem.Allocator, port: []const u8, cfg: *const std.json.Value) !miniswe.models.Model {
    var env = try helpers.makeEnv(alloc, &.{
        .{ "OPENAI_API_BASE", try std.fmt.allocPrint(alloc, "http://127.0.0.1:{s}", .{port}) },
        .{ "OPENAI_API_KEY", "fake-key" },
    });
    const model = try miniswe.models.getModel(alloc, "openai/fake", cfg, &env, .{});
    switch (model) {
        .litellm => |m| m.runtime = litellm.defaultRuntime(),
        .litellm_textbased => |m| m.inner.runtime = litellm.defaultRuntime(),
        else => {},
    }
    return model;
}

fn appWith(alloc: std.mem.Allocator, dir: []const u8, model: miniswe.models.Model) !*tui.app.ThriftyApp {
    return tui.app.ThriftyApp.init(alloc, .{
        .model = model,
        .model_name = "openai/fake",
        .model_label = "openai/fake",
        .env = .{ .local = try miniswe.environments.local.LocalEnvironment.init(alloc, .{ .cwd = dir }) },
        .cwd = dir,
        .rows = 30,
        .cols = 100,
        .step_limit = 0,
    });
}

/// Último mensaje con `role` de un body capturado.
fn lastOfRole(alloc: std.mem.Allocator, body_text: []const u8, role: []const u8) !std.json.Value {
    const v = try std.json.parseFromSliceLeaky(std.json.Value, alloc, body_text, .{});
    const msgs = v.object.get("messages").?.array.items;
    var i = msgs.len;
    while (i > 0) {
        i -= 1;
        const r = msgs[i].object.get("role") orelse continue;
        if (r == .string and std.mem.eql(u8, r.string, role)) return msgs[i];
    }
    return error.NoSuchMessage;
}

fn tmpScenarioDir(alloc: std.mem.Allocator, io: std.Io, tmp: *std.testing.TmpDir) ![]const u8 {
    const repo = try std.process.currentPathAlloc(io, alloc);
    return std.fmt.allocPrint(alloc, "{s}/.zig-cache/tmp/{s}", .{ repo, tmp.sub_path[0..] });
}

// ---------- formaterror-contradice-prompt ----------

fn expectNoBatchGuidance(text: []const u8) !void {
    for ([_][]const u8{ "COMPLETE_TASK", "Every response needs" }) |bad| {
        if (std.mem.indexOf(u8, text, bad) != null) {
            std.debug.print("\n--- «{s}» en el request:\n{s}\n", .{ bad, text[0..@min(text.len, 1500)] });
            return error.BatchGuidanceLeaked;
        }
    }
}

/// Sección `model:` con el format_error_template batch de mini.yaml (el que
/// el usuario tiene en su YAML), más el de la TUI aplicado encima.
fn tuiModelWithBatchTemplate(alloc: std.mem.Allocator, port: []const u8) !miniswe.models.Model {
    const builtin_cfg = try miniswe.config.getConfigFromSpec(alloc, "builtin:mini.yaml", null);
    var base_cfg: std.json.ObjectMap = .empty;
    try base_cfg.put(alloc, "cost_tracking", .{ .string = "ignore_errors" });
    try base_cfg.put(alloc, "format_error_template", builtin_cfg.object.get("model").?.object.get("format_error_template").?);
    const cfg = try alloc.create(std.json.Value);
    cfg.* = .{ .object = base_cfg };
    const model = try httpModel(alloc, port, cfg);
    tui.format_error.apply(model, tui.format_error.resolve(null));
    return model;
}

test "formaterror-contradice-prompt: una respuesta vacía recibe el format error de la TUI, no el batch" {
    if (!supports_shell) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var threaded = std.Io.Threaded.init(alloc, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const dir = try tmpScenarioDir(alloc, io, &tmp);

    var srv = try Scripted.start(alloc, io, dir, "20041",
        \\[{"kind": "empty"}, {"kind": "text", "text": "listo-final"}, {"kind": "text", "text": "de-nada"}]
    );
    defer srv.stop();
    const app = try appWith(alloc, dir, try tuiModelWithBatchTemplate(alloc, "20041"));
    defer app.deinit();

    try submit(app, "hola");
    try testing.expect(std.mem.indexOf(u8, app.frameBytes(), "listo-final") != null);
    try submit(app, "gracias");
    try testing.expect(std.mem.indexOf(u8, app.frameBytes(), "de-nada") != null);

    // El reintento lleva la rama vacía del template de la TUI, coherente con
    // el system prompt; antes: «Every response needs at least one bash tool
    // call… echo COMPLETE_TASK», y seguía en el request del turno siguiente.
    const body2 = try srv.body(2);
    const fe = try lastOfRole(alloc, body2, "user");
    try testing.expectEqualStrings(
        "Your previous reply was empty. Either call a tool to continue, or answer the user in plain text; a reply without tool calls ends your turn.",
        helpers.msgText(fe),
    );
    try expectNoBatchGuidance(body2);
    try expectNoBatchGuidance(try srv.body(3));
}

test "formaterror-contradice-prompt: una tool call malformada recibe el error real y cómo arreglarla" {
    if (!supports_shell) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var threaded = std.Io.Threaded.init(alloc, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const dir = try tmpScenarioDir(alloc, io, &tmp);

    var srv = try Scripted.start(alloc, io, dir, "20042",
        \\[{"kind": "raw_args", "args": "{bad"}, {"kind": "text", "text": "listo-final"}]
    );
    defer srv.stop();
    const app = try appWith(alloc, dir, try tuiModelWithBatchTemplate(alloc, "20042"));
    defer app.deinit();

    try submit(app, "corre algo");
    try testing.expect(std.mem.indexOf(u8, app.frameBytes(), "listo-final") != null);
    const body2 = try srv.body(2);
    const fe = helpers.msgText(try lastOfRole(alloc, body2, "user"));
    try expectContains(fe, "<error>\nError parsing tool call arguments");
    try expectContains(fe, "Fix the call");
    try expectNoBatchGuidance(body2);
}

// ---------- textos-espanol-al-modelo ----------

test "textos-espanol-al-modelo: el recorte de 16 KB llega al modelo en inglés" {
    if (!supports_shell) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var threaded = std.Io.Threaded.init(alloc, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const dir = try tmpScenarioDir(alloc, io, &tmp);

    // 20001 B de salida: capModelOutput recorta la cola a 16 KB y el
    // marcador del recorte viaja dentro de la observación (antes:
    // «[salida recortada: N B]» junto a templates que están en inglés).
    var srv = try Scripted.start(alloc, io, dir, "20045",
        \\[{"kind": "bash", "command": "python3 -c \"print('x' * 20000)\""}, {"kind": "text", "text": "listo-final"}]
    );
    defer srv.stop();
    var base_cfg: std.json.ObjectMap = .empty;
    try base_cfg.put(alloc, "cost_tracking", .{ .string = "ignore_errors" });
    try base_cfg.put(alloc, "observation_template", .{ .string = try builtinObservationTemplate(alloc, "mini.yaml") });
    const cfg: std.json.Value = .{ .object = base_cfg };
    const app = try appWith(alloc, dir, try httpModel(alloc, "20045", &cfg));
    defer app.deinit();

    try submit(app, "muestra");
    try testing.expect(std.mem.indexOf(u8, app.frameBytes(), "listo-final") != null);

    const obs = try lastToolContent(alloc, try srv.body(2));
    try expectContains(obs, "[output truncated: the first 4001 bytes were omitted]");
    try testing.expect(std.mem.indexOf(u8, obs, "salida recortada") == null);
}
