//! CONTRATO integration:tui-banda-sin-huecos — la conversación llega al
//! scrollback sin filas en blanco de la banda.
//!
//! Los deltas que la app manda al terminal (frame_sink) se reproducen en
//! `test_vt`, un VT con scrollback, y lo que queda escrito (scrollback + las
//! filas del documento en pantalla) se compara fila por fila con el
//! documento: ni huecos, ni filas repetidas, ni filas perdidas. Con la banda
//! asentada al fondo cada encogida (la vista previa del razonamiento al
//! llegar la respuesta, la fila de actividad al cerrar el turno, el composer
//! tras el submit) dejaba filas en blanco para siempre.
//!
//! - Turno real: ThriftyApp + modelo por HTTP contra un servidor SSE falso
//!   que piensa en trozos (la vista previa crece) y pide un `printf` por
//!   paso; bash local de verdad. Seis pasos, y un segundo prompt de cuatro
//!   líneas escrito con Alt+Enter.
//! - Frames guionados: la vista previa crece fila a fila y se va, y el
//!   bloque de la herramienta cae en el MISMO frame de la encogida o en el
//!   siguiente; al final el composer de tres líneas encoge tras el submit.
const std = @import("std");
const builtin = @import("builtin");
const helpers = @import("test_helpers");
const vt_mod = @import("test_vt");
const miniswe = @import("miniswe");
const tui = miniswe.tui;
const app_mod = tui.app;
const litellm = miniswe.models.litellm;
const testing = std.testing;

/// argv: puerto, log de requests, plan ("6,3": herramientas por turno).
/// Cada request piensa ~400 caracteres en trozos de 60 con pausas (la vista
/// previa llega a 4 filas); cada palabra lleva la marca RZ-<turno>-<paso>
/// (toda fila de la vista previa la muestra). Luego pide `printf 'paso-%s\n'
/// <turno>-<paso>` o, cumplido el plan del turno, contesta FIN-<turno>.
const SERVER_SCRIPT =
    \\import http.server, json, sys, time
    \\port, log, plan = int(sys.argv[1]), sys.argv[2], [int(x) for x in sys.argv[3].split(",")]
    \\class H(http.server.BaseHTTPRequestHandler):
    \\    protocol_version = "HTTP/1.1"
    \\    def log_message(self, *a): pass
    \\    def do_GET(self):
    \\        self.send_response(200); self.send_header("Content-Length", "2"); self.end_headers(); self.wfile.write(b"ok")
    \\    def chunk(self, data):
    \\        self.wfile.write(b"%x\r\n" % len(data) + data + b"\r\n"); self.wfile.flush()
    \\    def ev(self, obj):
    \\        self.chunk(("data: " + json.dumps(obj) + "\n\n").encode())
    \\    def delta(self, d, finish=None):
    \\        self.ev({"id": "s", "object": "chat.completion.chunk", "created": 0, "model": "fake",
    \\                 "choices": [{"index": 0, "delta": d, "finish_reason": finish}]})
    \\    def do_POST(self):
    \\        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))))
    \\        msgs = body["messages"]
    \\        users = [i for i, m in enumerate(msgs) if m.get("role") == "user"]
    \\        turn = len(users)
    \\        done = sum(1 for m in msgs[users[-1]:] if m.get("role") == "tool")
    \\        k = done + 1
    \\        with open(log, "a") as f:
    \\            f.write(json.dumps({"turn": turn, "k": k, "stream": bool(body.get("stream"))}) + "\n")
    \\        self.send_response(200)
    \\        self.send_header("Content-Type", "text/event-stream")
    \\        self.send_header("Transfer-Encoding", "chunked")
    \\        self.end_headers()
    \\        self.chunk(b": keep-alive\n\n")
    \\        text = " ".join("RZ-%d-%d:razono-%02d" % (turn, k, i) for i in range(1, 25))
    \\        for i in range(0, len(text), 60):
    \\            self.delta({"reasoning_content": text[i:i + 60]}); time.sleep(0.08)
    \\        time.sleep(0.2)
    \\        if done < plan[min(turn, len(plan)) - 1]:
    \\            args = json.dumps({"command": "printf 'paso-%%s\\n' %d-%d" % (turn, k)})
    \\            self.delta({"tool_calls": [{"index": 0, "id": "call_%d_%d" % (turn, k), "type": "function",
    \\                                        "function": {"name": "bash", "arguments": ""}}]})
    \\            for i in range(0, len(args), 9):
    \\                self.delta({"tool_calls": [{"index": 0, "function": {"arguments": args[i:i + 9]}}]})
    \\            self.delta({}, "tool_calls")
    \\        else:
    \\            self.delta({"content": "FIN-%d listo." % turn})
    \\            self.delta({}, "stop")
    \\        self.ev({"id": "s", "object": "chat.completion.chunk", "created": 0, "model": "fake", "choices": [],
    \\                 "usage": {"prompt_tokens": 11, "completion_tokens": 7}})
    \\        self.chunk(b"data: [DONE]\n\n")
    \\        self.wfile.write(b"0\r\n\r\n"); self.wfile.flush()
    \\http.server.ThreadingHTTPServer(("127.0.0.1", port), H).serve_forever()
;

const PORT = "21595";

const supports_shell = switch (builtin.target.os.tag) {
    .linux, .macos => true,
    else => false,
};

fn neverCancel(_: *anyopaque) bool {
    return false;
}

const Wire = struct {
    alloc: std.mem.Allocator,
    bytes: std.ArrayList(u8) = .empty,

    fn write(ctx: *anyopaque, data: []const u8) void {
        const self: *Wire = @ptrCast(@alignCast(ctx));
        self.bytes.appendSlice(self.alloc, data) catch {};
    }

    fn sink(self: *Wire) app_mod.FrameSink {
        return .{ .ctx = self, .write = write };
    }
};

fn commitOnce(app: *app_mod.ThriftyApp) !void {
    var should_exit = false;
    const cb = app.callbacks(&should_exit);
    try cb.commit_frame(cb.ctx);
}

fn typeText(app: *app_mod.ThriftyApp, text: []const u8) !void {
    for (text) |b| try app.ingestByte(b);
}

fn writeDoc(app: *app_mod.ThriftyApp, alloc: std.mem.Allocator, text: []const u8) !void {
    try app.shell.writeTranscriptClassified(alloc, &app.metrics, text, true, .unknown_raw);
}

fn trimTrailingBlanks(lines: []const []const u8) []const []const u8 {
    var n = lines.len;
    while (n > 0 and lines[n - 1].len == 0) n -= 1;
    return lines[0..n];
}

fn rowsWith(lines: []const []const u8, needle: []const u8) usize {
    var n: usize = 0;
    for (lines) |line| {
        if (std.mem.indexOf(u8, line, needle) != null) n += 1;
    }
    return n;
}

fn firstRowWith(lines: []const []const u8, needle: []const u8) ?usize {
    for (lines, 0..) |line, i| {
        if (std.mem.indexOf(u8, line, needle) != null) return i;
    }
    return null;
}

/// El contrato de fondo: reproduce el wire en un VT con scrollback y exige
/// que lo escrito (scrollback + pantalla sobre el footer) sea EXACTAMENTE el
/// documento: misma fila por fila, sin huecos ni repeticiones. Además: la
/// banda asentada termina abajo (separador en rows-3, statusline en la
/// última fila) y en el scrollback no queda nada de la banda.
fn expectDocumentIntact(alloc: std.mem.Allocator, app: *app_mod.ThriftyApp, wire: []const u8, rows: u16, cols: u16) !void {
    var vt = try vt_mod.Vt.init(alloc, rows, cols, true);
    try vt.feed(wire);
    const sep = (try vt.lastSeparatorRow(alloc)) orelse return error.NoFooter;
    const written = trimTrailingBlanks(try vt.history(alloc, sep - 1));
    const expected = trimTrailingBlanks(try vt_mod.documentRows(alloc, try app.transcriptTextForTesting(alloc), cols));

    var i: usize = 0;
    while (i < @max(written.len, expected.len)) : (i += 1) {
        const got: []const u8 = if (i < written.len) written[i] else "<nada>";
        const want: []const u8 = if (i < expected.len) expected[i] else "<nada>";
        if (!std.mem.eql(u8, got, want)) {
            std.debug.print("\n--- la fila {d} del terminal no es la del documento\n--- terminal:\n", .{i});
            vt_mod.dump(written, i -| 8, i + 8);
            std.debug.print("--- documento:\n", .{});
            vt_mod.dump(expected, i -| 8, i + 8);
            return error.DocumentRowsDiffer;
        }
    }
    if (vt_mod.blankRun(written, 2)) |at| {
        std.debug.print("\n--- dos filas en blanco seguidas en la fila {d}:\n", .{at});
        vt_mod.dump(written, at -| 4, at + 6);
        return error.BlankRun;
    }
    // Nada de la banda en el scrollback.
    for (vt.scrollback.items) |line| {
        if (std.mem.startsWith(u8, line, "────") or
            std.mem.indexOf(u8, line, "esc to interrupt") != null or
            std.mem.indexOf(u8, line, "Thinking") != null or
            std.mem.startsWith(u8, line, "  │")) return error.BandInScrollback;
    }
    // Banda asentada: el footer termina en la última fila.
    try testing.expectEqual(rows - 3, sep);
    try testing.expect((try vt.rowText(alloc, rows)).len > 0);
    try testing.expectEqual(@as(usize, 0), vt.styled_erases);
}

const Fixture = struct {
    alloc: std.mem.Allocator,
    threaded: std.Io.Threaded,
    dir: []const u8,
    log: []const u8,
    server: std.process.Child,

    fn init(alloc: std.mem.Allocator, sub_path: []const u8, plan: []const u8) !*Fixture {
        const self = try alloc.create(Fixture);
        self.alloc = alloc;
        self.threaded = std.Io.Threaded.init(alloc, .{});
        // Si algo falla antes de devolver el fixture, nadie llama a deinit:
        // el Threaded y el servidor se cierran aquí (un servidor huérfano
        // retenía el puerto y rompía las corridas siguientes).
        errdefer self.threaded.deinit();
        const io = self.threaded.io();
        const repo = try std.process.currentPathAlloc(io, alloc);
        self.dir = try std.fmt.allocPrint(alloc, "{s}/.zig-cache/tmp/{s}", .{ repo, sub_path });
        try helpers.makeDir(alloc, self.dir);
        self.log = try std.fmt.allocPrint(alloc, "{s}/requests.log", .{self.dir});
        const script = try std.fmt.allocPrint(alloc, "{s}/srv_banda.py", .{self.dir});
        try helpers.writeFile(alloc, script, SERVER_SCRIPT);
        self.server = try std.process.spawn(io, .{
            .argv = &.{ "python3", script, PORT, self.log, plan },
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
        });
        errdefer self.server.kill(io);
        var ready = false;
        var tries: usize = 0;
        while (tries < 200 and !ready) : (tries += 1) {
            if (miniswe.httpclient.get(alloc, "http://127.0.0.1:" ++ PORT ++ "/ok", .{})) |r| {
                ready = r.status == 200;
            } else |_| std.Io.sleep(io, std.Io.Duration.fromMilliseconds(50), .awake) catch {};
        }
        if (!ready) return error.ServerNotReady;
        return self;
    }

    fn deinit(self: *Fixture) void {
        self.server.kill(self.threaded.io());
        self.threaded.deinit();
    }

    fn app(self: *Fixture, wire: *Wire, rows: u16, cols: u16) !*app_mod.ThriftyApp {
        const alloc = self.alloc;
        var env = try helpers.makeEnv(alloc, &.{
            .{ "OPENAI_API_BASE", "http://127.0.0.1:" ++ PORT },
            .{ "OPENAI_API_KEY", "fake-key" },
        });
        var base_cfg: std.json.ObjectMap = .empty;
        try base_cfg.put(alloc, "cost_tracking", .{ .string = "ignore_errors" });
        const cfg: std.json.Value = .{ .object = base_cfg };
        const model = try miniswe.models.getModel(alloc, "openai/fake", &cfg, &env, .{});
        switch (model) {
            .litellm => |m| m.runtime = litellm.defaultRuntime(),
            .litellm_textbased => |m| m.inner.runtime = litellm.defaultRuntime(),
            else => {},
        }
        return app_mod.ThriftyApp.init(alloc, .{
            .model = model,
            .model_name = "openai/fake",
            .model_label = "openai/fake",
            .env = .{ .local = try miniswe.environments.local.LocalEnvironment.init(alloc, .{ .cwd = self.dir }) },
            .cwd = self.dir,
            .rows = rows,
            .cols = cols,
            .start_row = 1,
            .step_limit = 0,
            .show_thinking = true,
            // Las filas de herramienta del binario: "⏺ <qué hace>", "⎿ $ cmd"
            // y la salida (varias filas por paso).
            .tool_rows = .detailed,
            .cancel_hook = neverCancel,
            .frame_sink = wire.sink(),
        });
    }

    /// Requests que vio el servidor ({"turn", "k", "stream"} por línea).
    fn requestCount(self: *Fixture) !usize {
        const raw = try helpers.readFileAlloc(self.alloc, self.log);
        var it = std.mem.tokenizeScalar(u8, raw, '\n');
        var n: usize = 0;
        while (it.next()) |line| {
            const v = try helpers.parseJson(self.alloc, line);
            try testing.expect(v.object.get("stream").?.bool);
            n += 1;
        }
        return n;
    }
};

test "turno real con la banda asentada: la vista previa crece y se va sin dejar huecos" {
    if (!supports_shell) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const fx = try Fixture.init(alloc, tmp.sub_path[0..], "6,3");
    defer fx.deinit();

    var wire: Wire = .{ .alloc = alloc };
    const app = try fx.app(&wire, 20, 100);
    defer app.deinit();
    try commitOnce(app);

    // Turno 1: seis pasos; el documento desborda y la banda se asienta.
    try typeText(app, "haz los pasos");
    try app.ingestByte('\r');
    try commitOnce(app);
    // Turno 2: cuatro líneas con Alt+Enter (el composer crece a 4 filas y
    // encoge en el mismo frame que la tarjeta del prompt) y tres pasos.
    try typeText(app, "linea-uno\x1b\rlinea-dos\x1b\rlinea-tres\x1b\rlinea-cuatro");
    try commitOnce(app);
    const second_at = wire.bytes.items.len;
    try app.ingestByte('\r');
    try commitOnce(app);

    try testing.expectEqual(@as(usize, 11), try fx.requestCount());
    const transcript = try app.transcriptTextForTesting(alloc);
    try testing.expect(std.mem.indexOf(u8, transcript, "FIN-2") != null);
    try expectDocumentIntact(alloc, app, wire.bytes.items, 20, 100);

    // Cada paso una vez y en orden.
    var vt = try vt_mod.Vt.init(alloc, 20, 100, true);
    try vt.feed(wire.bytes.items);
    const written = try vt.history(alloc, 20);
    const markers = [_][]const u8{
        "paso-1-1", "paso-1-2",  "paso-1-3",  "paso-1-4",   "paso-1-5",     "paso-1-6", "FIN-1",
        "linea-uno", "linea-dos", "linea-tres", "linea-cuatro", "paso-2-1", "paso-2-2", "paso-2-3",
        "FIN-2",
    };
    var last: usize = 0;
    for (markers) |m| {
        try testing.expectEqual(@as(usize, 1), rowsWith(written, m));
        const at = firstRowWith(written, m).?;
        try testing.expect(at >= last);
        last = at;
    }
    // El primer frame del turno 2 no pinta el razonamiento del turno 1.
    const after = wire.bytes.items[second_at..];
    try testing.expect(std.mem.indexOf(u8, after, "RZ-1-") == null);
    try testing.expect(std.mem.indexOf(u8, after, "RZ-2-1") != null);
}

test "frames guionados: la herramienta cae en el frame de la encogida o en el siguiente" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var wire: Wire = .{ .alloc = alloc };
    const app = try app_mod.ThriftyApp.init(alloc, .{
        .rows = 20,
        .cols = 80,
        .start_row = 1,
        .show_thinking = true,
        .replies = &.{"respuesta-final del guion"},
        .frame_sink = wire.sink(),
    });
    defer app.deinit();
    try commitOnce(app);
    // Calentamiento: el documento desborda y la banda se asienta al fondo.
    var warm: std.ArrayList(u8) = .empty;
    for (1..31) |i| try warm.print(alloc, "calentamiento-{d:0>2}\n", .{i});
    try writeDoc(app, alloc, warm.items);
    try commitOnce(app);

    // Un turno en vuelo con seis pasos; filas de vista previa por paso.
    app.stream.active = true;
    const preview = [_]usize{ 4, 4, 2, 0, 3, 1 };
    for (preview, 1..) |n, k| {
        app.thinking = true;
        app.thinking_preview_peak = 0;
        app.ib.reasoning.reset();
        try commitOnce(app);
        for (0..n) |j| {
            const piece = try std.fmt.allocPrint(alloc, "pienso en el paso {d}, fila {d}\n", .{ k, j + 1 });
            app.ib.reasoning.append(piece);
            try commitOnce(app);
        }
        app.thinking = false;
        const block = try std.fmt.allocPrint(alloc, "⏺ Bash(printf paso-{d})\n  ⎿  salida-{d}\n\n", .{ k, k });
        if (k % 2 == 1) {
            // La herramienta cae en el MISMO frame en que la banda encoge.
            try writeDoc(app, alloc, block);
            try commitOnce(app);
        } else {
            // Encoge primero ("Running"); el bloque llega en un frame después.
            try commitOnce(app);
            try commitOnce(app);
            try writeDoc(app, alloc, block);
            try commitOnce(app);
        }
    }
    // Cierre del turno: la fila de actividad y su aire se van.
    app.stream.active = false;
    try writeDoc(app, alloc, "  1s (↑1k ↓1k)\n");
    try commitOnce(app);
    try commitOnce(app);

    // El composer de tres líneas encoge tras el submit (respuesta enlatada).
    try typeText(app, "guion-a\x1b\rguion-b\x1b\rguion-c");
    try commitOnce(app);
    try app.ingestByte('\r');
    try commitOnce(app);

    try testing.expect(std.mem.indexOf(u8, try app.transcriptTextForTesting(alloc), "respuesta-final del guion") != null);
    try expectDocumentIntact(alloc, app, wire.bytes.items, 20, 80);
}
