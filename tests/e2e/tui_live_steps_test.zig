//! CONTRATO e2e:tui-live-steps — pasos detallados y Esc en el BINARIO real.
//!
//! `zig-out/bin/mini-tui` bajo PTY contra un servidor HTTP local, corriendo
//! en un directorio temporal. Prueba lo que solo el binario decide: que
//! enciende la presentación detallada y la descripción de comandos, y que el
//! Esc que llega por el terminal corta un comando en curso.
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

/// Servidor guionado por el último mensaje; guarda cada body en `log`.
const SERVER_SCRIPT =
    \\import http.server, json, sys, time
    \\port, log = int(sys.argv[1]), sys.argv[2]
    \\def calls(steps):
    \\    return {"role": "assistant", "content": None, "tool_calls": [
    \\        {"id": "c%d_%d" % (int(time.time() * 1000), i), "type": "function",
    \\         "function": {"name": "bash", "arguments": json.dumps({"command": cmd, "description": desc})}}
    \\        for i, (cmd, desc) in enumerate(steps)]}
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
    \\        lt = last.get("content") if isinstance(last.get("content"), str) else json.dumps(last.get("content"))
    \\        if last.get("role") == "user" and "PASOS" in lt:
    \\            resp = reply(calls([
    \\                ("cat notes.txt", "Read the notes file"),
    \\                ("python3 -c \"import pathlib; p = pathlib.Path('notes.txt'); p.write_text(p.read_text().replace('teh', 'the'))\"", "Fix the typo"),
    \\            ]))
    \\        elif last.get("role") == "user" and "COMANDO_LARGO" in lt:
    \\            resp = reply(calls([("sleep 30; echo nunca", "Wait for the slow job")]))
    \\        else:
    \\            resp = reply({"role": "assistant", "content": "FIN-DEL-TURNO"})
    \\        data = json.dumps(resp).encode()
    \\        self.send_response(200); self.send_header("Content-Type", "application/json")
    \\        self.send_header("Content-Length", str(len(data))); self.end_headers(); self.wfile.write(data)
    \\http.server.ThreadingHTTPServer(("127.0.0.1", port), H).serve_forever()
;

const MINI_CONFIG =
    \\agent:
    \\  system_template: "You are a helpful assistant."
    \\  step_limit: 8
    \\model:
    \\  cost_tracking: ignore_errors
;

fn closeFd(threaded: *std.Io.Threaded, fd: std.posix.fd_t) void {
    (std.Io.File{ .handle = fd, .flags = .{ .nonblocking = false } }).close(threaded.io());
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

const Step = struct {
    /// Bytes que se teclean en el PTY.
    text: []const u8,
    /// Texto (crudo) que debe aparecer para dar el paso por bueno.
    expect: []const u8,
    /// Tope para verlo aparecer.
    within_ms: i64 = 30_000,
};

const Run = struct {
    captured: []const u8,
    dir: []const u8,
    /// Milisegundos que tardó cada paso en ver su `expect`.
    step_ms: []const i64,
};

fn nowMs(io: std.Io) i64 {
    return @intCast(@divTrunc(std.Io.Timestamp.now(io, .real).nanoseconds, std.time.ns_per_ms));
}

fn runScenario(
    alloc: std.mem.Allocator,
    threaded: *std.Io.Threaded,
    tmp: *std.testing.TmpDir,
    port: u16,
    steps: []const Step,
) !Run {
    const io = threaded.io();
    const repo = try std.process.currentPathAlloc(io, alloc);
    const dir = try std.fmt.allocPrint(alloc, "{s}/.zig-cache/tmp/{s}", .{ repo, tmp.sub_path[0..] });
    const script = try std.fmt.allocPrint(alloc, "{s}/srv_steps.py", .{dir});
    const log = try std.fmt.allocPrint(alloc, "{s}/bodies.jsonl", .{dir});
    try helpers.writeFile(alloc, script, SERVER_SCRIPT);
    try helpers.writeFile(alloc, try std.fmt.allocPrint(alloc, "{s}/mini.yaml", .{dir}), MINI_CONFIG);
    try helpers.writeFile(alloc, try std.fmt.allocPrint(alloc, "{s}/notes.txt", .{dir}), "Notas\nteh cancel flow\nfin\n");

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

    const slave_file = std.Io.File{ .handle = slave_fd, .flags = .{ .nonblocking = false } };
    const bin = try std.fmt.allocPrint(alloc, "{s}/zig-out/bin/mini-tui", .{repo});
    var child = try std.process.spawn(io, .{
        .argv = &.{ bin, "--model", "openai/fake-steps" },
        .environ_map = &env,
        .cwd = .{ .path = dir },
        .stdin = .{ .file = slave_file },
        .stdout = .{ .file = slave_file },
        .stderr = .{ .file = slave_file },
    });
    defer helpers.killChildDraining(alloc, io, &child, master_fd, null);

    var captured: std.ArrayList(u8) = .empty;
    const step_ms = try alloc.alloc(i64, steps.len);
    var mark: usize = 0;
    for (steps, 0..) |step, index| {
        _ = c.write(master_fd, step.text.ptr, step.text.len);
        const started = nowMs(io);
        var found = false;
        while (nowMs(io) - started < step.within_ms) {
            var fds = [_]std.posix.pollfd{.{ .fd = master_fd, .events = std.posix.POLL.IN, .revents = 0 }};
            const n = std.posix.poll(&fds, 50) catch break;
            if (n > 0) {
                var buf: [8192]u8 = undefined;
                const got = std.posix.read(master_fd, &buf) catch 0;
                if (got > 0) try captured.appendSlice(alloc, buf[0..got]);
            }
            if (std.mem.indexOf(u8, captured.items[mark..], step.expect) != null) {
                found = true;
                break;
            }
        }
        step_ms[index] = nowMs(io) - started;
        if (!found) {
            std.debug.print("\n--- paso {d} sin «{s}»; capturado:\n{s}\n", .{ index, step.expect, try stripSgr(alloc, captured.items) });
            return error.StepNotReached;
        }
        mark = captured.items.len;
    }
    return .{ .captured = captured.items, .dir = dir, .step_ms = step_ms };
}

test "e2e: el binario pinta pasos detallados con título, comando y diff" {
    if (!supports_pty) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const run = try runScenario(alloc, &threaded, &tmp, 18791, &.{
        .{ .text = "PASOS corrige el typo\r", .expect = "FIN-DEL-TURNO" },
    });
    const plain = try stripSgr(alloc, run.captured);
    try std.testing.expect(std.mem.indexOf(u8, plain, "⏺ Read the notes file") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain, "⎿  $ cat notes.txt") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain, "⏺ Update(notes.txt)") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain, "Added 1 line, removed 1 line") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain, "● Ran") == null);
    // El binario pidió la descripción en el schema que viajó.
    const sent = try helpers.readFileAlloc(alloc, try std.fmt.allocPrint(alloc, "{s}/bodies.jsonl", .{run.dir}));
    try std.testing.expect(std.mem.indexOf(u8, sent, "Short title of what this command does") != null);
}

test "e2e: Esc por el terminal corta el comando en curso" {
    if (!supports_pty) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const run = try runScenario(alloc, &threaded, &tmp, 18792, &.{
        // La fila viva dice lo que corre: el comando ya arrancó.
        .{ .text = "COMANDO_LARGO\r", .expect = "Wait for the slow job" },
        // sleep 30 en curso: Esc tiene que cerrar el turno en segundos.
        .{ .text = "\x1b", .expect = "Cancelled", .within_ms = 5_000 },
    });
    try std.testing.expect(run.step_ms[1] < 5_000);
    const plain = try stripSgr(alloc, run.captured);
    try std.testing.expect(std.mem.indexOf(u8, plain, "Interrupted") != null);
}
