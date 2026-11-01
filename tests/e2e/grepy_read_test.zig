//! CONTRATO e2e:grepy-read — Grepy en la lectura en el BINARIO con el
//! codegraph REAL.
//!
//! `zig-out/bin/mini-tui` bajo PTY, con Grepy encendido, en un proyecto TS
//! temporal (el preflight construye los índices de verdad), contra un
//! servidor HTTP local que hace de modelo. El modelo lee un archivo largo
//! dos veces con `sed -n` y después pide su mapa con `graph node <ruta>`:
//! - la 1ª lectura llega con el mapa de lo que falta leer, de codegraph (con
//!   las firmas);
//! - la 2ª no repite lo ya visto;
//! - el mapa pedido es el del archivo entero y se pinta como Grepy(graph map);
//! - el registro local de uso tiene una fila `read` por lectura.
//! Sin codegraph, zg o rg instalados el contrato se salta (no se instala nada).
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
    \\PLAN = [
    \\    [("bash", {"command": "sed -n '1,60p' src/big.ts", "description": "Read the start of big.ts"})],
    \\    [("bash", {"command": "sed -n '1,80p' src/big.ts", "description": "Read a bit more of big.ts"})],
    \\    [("Grepy", {"mode": "graph", "graph_op": "node", "query": "src/big.ts"})],
    \\]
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
    \\        msgs = body["messages"]
    \\        ui = max([i for i, m in enumerate(msgs) if m.get("role") == "user" and isinstance(m.get("content"), str) and "LEER" in m["content"]] or [-1])
    \\        step = sum(1 for m in msgs[ui + 1:] if m.get("role") == "assistant") if ui >= 0 else 99
    \\        if step < len(PLAN):
    \\            calls = [{"id": "r-%d-%d" % (step, j), "type": "function", "function": {"name": n, "arguments": json.dumps(a)}}
    \\                     for j, (n, a) in enumerate(PLAN[step])]
    \\            resp = reply({"role": "assistant", "content": None, "tool_calls": calls})
    \\        else:
    \\            resp = reply({"role": "assistant", "content": "FIN-LECTURA"})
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

/// 400 líneas, una función exportada cada 20.
fn bigTs(alloc: std.mem.Allocator) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 1;
    while (i <= 400) : (i += 1) {
        if (i % 20 == 1) {
            try out.print(alloc, "export function part{d}(x: number): number {{\n", .{i});
        } else if (i % 20 == 19) {
            try out.appendSlice(alloc, "  return x;\n");
        } else if (i % 20 == 0) {
            try out.appendSlice(alloc, "}\n");
        } else {
            try out.print(alloc, "  const v{d} = x + {d};\n", .{ i, i });
        }
    }
    return out.items;
}

fn closeFd(threaded: *std.Io.Threaded, fd: std.posix.fd_t) void {
    (std.Io.File{ .handle = fd, .flags = .{ .nonblocking = false } }).close(threaded.io());
}

fn nowMs(io: std.Io) i64 {
    return @intCast(@divTrunc(std.Io.Timestamp.now(io, .real).nanoseconds, std.time.ns_per_ms));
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

fn readUntil(alloc: std.mem.Allocator, io: std.Io, fd: c_int, captured: *std.ArrayList(u8), from: usize, needle: []const u8, within_ms: i64) !bool {
    const started = nowMs(io);
    while (nowMs(io) - started < within_ms) {
        var fds = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
        const n = std.posix.poll(&fds, 50) catch return false;
        if (n > 0) {
            var buf: [8192]u8 = undefined;
            const got = std.posix.read(fd, &buf) catch 0;
            if (got > 0) try captured.appendSlice(alloc, buf[0..got]);
        }
        if (std.mem.indexOf(u8, captured.items[from..], needle) != null) return true;
    }
    return false;
}

/// Observaciones (mensajes `tool`) del último request, en orden.
fn lastObservations(alloc: std.mem.Allocator, log: []const u8) ![]const []const u8 {
    const all = try helpers.readFileAlloc(alloc, log);
    var last: []const u8 = "";
    var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, all, "\n"), '\n');
    while (it.next()) |l| last = l;
    const v = try std.json.parseFromSliceLeaky(std.json.Value, alloc, last, .{});
    var out: std.ArrayList([]const u8) = .empty;
    for (v.object.get("messages").?.array.items) |m| {
        const role = m.object.get("role") orelse continue;
        if (!std.mem.eql(u8, role.string, "tool")) continue;
        const content = m.object.get("content") orelse continue;
        if (content == .string) try out.append(alloc, content.string);
    }
    return out.items;
}

test "e2e: leer un archivo largo con sed trae su mapa real, no repite lo visto y graph map lo da entero" {
    if (!supports_pty) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const real_path = if (std.c.getenv("PATH")) |p| std.mem.span(p) else "/usr/bin:/bin";
    var probe_env = try helpers.processEnv(alloc);
    try probe_env.put("PATH", real_path);
    const tools = try helpers.runChild(alloc, &.{ "/bin/sh", "-c", "command -v codegraph && command -v zg && command -v rg" }, &probe_env);
    if (tools.code != 0) return error.SkipZigTest;

    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try std.process.currentPathAlloc(io, alloc);
    const dir = try std.fmt.allocPrint(alloc, "{s}/.zig-cache/tmp/{s}", .{ repo, tmp.sub_path[0..] });
    const script = try std.fmt.allocPrint(alloc, "{s}/srv_read.py", .{dir});
    const log = try std.fmt.allocPrint(alloc, "{s}/bodies.jsonl", .{dir});
    try helpers.writeFile(alloc, script, SERVER_SCRIPT);
    try helpers.writeFile(alloc, try std.fmt.allocPrint(alloc, "{s}/mini.yaml", .{dir}), MINI_CONFIG);
    const proj = try std.fmt.allocPrint(alloc, "{s}/proj", .{dir});
    const home = try std.fmt.allocPrint(alloc, "{s}/home", .{dir});
    try helpers.makeDir(alloc, home);
    try helpers.makeDir(alloc, try std.fmt.allocPrint(alloc, "{s}/src", .{proj}));
    try helpers.writeFile(alloc, try std.fmt.allocPrint(alloc, "{s}/src/big.ts", .{proj}), try bigTs(alloc));
    try helpers.writeFile(alloc, try std.fmt.allocPrint(alloc, "{s}/package.json", .{proj}), "{\"name\":\"probe\",\"version\":\"0.0.0\"}\n");
    _ = try helpers.runChild(alloc, &.{ "git", "init", "-q", proj }, null);

    const port: u16 = 21192;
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
    defer closeFd(&threaded, master_fd);
    try std.testing.expectEqual(@as(c_int, 0), c.grantpt(master_fd));
    try std.testing.expectEqual(@as(c_int, 0), c.unlockpt(master_fd));
    const slave_name = c.ptsname(master_fd) orelse return error.PtsnameFailed;
    const slave_fd = try std.posix.openatZ(std.posix.AT.FDCWD, slave_name, .{
        .ACCMODE = .RDWR,
        .NOCTTY = true,
        .CLOEXEC = true,
    }, 0);
    defer closeFd(&threaded, slave_fd);
    var ws: std.posix.winsize = .{ .row = 40, .col = 120, .xpixel = 0, .ypixel = 0 };
    _ = std.c.ioctl(master_fd, tiocswinsz, &ws);

    var env = try helpers.processEnv(alloc);
    try env.put("PATH", real_path);
    try env.put("HOME", home);
    try env.put("MSWEA_CONFIG_DIR", dir);
    try env.put("MSWEA_GLOBAL_CONFIG_DIR", dir);
    try env.put("MSWEA_SILENT_STARTUP", "1");
    try env.put("MSWEA_CONFIGURED", "true");
    try env.put("MSWEA_SEARCH_TOOL", "grepy");
    // Contrato #46: motores clásicos (sin el [Y/n] de semble/cbm).
    try env.put("MSWEA_GREPY_ENGINES", "classic");
    try env.put("OPENAI_API_KEY", "fake-key");
    try env.put("OPENAI_API_BASE", base);

    const slave_file = std.Io.File{ .handle = slave_fd, .flags = .{ .nonblocking = false } };
    const bin = try std.fmt.allocPrint(alloc, "{s}/zig-out/bin/mini-tui", .{repo});
    var child = try std.process.spawn(io, .{
        .argv = &.{ bin, "--model", "openai/fake-read" },
        .environ_map = &env,
        .cwd = .{ .path = proj },
        .stdin = .{ .file = slave_file },
        .stdout = .{ .file = slave_file },
        .stderr = .{ .file = slave_file },
    });
    defer helpers.killChildDraining(alloc, io, &child, master_fd, null);

    var captured: std.ArrayList(u8) = .empty;
    if (!try readUntil(alloc, io, master_fd, &captured, 0, "/help", 120_000)) {
        std.debug.print("\n--- la TUI no abrió; capturado:\n{s}\n", .{try stripSgr(alloc, captured.items)});
        return error.TuiNotReady;
    }
    const mark = captured.items.len;
    const msg = "LEER el archivo grande\r";
    _ = c.write(master_fd, msg.ptr, msg.len);
    if (!try readUntil(alloc, io, master_fd, &captured, mark, "FIN-LECTURA", 90_000)) {
        std.debug.print("\n--- sin FIN-LECTURA; capturado:\n{s}\n", .{try stripSgr(alloc, captured.items)});
        return error.StepNotReached;
    }

    const obs = try lastObservations(alloc, log);
    try std.testing.expectEqual(@as(usize, 3), obs.len);
    // 1ª lectura: el mapa del resto, de codegraph real (con la firma).
    try expectContains(obs[0], "  const v58 = x + 58;");
    try expectContains(obs[0], "[Grepy map of src/big.ts (400 lines), the parts you have not read yet:]");
    try expectContains(obs[0], "81 fn part81(x: number)");
    // 2ª: lo ya visto no se repite y el mapa no vuelve.
    try expectContains(obs[1], "[lines 1-60 of src/big.ts unchanged since you read them above; not repeated]");
    try expectContains(obs[1], "  const v62 = x + 62;");
    try expectMissing(obs[1], "Grepy map of");
    // 3ª: el mapa pedido, del archivo entero.
    try expectContains(obs[2], "src/big.ts — 400 lines, 20 symbols");
    try expectContains(obs[2], "  1 fn part1(x: number)");
    try expectContains(obs[2], "381 fn part381(x: number)");
    try expectContains(obs[2], "Read a part: sed -n 'A,Bp' src/big.ts");
    // El usuario ve la llamada como lo que es.
    const plain = try stripSgr(alloc, captured.items);
    try expectContains(plain, "Grepy(graph map 'src/big.ts')");
    // Registro local de uso: una fila `read` por lectura, sin rutas.
    const usage = try helpers.readFileAlloc(alloc, try std.fmt.allocPrint(alloc, "{s}/.thrifty/cache/grepy/usage.jsonl", .{home}));
    try expectContains(usage, "\"mode\":\"read\"");
    try expectContains(usage, "\"kinds\":[\"dedupe\"]");
    try expectContains(usage, "\"kinds\":[\"map\"]");
    try expectContains(usage, "\"op\":\"map\"");
    try expectMissing(usage, "big.ts");
}
