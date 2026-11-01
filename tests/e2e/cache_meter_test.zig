//! CONTRATO e2e:cache-meter — el medidor de cache y el guardián del prefijo
//! en el BINARIO (PLAN_PARIDAD_CACHE_DSH §7 fases A y B).
//!
//! `zig-out/bin/mini-tui` en un PTY contra un servidor falso de OpenAI que
//! reporta uso con cache y guarda los bytes crudos de cada mensaje:
//! - la línea del turno suma sus llamadas con el hit a un decimal y el badge
//!   redondea como `/usage` (T1–T3);
//! - tools paralelas, charla, `/thinking` apagado, `/effort`, Esc con el
//!   request en vuelo y `-c`: cada request es extensión byte a byte del
//!   anterior y `tools` no cambia (A4);
//! - después de `-c`, `/usage` publica el mismo número de llamadas, el mismo
//!   costo y la llamada abortada (T6, T12).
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
    \\import http.server, json, sys, time
    \\port, log = int(sys.argv[1]), sys.argv[2]
    \\dec = json.JSONDecoder()
    \\def raw_array(body, key):
    \\    at = body.find('"%s":' % key)
    \\    if at < 0: return None
    \\    i = body.index("[", at)
    \\    out = []; i += 1
    \\    while True:
    \\        while body[i] in " \n\r\t,": i += 1
    \\        if body[i] == "]": return out
    \\        _, end = dec.raw_decode(body, i)
    \\        out.append(body[i:end]); i = end
    \\def text_of(m):
    \\    c = m.get("content")
    \\    if isinstance(c, list):
    \\        return " ".join(p.get("text", "") for p in c if isinstance(p, dict))
    \\    return c or ""
    \\def usage(p, c, out):
    \\    return {"prompt_tokens": p, "completion_tokens": out, "prompt_tokens_details": {"cached_tokens": c}}
    \\def reply(msg, finish, u):
    \\    r = {"id": "resp-%d" % int(time.time() * 1000), "object": "chat.completion", "created": 7, "model": "fake",
    \\         "choices": [{"index": 0, "message": msg, "finish_reason": finish}]}
    \\    if u is not None: r["usage"] = u
    \\    return r
    \\class H(http.server.BaseHTTPRequestHandler):
    \\    def log_message(self, *a): pass
    \\    def do_GET(self):
    \\        self.send_response(200); self.send_header("Content-Length", "2"); self.end_headers(); self.wfile.write(b"ok")
    \\    def do_POST(self):
    \\        raw = self.rfile.read(int(self.headers.get("Content-Length", 0))).decode("utf-8")
    \\        body = json.loads(raw)
    \\        tools = raw_array(raw, "tools")
    \\        with open(log, "a") as f:
    \\            f.write(json.dumps({"msgs": raw_array(raw, "messages"), "tools": json.dumps(tools)}) + "\n")
    \\        msgs = body["messages"]; last = msgs[-1]; lt = text_of(last)
    \\        if last.get("role") == "tool":
    \\            resp = reply({"role": "assistant", "content": "FIN-HERRAMIENTAS", "reasoning_content": "RAZONA-FINAL"},
    \\                         "stop", usage(12000, 11750, 30))
    \\        elif "Resume la conversación anterior" in lt:
    \\            resp = reply({"role": "assistant", "content": "## Objetivo\nRESUMEN-DEL-MODELO"}, "stop", usage(25000, 24000, 200))
    \\        elif "HERRAMIENTAS" in lt:
    \\            calls = [{"id": "c%d_%d" % (int(time.time() * 1000), i), "type": "function",
    \\                      "function": {"name": "bash", "arguments": json.dumps({"command": "echo salida-%s" % k})}}
    \\                     for i, k in enumerate(["a", "b"])]
    \\            resp = reply({"role": "assistant", "content": None, "reasoning_content": "RAZONA-PASO", "tool_calls": calls},
    \\                         "tool_calls", usage(10000, 9000, 50))
    \\        elif "SIN-USAGE" in lt:
    \\            resp = reply({"role": "assistant", "content": "RESPUESTA-SIN-USAGE"}, "stop", None)
    \\        elif "ESPERA" in lt:
    \\            time.sleep(30); resp = reply({"role": "assistant", "content": "TARDE"}, "stop", usage(1, 0, 1))
    \\        else:
    \\            resp = reply({"role": "assistant", "content": "RESPUESTA-CHARLA", "reasoning_content": "RAZONA-CHARLA"},
    \\                         "stop", usage(13000, 12990, 20))
    \\        data = json.dumps(resp).encode()
    \\        try:
    \\            self.send_response(200); self.send_header("Content-Type", "application/json")
    \\            self.send_header("Content-Length", str(len(data))); self.end_headers(); self.wfile.write(data)
    \\        except OSError:
    \\            pass
    \\http.server.ThreadingHTTPServer(("127.0.0.1", port), H).serve_forever()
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

/// Espera `marker` en lo capturado DESPUÉS de `from`.
fn waitForAfter(alloc: std.mem.Allocator, io: std.Io, master: std.posix.fd_t, captured: *std.ArrayList(u8), from: usize, marker: []const u8) !void {
    const started = nowMs(io);
    while (nowMs(io) - started < 30_000) {
        if (std.mem.indexOfPos(u8, captured.items, @min(from, captured.items.len), marker) != null) return;
        if (std.mem.indexOf(u8, captured.items, "panic:") != null) break;
        try pump(alloc, master, captured, 50);
    }
    const tail = captured.items[captured.items.len -| 4000..];
    std.debug.print("\n--- nunca apareció «{s}»; final del pintado:\n{s}\n", .{ marker, tail });
    return error.MarkerNotShown;
}

fn send(master: std.posix.fd_t, bytes: []const u8) void {
    _ = c.write(master, bytes.ptr, bytes.len);
}

const Pty = struct {
    master: std.posix.fd_t,
    slave: std.posix.fd_t,

    fn open() !Pty {
        const master = c.posix_openpt(o_rdwr);
        if (master < 0) return error.OpenPtFailed;
        if (c.grantpt(master) != 0 or c.unlockpt(master) != 0) return error.PtyFailed;
        const slave_name = c.ptsname(master) orelse return error.PtsnameFailed;
        const slave = try std.posix.openatZ(std.posix.AT.FDCWD, slave_name, .{
            .ACCMODE = .RDWR,
            .NOCTTY = true,
            .CLOEXEC = true,
        }, 0);
        var size: std.posix.winsize = .{ .row = 40, .col = 110, .xpixel = 0, .ypixel = 0 };
        _ = std.c.ioctl(master, tiocswinsz, &size);
        return .{ .master = master, .slave = slave };
    }
};

/// "/q" + enter y espera la salida limpia del binario.
fn quit(alloc: std.mem.Allocator, io: std.Io, master: std.posix.fd_t, captured: *std.ArrayList(u8), child: *std.process.Child, exited: *bool) !void {
    send(master, "/q");
    try waitForAfter(alloc, io, master, captured, 0, "/quit");
    send(master, "\r");
    const pid = child.id.?;
    const started = nowMs(io);
    var status: c_int = 0;
    while (nowMs(io) - started < 15_000) {
        try pump(alloc, master, captured, 20);
        if (std.c.waitpid(pid, &status, 1) == pid) {
            exited.* = true;
            break;
        }
    }
    if (!exited.*) {
        const tail = captured.items[captured.items.len -| 4000..];
        std.debug.print("\n--- /q no cerró el binario; final del pintado:\n{s}\n", .{tail});
        return error.DidNotExit;
    }
    try std.testing.expectEqual(@as(c_int, 0), status);
}

const config_yaml =
    \\agent:
    \\  system_template: "You are a helpful assistant."
    \\  step_limit: 0
    \\model:
    \\  cost_tracking: ignore_errors
    \\
;

const registry_json =
    \\[{"model_name":"openai/gpt-meter","input_cost_per_token":0.000001,"output_cost_per_token":0.000002,"cache_input_cost_per_token":0.0000001}]
;

const Logged = struct { msgs: []const []const u8, tools: []const u8 };

fn launchBinary(alloc: std.mem.Allocator, io: std.Io, repo: []const u8, dir: []const u8, env: *helpers.EnvMap, pty: Pty, extra_arg: ?[]const u8) !std.process.Child {
    return launchModel(alloc, io, repo, dir, env, pty, "openai/gpt-meter", extra_arg);
}

fn launchModel(alloc: std.mem.Allocator, io: std.Io, repo: []const u8, dir: []const u8, env: *helpers.EnvMap, pty: Pty, model: []const u8, extra_arg: ?[]const u8) !std.process.Child {
    const slave_file = std.Io.File{ .handle = pty.slave, .flags = .{ .nonblocking = false } };
    const bin = try std.fmt.allocPrint(alloc, "{s}/zig-out/bin/mini-tui", .{repo});
    const argv: []const []const u8 = if (extra_arg) |arg|
        &.{ bin, "--model", model, arg }
    else
        &.{ bin, "--model", model };
    return std.process.spawn(io, .{
        .argv = argv,
        .environ_map = env,
        .cwd = .{ .path = dir },
        .stdin = .{ .file = slave_file },
        .stdout = .{ .file = slave_file },
        .stderr = .{ .file = slave_file },
    });
}

/// Línea `N calls · $X` de la tarjeta /usage pintada después de `from`.
fn usageCallsLine(alloc: std.mem.Allocator, captured: []const u8, from: usize) ![]const u8 {
    const at = std.mem.indexOfPos(u8, captured, from, " calls · ") orelse return error.NoUsageCard;
    var start = at;
    while (start > 0 and std.ascii.isDigit(captured[start - 1])) start -= 1;
    var end = at + " calls · ".len;
    while (end < captured.len and captured[end] != ' ' and captured[end] != 0x1b) end += 1;
    return alloc.dupe(u8, captured[start..end]);
}

test "e2e: medidor honesto y prefijo byte a byte a través de tools, /thinking, /effort, Esc y -c" {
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
    try helpers.writeFile(alloc, try std.fmt.allocPrint(alloc, "{s}/mini.yaml", .{dir}), config_yaml);
    const registry = try std.fmt.allocPrint(alloc, "{s}/registry.json", .{dir});
    try helpers.writeFile(alloc, registry, registry_json);
    const script = try std.fmt.allocPrint(alloc, "{s}/srv_meter.py", .{dir});
    try helpers.writeFile(alloc, script, SERVER_SCRIPT);
    const log = try std.fmt.allocPrint(alloc, "{s}/requests.jsonl", .{dir});
    const base = "http://127.0.0.1:21741";
    var server = try std.process.spawn(io, .{
        .argv = &.{ "python3", script, "21741", log },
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
    try env.put("OPENAI_API_KEY", "fake-key");
    try env.put("OPENAI_API_BASE", base ++ "/v1");
    try env.put("LITELLM_MODEL_REGISTRY_PATH", registry);
    try env.put("THRIFTY_SESSIONS_DIR", try std.fmt.allocPrint(alloc, "{s}/sessions", .{dir}));

    var usage_before: []const u8 = undefined;
    {
        const pty = try Pty.open();
        defer closeFd(&threaded, pty.master);
        defer closeFd(&threaded, pty.slave);
        var child = try launchBinary(alloc, io, repo, dir, &env, pty, null);
        var exited = false;
        var captured: std.ArrayList(u8) = .empty;
        defer if (!exited) helpers.killChildDraining(alloc, io, &child, pty.master, null);
        try waitForAfter(alloc, io, pty.master, &captured, 0, "Run /help for commands");

        // Tool loop con dos tools paralelas: dos llamadas, una línea de turno.
        var at = captured.items.len;
        send(pty.master, "HERRAMIENTAS corre dos\r");
        try waitForAfter(alloc, io, pty.master, &captured, at, "FIN-HERRAMIENTAS");
        try waitForAfter(alloc, io, pty.master, &captured, at, "(↑1.2k new · 20k cached 94.3% ↓80)");
        // Badge: 20 750 / 22 000 = 94.3% → «94%», igual que /usage.
        try waitForAfter(alloc, io, pty.master, &captured, at, "cached 20.8k 94%");

        at = captured.items.len;
        send(pty.master, "hola charla\r");
        try waitForAfter(alloc, io, pty.master, &captured, at, "RESPUESTA-CHARLA");

        // /thinking apagado: el request siguiente va sin streaming.
        at = captured.items.len;
        send(pty.master, "/thinking");
        try waitForAfter(alloc, io, pty.master, &captured, at, "/thinking");
        send(pty.master, "\r");
        try waitForAfter(alloc, io, pty.master, &captured, at, "thinking off");
        at = captured.items.len;
        send(pty.master, "otra charla\r");
        try waitForAfter(alloc, io, pty.master, &captured, at, "RESPUESTA-CHARLA");

        // /effort: cambia la config de la llamada, no el historial.
        at = captured.items.len;
        send(pty.master, "/effort high\r");
        try waitForAfter(alloc, io, pty.master, &captured, at, "effort");

        // Esc con el request en vuelo.
        at = captured.items.len;
        send(pty.master, "ESPERA larga\r");
        std.Io.sleep(io, std.Io.Duration.fromMilliseconds(1500), .awake) catch {};
        send(pty.master, "\x1b");
        try waitForAfter(alloc, io, pty.master, &captured, at, "Cancelled");

        at = captured.items.len;
        send(pty.master, "/usage\r");
        try waitForAfter(alloc, io, pty.master, &captured, at, "1 abortada");
        usage_before = try usageCallsLine(alloc, captured.items, at);
        try std.testing.expect(std.mem.startsWith(u8, usage_before, "4 calls · $"));
        try std.testing.expect(std.mem.indexOf(u8, captured.items, "panic:") == null);
        try quit(alloc, io, pty.master, &captured, &child, &exited);
    }
    {
        const pty = try Pty.open();
        defer closeFd(&threaded, pty.master);
        defer closeFd(&threaded, pty.slave);
        var child = try launchBinary(alloc, io, repo, dir, &env, pty, "-c");
        var exited = false;
        var captured: std.ArrayList(u8) = .empty;
        defer if (!exited) helpers.killChildDraining(alloc, io, &child, pty.master, null);
        try waitForAfter(alloc, io, pty.master, &captured, 0, "RESPUESTA-CHARLA");

        var at = captured.items.len;
        send(pty.master, "/usage\r");
        try waitForAfter(alloc, io, pty.master, &captured, at, "1 abortada");
        try std.testing.expectEqualStrings(usage_before, try usageCallsLine(alloc, captured.items, at));

        at = captured.items.len;
        send(pty.master, "sigue tras -c\r");
        try waitForAfter(alloc, io, pty.master, &captured, at, "RESPUESTA-CHARLA");
        try quit(alloc, io, pty.master, &captured, &child, &exited);
    }

    // Guardián del prefijo: 6 requests (2 del tool loop, 2 charlas, el
    // cortado con Esc y el de después de -c), cada uno extensión literal del
    // anterior.
    const raw = try helpers.readFileAlloc(alloc, log);
    var reqs: std.ArrayList(Logged) = .empty;
    var it = std.mem.tokenizeScalar(u8, raw, '\n');
    while (it.next()) |line| try reqs.append(alloc, try std.json.parseFromSliceLeaky(Logged, alloc, line, .{ .allocate = .alloc_always }));
    try std.testing.expectEqual(@as(usize, 6), reqs.items.len);
    for (reqs.items[0 .. reqs.items.len - 1], reqs.items[1..], 0..) |prev, next, n| {
        try std.testing.expectEqualStrings(prev.tools, next.tools);
        try std.testing.expect(next.msgs.len > prev.msgs.len);
        for (prev.msgs, 0..) |m, i| {
            if (!std.mem.eql(u8, m, next.msgs[i])) {
                std.debug.print("\n--- request {d} → {d}: el mensaje {d} cambió\n--- antes: {s}\n--- después: {s}\n", .{ n, n + 1, i, m[0..@min(m.len, 400)], next.msgs[i][0..@min(next.msgs[i].len, 400)] });
                return error.PrefixBroken;
            }
        }
    }
}

test "e2e: Claude con THRIFTY_CACHE_TTL=1h y THRIFTY_REPLAY_REASONING=0" {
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
    try helpers.writeFile(alloc, try std.fmt.allocPrint(alloc, "{s}/mini.yaml", .{dir}), config_yaml);
    const script = try std.fmt.allocPrint(alloc, "{s}/srv_meter.py", .{dir});
    try helpers.writeFile(alloc, script, SERVER_SCRIPT);
    const log = try std.fmt.allocPrint(alloc, "{s}/requests.jsonl", .{dir});
    const base = "http://127.0.0.1:21742";
    var server = try std.process.spawn(io, .{
        .argv = &.{ "python3", script, "21742", log },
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
    try env.put("OPENAI_API_KEY", "fake-key");
    try env.put("OPENAI_API_BASE", base ++ "/v1");
    try env.put("THRIFTY_CACHE_TTL", "1h");
    try env.put("THRIFTY_REPLAY_REASONING", "0");
    try env.put("THRIFTY_SESSIONS_DIR", try std.fmt.allocPrint(alloc, "{s}/sessions", .{dir}));

    const pty = try Pty.open();
    defer closeFd(&threaded, pty.master);
    defer closeFd(&threaded, pty.slave);
    var child = try launchModel(alloc, io, repo, dir, &env, pty, "openai/claude-meter", null);
    var exited = false;
    var captured: std.ArrayList(u8) = .empty;
    defer if (!exited) helpers.killChildDraining(alloc, io, &child, pty.master, null);
    try waitForAfter(alloc, io, pty.master, &captured, 0, "Run /help for commands");
    const at = captured.items.len;
    send(pty.master, "HERRAMIENTAS corre dos\r");
    try waitForAfter(alloc, io, pty.master, &captured, at, "FIN-HERRAMIENTAS");
    try quit(alloc, io, pty.master, &captured, &child, &exited);

    const raw = try helpers.readFileAlloc(alloc, log);
    var reqs: std.ArrayList(Logged) = .empty;
    var it = std.mem.tokenizeScalar(u8, raw, '\n');
    while (it.next()) |line| try reqs.append(alloc, try std.json.parseFromSliceLeaky(Logged, alloc, line, .{ .allocate = .alloc_always }));
    try std.testing.expectEqual(@as(usize, 2), reqs.items.len);
    // El segundo request lleva el paso con razonamiento: no viaja, y los
    // puntos de cache piden 1h.
    var ttl_markers: usize = 0;
    for (reqs.items[1].msgs) |m| {
        try std.testing.expect(std.mem.indexOf(u8, m, "reasoning_content") == null);
        try std.testing.expect(std.mem.indexOf(u8, m, "RAZONA-PASO") == null);
        ttl_markers += std.mem.count(u8, m, "\"ttl\"");
    }
    try std.testing.expect(ttl_markers >= 2);
}
