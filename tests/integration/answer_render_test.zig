//! CONTRATO integration:answer-render — la respuesta del modelo se pinta
//! limpia dentro del ancho, con piezas reales: ThriftyApp con el tema que
//! activa la app + modelo HTTP contra un servidor falso que contesta con
//! markdown (encabezados, tabla ancha, lista, cita y bloque de código).
//!
//! - Ningún renglón del transcript pasa del ancho; la tabla sale en UNA caja
//!   con todos sus renglones del mismo ancho (antes: filas partidas por el
//!   envoltorio); el código, en su marco.
//! - Los colores son los del tema de Thrifty (encabezados, código en línea).
//! - Al achicar la terminal la tabla se vuelve a dibujar al ancho nuevo.
//! - Con `/theme light` la respuesta siguiente usa la paleta clara.
//! - Un fence sangrado 4 espacios dentro de una lista sale como código con su
//!   lenguaje (no como texto con los ``` a la vista) y lo que sigue al fence
//!   llega intacto: ni `<br>` perdidos ni `>>` reescritos dentro del código.
const std = @import("std");
const builtin = @import("builtin");
const helpers = @import("test_helpers");
const miniswe = @import("miniswe");
const tui = miniswe.tui;
const litellm = miniswe.models.litellm;
const testing = std.testing;

/// argv: puerto, archivo con la respuesta. Cada POST recibe esa respuesta
/// (SSE si el request pide stream).
const SERVER_SCRIPT =
    \\import http.server, json, sys
    \\port, answer_path = int(sys.argv[1]), sys.argv[2]
    \\answer = open(answer_path, encoding="utf-8").read()
    \\class H(http.server.BaseHTTPRequestHandler):
    \\    protocol_version = "HTTP/1.1"
    \\    def log_message(self, *a): pass
    \\    def do_GET(self):
    \\        self.send_response(200); self.send_header("Content-Length", "2"); self.end_headers(); self.wfile.write(b"ok")
    \\    def do_POST(self):
    \\        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))))
    \\        msg = {"role": "assistant", "content": answer}
    \\        usage = {"prompt_tokens": 10, "completion_tokens": 5}
    \\        if body.get("stream"):
    \\            events = [{"choices": [{"index": 0, "delta": msg, "finish_reason": None}]},
    \\                      {"choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}], "usage": usage}]
    \\            data = b"".join(b"data: " + json.dumps(e).encode() + b"\n\n" for e in events) + b"data: [DONE]\n\n"
    \\            ctype = "text/event-stream"
    \\        else:
    \\            data = json.dumps({"id": "x", "object": "chat.completion", "created": 0, "model": "fake",
    \\                "choices": [{"index": 0, "message": msg, "finish_reason": "stop"}], "usage": usage}).encode()
    \\            ctype = "application/json"
    \\        self.send_response(200); self.send_header("Content-Type", ctype)
    \\        self.send_header("Content-Length", str(len(data))); self.end_headers()
    \\        self.wfile.write(data); self.wfile.flush()
    \\http.server.ThreadingHTTPServer(("127.0.0.1", port), H).serve_forever()
;

/// Lo que contesta el modelo: lo típico de GLM/DeepSeek.
pub const ANSWER =
    \\## 📊 Resumen del análisis
    \\
    \\Revisé los **3 archivos**; el pool vive en `httpclient.zig`.
    \\
    \\| Archivo | Función | Qué hace | Riesgo |
    \\|---|---|---|---|
    \\| src/miniswe/httpclient.zig | pooledPost | Reusa la conexión ociosa del pool si sigue viva, es del mismo origen y no pasó el TTL de 30 segundos | medio |
    \\| src/miniswe/tui/app.zig | runQueryThread | Corre el query del modelo en su propio hilo y despierta al loop con un futex cuando termina | bajo |
    \\
    \\- **Spawn**: crea el proceso con `posix_spawn`
    \\- **Timeout**: mata el grupo si excede el límite
    \\
    \\> 💡 puedes desactivar el pool con `THRIFTY_HTTP_KEEPALIVE=0`.
    \\
    \\```zig
    \\const pool = try acquirePool();
    \\```
    \\
    \\FIN-RENDER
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

fn sleepMs(ms: i64) void {
    var t = std.Io.Threaded.init(std.heap.page_allocator, .{});
    std.Io.sleep(t.io(), std.Io.Duration.fromMilliseconds(ms), .awake) catch {};
}

/// Texto visible sin CSI ni OSC.
fn strip(alloc: std.mem.Allocator, bytes: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < bytes.len) {
        if (bytes[i] == 0x1b) {
            i = tui.display_width.ansiSequenceEnd(bytes, i);
            continue;
        }
        try out.append(alloc, bytes[i]);
        i += 1;
    }
    return out.items;
}

const Fixture = struct {
    alloc: std.mem.Allocator,
    threaded: std.Io.Threaded,
    dir: []const u8,
    server: std.process.Child,

    fn init(alloc: std.mem.Allocator, sub_path: []const u8, port: []const u8) !*Fixture {
        return initWith(alloc, sub_path, port, ANSWER);
    }

    /// Como `init`, pero el modelo contesta `answer`.
    fn initWith(alloc: std.mem.Allocator, sub_path: []const u8, port: []const u8, answer: []const u8) !*Fixture {
        const self = try alloc.create(Fixture);
        self.alloc = alloc;
        self.threaded = std.Io.Threaded.init(alloc, .{});
        const io = self.threaded.io();
        const repo = try std.process.currentPathAlloc(io, alloc);
        self.dir = try std.fmt.allocPrint(alloc, "{s}/.zig-cache/tmp/{s}", .{ repo, sub_path });
        try helpers.makeDir(alloc, self.dir);
        const answer_path = try std.fmt.allocPrint(alloc, "{s}/answer.md", .{self.dir});
        try helpers.writeFile(alloc, answer_path, answer);
        const script = try std.fmt.allocPrint(alloc, "{s}/srv_answer.py", .{self.dir});
        try helpers.writeFile(alloc, script, SERVER_SCRIPT);
        self.server = try std.process.spawn(io, .{
            .argv = &.{ "python3", script, port, answer_path },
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

    fn app(self: *Fixture, port: []const u8, cols: u16) !*tui.app.ThriftyApp {
        const alloc = self.alloc;
        const env = try helpers.makeEnv(alloc, &.{
            .{ "OPENAI_API_BASE", try std.fmt.allocPrint(alloc, "http://127.0.0.1:{s}", .{port}) },
            .{ "OPENAI_API_KEY", "fake-key" },
        });
        var base_cfg: std.json.ObjectMap = .empty;
        try base_cfg.put(alloc, "cost_tracking", .{ .string = "ignore_errors" });
        const cfg: std.json.Value = .{ .object = base_cfg };
        const model = try miniswe.models.getModel(alloc, "openai/fake", &cfg, &env, .{});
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
            .rows = 40,
            .cols = cols,
            .step_limit = 0,
            .cancel_hook = neverCancel,
            .initial_theme_light = false,
        });
    }
};

/// Renglones visibles del transcript desde el último `from` (la respuesta).
fn answerRows(alloc: std.mem.Allocator, doc: []const u8) ![]const []const u8 {
    const visible = try strip(alloc, doc);
    const start = std.mem.lastIndexOf(u8, visible, "Resumen del análisis") orelse return error.AnswerNotShown;
    const line_start = if (std.mem.lastIndexOfScalar(u8, visible[0..start], '\n')) |nl| nl + 1 else 0;
    const end_marker = std.mem.indexOfPos(u8, visible, start, "FIN-RENDER") orelse return error.AnswerNotShown;
    const line_end = std.mem.indexOfScalarPos(u8, visible, end_marker, '\n') orelse visible.len;
    var out: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, visible[line_start..line_end], '\n');
    while (it.next()) |row| try out.append(alloc, row);
    return out.items;
}

/// Ningún renglón pasa de `cols` y la caja de la tabla está entera: una
/// apertura, un cierre y todos sus renglones del mismo ancho.
fn expectCleanAnswer(alloc: std.mem.Allocator, rows: []const []const u8, cols: u16) !void {
    var box_width: ?usize = null;
    var opens: usize = 0;
    var code_frames: usize = 0;
    var in_code = false;
    for (rows) |row| {
        const w = tui.display_width.visibleWidth(row);
        if (w > cols) {
            std.debug.print("\nrenglón de {d} > {d}: «{s}»\n", .{ w, cols, row });
            return error.TestUnexpectedResult;
        }
        const body = std.mem.trimStart(u8, row, " ");
        // El marco del código (╭─ zig … ╰───) no es parte de la tabla.
        if (std.mem.startsWith(u8, body, "╭─ zig")) {
            code_frames += 1;
            in_code = true;
            continue;
        }
        if (in_code) {
            if (std.mem.startsWith(u8, body, "╰")) in_code = false;
            continue;
        }
        const boxed = std.mem.startsWith(u8, body, "╭") or std.mem.startsWith(u8, body, "├") or
            std.mem.startsWith(u8, body, "╰") or
            (std.mem.startsWith(u8, body, "│") and std.mem.endsWith(u8, std.mem.trimEnd(u8, body, " "), "│"));
        if (!boxed) continue;
        if (std.mem.startsWith(u8, body, "╭")) opens += 1;
        if (box_width) |bw| try testing.expectEqual(bw, w) else box_width = w;
    }
    try testing.expectEqual(@as(usize, 1), opens);
    try testing.expectEqual(@as(usize, 1), code_frames);
    _ = alloc;
}

test "una respuesta con tabla, lista, cita y código se pinta dentro del ancho y con color" {
    if (!supports_shell) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const fx = try Fixture.init(alloc, tmp.sub_path[0..], "20986");
    defer fx.deinit();
    defer tui.render.initTheme(false, null);

    const app = try fx.app("20986", 80);
    defer app.deinit();
    try submit(app, "resume");
    const doc = app.shell.transcript.items;
    const rows = try answerRows(alloc, doc);
    try expectCleanAnswer(alloc, rows, 80);
    const visible = try strip(alloc, doc);
    try testing.expect(std.mem.indexOf(u8, visible, "|---|") == null);
    // Tema de Thrifty: H2 violeta y código en línea durazno.
    try testing.expect(std.mem.indexOf(u8, doc, "\x1b[38;5;141m📊 Resumen") != null);
    try testing.expect(std.mem.indexOf(u8, doc, tui.thrifty_theme.thrifty_dark.inline_code_open ++ "httpclient.zig") != null);
    try testing.expect(std.mem.indexOf(u8, doc, tui.answer_palette.dark.table.border ++ "╭") != null);
}

test "al achicar la terminal la tabla se vuelve a dibujar al ancho nuevo" {
    if (!supports_shell) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const fx = try Fixture.init(alloc, tmp.sub_path[0..], "20987");
    defer fx.deinit();
    defer tui.render.initTheme(false, null);

    const app = try fx.app("20987", 110);
    defer app.deinit();
    try submit(app, "resume");
    try expectCleanAnswer(alloc, try answerRows(alloc, app.shell.transcript.items), 110);
    try app.applyTerminalSize(40, 56);
    const rows = try answerRows(alloc, app.shell.transcript.items);
    try expectCleanAnswer(alloc, rows, 56);
    // Una sola copia de la respuesta tras el reflow.
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, try strip(alloc, app.shell.transcript.items), "FIN-RENDER"));
}

test "/theme light hace que la respuesta siguiente use la paleta clara" {
    if (!supports_shell) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const fx = try Fixture.init(alloc, tmp.sub_path[0..], "20988");
    defer fx.deinit();
    defer tui.render.initTheme(false, null);

    const app = try fx.app("20988", 90);
    defer app.deinit();
    try submit(app, "/theme light");
    const before = app.shell.transcript.items.len;
    try submit(app, "resume");
    const answer_bytes = app.shell.transcript.items[before..];
    const light = tui.answer_palette.light;
    try testing.expect(std.mem.indexOf(u8, answer_bytes, light.table.border ++ "╭") != null);
    try testing.expect(std.mem.indexOf(u8, answer_bytes, tui.thrifty_theme.thrifty_light.inline_code_open ++ "httpclient.zig") != null);
    try testing.expect(std.mem.indexOf(u8, answer_bytes, tui.answer_palette.dark.table.border ++ "╭") == null);
}

/// Lo típico de un modelo que anida el bloque de código en la lista con 4
/// espacios, más código que trae `<br>`, `|` y `>>` de verdad.
const LIST_FENCE_ANSWER =
    \\Pasos para instalar:
    \\
    \\1. Instala las dependencias:
    \\    ```bash
    \\    npm install
    \\    ```
    \\2. Revisa la salida:
    \\
    \\```text
    \\a | b<br>c
    \\>> append
    \\```
    \\
    \\FIN-LISTA
;

test "un fence sangrado dentro de una lista sale como código bash y el código siguiente llega intacto" {
    if (!supports_shell) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const fx = try Fixture.initWith(alloc, tmp.sub_path[0..], "20989", LIST_FENCE_ANSWER);
    defer fx.deinit();
    defer tui.render.initTheme(false, null);

    const app = try fx.app("20989", 80);
    defer app.deinit();
    try submit(app, "instala");
    const doc = app.shell.transcript.items;
    const visible = try strip(alloc, doc);
    const start = std.mem.lastIndexOf(u8, visible, "Pasos para instalar") orelse return error.AnswerNotShown;
    const answer = visible[start..];
    try testing.expect(std.mem.indexOf(u8, answer, "FIN-LISTA") != null);
    try testing.expect(std.mem.indexOf(u8, answer, "╭─ bash") != null);
    try testing.expect(std.mem.indexOf(u8, answer, "```") == null);
    try testing.expect(std.mem.indexOf(u8, answer, "│ npm install") != null);
    try testing.expect(std.mem.indexOf(u8, answer, "│ a | b<br>c") != null);
    try testing.expect(std.mem.indexOf(u8, answer, "│ >> append") != null);
    try testing.expect(std.mem.indexOfScalar(u8, doc, tui.table_layout.break_mark) == null);
}
