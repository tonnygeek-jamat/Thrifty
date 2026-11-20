//! CONTRATO e2e:prompt-queue — la cola de mensajes en el BINARIO real.
//!
//! `zig-out/bin/mini-tui` en un PTY de 30x100 contra un modelo falso. Todo lo
//! que escribe se reproduce en `test_vt`, así el contrato mira la PANTALLA
//! (lo que ve el usuario), no los bytes sueltos del pintado incremental.
//!
//! El trabajo del turno espera a una compuerta (un archivo que el contrato
//! crea): el comando o el modelo siguen ocupados lo que haga falta para
//! teclear, sin depender de un `sleep` que una máquina cargada vuelve corto.
//!
//! - Con un comando corriendo: lo enviado se ve en el panel «En cola» sobre
//!   el composer, numerado, con las teclas; ↑ elige, Backspace quita, Esc
//!   vuelve sin cortar el turno, Enter sube a editar y Enter lo reencola. Al
//!   cerrar el turno sale lo que quedó, tal cual, como un prompt nuevo.
//! - «Enviar ya» (Enter con el composer vacío): el título cambia y el
//!   mensaje entra en el siguiente paso, envuelto como steering.
//! - Con el modelo pensando: la cola se ve igual y la respuesta en curso no
//!   se corta.
//! - Esc fuera de la cola corta el turno y devuelve lo encolado al composer.
const std = @import("std");
const builtin = @import("builtin");
const helpers = @import("test_helpers");
const vt_mod = @import("test_vt");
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

const ROWS: u16 = 30;
const COLS: u16 = 100;

/// argv: puerto, bitácora de requests, compuerta. El comando de LARGO y la
/// respuesta de PIENSA esperan a que exista la compuerta.
const SERVER_SCRIPT =
    \\import http.server, json, os, sys, time
    \\port, log, gate = int(sys.argv[1]), sys.argv[2], sys.argv[3]
    \\def text_of(m):
    \\    c = m.get("content")
    \\    if isinstance(c, list):
    \\        return " ".join(p.get("text", "") for p in c if isinstance(p, dict))
    \\    return c or ""
    \\def call(cmd, desc):
    \\    return {"role": "assistant", "content": None, "tool_calls": [
    \\        {"id": "c%d" % int(time.time() * 1000), "type": "function",
    \\         "function": {"name": "bash", "arguments": json.dumps({"command": cmd, "description": desc})}}]}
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
    \\        if last.get("role") == "user" and "user_steering" in lt:
    \\            resp = final("FIN-CON-STEER")
    \\        elif last.get("role") == "user" and "PIENSA" in lt:
    \\            deadline = time.time() + 60
    \\            while not os.path.exists(gate) and time.time() < deadline: time.sleep(0.05)
    \\            resp = final("FIN-PENSADO")
    \\        elif last.get("role") == "user" and "LARGO" in lt:
    \\            resp = reply(call("while [ ! -f compuerta ]; do sleep 0.1; done; echo paso1", "Wait for the slow job"))
    \\        elif last.get("role") == "tool" and "paso1" in lt:
    \\            resp = final("FIN-TAREA")
    \\        else:
    \\            resp = final("RESPUESTA[" + lt.strip()[-40:] + "]")
    \\        data = json.dumps(resp).encode()
    \\        try:
    \\            self.send_response(200); self.send_header("Content-Type", "application/json")
    \\            self.send_header("Content-Length", str(len(data))); self.end_headers(); self.wfile.write(data)
    \\        except OSError:
    \\            pass
    \\http.server.ThreadingHTTPServer(("127.0.0.1", port), H).serve_forever()
;

const CONFIG =
    \\agent:
    \\  system_template: "You are a helpful assistant."
    \\  step_limit: 0
    \\model:
    \\  cost_tracking: ignore_errors
    \\
;

fn closeFd(threaded: *std.Io.Threaded, fd: std.posix.fd_t) void {
    (std.Io.File{ .handle = fd, .flags = .{ .nonblocking = false } }).close(threaded.io());
}

fn nowMs(io: std.Io) i64 {
    return @intCast(@divTrunc(std.Io.Timestamp.now(io, .real).nanoseconds, std.time.ns_per_ms));
}

const up = "\x1b[A";
const backspace = "\x7f";
const esc = "\x1b";

/// Un request que llegó al servidor: quién habla al final y qué dice.
const Sent = struct {
    role: []const u8,
    text: []const u8,
};

const Session = struct {
    alloc: std.mem.Allocator,
    threaded: *std.Io.Threaded,
    io: std.Io,
    dir: []const u8,
    master: std.posix.fd_t,
    slave: std.posix.fd_t,
    child: std.process.Child,
    server: std.process.Child,
    captured: std.ArrayList(u8) = .empty,

    fn start(alloc: std.mem.Allocator, threaded: *std.Io.Threaded, tmp: *std.testing.TmpDir, port: u16) !*Session {
        const io = threaded.io();
        const repo = try std.process.currentPathAlloc(io, alloc);
        const dir = try std.fmt.allocPrint(alloc, "{s}/.zig-cache/tmp/{s}", .{ repo, tmp.sub_path[0..] });
        try helpers.makeDir(alloc, dir);
        try helpers.writeFile(alloc, try std.fmt.allocPrint(alloc, "{s}/mini.yaml", .{dir}), CONFIG);
        const script = try std.fmt.allocPrint(alloc, "{s}/srv_cola.py", .{dir});
        try helpers.writeFile(alloc, script, SERVER_SCRIPT);
        const port_str = try std.fmt.allocPrint(alloc, "{d}", .{port});
        var server = try std.process.spawn(io, .{
            .argv = &.{
                "python3",                                                   script,                                                 port_str,
                try std.fmt.allocPrint(alloc, "{s}/requests.jsonl", .{dir}), try std.fmt.allocPrint(alloc, "{s}/compuerta", .{dir}),
            },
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

        const master = c.posix_openpt(o_rdwr);
        if (master < 0) return error.OpenptFailed;
        if (c.grantpt(master) != 0 or c.unlockpt(master) != 0) return error.GrantptFailed;
        const slave = try std.posix.openatZ(std.posix.AT.FDCWD, c.ptsname(master) orelse return error.PtsnameFailed, .{
            .ACCMODE = .RDWR,
            .NOCTTY = true,
            .CLOEXEC = true,
        }, 0);
        var ws: std.posix.winsize = .{ .row = ROWS, .col = COLS, .xpixel = 0, .ypixel = 0 };
        _ = std.c.ioctl(master, tiocswinsz, &ws);

        var env = try helpers.processEnv(alloc);
        try env.put("HOME", dir);
        try env.put("MSWEA_CONFIG_DIR", dir);
        try env.put("MSWEA_GLOBAL_CONFIG_DIR", dir);
        try env.put("MSWEA_SILENT_STARTUP", "1");
        try env.put("MSWEA_CONFIGURED", "true");
        try env.put("MSWEA_SEARCH_TOOL", "bash");
        try env.put("MSWEA_GREPY_ENGINES", "classic");
        try env.put("MSWEA_AIDER", "0");
        try env.put("DO_NOT_TRACK", "1");
        try env.put("OPENAI_API_KEY", "fake-key");
        try env.put("OPENAI_API_BASE", base);
        _ = env.swapRemove("TMUX");
        const slave_file = std.Io.File{ .handle = slave, .flags = .{ .nonblocking = false } };
        const child = try std.process.spawn(io, .{
            .argv = &.{ try std.fmt.allocPrint(alloc, "{s}/zig-out/bin/mini-tui", .{repo}), "--model", "openai/fake", "--yolo" },
            .environ_map = &env,
            .cwd = .{ .path = dir },
            .stdin = .{ .file = slave_file },
            .stdout = .{ .file = slave_file },
            .stderr = .{ .file = slave_file },
        });
        const self = try alloc.create(Session);
        self.* = .{
            .alloc = alloc,
            .threaded = threaded,
            .io = io,
            .dir = dir,
            .master = master,
            .slave = slave,
            .child = child,
            .server = server,
        };
        return self;
    }

    fn deinit(self: *Session) void {
        helpers.killChildDraining(self.alloc, self.io, &self.child, self.master, null);
        self.server.kill(self.io);
        closeFd(self.threaded, self.slave);
        closeFd(self.threaded, self.master);
    }

    fn pump(self: *Session, wait_ms: i32) !void {
        var fds = [_]std.posix.pollfd{.{ .fd = self.master, .events = std.posix.POLL.IN, .revents = 0 }};
        const n = std.posix.poll(&fds, wait_ms) catch return;
        if (n == 0) return;
        var buf: [65536]u8 = undefined;
        const got = std.posix.read(self.master, &buf) catch 0;
        if (got > 0) try self.captured.appendSlice(self.alloc, buf[0..got]);
    }

    fn send(self: *Session, bytes: []const u8) void {
        _ = c.write(self.master, bytes.ptr, bytes.len);
    }

    /// La pantalla tal como quedó con todo lo escrito hasta ahora.
    fn screen(self: *Session) ![]const []const u8 {
        var vt = try vt_mod.Vt.init(self.alloc, ROWS, COLS, true);
        defer vt.deinit();
        try vt.feed(self.captured.items);
        var rows: std.ArrayList([]const u8) = .empty;
        var r: u16 = 1;
        while (r <= ROWS) : (r += 1) try rows.append(self.alloc, try vt.rowText(self.alloc, r));
        return rows.items;
    }

    fn dump(rows: []const []const u8) void {
        std.debug.print("\n--- pantalla:\n", .{});
        for (rows, 1..) |row, number| std.debug.print("{d:>2} │{s}\n", .{ number, row });
    }

    /// Espera a que alguna fila de la pantalla contenga `needle`.
    fn waitScreen(self: *Session, needle: []const u8) ![]const []const u8 {
        const started = nowMs(self.io);
        var rows: []const []const u8 = &.{};
        while (nowMs(self.io) - started < 30_000) {
            try self.pump(40);
            rows = try self.screen();
            if (rowWith(rows, needle) != null) return rows;
            if (std.mem.indexOf(u8, self.captured.items, "panic:") != null) break;
        }
        std.debug.print("\n--- la pantalla nunca mostró «{s}»", .{needle});
        dump(rows);
        return error.ScreenNeverShowed;
    }

    /// Espera a que ninguna fila de la pantalla contenga `needle`.
    fn waitScreenWithout(self: *Session, needle: []const u8) ![]const []const u8 {
        const started = nowMs(self.io);
        var rows: []const []const u8 = &.{};
        while (nowMs(self.io) - started < 30_000) {
            try self.pump(40);
            rows = try self.screen();
            if (rowWith(rows, needle) == null) return rows;
        }
        std.debug.print("\n--- la pantalla siguió mostrando «{s}»", .{needle});
        dump(rows);
        return error.ScreenKeptShowing;
    }

    /// Abre la compuerta: el comando (o el modelo) deja de esperar.
    fn openGate(self: *Session) !void {
        try helpers.writeFile(self.alloc, try std.fmt.allocPrint(self.alloc, "{s}/compuerta", .{self.dir}), "ya\n");
    }

    fn requests(self: *Session) ![]const Sent {
        const raw = helpers.readFileAlloc(self.alloc, try std.fmt.allocPrint(self.alloc, "{s}/requests.jsonl", .{self.dir})) catch return &.{};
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

    /// Espera a que el servidor haya recibido `count` requests.
    fn waitRequests(self: *Session, count: usize) ![]const Sent {
        const started = nowMs(self.io);
        while (nowMs(self.io) - started < 30_000) {
            try self.pump(40);
            const sent = try self.requests();
            if (sent.len >= count) return sent;
        }
        return error.RequestsNeverArrived;
    }
};

fn rowWith(rows: []const []const u8, needle: []const u8) ?usize {
    for (rows, 0..) |row, index| {
        if (std.mem.indexOf(u8, row, needle) != null) return index;
    }
    return null;
}

fn expectRow(rows: []const []const u8, exact: []const u8) !usize {
    for (rows, 0..) |row, index| {
        if (std.mem.eql(u8, row, exact)) return index;
    }
    std.debug.print("\n--- ninguna fila es «{s}»", .{exact});
    Session.dump(rows);
    return error.RowNotOnScreen;
}

fn expectNoRowWith(rows: []const []const u8, needle: []const u8) !void {
    if (rowWith(rows, needle) != null) {
        std.debug.print("\n--- la pantalla no debía mostrar «{s}»", .{needle});
        Session.dump(rows);
        return error.RowOnScreen;
    }
}

fn expectNeverSent(sent: []const Sent, needle: []const u8) !void {
    for (sent) |request| {
        if (std.mem.indexOf(u8, request.text, needle) != null) {
            std.debug.print("\n--- un request llevó «{s}»: {s}\n", .{ needle, request.text });
            return error.SentToTheModel;
        }
    }
}

test "e2e: lo enviado con un comando corriendo se ve en cola, se quita, se edita y sale al cerrar el turno" {
    if (!supports_pty) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const s = try Session.start(alloc, &threaded, &tmp, 18561);
    defer s.deinit();

    _ = try s.waitScreen("Run /help");
    s.send("LARGO\r");
    _ = try s.waitScreen("Wait for the slow job");

    s.send("MSG-UNO\r");
    _ = try s.waitScreen("En cola (1)");
    s.send("MSG-DOS\r");
    var rows = try s.waitScreen("En cola (2)");

    // El panel: título, mensajes numerados y teclas, entre la fila de
    // actividad del turno y el composer.
    const activity = rowWith(rows, "esc to interrupt") orelse return error.NoActivityRow;
    const header = try expectRow(rows, "╭ En cola (2) · salen al terminar la tarea");
    try std.testing.expectEqual(header + 1, try expectRow(rows, "│ 1 MSG-UNO"));
    try std.testing.expectEqual(header + 2, try expectRow(rows, "│ 2 MSG-DOS"));
    try std.testing.expectEqual(header + 3, try expectRow(rows, "╰ ↑ editar o quitar · enter enviar ya"));
    const composer = try expectRow(rows, "┃");
    try std.testing.expect(activity < header and header + 3 < composer);
    // Nada encolado llegó al modelo ni a la conversación.
    try expectNeverSent(try s.requests(), "MSG-");

    // ↑ elige el último; las teclas pasan a ser las de la cola.
    s.send(up);
    rows = try s.waitScreen("│ ❯ MSG-DOS");
    _ = try expectRow(rows, "│ 1 MSG-UNO");
    _ = try expectRow(rows, "╰ enter editar · ⌫ quitar · ↑↓ elegir · esc volver");

    // Backspace lo quita.
    s.send(backspace);
    rows = try s.waitScreen("En cola (1)");
    try expectNoRowWith(rows, "MSG-DOS");
    _ = try expectRow(rows, "│ ❯ MSG-UNO");

    // Esc vuelve al composer: el turno sigue trabajando.
    s.send(esc);
    rows = try s.waitScreen("↑ editar o quitar");
    _ = try expectRow(rows, "│ 1 MSG-UNO");
    try std.testing.expect(rowWith(rows, "esc to interrupt") != null);
    try expectNoRowWith(rows, "Cancelled");

    // ↑ y Enter lo suben al composer; ya no está en cola.
    s.send(up);
    _ = try s.waitScreen("│ ❯ MSG-UNO");
    s.send("\r");
    rows = try s.waitScreen("┃ MSG-UNO");
    try expectNoRowWith(rows, "En cola");

    // Se corrige y Enter lo devuelve a la cola.
    s.send("-EDITADO\r");
    rows = try s.waitScreen("│ 1 MSG-UNO-EDITADO");
    _ = try expectRow(rows, "╭ En cola (1) · salen al terminar la tarea");
    _ = try expectRow(rows, "┃");

    // El comando termina, el turno cierra y lo encolado sale solo, como un
    // prompt nuevo y con el texto corregido.
    try s.openGate();
    rows = try s.waitScreen("RESPUESTA[MSG-UNO-EDITADO]");
    rows = try s.waitScreenWithout("esc to interrupt");
    try expectNoRowWith(rows, "En cola");
    const task_end = rowWith(rows, "FIN-TAREA") orelse return error.NoTaskAnswer;
    const queued_card = rowWith(rows, "┃ MSG-UNO-EDITADO") orelse return error.NoQueuedCard;
    try std.testing.expect(task_end < queued_card);

    const sent = try s.requests();
    try std.testing.expectEqual(@as(usize, 3), sent.len);
    try std.testing.expectEqualStrings("user", sent[2].role);
    try std.testing.expectEqualStrings("MSG-UNO-EDITADO", sent[2].text);
    try expectNeverSent(sent, "MSG-DOS");
    try expectNeverSent(sent, "<user_steering>");
}

test "e2e: enviar ya (Enter con el composer vacío) mete el mensaje en el siguiente paso" {
    if (!supports_pty) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const s = try Session.start(alloc, &threaded, &tmp, 18562);
    defer s.deinit();

    _ = try s.waitScreen("Run /help");
    s.send("LARGO\r");
    _ = try s.waitScreen("Wait for the slow job");
    s.send("usa python mejor\r");
    var rows = try s.waitScreen("En cola (1)");
    _ = try expectRow(rows, "╰ ↑ editar o quitar · enter enviar ya");

    s.send("\r");
    rows = try s.waitScreen("entran en el siguiente paso");
    _ = try expectRow(rows, "╭ En cola (1) · entran en el siguiente paso");
    _ = try expectRow(rows, "│ 1 usa python mejor");
    // Ya pedido, deja de ofrecerse.
    _ = try expectRow(rows, "╰ ↑ editar o quitar");
    // El comando en curso no se corta: el mensaje espera a que termine.
    try std.testing.expectEqual(@as(usize, 1), (try s.requests()).len);

    try s.openGate();
    rows = try s.waitScreen("FIN-CON-STEER");
    rows = try s.waitScreenWithout("esc to interrupt");
    try expectNoRowWith(rows, "En cola");
    // El usuario ve su mensaje, no el envoltorio.
    try std.testing.expect(rowWith(rows, "┃ usa python mejor") != null);
    try expectNoRowWith(rows, "user_steering");

    const sent = try s.requests();
    try std.testing.expectEqual(@as(usize, 2), sent.len);
    try std.testing.expectEqualStrings("user", sent[1].role);
    try std.testing.expect(std.mem.indexOf(u8, sent[1].text, "<user_steering>") != null);
    try std.testing.expect(std.mem.indexOf(u8, sent[1].text, "usa python mejor") != null);
}

test "e2e: con el modelo pensando la cola se ve y la respuesta en curso no se corta" {
    if (!supports_pty) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const s = try Session.start(alloc, &threaded, &tmp, 18563);
    defer s.deinit();

    _ = try s.waitScreen("Run /help");
    s.send("PIENSA\r");
    _ = try s.waitScreen("Thinking");
    _ = try s.waitRequests(1);
    s.send("luego explica el resultado\r");
    var rows = try s.waitScreen("En cola (1)");
    _ = try expectRow(rows, "│ 1 luego explica el resultado");
    // El modelo sigue pensando la misma respuesta: no hubo un segundo request.
    try std.testing.expect(rowWith(rows, "Thinking") != null);
    try std.testing.expectEqual(@as(usize, 1), (try s.requests()).len);

    try s.openGate();
    rows = try s.waitScreen("RESPUESTA[luego explica el resultado]");
    rows = try s.waitScreenWithout("esc to interrupt");
    try std.testing.expect(rowWith(rows, "FIN-PENSADO") != null);
    try expectNoRowWith(rows, "En cola");

    const sent = try s.requests();
    try std.testing.expectEqual(@as(usize, 2), sent.len);
    try std.testing.expectEqualStrings("luego explica el resultado", sent[1].text);
    try expectNeverSent(sent, "<user_steering>");
}

test "e2e: Esc fuera de la cola corta el turno y devuelve lo encolado al composer" {
    if (!supports_pty) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const s = try Session.start(alloc, &threaded, &tmp, 18564);
    defer s.deinit();

    _ = try s.waitScreen("Run /help");
    s.send("LARGO\r");
    _ = try s.waitScreen("Wait for the slow job");
    s.send("para después\r");
    _ = try s.waitScreen("En cola (1)");

    s.send(esc);
    var rows = try s.waitScreen("Cancelled");
    rows = try s.waitScreen("┃ para después");
    try expectNoRowWith(rows, "En cola");

    // Nada sale solo: el mensaje espera en el composer a que el usuario decida.
    const before = (try s.requests()).len;
    var waited: usize = 0;
    while (waited < 15) : (waited += 1) try s.pump(60);
    const sent = try s.requests();
    try std.testing.expectEqual(before, sent.len);
    try expectNeverSent(sent, "para después");
}
