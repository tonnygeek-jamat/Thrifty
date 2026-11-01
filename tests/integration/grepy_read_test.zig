//! CONTRATO integration:grepy-read — Grepy en la lectura con piezas reales:
//! ThriftyApp + LitellmModel con transporte HTTP de verdad + entorno local
//! que corre /bin/sh. Sin runtime de Grepy (no hay índices): los mapas salen
//! del contenido (nativos).
//!
//! Escenarios:
//! 1. Releer: un bloque ya visto y sin cambios no se repite; el mapa de lo
//!    que falta leer de un archivo largo llega una sola vez.
//! 2. Un archivo que no cabe: se corta en líneas enteras bajo 10 000
//!    caracteres, con el rango y el mapa de lo omitido (la plantilla ya no
//!    corta a ciegas).
//! 3. Dos lecturas en paralelo del mismo rango: la segunda no repite la
//!    primera (llegan en el mismo lote de observaciones).
//! 4. Editado entre lecturas: lo que cambió se muestra otra vez.
//! 5. Con `grepy_reads` apagado (default) nada cambia: cambio aditivo.
const std = @import("std");
const builtin = @import("builtin");
const helpers = @import("test_helpers");
const miniswe = @import("miniswe");
const tui = miniswe.tui;
const litellm = miniswe.models.litellm;
const testing = std.testing;

const SERVER_SCRIPT =
    \\import http.server, json, sys
    \\port, log = int(sys.argv[1]), sys.argv[2]
    \\SCRIPTS = {
    \\    "RELEER": [[("bash", "sed -n '1,60p' src/big.ts")], [("bash", "sed -n '1,80p' src/big.ts")]],
    \\    "GRANDE": [[("bash", "cat src/huge.ts")]],
    \\    "PARALELO": [[("bash", "sed -n '100,140p' src/big.ts"), ("bash", "sed -n '100,140p' src/big.ts")]],
    \\    "COMPACTA": [[("bash", "sed -n '1,60p' src/big.ts")], [("bash", "cat src/huge.ts")], [("bash", "cat src/huge2.ts")], [("bash", "cat src/huge3.ts")], [("bash", "cat src/huge4.ts")]],
    \\    "RELEE": [[("bash", "sed -n '1,60p' src/big.ts")]],
    \\    "SIGUE": [[("bash", "sed -n '300,320p' src/big.ts")]],
    \\    "EDITADO": [[("bash", "sed -n '1,30p' src/big.ts")],
    \\                [("bash", "python3 -c \"import pathlib; p = pathlib.Path('src/big.ts'); p.write_text(p.read_text().replace('const v5 = x + 5;', 'const v5 = x * 5;'))\"")],
    \\                [("bash", "sed -n '1,30p' src/big.ts")]],
    \\}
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
    \\        msgs = body["messages"]
    \\        ui = max(i for i, m in enumerate(msgs) if m.get("role") == "user" and isinstance(m.get("content"), str) and any(k in m["content"] for k in SCRIPTS))
    \\        key = next(k for k in SCRIPTS if k in msgs[ui]["content"])
    \\        step = sum(1 for m in msgs[ui + 1:] if m.get("role") == "assistant")
    \\        plan = SCRIPTS[key]
    \\        if step < len(plan):
    \\            calls = [{"id": "%s-%d-%d" % (key, step, j), "type": "function",
    \\                      "function": {"name": name, "arguments": json.dumps({"command": cmd, "description": "Read the file"})}}
    \\                     for j, (name, cmd) in enumerate(plan[step])]
    \\            resp = reply({"role": "assistant", "content": None, "tool_calls": calls})
    \\        else:
    \\            resp = reply({"role": "assistant", "content": "FIN-LECTURA"})
    \\        data = json.dumps(resp).encode()
    \\        self.send_response(200); self.send_header("Content-Type", "application/json")
    \\        self.send_header("Content-Length", str(len(data))); self.end_headers(); self.wfile.write(data)
    \\http.server.ThreadingHTTPServer(("127.0.0.1", port), H).serve_forever()
;

/// 400 líneas, una función cada 20.
fn bigTs(alloc: std.mem.Allocator) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 1;
    while (i <= 400) : (i += 1) {
        if (i % 20 == 1) {
            try out.print(alloc, "export function part{d}(x: number): number {{\n", .{i});
        } else if (i % 20 == 0) {
            try out.appendSlice(alloc, "}\n");
        } else {
            try out.print(alloc, "  const v{d} = x + {d};\n", .{ i, i });
        }
    }
    return out.items;
}

/// ~33 000 caracteres: no cabe en una observación.
fn hugeTs(alloc: std.mem.Allocator) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 1;
    while (i <= 600) : (i += 1) {
        if (i % 50 == 1) {
            try out.print(alloc, "export function section{d}(rows: Row[]) {{\n", .{i});
        } else {
            try out.print(alloc, "  rows.push(makeRow({d}, \"cell value {d}\"));\n", .{ i, i });
        }
    }
    return out.items;
}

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

    /// Contenido de cada mensaje `tool` del ÚLTIMO request, en orden.
    fn lastObservations(self: *Fixture) ![]const []const u8 {
        const all = helpers.readFileAlloc(self.alloc, self.log) catch return &.{};
        var last: []const u8 = "";
        var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, all, "\n"), '\n');
        while (it.next()) |l| last = l;
        const v = try std.json.parseFromSliceLeaky(std.json.Value, self.alloc, last, .{});
        var out: std.ArrayList([]const u8) = .empty;
        for (v.object.get("messages").?.array.items) |m| {
            const role = m.object.get("role") orelse continue;
            if (!std.mem.eql(u8, role.string, "tool")) continue;
            const c = m.object.get("content") orelse continue;
            if (c == .string) try out.append(self.alloc, c.string);
        }
        return out.items;
    }
};

fn setup(alloc: std.mem.Allocator, tmp: *std.testing.TmpDir, port: u16, reads_on: bool) !Fixture {
    return setupWindow(alloc, tmp, port, reads_on, null);
}

fn setupWindow(alloc: std.mem.Allocator, tmp: *std.testing.TmpDir, port: u16, reads_on: bool, window: ?u32) !Fixture {
    var threaded = std.Io.Threaded.init(alloc, .{});
    const io = threaded.io();
    const repo = try std.process.currentPathAlloc(io, alloc);
    const dir = try std.fmt.allocPrint(alloc, "{s}/.zig-cache/tmp/{s}", .{ repo, tmp.sub_path[0..] });
    const script = try std.fmt.allocPrint(alloc, "{s}/srv_read.py", .{dir});
    const log = try std.fmt.allocPrint(alloc, "{s}/bodies.jsonl", .{dir});
    try helpers.writeFile(alloc, script, SERVER_SCRIPT);
    try helpers.makeDir(alloc, try std.fmt.allocPrint(alloc, "{s}/src", .{dir}));
    try helpers.writeFile(alloc, try std.fmt.allocPrint(alloc, "{s}/src/big.ts", .{dir}), try bigTs(alloc));
    try helpers.writeFile(alloc, try std.fmt.allocPrint(alloc, "{s}/src/huge.ts", .{dir}), try hugeTs(alloc));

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
        .model_name = "openai/gpt-read",
        .cost_tracking = "ignore_errors",
        .search_tool = .grepy,
        .describe_commands = true,
    }, env, litellm.defaultRuntime());
    const app = try tui.app.ThriftyApp.init(alloc, .{
        .model = model.interface(),
        .tool_rows = .detailed,
        .grepy_reads = reads_on,
        .context_window = window,
        .cwd = dir,
        .env = .{ .local = try miniswe.environments.local.LocalEnvironment.init(alloc, .{ .cwd = dir, .timeout = 30 }) },
        .cols = 110,
    });
    return .{ .alloc = alloc, .threaded = threaded, .server = server, .dir = dir, .log = log, .app = app };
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

test "releer: el bloque ya visto no se repite y el mapa del resto llega una vez" {
    if (!supports_shell) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var fx = try setup(alloc, &tmp, 18911, true);
    defer fx.deinit();

    try submit(fx.app, "RELEER el archivo grande");
    const obs = try fx.lastObservations();
    try testing.expectEqual(@as(usize, 2), obs.len);
    // 1ª lectura: las 60 líneas y el mapa de lo que falta (archivo de 400).
    try expectContains(obs[0], "  const v59 = x + 59;");
    try expectContains(obs[0], "[Grepy map of src/big.ts (400 lines), the parts you have not read yet:]");
    try expectContains(obs[0], "81 fn part81");
    try expectMissing(obs[0], "fn part21\n"); // ya está en lo leído
    // 2ª lectura: 1-60 no se repite; 61-80 sí; el mapa no vuelve.
    try expectContains(obs[1], "[lines 1-60 of src/big.ts unchanged since you read them above; not repeated]");
    try expectContains(obs[1], "  const v62 = x + 62;");
    try expectContains(obs[1], "export function part61(x: number): number {");
    try expectMissing(obs[1], "  const v30 = x + 30;");
    try expectMissing(obs[1], "Grepy map of");
}

test "un archivo que no cabe se corta en líneas enteras con el rango y el mapa de lo omitido" {
    if (!supports_shell) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var fx = try setup(alloc, &tmp, 18912, true);
    defer fx.deinit();

    try submit(fx.app, "GRANDE léelo entero");
    const obs = try fx.lastObservations();
    try testing.expectEqual(@as(usize, 1), obs.len);
    // La plantilla no tuvo que cortar a ciegas.
    try expectMissing(obs[0], "<elided_chars>");
    try expectContains(obs[0], "[Grepy: output cut here to stay under the 10,000-character limit. Not shown: src/huge.ts lines ");
    try expectContains(obs[0], "-600. Read the part you need with sed -n.]");
    try expectContains(obs[0], "fn section551");
    // Cada línea de código mostrada está entera.
    var it = std.mem.splitScalar(u8, obs[0], '\n');
    while (it.next()) |l| {
        if (std.mem.startsWith(u8, l, "  rows.push(")) try testing.expect(std.mem.endsWith(u8, l, "\"));"));
    }
}

test "dos lecturas en paralelo del mismo rango: la segunda no repite la primera" {
    if (!supports_shell) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var fx = try setup(alloc, &tmp, 18913, true);
    defer fx.deinit();

    try submit(fx.app, "PARALELO dos veces lo mismo");
    const obs = try fx.lastObservations();
    try testing.expectEqual(@as(usize, 2), obs.len);
    try expectContains(obs[0], "  const v130 = x + 130;");
    try expectContains(obs[1], "[lines 100-140 of src/big.ts unchanged since you read them above; not repeated]");
    try expectMissing(obs[1], "  const v130 = x + 130;");
}

test "editado entre lecturas: lo que cambió se vuelve a mostrar" {
    if (!supports_shell) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var fx = try setup(alloc, &tmp, 18914, true);
    defer fx.deinit();

    try submit(fx.app, "EDITADO lee, cambia y relee");
    const obs = try fx.lastObservations();
    try testing.expectEqual(@as(usize, 3), obs.len);
    // La línea editada (5) parte el bloque: 6-30 (25 líneas) sí se omite,
    // 1-4 son pocas y van completas, y la 5 llega con su texto nuevo.
    try expectContains(obs[2], "  const v5 = x * 5;");
    try expectContains(obs[2], "[lines 6-30 of src/big.ts unchanged since you read them above; not repeated]");
    try expectContains(obs[2], "  const v4 = x + 4;");
}

test "con grepy_reads apagado (default) las lecturas llegan tal cual" {
    if (!supports_shell) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var fx = try setup(alloc, &tmp, 21191, false);
    defer fx.deinit();

    try submit(fx.app, "RELEER el archivo grande");
    const obs = try fx.lastObservations();
    try testing.expectEqual(@as(usize, 2), obs.len);
    try expectMissing(obs[0], "Grepy map of");
    try expectMissing(obs[1], "not repeated");
    try expectContains(obs[1], "  const v30 = x + 30;");
}

test "después de una compactación lo compactado se vuelve a mostrar (el modelo ya no lo ve)" {
    if (!supports_shell) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    // Ventana de 40K (lo mínimo que compacta: umbral 32K, se conservan 8K):
    // cuatro lecturas de ~9 000 caracteres llenan el turno viejo.
    var fx = try setupWindow(alloc, &tmp, 21193, true, 40_000);
    defer fx.deinit();
    for ([_][]const u8{ "huge2", "huge3", "huge4" }) |name| {
        try helpers.writeFile(alloc, try std.fmt.allocPrint(alloc, "{s}/src/{s}.ts", .{ fx.dir, name }), try hugeTs(alloc));
    }

    try submit(fx.app, "COMPACTA lee varias partes");
    // Un segundo turno: lo compactable es el turno viejo, no el último.
    try submit(fx.app, "SIGUE con otra parte");
    try testing.expect(try fx.app.runCompaction(fx.app.model, null));
    try testing.expect(fx.app.compactionGenerations() >= 1);
    try submit(fx.app, "RELEE el principio");
    const obs = try fx.lastObservations();
    const last = obs[obs.len - 1];
    try expectContains(last, "  const v30 = x + 30;");
    try expectMissing(last, "not repeated");
}
