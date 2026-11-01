//! CONTRATO integration:edit-radius — radio obligatorio con piezas reales:
//! ThriftyApp + LitellmModel con transporte HTTP de verdad + entorno local
//! que corre /bin/sh. Un codegraph falso en el PATH registra cada llamada y
//! contesta con la forma real de `impact --json`.
//!
//! Escenarios:
//! 1. El modelo cambia una firma: el arnés corre impact sobre el símbolo
//!    VIEJO, ANTES de sincronizar el índice; los dependientes viajan en la
//!    misma observación y el paso se pinta como Grepy(graph impact …).
//! 2. Solo cambia el cuerpo: no hay radio, pero el índice se sincroniza.
//! 3. Sin `edit_radius` (default) no se toca codegraph: cambio aditivo.
//! 4. Misma firma, pero cambió lo que devuelve: una línea con sus callers
//!    (pendiente #6 de Grepy.md).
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
    \\EDITS = {
    \\    "FIRMA": ("python3 -c \"import pathlib; p = pathlib.Path('src/lib.rs'); p.write_text(p.read_text().replace('fn load_config(path', 'fn load_config(strict: bool, path'))\"", "Add the strict flag"),
    \\    "RETORNO": ("python3 -c \"import pathlib; p = pathlib.Path('src/lib.rs'); p.write_text(p.read_text().replace('    path.to_string()', '    if path.is_empty() { return String::new(); }\\n    path.to_string()'))\"", "Return early on an empty path"),
    \\    "CUERPO": ("python3 -c \"import pathlib; p = pathlib.Path('src/lib.rs'); p.write_text(p.read_text().replace('path.to_string()', 'path.trim().to_string()'))\"", "Trim the path"),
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
    \\        last = body["messages"][-1]
    \\        lt = last.get("content") if isinstance(last.get("content"), str) else ""
    \\        key = next((k for k in EDITS if last.get("role") == "user" and k in lt), None)
    \\        if key:
    \\            cmd, desc = EDITS[key]
    \\            args = json.dumps({"command": cmd, "description": desc})
    \\            resp = reply({"role": "assistant", "content": None, "tool_calls": [
    \\                {"id": "c1", "type": "function", "function": {"name": "bash", "arguments": args}}]})
    \\        else:
    \\            resp = reply({"role": "assistant", "content": "FIN-EDICION"})
    \\        data = json.dumps(resp).encode()
    \\        self.send_response(200); self.send_header("Content-Type", "application/json")
    \\        self.send_header("Content-Length", str(len(data))); self.end_headers(); self.wfile.write(data)
    \\http.server.ThreadingHTTPServer(("127.0.0.1", port), H).serve_forever()
;

const LIB_RS =
    \\pub fn load_config(path: &str) -> String {
    \\    path.to_string()
    \\}
    \\
;

/// Forma real de `codegraph impact --depth 1 --json`: el propio símbolo y
/// dos dependientes directos en src/main.rs.
const IMPACT_JSON =
    \\{"symbol": "load_config", "depth": 1, "definitions": [{"definition": {"name": "load_config", "kind": "function", "filePath": "src/lib.rs", "startLine": 1, "id": "function:a"}, "affected": [{"id": "function:a", "name": "load_config", "kind": "function", "filePath": "src/lib.rs", "startLine": 1}, {"id": "function:b", "name": "start", "kind": "function", "filePath": "src/main.rs", "startLine": 5}, {"id": "function:c", "name": "helper", "kind": "function", "filePath": "src/main.rs", "startLine": 9}]}]}
;

const Fixture = struct {
    alloc: std.mem.Allocator,
    threaded: std.Io.Threaded,
    server: std.process.Child,
    dir: []const u8,
    log: []const u8,
    cg_log: []const u8,
    app: *tui.app.ThriftyApp,

    fn deinit(self: *Fixture) void {
        self.app.deinit();
        self.server.kill(self.threaded.io());
        self.threaded.deinit();
    }

    fn bodies(self: *Fixture) ![]const u8 {
        return helpers.readFileAlloc(self.alloc, self.log) catch "";
    }

    /// Cada llamada que recibió el codegraph falso, una por línea.
    fn codegraphCalls(self: *Fixture) ![]const u8 {
        return helpers.readFileAlloc(self.alloc, self.cg_log) catch "";
    }

    fn transcript(self: *Fixture) ![]const u8 {
        return stripSgr(self.alloc, try self.app.transcriptTextForTesting(self.alloc));
    }
};

fn setup(alloc: std.mem.Allocator, tmp: *std.testing.TmpDir, port: u16, radius_on: bool) !Fixture {
    var threaded = std.Io.Threaded.init(alloc, .{});
    const io = threaded.io();
    const repo = try std.process.currentPathAlloc(io, alloc);
    const dir = try std.fmt.allocPrint(alloc, "{s}/.zig-cache/tmp/{s}", .{ repo, tmp.sub_path[0..] });
    const script = try std.fmt.allocPrint(alloc, "{s}/srv_radius.py", .{dir});
    const log = try std.fmt.allocPrint(alloc, "{s}/bodies.jsonl", .{dir});
    const cg_log = try std.fmt.allocPrint(alloc, "{s}/codegraph_calls.log", .{dir});
    try helpers.writeFile(alloc, script, SERVER_SCRIPT);
    try helpers.makeDir(alloc, try std.fmt.allocPrint(alloc, "{s}/src", .{dir}));
    try helpers.writeFile(alloc, try std.fmt.allocPrint(alloc, "{s}/src/lib.rs", .{dir}), LIB_RS);
    const bin_dir = try std.fmt.allocPrint(alloc, "{s}/bin", .{dir});
    try helpers.makeDir(alloc, bin_dir);
    const json_path = try std.fmt.allocPrint(alloc, "{s}/impact.json", .{dir});
    try helpers.writeFile(alloc, json_path, IMPACT_JSON);
    const fake = try std.fmt.allocPrint(alloc, "{s}/codegraph", .{bin_dir});
    try helpers.writeFile(alloc, fake, try std.fmt.allocPrint(alloc,
        \\#!/bin/sh
        \\echo "$*" >> '{s}'
        \\if [ "$1" = impact ]; then cat '{s}'; fi
        \\
    , .{ cg_log, json_path }));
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
        .model_name = "openai/gpt-radius",
        .cost_tracking = "ignore_errors",
        .search_tool = .grepy,
        .describe_commands = true,
    }, env, litellm.defaultRuntime());
    var proc_env = try helpers.processEnv(alloc);
    var shell_env: std.json.ObjectMap = .empty;
    try shell_env.put(alloc, "PATH", .{ .string = try std.fmt.allocPrint(alloc, "{s}:{s}", .{ bin_dir, proc_env.get("PATH") orelse "/usr/bin:/bin" }) });
    const app = try tui.app.ThriftyApp.init(alloc, .{
        .model = model.interface(),
        .tool_rows = .detailed,
        .edit_radius = radius_on,
        .cwd = dir,
        .env = .{ .local = try miniswe.environments.local.LocalEnvironment.init(alloc, .{ .cwd = dir, .timeout = 30, .env = .{ .object = shell_env } }) },
        .cols = 110,
    });
    return .{ .alloc = alloc, .threaded = threaded, .server = server, .dir = dir, .log = log, .cg_log = cg_log, .app = app };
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

test "firma cambiada: radio del símbolo viejo antes del sync, en la observación y en pantalla" {
    if (!supports_shell) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var fx = try setup(alloc, &tmp, 18787, true);
    defer fx.deinit();

    try submit(fx.app, "FIRMA agrega el flag strict");
    // La edición fue real.
    const lib = try helpers.readFileAlloc(alloc, try std.fmt.allocPrint(alloc, "{s}/src/lib.rs", .{fx.dir}));
    try expectContains(lib, "fn load_config(strict: bool, path: &str)");
    // Orden: impact sobre la firma vieja con el índice de antes (directos y,
    // con dependientes, un nivel más: contrato #49), luego sync.
    try testing.expectEqualStrings(
        "impact load_config --file src/lib.rs --depth 1 --json\nimpact load_config --file src/lib.rs --depth 2 --json\nsync -q\n",
        try fx.codegraphCalls(),
    );
    // El modelo recibe los dependientes en la observación de su comando.
    const sent = try fx.bodies();
    try expectContains(sent, "<edit_radius>");
    try expectContains(sent, "This edit changed the definition of load_config (src/lib.rs:1). 2 direct dependents in 1 file still use the old definition");
    try expectContains(sent, "src/main.rs: start:5, helper:9");
    // El usuario lo ve como la llamada Grepy que es, tras el diff.
    const t = try fx.transcript();
    try expectContains(t, "⏺ Update(src/lib.rs)");
    try expectContains(t, "⏺ Grepy(graph impact 'load_config')");
    try expectContains(t, "2 direct dependents in 1 file");
    try expectContains(t, "FIN-EDICION");
    const update_at = std.mem.indexOf(u8, t, "Update(src/lib.rs)").?;
    const radius_at = std.mem.indexOf(u8, t, "Grepy(graph impact").?;
    try testing.expect(update_at < radius_at);
}

test "solo el cuerpo: sin radio, pero el índice se sincroniza" {
    if (!supports_shell) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var fx = try setup(alloc, &tmp, 18788, true);
    defer fx.deinit();

    try submit(fx.app, "CUERPO recorta el path");
    try testing.expectEqualStrings("sync -q\n", try fx.codegraphCalls());
    try expectMissing(try fx.bodies(), "<edit_radius>");
    const t = try fx.transcript();
    try expectContains(t, "⏺ Update(src/lib.rs)");
    try expectMissing(t, "graph impact");
}

test "sin edit_radius (default) no se toca codegraph" {
    if (!supports_shell) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var fx = try setup(alloc, &tmp, 18789, false);
    defer fx.deinit();

    try submit(fx.app, "FIRMA agrega el flag strict");
    try testing.expectEqualStrings("", try fx.codegraphCalls());
    try expectMissing(try fx.bodies(), "<edit_radius>");
    try expectContains(try fx.transcript(), "⏺ Update(src/lib.rs)");
}

test "misma firma, otro retorno: una línea con los callers que manejan su resultado" {
    if (!supports_shell) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var fx = try setup(alloc, &tmp, 18780, true);
    defer fx.deinit();

    try submit(fx.app, "RETORNO en vacío");
    const lib = try helpers.readFileAlloc(alloc, try std.fmt.allocPrint(alloc, "{s}/src/lib.rs", .{fx.dir}));
    try expectContains(lib, "return String::new();");
    const sent = try fx.bodies();
    try expectContains(sent, "<edit_radius>");
    try expectContains(sent, "This edit changed what load_config returns or throws (src/lib.rs:1) without changing its signature. 2 direct callers handle its result: start (src/main.rs), helper (src/main.rs)");
    // No es un cambio de firma.
    try testing.expect(std.mem.indexOf(u8, sent, "changed the definition of load_config") == null);
}
