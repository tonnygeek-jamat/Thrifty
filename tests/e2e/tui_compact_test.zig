//! CONTRATO e2e:compact — compactación en el BINARIO real.
//!
//! `zig-out/bin/mini-tui` bajo PTY contra un servidor HTTP local. Es la única
//! capa que prueba el camino completo: teclas del PTY → composer → submitText
//! → runCompaction → estado → transcript y statusline en los bytes que el
//! terminal recibió.
//!
//! Escenarios:
//! 1. `/compact` manual sobre un historial grande.
//! 2. El proveedor responde 413 (contexto desbordado): la app compacta en modo
//!    emergencia y reintenta el turno en vez de morir.
//! 3. La orden manual `/compact`: compacta sin piso artificial (también por
//!    debajo de 50K) y vuelve a compactar sin conocer la ventana del modelo.
//! 4. Un turno largo (26 pasos de herramienta, ningún mensaje nuevo del
//!    usuario) cruza el umbral dos veces: la segunda pasada parte de un corte
//!    a mitad de turno y tiene que compactar igual (sesión fvq5rr77: «no hay
//!    frontera de turno o paso válida para recortar» en cada paso).
const std = @import("std");
const builtin = @import("builtin");
const helpers = @import("test_helpers");
const miniswe = @import("miniswe");

const supports_pty = switch (builtin.target.os.tag) {
    .linux, .macos => true,
    else => false,
};

const c = struct {
    extern "c" fn posix_openpt(flags: c_int) c_int;
    extern "c" fn grantpt(fd: c_int) c_int;
    extern "c" fn unlockpt(fd: c_int) c_int;
    extern "c" fn ptsname(fd: c_int) ?[*:0]u8;
    extern "c" fn write(fd: c_int, buf: [*]const u8, n: usize) isize;
};

const o_rdwr: c_int = 0x2;

const tiocswinsz: c_int = switch (builtin.target.os.tag) {
    .macos => @bitCast(@as(u32, 0x80087467)),
    .linux => @intCast(std.os.linux.T.IOCSWINSZ),
    else => 0,
};

/// Servidor mínimo. `fail_on` (opcional) hace que el request número N responda
/// 413 con un cuerpo de contexto desbordado; el resto devuelve el payload.
const SERVER_SCRIPT =
    \\import http.server, sys
    \\
    \\port = int(sys.argv[1])
    \\payload = sys.argv[2]
    \\requests_path = sys.argv[3]
    \\fail_on = int(sys.argv[4])
    \\count = 0
    \\
    \\class H(http.server.BaseHTTPRequestHandler):
    \\    def _send(self, code, body, ctype="application/json"):
    \\        self.send_response(code)
    \\        self.send_header("Content-Type", ctype)
    \\        self.send_header("Content-Length", str(len(body)))
    \\        self.end_headers()
    \\        if self.command != "HEAD":
    \\            self.wfile.write(body)
    \\    def do_GET(self):
    \\        self._send(200, b"ok", "text/plain")
    \\    def do_POST(self):
    \\        global count
    \\        count += 1
    \\        n = int(self.headers.get("Content-Length", 0))
    \\        body = self.rfile.read(n)
    \\        if fail_on > 0 and count == fail_on:
    \\            with open(requests_path, "ab") as f:
    \\                f.write(body + b"\\n--HTTP-413--\\n---REQUEST---\\n")
    \\            self._send(413, b'{"error":{"code":"context_length_exceeded",'
    \\                              b'"message":"maximum context length exceeded"}}')
    \\            return
    \\        with open(payload, "rb") as f:
    \\            with open(requests_path, "ab") as out:
    \\                out.write(body + b"\\n--HTTP-200--\\n---REQUEST---\\n")
    \\            self._send(200, f.read())
    \\    def log_message(self, *a):
    \\        pass
    \\
    \\http.server.HTTPServer(("127.0.0.1", port), H).serve_forever()
;

/// Límite explícito de 100K: la automática correría en 80K. Con los 60K que
/// mide el proveedor sólo compacta la orden manual (que pide rebasar 50K).
const MINI_CONFIG =
    \\agent:
    \\  system_template: "You are a helpful assistant."
    \\  step_limit: 8
    \\model:
    \\  cost_tracking: ignore_errors
    \\  context_window: 100000
    \\  model_kwargs:
    \\    drop_params: true
;

/// Sin `context_window` y con un modelo que no está en el catálogo: la ventana
/// es desconocida. La regla no depende de ella.
const NO_WINDOW_CONFIG =
    \\agent:
    \\  system_template: "You are a helpful assistant."
    \\  step_limit: 8
    \\model:
    \\  cost_tracking: ignore_errors
    \\  model_kwargs:
    \\    drop_params: true
;

/// Límite explícito de 64K (compacta en 51.2K, conserva 12.8K) y pasos de
/// sobra para un turno largo.
const LONG_TURN_CONFIG =
    \\agent:
    \\  system_template: "You are a helpful assistant."
    \\  step_limit: 80
    \\model:
    \\  cost_tracking: ignore_errors
    \\  context_window: 64000
    \\  model_kwargs:
    \\    drop_params: true
;

/// Servidor de los escenarios de la regla. Dos modos:
/// - `manual`: respuestas conversacionales; el proveedor mide 30K más en cada
///   request (30K, 60K, 90K...).
/// - `long`: un proveedor denso que cuenta el doble que caracteres/4 (como
///   Fable 5.2) y pide `tool_steps` pasos de herramienta de ~8K caracteres
///   antes de cerrar el turno.
/// En ambos, la petición de resumen recibe un resumen corto. Cada request deja
/// una línea JSON en el log: tokens medidos y si era un resumen.
const RULE_SERVER_SCRIPT =
    \\import http.server, json, sys
    \\
    \\port, log_path, mode, tool_steps = int(sys.argv[1]), sys.argv[2], sys.argv[3], int(sys.argv[4])
    \\state = {"n": 0, "steps": 0}
    \\BIG = "A" * 40000
    \\
    \\def reply(msg, finish, prompt_tokens):
    \\    return {"id": "x", "object": "chat.completion", "created": 0, "model": "fake",
    \\            "choices": [{"index": 0, "message": msg, "finish_reason": finish}],
    \\            "usage": {"prompt_tokens": prompt_tokens, "completion_tokens": 20}}
    \\
    \\class H(http.server.BaseHTTPRequestHandler):
    \\    def log_message(self, *a):
    \\        pass
    \\    def do_GET(self):
    \\        self.send_response(200)
    \\        self.send_header("Content-Length", "2")
    \\        self.end_headers()
    \\        self.wfile.write(b"ok")
    \\    def do_POST(self):
    \\        raw = self.rfile.read(int(self.headers.get("Content-Length", 0)))
    \\        body = json.loads(raw)
    \\        state["n"] += 1
    \\        text = body["messages"][-1].get("content") or ""
    \\        if not isinstance(text, str):
    \\            text = json.dumps(text)
    \\        summary = "Resume la conversaci" in text
    \\        if mode == "manual":
    \\            tokens = 30000 * state["n"]
    \\            content = "## Objetivo\nRESUMEN-E2E" if summary else BIG + "FIN-DE-RESPUESTA"
    \\            resp = reply({"role": "assistant", "content": content}, "stop", tokens)
    \\        else:
    \\            tokens = len(raw) // 2
    \\            if summary:
    \\                resp = reply({"role": "assistant", "content": "## Objetivo\nRESUMEN-E2E del turno largo"}, "stop", tokens)
    \\            elif state["steps"] < tool_steps:
    \\                state["steps"] += 1
    \\                cmd = "head -c 8000 /dev/zero | tr '\\0' x; echo paso-%d" % state["steps"]
    \\                call = {"id": "c%d" % state["steps"], "type": "function",
    \\                        "function": {"name": "bash", "arguments": json.dumps({"command": cmd})}}
    \\                resp = reply({"role": "assistant", "content": None, "tool_calls": [call]}, "tool_calls", tokens)
    \\            else:
    \\                resp = reply({"role": "assistant", "content": "FIN-TURNO-LARGO"}, "stop", tokens)
    \\        with open(log_path, "a") as f:
    \\            f.write(json.dumps({"n": state["n"], "prompt_tokens": tokens, "summary": summary}) + "\n")
    \\        data = json.dumps(resp).encode()
    \\        self.send_response(200)
    \\        self.send_header("Content-Type", "application/json")
    \\        self.send_header("Content-Length", str(len(data)))
    \\        self.end_headers()
    \\        self.wfile.write(data)
    \\
    \\http.server.HTTPServer(("127.0.0.1", port), H).serve_forever()
;

/// Respuesta conversacional grande (~10K tokens): sin tool calls el turno
/// cierra en UNA llamada y deja historial suficiente para compactar.
fn buildPayload(alloc: std.mem.Allocator) ![]const u8 {
    const body = try alloc.alloc(u8, 40_000);
    @memset(body, 'A');
    return std.fmt.allocPrint(
        alloc,
        "{{\"id\":\"chatcmpl-1\",\"object\":\"chat.completion\",\"created\":0,\"model\":\"fake\"," ++ "\"choices\":[{{\"index\":0,\"message\":{{\"role\":\"assistant\",\"content\":\"{s}FIN-DE-RESPUESTA\"}}," ++ "\"finish_reason\":\"stop\"}}]," ++ "\"usage\":{{\"prompt_tokens\":60000,\"completion_tokens\":9000}}}}",
        .{body},
    );
}

fn closeFd(threaded: *std.Io.Threaded, fd: std.posix.fd_t) void {
    (std.Io.File{ .handle = fd, .flags = .{ .nonblocking = false } }).close(threaded.io());
}

const Step = struct {
    /// Bytes que se teclean en el PTY.
    text: []const u8,
    /// Texto que debe aparecer en el frame para dar el paso por bueno.
    expect: []const u8,
};

const ScenarioResult = struct {
    output: []const u8,
    requests: []const u8,
};

/// Variantes de los escenarios de la regla (3 y 4). Sin `rule_mode` el
/// escenario es el de siempre: payload fijo y `MINI_CONFIG`.
const ScenarioOptions = struct {
    config: []const u8 = MINI_CONFIG,
    /// Modo de `RULE_SERVER_SCRIPT` (`manual` | `long`); null = `SERVER_SCRIPT`.
    rule_mode: ?[]const u8 = null,
    /// Pasos de herramienta que pide el servidor en modo `long`.
    tool_steps: u32 = 0,
    /// Espera máxima por paso tecleado.
    step_timeout_s: i96 = 30,
};

/// Corre un escenario completo y devuelve todo lo que el terminal recibió.
fn runScenario(
    alloc: std.mem.Allocator,
    threaded: *std.Io.Threaded,
    port: u16,
    fail_on: u32,
    steps: []const Step,
) !ScenarioResult {
    return runScenarioWith(alloc, threaded, port, fail_on, steps, .{});
}

fn runScenarioWith(
    alloc: std.mem.Allocator,
    threaded: *std.Io.Threaded,
    port: u16,
    fail_on: u32,
    steps: []const Step,
    options: ScenarioOptions,
) !ScenarioResult {
    const io = threaded.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    const script_path = try std.fmt.allocPrint(alloc, "{s}/srv_compact.py", .{dir});
    const payload_path = try std.fmt.allocPrint(alloc, "{s}/payload.json", .{dir});
    const requests_path = try std.fmt.allocPrint(alloc, "{s}/requests.log", .{dir});
    const config_path = try std.fmt.allocPrint(alloc, "{s}/mini.yaml", .{dir});
    try helpers.writeFile(alloc, script_path, if (options.rule_mode != null) RULE_SERVER_SCRIPT else SERVER_SCRIPT);
    try helpers.writeFile(alloc, payload_path, try buildPayload(alloc));
    try helpers.writeFile(alloc, config_path, options.config);

    const port_str = try std.fmt.allocPrint(alloc, "{d}", .{port});
    const fail_str = try std.fmt.allocPrint(alloc, "{d}", .{fail_on});
    const steps_str = try std.fmt.allocPrint(alloc, "{d}", .{options.tool_steps});
    const srv_argv: []const []const u8 = if (options.rule_mode) |mode|
        &.{ "python3", script_path, port_str, requests_path, mode, steps_str }
    else
        &.{ "python3", script_path, port_str, payload_path, requests_path, fail_str };
    var server = try std.process.spawn(io, .{
        .argv = srv_argv,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    defer server.kill(io);
    const base = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}", .{port});

    var ready = false;
    var tries: usize = 0;
    while (tries < 200) : (tries += 1) {
        const url = try std.fmt.allocPrint(alloc, "{s}/healthz", .{base});
        if (miniswe.httpclient.get(alloc, url, .{})) |r| {
            if (r.status == 200) {
                ready = true;
                break;
            }
        } else |_| {}
        std.Io.sleep(io, std.Io.Duration.fromMilliseconds(50), .awake) catch {};
    }
    if (!ready) return error.ServerNotReady;

    const master_fd = c.posix_openpt(o_rdwr);
    try std.testing.expect(master_fd >= 0);
    defer closeFd(threaded, master_fd);
    try std.testing.expectEqual(@as(c_int, 0), c.grantpt(master_fd));
    try std.testing.expectEqual(@as(c_int, 0), c.unlockpt(master_fd));
    const slave_name = c.ptsname(master_fd) orelse return error.PtsnameFailed;
    const slave_fd = try std.posix.openatZ(std.posix.AT.FDCWD, slave_name, .{
        .ACCMODE = .RDWR,
        .NOCTTY = true,
        .CLOEXEC = true,
    }, 0);
    defer closeFd(threaded, slave_fd);
    var ws: std.posix.winsize = .{ .row = 24, .col = 100, .xpixel = 0, .ypixel = 0 };
    _ = std.c.ioctl(master_fd, tiocswinsz, &ws);

    var env = try helpers.processEnv(alloc);
    try env.put("MSWEA_CONFIG_DIR", dir);
    try env.put("MSWEA_GLOBAL_CONFIG_DIR", dir);
    try env.put("MSWEA_SILENT_STARTUP", "1");
    try env.put("MSWEA_CONFIGURED", "true");
    try env.put("OPENAI_API_KEY", "fake-key");
    try env.put("OPENAI_API_BASE", base);
    if (options.rule_mode != null) {
        // Los escenarios de la regla no escriben en el historial real del
        // dueño ni dependen de su buscador.
        const repo = try std.process.currentPathAlloc(io, alloc);
        try env.put("HOME", try std.fmt.allocPrint(alloc, "{s}/{s}", .{ repo, dir }));
        try env.put("MSWEA_SEARCH_TOOL", "bash");
    }

    const slave_file = std.Io.File{ .handle = slave_fd, .flags = .{ .nonblocking = false } };
    const argv = [_][]const u8{ "zig-out/bin/mini-tui", "--model", "openai/fake-compact" };
    var child = try std.process.spawn(io, .{
        .argv = &argv,
        .environ_map = &env,
        .stdin = .{ .file = slave_file },
        .stdout = .{ .file = slave_file },
        .stderr = .{ .file = slave_file },
    });
    defer helpers.killChildDraining(alloc, io, &child, master_fd, null);

    var captured: std.ArrayList(u8) = .empty;
    var mark: usize = 0;
    for (steps) |step| {
        _ = c.write(master_fd, step.text.ptr, step.text.len);
        const deadline = std.Io.Timestamp.now(io, .real).nanoseconds + options.step_timeout_s * std.time.ns_per_s;
        var found = false;
        while (std.Io.Timestamp.now(io, .real).nanoseconds < deadline) {
            var fds = [_]std.posix.pollfd{.{ .fd = master_fd, .events = std.posix.POLL.IN, .revents = 0 }};
            const n = std.posix.poll(&fds, 100) catch break;
            if (n > 0) {
                var buf: [4096]u8 = undefined;
                const got = std.posix.read(master_fd, &buf) catch 0;
                if (got > 0) try captured.appendSlice(alloc, buf[0..got]);
            }
            if (std.mem.indexOf(u8, captured.items[mark..], step.expect) != null) {
                found = true;
                break;
            }
        }
        if (!found) {
            const capture_path = try std.fmt.allocPrint(
                alloc,
                ".zig-cache/tmp/{s}/capture.txt",
                .{tmp.sub_path[0..]},
            );
            try helpers.writeFile(alloc, capture_path, captured.items);
            return error.StepNotReached;
        }
        mark = captured.items.len;
    }
    return .{
        .output = captured.items,
        .requests = try helpers.readFileAlloc(alloc, requests_path),
    };
}

test "e2e: /compact en el binario real resume el tramo viejo" {
    if (!supports_pty) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();

    const result = try runScenario(alloc, &threaded, 18471, 0, &.{
        .{ .text = "hola\r", .expect = "FIN-DE-RESPUESTA" },
        .{ .text = "sigue\r", .expect = "FIN-DE-RESPUESTA" },
        .{ .text = "/compact\r", .expect = "compactado ×1" },
        .{ .text = "/records\r", .expect = "records · compactación ×1" },
    });
    // El statusline anuncia las generaciones de la sesión.
    const captured = result.output;
    try std.testing.expect(std.mem.indexOf(u8, captured, "·×1") != null);
    // La evidencia de la pasada es consultable desde el binario real.
    try std.testing.expect(std.mem.indexOf(u8, captured, "M1") != null);
}

test "e2e: un 413 del proveedor compacta y reintenta el turno" {
    if (!supports_pty) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();

    // El segundo request (turno 2) revienta por tamaño; la app debe compactar
    // en modo emergencia y reintentar hasta recibir la respuesta.
    const result = try runScenario(alloc, &threaded, 18472, 2, &.{
        .{ .text = "hola\r", .expect = "FIN-DE-RESPUESTA" },
        .{ .text = "sigue\r", .expect = "FIN-DE-RESPUESTA" },
    });
    const captured = result.output;
    try std.testing.expect(std.mem.indexOf(u8, captured, "compactado") != null);
    try std.testing.expect(std.mem.indexOf(u8, captured, "ContextWindowExceededError") == null);
    // Evidencia del servidor: request 1 normal, request 2 con 413 y request 3
    // real tras compactar. Un repintado de la respuesta no puede pasar.
    const requests = result.requests;
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, requests, "--HTTP-413--"));
    try std.testing.expect(std.mem.count(u8, requests, "--HTTP-200--") >= 2);
    var parts = std.mem.splitSequence(u8, requests, "---REQUEST---");
    var last: []const u8 = "";
    while (parts.next()) |part| {
        if (part.len > 10) last = part;
    }
    try std.testing.expect(std.mem.indexOf(u8, last, "--HTTP-200--") != null);
    try std.testing.expect(std.mem.indexOf(u8, last, "sigue") != null);
}

// ---------- La regla del usuario en el binario real ----------

test "e2e: /compact compacta por debajo de 50K y recompacta después sin conocer la ventana" {
    if (!supports_pty) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();

    const result = try runScenarioWith(alloc, &threaded, 18473, 0, &.{
        // El proveedor midió 30K: `/compact` manual funciona sin rechazo ni error.
        .{ .text = "hola\r", .expect = "FIN-DE-RESPUESTA" },
        .{ .text = "/compact\r", .expect = "compactado ×1" },
        // Segundo turno: recompacta limpio sin conocer la ventana.
        .{ .text = "sigue\r", .expect = "FIN-DE-RESPUESTA" },
        .{ .text = "/compact\r", .expect = "compactado ×2" },
    }, .{ .config = NO_WINDOW_CONFIG, .rule_mode = "manual" });
    const captured = result.output;
    try std.testing.expect(std.mem.indexOf(u8, captured, "ventana de contexto desconocida") == null);
    try std.testing.expect(std.mem.indexOf(u8, captured, "no hay frontera") == null);
    try std.testing.expect(std.mem.indexOf(u8, captured, "Compaction failed") == null);
    // El resumen lo escribió el modelo (la petición de resumen llegó al servidor).
    try std.testing.expect(std.mem.indexOf(u8, result.requests, "\"summary\": true") != null);
}

test "e2e: un turno largo cruza el umbral dos veces y la segunda pasada no se atasca" {
    if (!supports_pty) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();

    const result = try runScenarioWith(alloc, &threaded, 18474, 0, &.{
        .{ .text = "revisa todo\r", .expect = "FIN-TURNO-LARGO" },
    }, .{ .config = LONG_TURN_CONFIG, .rule_mode = "long", .tool_steps = 26, .step_timeout_s = 240 });
    const captured = result.output;
    // Dos pasadas automáticas dentro del MISMO turno. La segunda arranca en un
    // paso del asistente: lo que se envía ya no trae mensajes del usuario.
    try std.testing.expect(std.mem.indexOf(u8, captured, "compactado ×2") != null);
    try std.testing.expect(std.mem.indexOf(u8, captured, "no hay frontera") == null);

    // Lo que midió el proveedor en cada request: nunca se le mandó más que el
    // límite (64K), y hubo al menos dos peticiones de resumen.
    var max_tokens: i64 = 0;
    var summaries: usize = 0;
    var requests: usize = 0;
    var lines = std.mem.splitScalar(u8, result.requests, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        const parsed = try std.json.parseFromSlice(std.json.Value, alloc, line, .{});
        const obj = parsed.value.object;
        requests += 1;
        max_tokens = @max(max_tokens, obj.get("prompt_tokens").?.integer);
        if (obj.get("summary").?.bool) summaries += 1;
    }
    try std.testing.expect(requests >= 27);
    try std.testing.expect(summaries >= 2);
    try std.testing.expect(max_tokens < 64_000);
}
