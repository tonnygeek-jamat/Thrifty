//! CONTRATO e2e:compaction-cache — el resumen de la compactación frente al
//! cache del proveedor, en el BINARIO real.
//!
//! `zig-out/bin/mini-tui` bajo PTY, con un modelo de Anthropic (`claude-…`)
//! ruteado a un gateway falso que EMULA su cache: sólo hay prefijo cacheado
//! donde un request anterior dejó un punto (`cache_control`), la búsqueda
//! retrocede como mucho 20 bloques desde el punto, y todo lo que queda entre
//! el prefijo encontrado y el último punto se escribe.
//!
//! Un turno largo cruza el umbral dos veces:
//!
//! 1. La primera compactación ocurre con la sesión activa: el resumen reusa
//!    el prefijo literal y lo LEE del cache (≥ 90% del prompt).
//! 2. Justo antes de la segunda, el gateway desaloja todo (lo mismo que pasa
//!    tras una pausa, un cambio de effort o la medianoche): el corte cae antes
//!    del único punto que queda. El resumen tiene que ir como transcripción
//!    corta y SIN puntos, para no escribir en cache un prefijo de un solo uso.
//!    El binario anterior mandaba el tramo entero con puntos: en las sesiones
//!    reales fueron 1.02M tokens escritos para nadie (auditoría 2026-11-12).
//!
//! Al final, `/effort` avisa cuánto se reescribiría y cómo evitarlo.
//!
//! Segundo escenario — volver de una pausa. La sesión se guarda, su última
//! llamada se envejece una hora en el historial y el binario la reanuda: con
//! el cache vencido y 60K de contexto (< 500K), NO ofrece compactar ni compacta
//! solo; deja el aviso de cache vencido y envía el turno directo.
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

const port = "18476";

/// Gateway falso con cache de puntos explícitos. Cada request deja una línea
/// JSON: si era el resumen, tokens del prompt, leídos, escritos y cuántos
/// puntos traía. El proveedor es denso: 2 caracteres por token.
const SERVER_SCRIPT =
    \\import hashlib, http.server, json, sys
    \\
    \\port, log_path, tool_steps, evict_at = int(sys.argv[1]), sys.argv[2], int(sys.argv[3]), int(sys.argv[4])
    \\state = {"n": 0, "steps": 0, "summaries": 0, "evicted": False}
    \\entries = set()
    \\
    \\def norm(m):
    \\    m = dict(m)
    \\    m.pop("cache_control", None)
    \\    c = m.get("content")
    \\    if isinstance(c, list):
    \\        m["content"] = "".join(b.get("text", "") if isinstance(b, dict) else "" for b in c)
    \\    return json.dumps(m, sort_keys=True)
    \\
    \\def marked(m):
    \\    if "cache_control" in m:
    \\        return True
    \\    c = m.get("content")
    \\    return isinstance(c, list) and any(isinstance(b, dict) and "cache_control" in b for b in c)
    \\
    \\def blocks(m):
    \\    c = m.get("content")
    \\    n = len(m.get("tool_calls") or []) + (len(c) if isinstance(c, list) else (1 if c else 0))
    \\    return max(n, 1)
    \\
    \\def account(msgs, evict):
    \\    norms = [norm(m) for m in msgs]
    \\    h = hashlib.sha256()
    \\    hashes = []
    \\    for s in norms:
    \\        h.update(s.encode())
    \\        hashes.append(h.hexdigest())
    \\    tokens = [len(s) // 2 for s in norms]
    \\    marks = [i for i, m in enumerate(msgs) if marked(m)]
    \\    if evict:
    \\        entries.clear()
    \\    hit = -1
    \\    for b in reversed(marks):
    \\        k, back = b, 0
    \\        while k >= 0 and back <= 20:
    \\            if hashes[k] in entries:
    \\                hit = k
    \\                break
    \\            back += blocks(msgs[k])
    \\            k -= 1
    \\        if hit >= 0:
    \\            break
    \\    cached = sum(tokens[: hit + 1])
    \\    written = sum(tokens[hit + 1 : marks[-1] + 1]) if marks else 0
    \\    for b in marks:
    \\        entries.add(hashes[b])
    \\    return sum(tokens), cached, written, len(marks)
    \\
    \\def reply(msg, finish, prompt, cached, written):
    \\    return {"id": "x", "object": "chat.completion", "created": 0, "model": "fake",
    \\            "choices": [{"index": 0, "message": msg, "finish_reason": finish}],
    \\            "usage": {"prompt_tokens": prompt, "completion_tokens": 20,
    \\                      "prompt_tokens_details": {"cached_tokens": cached, "cache_write_tokens": written}}}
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
    \\        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))))
    \\        msgs = body["messages"]
    \\        state["n"] += 1
    \\        last = msgs[-1].get("content") or ""
    \\        if isinstance(last, list):
    \\            last = "".join(b.get("text", "") if isinstance(b, dict) else "" for b in last)
    \\        summary = last.startswith("Resume la conversaci")
    \\        total = sum(len(norm(m)) // 2 for m in msgs)
    \\        # Un solo desalojo: el último request de la conversación antes de la
    \\        # segunda compactación llega con el cache vacío.
    \\        evict = (not summary and not state["evicted"] and state["summaries"] >= 1 and total >= evict_at)
    \\        if evict:
    \\            state["evicted"] = True
    \\        prompt, cached, written, marks = account(msgs, evict)
    \\        if summary:
    \\            state["summaries"] += 1
    \\            resp = reply({"role": "assistant", "content": "## Objetivo\nRESUMEN-E2E del turno largo"}, "stop", prompt, cached, written)
    \\        elif state["steps"] < tool_steps:
    \\            state["steps"] += 1
    \\            cmd = "head -c 8000 /dev/zero | tr '\\0' x; echo paso-%d" % state["steps"]
    \\            call = {"id": "c%d" % state["steps"], "type": "function",
    \\                    "function": {"name": "bash", "arguments": json.dumps({"command": cmd})}}
    \\            resp = reply({"role": "assistant", "content": None, "tool_calls": [call]}, "tool_calls", prompt, cached, written)
    \\        else:
    \\            resp = reply({"role": "assistant", "content": "FIN-TURNO-CACHE"}, "stop", prompt, cached, written)
    \\        with open(log_path, "a") as f:
    \\            f.write(json.dumps({"n": state["n"], "summary": summary, "evicted": evict, "prompt": prompt,
    \\                                "cached": cached, "written": written, "marks": marks, "messages": len(msgs)}) + "\n")
    \\        data = json.dumps(resp).encode()
    \\        self.send_response(200)
    \\        self.send_header("Content-Type", "application/json")
    \\        self.send_header("Content-Length", str(len(data)))
    \\        self.end_headers()
    \\        self.wfile.write(data)
    \\
    \\http.server.HTTPServer(("127.0.0.1", port), H).serve_forever()
;

/// Límite explícito de 64K: compacta en 51.2K y conserva 12.8K.
const CONFIG =
    \\agent:
    \\  system_template: "You are a helpful assistant."
    \\  step_limit: 80
    \\model:
    \\  cost_tracking: ignore_errors
    \\  context_window: 64000
;

fn closeFd(threaded: *std.Io.Threaded, fd: std.posix.fd_t) void {
    (std.Io.File{ .handle = fd, .flags = .{ .nonblocking = false } }).close(threaded.io());
}

fn nowMs(io: std.Io) i64 {
    return @intCast(@divTrunc(std.Io.Timestamp.now(io, .real).nanoseconds, std.time.ns_per_ms));
}

fn pump(alloc: std.mem.Allocator, master: std.posix.fd_t, captured: *std.ArrayList(u8), wait_ms: i32) !void {
    var fds = [_]std.posix.pollfd{.{ .fd = master, .events = std.posix.POLL.IN, .revents = 0 }};
    const n = std.posix.poll(&fds, wait_ms) catch return;
    if (n == 0) return;
    var buf: [65536]u8 = undefined;
    const got = std.posix.read(master, &buf) catch 0;
    if (got > 0) try captured.appendSlice(alloc, buf[0..got]);
}

fn waitForAfter(alloc: std.mem.Allocator, io: std.Io, master: std.posix.fd_t, captured: *std.ArrayList(u8), from: usize, marker: []const u8, timeout_ms: i64) !void {
    const started = nowMs(io);
    while (nowMs(io) - started < timeout_ms) {
        if (std.mem.indexOfPos(u8, captured.items, @min(from, captured.items.len), marker) != null) return;
        if (std.mem.indexOf(u8, captured.items, "panic:") != null) break;
        try pump(alloc, master, captured, 50);
    }
    const tail = captured.items[captured.items.len -| 3000..];
    std.debug.print("\n--- nunca apareció «{s}»; final del pintado:\n{s}\n", .{ marker, tail });
    return error.MarkerNotShown;
}

fn send(master: std.posix.fd_t, bytes: []const u8) void {
    _ = c.write(master, bytes.ptr, bytes.len);
}

const Request = struct {
    summary: bool,
    evicted: bool,
    prompt: i64,
    cached: i64,
    written: i64,
    marks: i64,
};

fn parseLog(alloc: std.mem.Allocator, text: []const u8) ![]Request {
    var out: std.ArrayList(Request) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        const parsed = try std.json.parseFromSlice(std.json.Value, alloc, line, .{});
        const o = parsed.value.object;
        try out.append(alloc, .{
            .summary = o.get("summary").?.bool,
            .evicted = o.get("evicted").?.bool,
            .prompt = o.get("prompt").?.integer,
            .cached = o.get("cached").?.integer,
            .written = o.get("written").?.integer,
            .marks = o.get("marks").?.integer,
        });
    }
    return out.items;
}

test "e2e: el resumen se lee del cache cuando puede y, cuando no, va corto y sin escribir nada" {
    if (!supports_pty) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const repo = try std.process.currentPathAlloc(io, alloc);
    const dir = try std.fmt.allocPrint(alloc, "{s}/.zig-cache/tmp/{s}", .{ repo, tmp.sub_path[0..] });
    try helpers.writeFile(alloc, try std.fmt.allocPrint(alloc, "{s}/mini.yaml", .{dir}), CONFIG);
    const script = try std.fmt.allocPrint(alloc, "{s}/srv_cache_resumen.py", .{dir});
    const log_path = try std.fmt.allocPrint(alloc, "{s}/requests.jsonl", .{dir});
    try helpers.writeFile(alloc, script, SERVER_SCRIPT);
    const base = "http://127.0.0.1:" ++ port;

    // 26 pasos; el desalojo cae en el request de ≥ 47.1K tokens que sigue al
    // primer resumen: el último antes de que el contexto cruce los 51.2K.
    var server = try std.process.spawn(io, .{
        .argv = &.{ "python3", script, port, log_path, "26", "47100" },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    defer server.kill(io);
    var ready = false;
    var tries: usize = 0;
    while (tries < 200 and !ready) : (tries += 1) {
        if (miniswe.httpclient.get(alloc, base ++ "/ok", .{})) |r| {
            ready = r.status == 200;
        } else |_| std.Io.sleep(io, std.Io.Duration.fromMilliseconds(50), .awake) catch {};
    }
    if (!ready) return error.ServerNotReady;

    const master = c.posix_openpt(o_rdwr);
    if (master < 0) return error.OpenPtFailed;
    defer closeFd(&threaded, master);
    if (c.grantpt(master) != 0 or c.unlockpt(master) != 0) return error.PtyFailed;
    const slave_name = c.ptsname(master) orelse return error.PtsnameFailed;
    const slave = try std.posix.openatZ(std.posix.AT.FDCWD, slave_name, .{
        .ACCMODE = .RDWR,
        .NOCTTY = true,
        .CLOEXEC = true,
    }, 0);
    defer closeFd(&threaded, slave);
    var size: std.posix.winsize = .{ .row = 40, .col = 160, .xpixel = 0, .ypixel = 0 };
    _ = std.c.ioctl(master, tiocswinsz, &size);

    var env = try helpers.processEnv(alloc);
    try env.put("HOME", dir);
    try env.put("MSWEA_CONFIG_DIR", dir);
    try env.put("MSWEA_GLOBAL_CONFIG_DIR", dir);
    try env.put("MSWEA_SILENT_STARTUP", "1");
    try env.put("MSWEA_CONFIGURED", "true");
    try env.put("MSWEA_SEARCH_TOOL", "bash");
    // El modelo es del catálogo (ruta del gateway local): se apunta al falso.
    try env.put("CLIPROXY_API_BASE", base);

    const slave_file = std.Io.File{ .handle = slave, .flags = .{ .nonblocking = false } };
    const bin = try std.fmt.allocPrint(alloc, "{s}/zig-out/bin/mini-tui", .{repo});
    var child = try std.process.spawn(io, .{
        .argv = &.{ bin, "--model", "claude-opus-5-5" },
        .environ_map = &env,
        .cwd = .{ .path = dir },
        .stdin = .{ .file = slave_file },
        .stdout = .{ .file = slave_file },
        .stderr = .{ .file = slave_file },
    });
    defer helpers.killChildDraining(alloc, io, &child, master, null);

    var captured: std.ArrayList(u8) = .empty;
    try waitForAfter(alloc, io, master, &captured, 0, "Run /help for commands", 20_000);
    var at = captured.items.len;
    send(master, "revisa todo\r");
    try waitForAfter(alloc, io, master, &captured, at, "FIN-TURNO-CACHE", 240_000);
    try std.testing.expect(std.mem.indexOfPos(u8, captured.items, at, "compactado ×2") != null);

    const requests = try parseLog(alloc, try helpers.readFileAlloc(alloc, log_path));
    var summaries: std.ArrayList(Request) = .empty;
    var evictions: usize = 0;
    var conversation_marked: usize = 0;
    var conversation: usize = 0;
    for (requests) |r| {
        if (r.summary) {
            try summaries.append(alloc, r);
        } else {
            conversation += 1;
            if (r.marks > 0) conversation_marked += 1;
            if (r.evicted) evictions += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 2), summaries.items.len);
    try std.testing.expectEqual(@as(usize, 1), evictions);
    // La conversación sí lleva sus puntos: de eso vive el cache.
    try std.testing.expectEqual(conversation, conversation_marked);

    // 1) Sesión activa: el resumen reusa el prefijo literal y lo lee del cache.
    const first = summaries.items[0];
    try std.testing.expect(first.marks > 0);
    try std.testing.expect(first.prompt > 30_000);
    if (first.cached * 10 < first.prompt * 9) {
        std.debug.print("\n--- primer resumen: {d} de {d} tokens leídos del cache\n", .{ first.cached, first.prompt });
        return error.FirstSummaryMissedTheCache;
    }
    // 2) Cache desalojado y corte anterior al único punto que queda: el
    //    resumen va como transcripción (acotada a media ventana: 32K), sin
    //    puntos y sin escribir nada.
    const second = summaries.items[1];
    if (second.marks != 0 or second.written != 0 or second.prompt > 32_000) {
        std.debug.print("\n--- segundo resumen: prompt {d}, leídos {d}, ESCRITOS {d}, puntos {d}\n", .{ second.prompt, second.cached, second.written, second.marks });
        return error.ColdSummaryWroteThrowawayCache;
    }

    // /effort a media sesión: dice cuánto se reescribe y cómo evitarlo.
    at = captured.items.len;
    send(master, "/effort low\r");
    try waitForAfter(alloc, io, master, &captured, at, "el próximo request se cobra sin cache", 20_000);
    try waitForAfter(alloc, io, master, &captured, at, "se reescriben ~", 5_000);
    try waitForAfter(alloc, io, master, &captured, at, "antes de enviar para conservarlo", 5_000);
}

// ---------- Volver de una pausa ----------

const pause_port = "18477";

/// Gateway del escenario de la pausa: respuestas largas, 60K de prompt
/// medidos en cada llamada y un resumen corto para la petición de resumen.
const PAUSE_SERVER_SCRIPT =
    \\import http.server, json, sys
    \\
    \\port, log_path = int(sys.argv[1]), sys.argv[2]
    \\state = {"n": 0, "answers": 0}
    \\BIG = "A" * 40000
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
    \\        raw = self.rfile.read(int(self.headers.get("Content-Length", 0))).decode("utf-8")
    \\        body = json.loads(raw)
    \\        state["n"] += 1
    \\        last = body["messages"][-1].get("content") or ""
    \\        if isinstance(last, list):
    \\            last = "".join(b.get("text", "") if isinstance(b, dict) else "" for b in last)
    \\        summary = last.startswith("Resume la conversaci")
    \\        if summary:
    \\            content = "## Objetivo\nRESUMEN-DE-LA-PAUSA"
    \\        else:
    \\            state["answers"] += 1
    \\            content = BIG + " FIN-PAUSA-%d" % state["answers"]
    \\        with open(log_path, "a") as f:
    \\            f.write(json.dumps({"n": state["n"], "summary": summary, "marks": raw.count("cache_control"),
    \\                                "messages": len(body["messages"]),
    \\                                "compacted_view": "Contexto compactado" in raw}) + "\n")
    \\        resp = {"id": "x", "object": "chat.completion", "created": 0, "model": "fake",
    \\                "choices": [{"index": 0, "message": {"role": "assistant", "content": content}, "finish_reason": "stop"}],
    \\                "usage": {"prompt_tokens": 60000, "completion_tokens": 20,
    \\                          "prompt_tokens_details": {"cached_tokens": 59000}}}
    \\        data = json.dumps(resp).encode()
    \\        self.send_response(200)
    \\        self.send_header("Content-Type", "application/json")
    \\        self.send_header("Content-Length", str(len(data)))
    \\        self.end_headers()
    \\        self.wfile.write(data)
    \\
    \\http.server.HTTPServer(("127.0.0.1", port), H).serve_forever()
;

/// Sin límite explícito: la automática queda en 500K y no dispara en 60K.
const PAUSE_CONFIG =
    \\agent:
    \\  system_template: "You are a helpful assistant."
    \\  step_limit: 20
    \\model:
    \\  cost_tracking: ignore_errors
;

/// Envejece una hora la última llamada medida de cada sesión del historial:
/// como si el usuario volviera una hora después.
const AGE_SCRIPT =
    \\import json, sqlite3, sys
    \\con = sqlite3.connect(sys.argv[1])
    \\aged = 0
    \\for sid, seq, body in con.execute("select session_id, seq, body from messages where role='assistant'").fetchall():
    \\    msg = json.loads(body)
    \\    extra = msg.get("extra")
    \\    if isinstance(extra, dict) and isinstance(extra.get("timestamp"), (int, float)):
    \\        extra["timestamp"] -= 3600
    \\        con.execute("update messages set body=? where session_id=? and seq=?", (json.dumps(msg), sid, seq))
    \\        aged += 1
    \\con.commit()
    \\print(aged)
;

const PauseRequest = struct { summary: bool, marks: i64, messages: i64, compacted_view: bool };

fn parsePauseLog(alloc: std.mem.Allocator, path: []const u8) ![]PauseRequest {
    var out: std.ArrayList(PauseRequest) = .empty;
    const text = helpers.readFileAlloc(alloc, path) catch return out.items;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        const o = (try std.json.parseFromSlice(std.json.Value, alloc, line, .{})).value.object;
        try out.append(alloc, .{
            .summary = o.get("summary").?.bool,
            .marks = o.get("marks").?.integer,
            .messages = o.get("messages").?.integer,
            .compacted_view = o.get("compacted_view").?.bool,
        });
    }
    return out.items;
}

const Run = struct {
    master: std.posix.fd_t,
    slave: std.posix.fd_t,
    child: std.process.Child,
    captured: std.ArrayList(u8) = .empty,

    fn start(alloc: std.mem.Allocator, io: std.Io, env: *helpers.EnvMap, bin: []const u8, dir: []const u8, resume_latest: bool) !Run {
        const master = c.posix_openpt(o_rdwr);
        if (master < 0) return error.OpenPtFailed;
        if (c.grantpt(master) != 0 or c.unlockpt(master) != 0) return error.PtyFailed;
        const slave_name = c.ptsname(master) orelse return error.PtsnameFailed;
        const slave = try std.posix.openatZ(std.posix.AT.FDCWD, slave_name, .{
            .ACCMODE = .RDWR,
            .NOCTTY = true,
            .CLOEXEC = true,
        }, 0);
        var size: std.posix.winsize = .{ .row = 40, .col = 120, .xpixel = 0, .ypixel = 0 };
        _ = std.c.ioctl(master, tiocswinsz, &size);
        const slave_file = std.Io.File{ .handle = slave, .flags = .{ .nonblocking = false } };
        const argv: []const []const u8 = if (resume_latest)
            &.{ bin, "--model", "claude-opus-5-5", "-c" }
        else
            &.{ bin, "--model", "claude-opus-5-5" };
        const child = try std.process.spawn(io, .{
            .argv = argv,
            .environ_map = env,
            .cwd = .{ .path = dir },
            .stdin = .{ .file = slave_file },
            .stdout = .{ .file = slave_file },
            .stderr = .{ .file = slave_file },
        });
        _ = alloc;
        return .{ .master = master, .slave = slave, .child = child };
    }

    fn wait(self: *Run, alloc: std.mem.Allocator, io: std.Io, from: usize, marker: []const u8) !void {
        return waitForAfter(alloc, io, self.master, &self.captured, from, marker, 30_000);
    }

    /// Deja pasar `ms` leyendo lo que llegue (la respuesta se manda cuando la
    /// tarjeta ya está quieta, como la mandaría una persona).
    fn settle(self: *Run, alloc: std.mem.Allocator, io: std.Io, ms: i64) !void {
        const started = nowMs(io);
        while (nowMs(io) - started < ms) try pump(alloc, self.master, &self.captured, 25);
    }

    /// `/quit` y espera la salida limpia: el historial queda en disco.
    fn quit(self: *Run, alloc: std.mem.Allocator, io: std.Io, threaded: *std.Io.Threaded) !void {
        send(self.master, "/quit\r");
        const pid = self.child.id.?;
        const started = nowMs(io);
        var status: c_int = 0;
        var exited = false;
        while (nowMs(io) - started < 15_000) {
            try pump(alloc, self.master, &self.captured, 20);
            if (std.c.waitpid(pid, &status, 1) == pid) {
                exited = true;
                break;
            }
        }
        closeFd(threaded, self.master);
        closeFd(threaded, self.slave);
        if (!exited) {
            std.posix.kill(pid, .KILL) catch {};
            return error.DidNotExit;
        }
    }
};

test "e2e: al volver de una pausa no se ofrece compactar y envía directo con aviso de cache" {
    if (!supports_pty) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const repo = try std.process.currentPathAlloc(io, alloc);
    const dir = try std.fmt.allocPrint(alloc, "{s}/.zig-cache/tmp/{s}", .{ repo, tmp.sub_path[0..] });
    try helpers.writeFile(alloc, try std.fmt.allocPrint(alloc, "{s}/mini.yaml", .{dir}), PAUSE_CONFIG);
    const script = try std.fmt.allocPrint(alloc, "{s}/srv_pausa.py", .{dir});
    const age_script = try std.fmt.allocPrint(alloc, "{s}/envejece.py", .{dir});
    const log_path = try std.fmt.allocPrint(alloc, "{s}/requests.jsonl", .{dir});
    const db_path = try std.fmt.allocPrint(alloc, "{s}/.thrifty/sessions/sessions.db", .{dir});
    try helpers.writeFile(alloc, script, PAUSE_SERVER_SCRIPT);
    try helpers.writeFile(alloc, age_script, AGE_SCRIPT);
    const base = "http://127.0.0.1:" ++ pause_port;

    var server = try std.process.spawn(io, .{
        .argv = &.{ "python3", script, pause_port, log_path },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    defer server.kill(io);
    var ready = false;
    var tries: usize = 0;
    while (tries < 200 and !ready) : (tries += 1) {
        if (miniswe.httpclient.get(alloc, base ++ "/ok", .{})) |r| {
            ready = r.status == 200;
        } else |_| std.Io.sleep(io, std.Io.Duration.fromMilliseconds(50), .awake) catch {};
    }
    if (!ready) return error.ServerNotReady;

    var env = try helpers.processEnv(alloc);
    try env.put("HOME", dir);
    try env.put("MSWEA_CONFIG_DIR", dir);
    try env.put("MSWEA_GLOBAL_CONFIG_DIR", dir);
    try env.put("MSWEA_SILENT_STARTUP", "1");
    try env.put("MSWEA_CONFIGURED", "true");
    try env.put("MSWEA_SEARCH_TOOL", "bash");
    try env.put("CLIPROXY_API_BASE", base);
    const bin = try std.fmt.allocPrint(alloc, "{s}/zig-out/bin/mini-tui", .{repo});
    const title = "¿Compactar antes de enviar?";

    // ---- Sesión nueva: una llamada con 60K medidos, y a disco ----
    {
        var run = try Run.start(alloc, io, &env, bin, dir, false);
        try run.wait(alloc, io, 0, "Run /help for commands");
        send(run.master, "hola\r");
        try run.wait(alloc, io, 0, "FIN-PAUSA-1");
        try std.testing.expect(std.mem.indexOf(u8, run.captured.items, title) == null);
        try run.settle(alloc, io, 300);
        try run.quit(alloc, io, &threaded);
    }

    // ---- Una hora después: envía directo con aviso, sin tarjeta ni compactación ----
    _ = try helpers.runChild(alloc, &.{ "python3", age_script, db_path }, null);
    {
        var run = try Run.start(alloc, io, &env, bin, dir, true);
        try run.wait(alloc, io, 0, "FIN-PAUSA-1");
        try run.settle(alloc, io, 500);
        const at = run.captured.items.len;
        send(run.master, "sigue con lo de ayer\r");
        try run.wait(alloc, io, at, "probablemente expir");
        try run.wait(alloc, io, at, "FIN-PAUSA-2");
        try std.testing.expect(std.mem.indexOfPos(u8, run.captured.items, at, title) == null);
        try std.testing.expect(std.mem.indexOfPos(u8, run.captured.items, at, "compactado") == null);
        try run.settle(alloc, io, 300);
        try run.quit(alloc, io, &threaded);
    }
    const requests = try parsePauseLog(alloc, log_path);
    try std.testing.expectEqual(@as(usize, 2), requests.len);
    try std.testing.expect(!requests[1].summary);
    try std.testing.expect(!requests[1].compacted_view);
}
