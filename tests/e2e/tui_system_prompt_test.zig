//! CONTRATO e2e:tui-system-prompt — el system prompt que manda el BINARIO.
//!
//! `zig-out/bin/mini-tui` bajo PTY contra un servidor HTTP local que guarda
//! cada request. Lo que solo el binario decide: que con un mini.yaml propio
//! (que reemplaza al builtin completo y no trae tui_system_template, como el
//! del usuario) viaja el prompt de la TUI rendido con el entorno real, no el
//! system_template batch; y que `agent.tui_system_template` lo reemplaza.
//!
//! Cambio autorizado (2026-11-09, plan «reintentos persistentes y comandos
//! sin límite de 30 s», aprobado por TonnyDev): la TUI ya no mata los
//! comandos del modelo a los 30 s (`environment.tui_timeout`, 0 por
//! defecto), así que la nota dice «Commands have no time limit» en vez de
//! «killed after 30 s.» y `{{timeout}}` rinde 0. Antes el modelo se negaba
//! a un `sleep` de 2 h que el usuario pidió (sesión b1fb3hkh).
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

const SERVER_SCRIPT =
    \\import http.server, json, sys
    \\port, log = int(sys.argv[1]), sys.argv[2]
    \\class H(http.server.BaseHTTPRequestHandler):
    \\    def log_message(self, *a): pass
    \\    def do_GET(self):
    \\        self.send_response(200); self.send_header("Content-Length", "2"); self.end_headers(); self.wfile.write(b"ok")
    \\    def do_POST(self):
    \\        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))))
    \\        with open(log, "a") as f: f.write(json.dumps(body) + "\n")
    \\        resp = {"id": "x", "object": "chat.completion", "created": 0, "model": "fake",
    \\                "choices": [{"index": 0, "message": {"role": "assistant", "content": "QUE-ONDA-E2E"}, "finish_reason": "stop"}],
    \\                "usage": {"prompt_tokens": 10, "completion_tokens": 5}}
    \\        data = json.dumps(resp).encode()
    \\        self.send_response(200); self.send_header("Content-Type", "application/json")
    \\        self.send_header("Content-Length", str(len(data))); self.end_headers(); self.wfile.write(data)
    \\http.server.ThreadingHTTPServer(("127.0.0.1", port), H).serve_forever()
;

/// Forma del mini.yaml del usuario: system_template batch, sin prompt de TUI.
const USER_STYLE_CONFIG =
    \\agent:
    \\  system_template: |
    \\    You are a helpful assistant that can interact with a computer.
    \\  step_limit: 8
    \\model:
    \\  cost_tracking: ignore_errors
;

const OVERRIDE_CONFIG =
    \\agent:
    \\  system_template: "You are a helpful assistant."
    \\  tui_system_template: "PROMPT-PROPIO en {{cwd}} con timeout {{timeout}}"
    \\  step_limit: 8
    \\model:
    \\  cost_tracking: ignore_errors
;

fn closeFd(threaded: *std.Io.Threaded, fd: std.posix.fd_t) void {
    (std.Io.File{ .handle = fd, .flags = .{ .nonblocking = false } }).close(threaded.io());
}

fn nowMs(io: std.Io) i64 {
    return @intCast(@divTrunc(std.Io.Timestamp.now(io, .real).nanoseconds, std.time.ns_per_ms));
}

const Sent = struct {
    dir: []const u8,
    /// Contenido del mensaje system del primer request.
    system: []const u8,
    /// Contenido del primer mensaje user (con la nota de entorno del arnés).
    user: []const u8,
};

/// Corre el binario con `config` como mini.yaml propio, teclea un saludo y
/// devuelve el system prompt que viajó en el request.
fn runGreeting(alloc: std.mem.Allocator, threaded: *std.Io.Threaded, tmp: *std.testing.TmpDir, port: u16, config: []const u8) !Sent {
    const io = threaded.io();
    const repo = try std.process.currentPathAlloc(io, alloc);
    const dir = try std.fmt.allocPrint(alloc, "{s}/.zig-cache/tmp/{s}", .{ repo, tmp.sub_path[0..] });
    const script = try std.fmt.allocPrint(alloc, "{s}/srv_prompt.py", .{dir});
    const log = try std.fmt.allocPrint(alloc, "{s}/bodies.jsonl", .{dir});
    try helpers.writeFile(alloc, script, SERVER_SCRIPT);
    try helpers.writeFile(alloc, try std.fmt.allocPrint(alloc, "{s}/mini.yaml", .{dir}), config);

    const port_str = try std.fmt.allocPrint(alloc, "{d}", .{port});
    var server = try std.process.spawn(io, .{
        .argv = &.{ "python3", script, port_str, log },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    defer server.kill(io);
    const base = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}", .{port});
    var ready = false;
    var tries: usize = 0;
    while (tries < 200 and !ready) : (tries += 1) {
        if (miniswe.httpclient.get(alloc, try std.fmt.allocPrint(alloc, "{s}/ok", .{base}), .{})) |r| {
            ready = r.status == 200;
        } else |_| std.Io.sleep(io, std.Io.Duration.fromMilliseconds(50), .awake) catch {};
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
    var ws: std.posix.winsize = .{ .row = 40, .col = 110, .xpixel = 0, .ypixel = 0 };
    _ = std.c.ioctl(master_fd, tiocswinsz, &ws);

    var env = try helpers.processEnv(alloc);
    try env.put("HOME", dir);
    try env.put("MSWEA_CONFIG_DIR", dir);
    try env.put("MSWEA_GLOBAL_CONFIG_DIR", dir);
    try env.put("MSWEA_SILENT_STARTUP", "1");
    try env.put("MSWEA_CONFIGURED", "true");
    try env.put("MSWEA_SEARCH_TOOL", "bash");
    try env.put("OPENAI_API_KEY", "fake-key");
    try env.put("OPENAI_API_BASE", base);
    try env.put("LANG", "es_MX.UTF-8");
    _ = env.swapRemove("LC_ALL");
    _ = env.swapRemove("LC_MESSAGES");

    const slave_file = std.Io.File{ .handle = slave_fd, .flags = .{ .nonblocking = false } };
    const bin = try std.fmt.allocPrint(alloc, "{s}/zig-out/bin/mini-tui", .{repo});
    var child = try std.process.spawn(io, .{
        .argv = &.{ bin, "--model", "openai/fake-prompt" },
        .environ_map = &env,
        .cwd = .{ .path = dir },
        .stdin = .{ .file = slave_file },
        .stdout = .{ .file = slave_file },
        .stderr = .{ .file = slave_file },
    });
    defer helpers.killChildDraining(alloc, io, &child, master_fd, null);

    const greeting = "kiovole\r";
    _ = c.write(master_fd, greeting.ptr, greeting.len);
    var captured: std.ArrayList(u8) = .empty;
    const started = nowMs(io);
    var found = false;
    while (nowMs(io) - started < 30_000) {
        var fds = [_]std.posix.pollfd{.{ .fd = master_fd, .events = std.posix.POLL.IN, .revents = 0 }};
        const n = std.posix.poll(&fds, 50) catch break;
        if (n > 0) {
            var buf: [8192]u8 = undefined;
            const got = std.posix.read(master_fd, &buf) catch 0;
            if (got > 0) try captured.appendSlice(alloc, buf[0..got]);
        }
        if (std.mem.indexOf(u8, captured.items, "QUE-ONDA-E2E") != null) {
            found = true;
            break;
        }
    }
    if (!found) return error.ReplyNotShown;

    const raw = try helpers.readFileAlloc(alloc, log);
    const first_line = std.mem.sliceTo(raw, '\n');
    const body = try helpers.parseJson(alloc, first_line);
    const msgs = body.object.get("messages").?.array.items;
    try std.testing.expectEqualStrings("system", helpers.str(msgs[0].object.get("role").?));
    try std.testing.expectEqualStrings("user", helpers.str(msgs[1].object.get("role").?));
    // Un saludo: una sola llamada.
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, std.mem.trimEnd(u8, raw, "\n"), "\n") + 1);
    return .{
        .dir = dir,
        .system = helpers.str(msgs[0].object.get("content").?),
        .user = helpers.str(msgs[1].object.get("content").?),
    };
}

fn expectContains(haystack: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, haystack, needle) == null) {
        std.debug.print("\n--- no se encontró: «{s}»\n--- en:\n{s}\n", .{ needle, haystack });
        return error.TestExpectedContains;
    }
}

test "e2e: con un mini.yaml propio viaja el prompt de la TUI rendido con el entorno real" {
    if (!supports_pty) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const sent = try runGreeting(alloc, &threaded, &tmp, 18795, USER_STYLE_CONFIG);
    // El system prompt es agnóstico del proyecto: el cwd NO viaja ahí.
    try std.testing.expect(std.mem.startsWith(u8, sent.system, "You are Thrifty, a coding agent in the user's terminal.\n"));
    try std.testing.expect(std.mem.indexOf(u8, sent.system, sent.dir) == null);
    // El entorno real viaja como nota de harness del primer turno.
    try expectContains(sent.user, try std.fmt.allocPrint(alloc, "Working directory: {s} (system: ", .{sent.dir}));
    try expectContains(sent.user, "user locale es_MX");
    try expectContains(sent.user, "Commands have no time limit");
    try std.testing.expect(std.mem.indexOf(u8, sent.user, "killed after") == null);
    try expectContains(sent.system, "A reply without tool calls ends your turn");
    try std.testing.expect(std.mem.indexOf(u8, sent.system, "helpful assistant") == null);
}

test "e2e: agent.tui_system_template del mini.yaml reemplaza el de fábrica" {
    if (!supports_pty) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const sent = try runGreeting(alloc, &threaded, &tmp, 18796, OVERRIDE_CONFIG);
    const expected = try std.fmt.allocPrint(alloc, "PROMPT-PROPIO en {s} con timeout 0", .{sent.dir});
    try std.testing.expectEqualStrings(expected, sent.system);
}
