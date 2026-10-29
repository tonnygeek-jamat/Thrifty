//! CONTRATO e2e:fix-utf8-plantillas — UTF-8 en el BINARIO (lote
//! utf8-plantillas, parte 1).
//!
//! `zig-out/bin/mini-tui` en una PTY de 40x110 contra un servidor falso que
//! decodifica cada body en modo ESTRICTO (utf-8 + json) y responde 400 si
//! falla, como un proveedor estricto:
//! - tojson-utf8-invalido: con el observation_template de la builtin
//!   (`| tojson`), un `printf` con bytes sueltos y 3400 '─' (antes, body
//!   inválido y SIGABRT) y un «€» a medias en el composer (Ctrl+_ deshace su
//!   último byte; antes, SIGABRT sin request).
//! - plantillas-bytes-vs-chars: con un template de la forma del usuario
//!   (<output> si length < 10000), 4000 '─' llegan enteras, sin <warning>.
//! - repair-mojibake-panic: una entrega COMPLETE_TASK con mojibake que
//!   termina a mitad de una flecha se pinta reparada y /q cierra con 0.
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

// Cada body se guarda en <dir>/bodyN.json; si no decodifica estricto, además
// <dir>/INVALID_N y la respuesta es 400. Los comandos llevan los bytes en
// octal / \x: ASCII puro, así la reparación de mojibake del comando no los
// toca y no dependen del locale del shell.
const SERVER_SCRIPT =
    \\import http.server, json, os, sys
    \\port = int(sys.argv[1]); outdir = sys.argv[2]; scenario = sys.argv[3]
    \\SCRIPTS = {
    \\    "bytes": [
    \\        r"printf 'A\200B\377C\n'",
    \\        r"""python3 -c "import sys; sys.stdout.buffer.write(b'\xe2\x94\x80' * 3400 + b'\n')" """,
    \\        "listo-final",
    \\        "listo-dos",
    \\    ],
    \\    "chars": [
    \\        r"""python3 -c "import sys; sys.stdout.buffer.write(b'\xe2\x94\x80' * 4000 + b'\n')" """,
    \\        "listo-final",
    \\    ],
    \\    "moji": [
    \\        r"printf 'COMPLETE_TASK_AND_SUBMIT_FINAL_OUTPUT\n\303\203\302\251 resumen \342\206'",
    \\    ],
    \\    "fe_empty": ["@empty", "listo-final", "listo-gracias"],
    \\    "fe_own": ["@badargs", "listo-final"],
    \\    "obs_trim": ["echo '  hola  '", "listo-final"],
    \\    "big": [r"""python3 -c "print('x' * 20000)" """, "listo-final"],
    \\}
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
    \\        steps = SCRIPTS[scenario]
    \\        step = steps[min(n, len(steps)) - 1]
    \\        if step.startswith("listo-"):
    \\            msg = {"role": "assistant", "content": step}
    \\            finish = "stop"
    \\        elif step == "@empty":
    \\            msg = {"role": "assistant", "content": ""}
    \\            finish = "stop"
    \\        elif step == "@badargs":
    \\            msg = {"role": "assistant", "content": "",
    \\                   "tool_calls": [{"id": "c%d" % n, "type": "function", "function": {
    \\                       "name": "bash", "arguments": "{bad"}}]}
    \\            finish = "tool_calls"
    \\        else:
    \\            msg = {"role": "assistant", "content": "",
    \\                   "tool_calls": [{"id": "c%d" % n, "type": "function", "function": {
    \\                       "name": "bash", "arguments": json.dumps({"command": step})}}]}
    \\            finish = "tool_calls"
    \\        self.reply(200, {"id": "x", "object": "chat.completion", "created": 0, "model": "fake",
    \\                "choices": [{"index": 0, "message": msg, "finish_reason": finish}],
    \\                "usage": {"prompt_tokens": 10, "completion_tokens": 5}})
    \\http.server.ThreadingHTTPServer(("127.0.0.1", port), H).serve_forever()
;

const CONFIG_HEAD =
    \\agent:
    \\  system_template: "You are a helpful assistant."
    \\  step_limit: 0
    \\model:
    \\  cost_tracking: ignore_errors
    \\
;

// La forma del observation_template del usuario: texto plano, sin tojson.
const USER_LIKE_TEMPLATE =
    \\  observation_template: |
    \\    <returncode>{{output.returncode}}</returncode>
    \\    {% if output.output | length < 10000 -%}
    \\    <output>
    \\    {{ output.output -}}
    \\    </output>
    \\    {%- else -%}
    \\    <warning>
    \\    The output of your last command was too long.
    \\    </warning>
    \\    {%- set elided_chars = output.output | length - 10000 -%}
    \\    <output_head>
    \\    {{ output.output[:5000] }}
    \\    </output_head>
    \\    <elided_chars>
    \\    {{ elided_chars }} characters elided
    \\    </elided_chars>
    \\    <output_tail>
    \\    {{ output.output[-5000:] }}
    \\    </output_tail>
    \\    {%- endif -%}
    \\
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

fn waitForMarker(alloc: std.mem.Allocator, io: std.Io, master: std.posix.fd_t, captured: *std.ArrayList(u8), marker: []const u8) !void {
    const started = nowMs(io);
    while (nowMs(io) - started < 30_000) {
        if (std.mem.indexOf(u8, captured.items, marker) != null) return;
        if (std.mem.indexOf(u8, captured.items, "panic:") != null) break;
        try pump(alloc, master, captured, 50);
    }
    const tail = captured.items[captured.items.len -| 4000..];
    std.debug.print("\n--- nunca apareció «{s}»; final del pintado:\n{s}\n", .{ marker, tail });
    return error.MarkerNotShown;
}

/// observation_template de la config builtin como bloque YAML bajo `model:`.
fn builtinTemplateBlock(alloc: std.mem.Allocator) ![]const u8 {
    const cfg = try miniswe.config.getConfigFromSpec(alloc, "builtin:mini.yaml", null);
    const tpl = cfg.object.get("model").?.object.get("observation_template").?.string;
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(alloc, "  observation_template: |\n");
    var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, tpl, "\n"), '\n');
    while (it.next()) |line| {
        if (line.len > 0) try out.appendSlice(alloc, "    ");
        try out.appendSlice(alloc, line);
        try out.append(alloc, '\n');
    }
    return out.items;
}

/// Contenido del último mensaje con `role` en un body capturado.
fn lastContent(alloc: std.mem.Allocator, body: []const u8, role: []const u8) ![]const u8 {
    const v = try std.json.parseFromSliceLeaky(std.json.Value, alloc, body, .{});
    const msgs = v.object.get("messages").?.array.items;
    var i = msgs.len;
    while (i > 0) {
        i -= 1;
        const r = msgs[i].object.get("role") orelse continue;
        if (r == .string and std.mem.eql(u8, r.string, role)) return helpers.msgText(msgs[i]);
    }
    return error.NoSuchMessage;
}

fn readBody(alloc: std.mem.Allocator, dir: []const u8, n: usize) ![]const u8 {
    return helpers.readFileAlloc(alloc, try std.fmt.allocPrint(alloc, "{s}/body{d}.json", .{ dir, n }));
}

fn expectNoInvalidBodies(alloc: std.mem.Allocator, dir: []const u8, upto: usize) !void {
    for (1..upto + 1) |n| {
        const bad = try std.fmt.allocPrint(alloc, "{s}/INVALID_{d}", .{ dir, n });
        if (helpers.fileExists(alloc, bad)) {
            std.debug.print("\n--- body {d} inválido: {s}\n", .{ n, try helpers.readFileAlloc(alloc, bad) });
            return error.InvalidBody;
        }
    }
}

/// Una sesión del binario en PTY contra el servidor falso del escenario.
const Session = struct {
    alloc: std.mem.Allocator,
    io: std.Io,
    threaded: *std.Io.Threaded,
    server: std.process.Child,
    child: std.process.Child,
    master: std.posix.fd_t,
    slave: std.posix.fd_t,
    exited: bool = false,
    captured: std.ArrayList(u8) = .empty,

    fn start(
        self: *Session,
        alloc: std.mem.Allocator,
        threaded: *std.Io.Threaded,
        dir: []const u8,
        port: []const u8,
        scenario: []const u8,
        config: []const u8,
    ) !void {
        const io = threaded.io();
        const script = try std.fmt.allocPrint(alloc, "{s}/srv_utf8.py", .{dir});
        try helpers.writeFile(alloc, script, SERVER_SCRIPT);
        try helpers.writeFile(alloc, try std.fmt.allocPrint(alloc, "{s}/mini.yaml", .{dir}), config);
        var server = try std.process.spawn(io, .{
            .argv = &.{ "python3", script, port, dir, scenario },
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
        });
        errdefer server.kill(io);
        const base = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{s}", .{port});
        const ok_url = try std.fmt.allocPrint(alloc, "{s}/ok", .{base});
        var ready = false;
        var tries: usize = 0;
        while (tries < 200 and !ready) : (tries += 1) {
            if (miniswe.httpclient.get(alloc, ok_url, .{})) |r| {
                ready = r.status == 200;
            } else |_| std.Io.sleep(io, std.Io.Duration.fromMilliseconds(50), .awake) catch {};
        }
        if (!ready) return error.ServerNotReady;

        const master = c.posix_openpt(o_rdwr);
        if (master < 0) return error.OpenPtFailed;
        errdefer closeFd(threaded, master);
        if (c.grantpt(master) != 0 or c.unlockpt(master) != 0) return error.PtyFailed;
        const slave_name = c.ptsname(master) orelse return error.PtsnameFailed;
        const slave = try std.posix.openatZ(std.posix.AT.FDCWD, slave_name, .{
            .ACCMODE = .RDWR,
            .NOCTTY = true,
            .CLOEXEC = true,
        }, 0);
        errdefer closeFd(threaded, slave);
        var ws: std.posix.winsize = .{ .row = 40, .col = 110, .xpixel = 0, .ypixel = 0 };
        _ = std.c.ioctl(master, tiocswinsz, &ws);

        var env = try helpers.processEnv(alloc);
        try env.put("HOME", dir);
        try env.put("MSWEA_CONFIG_DIR", dir);
        try env.put("MSWEA_GLOBAL_CONFIG_DIR", dir);
        try env.put("MSWEA_SILENT_STARTUP", "1");
        try env.put("MSWEA_CONFIGURED", "true");
        try env.put("MSWEA_SEARCH_TOOL", "bash");
        try env.put("OPENAI_API_KEY", "fake-key");
        try env.put("OPENAI_API_BASE", base);

        const repo = try std.process.currentPathAlloc(io, alloc);
        const slave_file = std.Io.File{ .handle = slave, .flags = .{ .nonblocking = false } };
        const bin = try std.fmt.allocPrint(alloc, "{s}/zig-out/bin/mini-tui", .{repo});
        const child = try std.process.spawn(io, .{
            .argv = &.{ bin, "--model", "openai/fake" },
            .environ_map = &env,
            .cwd = .{ .path = dir },
            .stdin = .{ .file = slave_file },
            .stdout = .{ .file = slave_file },
            .stderr = .{ .file = slave_file },
        });
        self.* = .{
            .alloc = alloc,
            .io = io,
            .threaded = threaded,
            .server = server,
            .child = child,
            .master = master,
            .slave = slave,
        };
    }

    fn deinit(self: *Session) void {
        if (!self.exited) {
            if (self.child.id) |pid| std.posix.kill(pid, .KILL) catch {};
            self.child.kill(self.io);
        }
        self.server.kill(self.io);
        closeFd(self.threaded, self.slave);
        closeFd(self.threaded, self.master);
    }

    fn send(self: *Session, bytes: []const u8) void {
        _ = c.write(self.master, bytes.ptr, bytes.len);
    }

    fn waitFor(self: *Session, marker: []const u8) !void {
        return waitForMarker(self.alloc, self.io, self.master, &self.captured, marker);
    }

    fn expectNoPanic(self: *Session) !void {
        if (std.mem.indexOf(u8, self.captured.items, "panic:") != null) {
            const tail = self.captured.items[self.captured.items.len -| 4000..];
            std.debug.print("\n--- panic en el binario:\n{s}\n", .{tail});
            return error.BinaryPanicked;
        }
    }

    /// "/q" + enter: el binario sale; devuelve el status de waitpid.
    fn quit(self: *Session) !c_int {
        self.send("/q");
        try self.waitFor("/quit");
        self.send("\r");
        const pid = self.child.id.?;
        const started = nowMs(self.io);
        var status: c_int = 0;
        while (nowMs(self.io) - started < 15_000) {
            try pump(self.alloc, self.master, &self.captured, 20);
            if (std.c.waitpid(pid, &status, 1) == pid) {
                self.exited = true;
                return status;
            }
        }
        const tail = self.captured.items[self.captured.items.len -| 4000..];
        std.debug.print("\n--- /q no cerró el binario; final del pintado:\n{s}\n", .{tail});
        return error.DidNotExit;
    }
};

fn scenarioDir(alloc: std.mem.Allocator, io: std.Io, tmp: *std.testing.TmpDir) ![]const u8 {
    const repo = try std.process.currentPathAlloc(io, alloc);
    return std.fmt.allocPrint(alloc, "{s}/.zig-cache/tmp/{s}", .{ repo, tmp.sub_path[0..] });
}

test "e2e tojson-utf8-invalido: bytes sueltos, 3400 '─' y un € a medias sin panic ni body inválido" {
    if (!supports_pty) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try scenarioDir(alloc, io, &tmp);

    const config = try std.mem.concat(alloc, u8, &.{ CONFIG_HEAD, try builtinTemplateBlock(alloc) });
    var s: Session = undefined;
    try s.start(alloc, &threaded, dir, "20050", "bytes", config);
    defer s.deinit();

    try s.waitFor("Run /help for commands");
    s.send("revisa\r");
    try s.waitFor("listo-final");
    // «precio 5€» y Ctrl+_: el undo quita el último byte del € y el texto
    // viaja con una secuencia truncada (antes, SIGABRT en tojson).
    s.send("precio 5\xe2\x82\xac");
    s.send("\x1f");
    s.send("\r");
    try s.waitFor("listo-dos");
    try s.expectNoPanic();
    try expectNoInvalidBodies(alloc, dir, 4);

    // printf: la salida llega saneada como errors="replace".
    const obs1 = try lastContent(alloc, try readBody(alloc, dir, 2), "tool");
    try std.testing.expect(std.mem.indexOf(u8, obs1, "A\u{FFFD}B\u{FFFD}C") != null);
    // 3400 '─' (10200 B): rama corta, la salida entera (como Python).
    const obs2 = try lastContent(alloc, try readBody(alloc, dir, 3), "tool");
    try std.testing.expect(std.mem.indexOf(u8, obs2, "output_head") == null);
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, alloc, obs2, .{});
    const out = parsed.object.get("output").?.string;
    try std.testing.expectEqual(@as(usize, 3400), std.mem.count(u8, out, "─"));
    // El texto del composer llega en un body válido.
    const user = try lastContent(alloc, try readBody(alloc, dir, 4), "user");
    try std.testing.expect(std.mem.startsWith(u8, user, "precio 5"));
    try std.testing.expect(!std.mem.endsWith(u8, user, "€"));

    try std.testing.expectEqual(@as(c_int, 0), try s.quit());
}

test "e2e plantillas-bytes-vs-chars: 4000 '─' llegan enteras con un template de la forma del usuario" {
    if (!supports_pty) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try scenarioDir(alloc, io, &tmp);

    var s: Session = undefined;
    try s.start(alloc, &threaded, dir, "20051", "chars", CONFIG_HEAD ++ USER_LIKE_TEMPLATE);
    defer s.deinit();

    try s.waitFor("Run /help for commands");
    s.send("dibuja\r");
    try s.waitFor("listo-final");
    try s.expectNoPanic();
    try expectNoInvalidBodies(alloc, dir, 2);

    // 4000 caracteres (12000 B) < 10000: Python manda <output> completo;
    // antes: <warning>, "2000 characters elided" y cortes a mitad de '─'.
    const obs = try lastContent(alloc, try readBody(alloc, dir, 2), "tool");
    try std.testing.expect(std.unicode.utf8ValidateSlice(obs));
    try std.testing.expect(std.mem.indexOf(u8, obs, "<output>") != null);
    try std.testing.expect(std.mem.indexOf(u8, obs, "<warning>") == null);
    try std.testing.expect(std.mem.indexOf(u8, obs, "elided") == null);
    try std.testing.expectEqual(@as(usize, 4000), std.mem.count(u8, obs, "─"));

    try std.testing.expectEqual(@as(c_int, 0), try s.quit());
}

test "e2e repair-mojibake-panic: entrega con mojibake y flecha truncada se pinta y /q cierra con 0" {
    if (!supports_pty) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try scenarioDir(alloc, io, &tmp);

    var s: Session = undefined;
    try s.start(alloc, &threaded, dir, "20052", "moji", CONFIG_HEAD);
    defer s.deinit();

    try s.waitFor("Run /help for commands");
    s.send("entrega\r");
    // La entrega reparada ("Ã©" → "é"); antes, panic en utf8Decode2.
    try s.waitFor("é resumen");
    try s.expectNoPanic();
    const final_at = std.mem.lastIndexOf(u8, s.captured.items, "é resumen") orelse return error.NoFinalMojibakeRepair;
    try std.testing.expect(std.mem.indexOfPos(u8, s.captured.items, final_at, "Ã©") == null);
    try std.testing.expectEqual(@as(c_int, 0), try s.quit());
    try s.expectNoPanic();
}

// ---------- parte 2 ----------

/// `text` como block scalar YAML (`  key: |`) bajo la sección en curso.
fn yamlBlock(alloc: std.mem.Allocator, key: []const u8, text: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(alloc, try std.fmt.allocPrint(alloc, "  {s}: |\n", .{key}));
    var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, text, "\n"), '\n');
    while (it.next()) |line| {
        if (line.len > 0) try out.appendSlice(alloc, "    ");
        try out.appendSlice(alloc, line);
        try out.append(alloc, '\n');
    }
    return out.items;
}

fn expectNoBatchGuidance(alloc: std.mem.Allocator, dir: []const u8, upto: usize) !void {
    for (1..upto + 1) |n| {
        const text = try readBody(alloc, dir, n);
        for ([_][]const u8{ "COMPLETE_TASK", "Every response needs" }) |bad| {
            if (std.mem.indexOf(u8, text, bad) != null) {
                std.debug.print("\n--- «{s}» en el body {d}\n", .{ bad, n });
                return error.BatchGuidanceLeaked;
            }
        }
    }
}

test "e2e formaterror-contradice-prompt: con el format_error_template batch del usuario, la respuesta vacía recibe el de la TUI" {
    if (!supports_pty) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try scenarioDir(alloc, io, &tmp);

    // mini.yaml con la forma del del usuario: el format_error_template batch
    // («Every response needs… bash… COMPLETE_TASK») y sin el de la TUI.
    const builtin_cfg = try miniswe.config.getConfigFromSpec(alloc, "builtin:mini.yaml", null);
    const batch = builtin_cfg.object.get("model").?.object.get("format_error_template").?.string;
    const config = try std.mem.concat(alloc, u8, &.{ CONFIG_HEAD, try yamlBlock(alloc, "format_error_template", batch) });
    var s: Session = undefined;
    try s.start(alloc, &threaded, dir, "20053", "fe_empty", config);
    defer s.deinit();

    try s.waitFor("Run /help for commands");
    s.send("hola\r");
    try s.waitFor("listo-final");
    s.send("gracias\r");
    try s.waitFor("listo-gracias");
    try s.expectNoPanic();

    // Ningún request lleva la guía batch (antes: el reintento y todo el
    // turno siguiente); el reintento dice lo mismo que el system prompt.
    try expectNoBatchGuidance(alloc, dir, 3);
    const fe = try lastContent(alloc, try readBody(alloc, dir, 2), "user");
    try std.testing.expect(std.mem.startsWith(u8, fe, "Your previous reply was empty"));
    try std.testing.expectEqual(@as(c_int, 0), try s.quit());
}

test "e2e formaterror-contradice-prompt: agent.tui_format_error_template del YAML reemplaza al de fábrica" {
    if (!supports_pty) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try scenarioDir(alloc, io, &tmp);

    const config =
        \\agent:
        \\  system_template: "You are a helpful assistant."
        \\  step_limit: 0
        \\  tui_format_error_template: "FE-PROPIO {{ error }}"
        \\model:
        \\  cost_tracking: ignore_errors
        \\
    ;
    var s: Session = undefined;
    try s.start(alloc, &threaded, dir, "20054", "fe_own", config);
    defer s.deinit();

    try s.waitFor("Run /help for commands");
    s.send("corre algo\r");
    try s.waitFor("listo-final");
    try s.expectNoPanic();
    const fe = try lastContent(alloc, try readBody(alloc, dir, 2), "user");
    try std.testing.expect(std.mem.startsWith(u8, fe, "FE-PROPIO Error parsing tool call arguments"));
    try std.testing.expectEqual(@as(c_int, 0), try s.quit());
}

// ---------- textos-espanol-al-modelo ----------

test "e2e textos-espanol-al-modelo: el marcador del recorte viaja en inglés" {
    if (!supports_pty) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try scenarioDir(alloc, io, &tmp);

    // 20001 B de salida contra el observation_template de la builtin: el
    // marcador del recorte de 16 KB llega en inglés; el transcript visible
    // sigue con sus textos de UI.
    const config = try std.mem.concat(alloc, u8, &.{ CONFIG_HEAD, try builtinTemplateBlock(alloc) });
    var s: Session = undefined;
    try s.start(alloc, &threaded, dir, "20056", "big", config);
    defer s.deinit();

    try s.waitFor("Run /help for commands");
    s.send("muestra\r");
    try s.waitFor("listo-final");
    try s.expectNoPanic();
    try expectNoInvalidBodies(alloc, dir, 2);

    const obs = try lastContent(alloc, try readBody(alloc, dir, 2), "tool");
    try std.testing.expect(std.mem.indexOf(u8, obs, "\"elided_chars\": 10001") != null);
    try std.testing.expect(std.mem.indexOf(u8, obs, "salida recortada") == null);
    try std.testing.expectEqual(@as(c_int, 0), try s.quit());
}
