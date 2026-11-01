//! CONTRATO e2e:edit-radius — radio obligatorio en el BINARIO con el
//! codegraph REAL.
//!
//! `zig-out/bin/mini-tui` bajo PTY, con Grepy encendido, en un proyecto Rust
//! temporal (el preflight construye los índices de verdad), contra un
//! servidor HTTP local que hace de modelo. El modelo cambia la firma de una
//! función: el arnés tiene que correr `codegraph impact` sobre la firma vieja,
//! anexar los callers reales a la observación y pintarlo como Grepy.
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
    \\EDIT = "python3 -c \"import pathlib; p = pathlib.Path('src/lib.rs'); p.write_text(p.read_text().replace('fn load_config(path', 'fn load_config(strict: bool, path'))\""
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
    \\        lt = last.get("content") if isinstance(last.get("content"), str) else ""
    \\        if last.get("role") == "user" and "FIRMA" in lt:
    \\            args = json.dumps({"command": EDIT, "description": "Add the strict flag"})
    \\            resp = reply({"role": "assistant", "content": None, "tool_calls": [
    \\                {"id": "c1", "type": "function", "function": {"name": "bash", "arguments": args}}]})
    \\        else:
    \\            resp = reply({"role": "assistant", "content": "FIN-EDICION"})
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

const CARGO_TOML =
    \\[package]
    \\name = "probe"
    \\version = "0.1.0"
    \\edition = "2021"
    \\
;

const LIB_RS =
    \\pub fn load_config(path: &str) -> String {
    \\    path.to_string()
    \\}
    \\
    \\pub fn start() -> String {
    \\    load_config("a")
    \\}
    \\
    \\pub fn restart() -> String {
    \\    load_config("b")
    \\}
    \\
;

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

/// Lee del PTY hasta ver `needle` (desde `from`) o agotar el tope.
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

test "e2e: cambiar una firma corre codegraph impact real y los callers viajan al modelo" {
    if (!supports_pty) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    // Motor de Grepy instalado o no hay contrato que probar (no se instala nada).
    // helpers.processEnv es hermético (PATH mínimo, Grepy apagado): este
    // contrato necesita el motor de Grepy, así que usa el PATH real.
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
    const script = try std.fmt.allocPrint(alloc, "{s}/srv_radius.py", .{dir});
    const log = try std.fmt.allocPrint(alloc, "{s}/bodies.jsonl", .{dir});
    try helpers.writeFile(alloc, script, SERVER_SCRIPT);
    try helpers.writeFile(alloc, try std.fmt.allocPrint(alloc, "{s}/mini.yaml", .{dir}), MINI_CONFIG);
    // Proyecto, home y config separados: codegraph no indexa el home.
    const proj = try std.fmt.allocPrint(alloc, "{s}/proj", .{dir});
    const home = try std.fmt.allocPrint(alloc, "{s}/home", .{dir});
    try helpers.makeDir(alloc, home);
    try helpers.makeDir(alloc, try std.fmt.allocPrint(alloc, "{s}/src", .{proj}));
    try helpers.writeFile(alloc, try std.fmt.allocPrint(alloc, "{s}/Cargo.toml", .{proj}), CARGO_TOML);
    try helpers.writeFile(alloc, try std.fmt.allocPrint(alloc, "{s}/src/lib.rs", .{proj}), LIB_RS);
    // Proyecto propio: los índices se anclan aquí, no en el repo que lo contiene.
    _ = try helpers.runChild(alloc, &.{ "git", "init", "-q", proj }, null);

    const port: u16 = 18797;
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
    // Contrato #46: este contrato prueba codegraph impact real; sin esto
    // Thrifty ofrecería instalar semble y cbm (motores nuevos) en el HOME
    // aislado y el [Y/n] taparía la TUI.
    try env.put("MSWEA_GREPY_ENGINES", "classic");
    try env.put("OPENAI_API_KEY", "fake-key");
    try env.put("OPENAI_API_BASE", base);

    const slave_file = std.Io.File{ .handle = slave_fd, .flags = .{ .nonblocking = false } };
    const bin = try std.fmt.allocPrint(alloc, "{s}/zig-out/bin/mini-tui", .{repo});
    var child = try std.process.spawn(io, .{
        .argv = &.{ bin, "--model", "openai/fake-radius" },
        .environ_map = &env,
        .cwd = .{ .path = proj },
        .stdin = .{ .file = slave_file },
        .stdout = .{ .file = slave_file },
        .stderr = .{ .file = slave_file },
    });
    defer helpers.killChildDraining(alloc, io, &child, master_fd, null);

    var captured: std.ArrayList(u8) = .empty;
    // El preflight de Grepy indexa el proyecto antes de abrir la TUI.
    if (!try readUntil(alloc, io, master_fd, &captured, 0, "/help", 120_000)) {
        std.debug.print("\n--- la TUI no abrió; capturado:\n{s}\n", .{try stripSgr(alloc, captured.items)});
        return error.TuiNotReady;
    }
    const mark = captured.items.len;
    const msg = "FIRMA agrega el flag strict\r";
    _ = c.write(master_fd, msg.ptr, msg.len);
    if (!try readUntil(alloc, io, master_fd, &captured, mark, "FIN-EDICION", 60_000)) {
        std.debug.print("\n--- sin FIN-EDICION; capturado:\n{s}\n", .{try stripSgr(alloc, captured.items)});
        return error.StepNotReached;
    }

    // La edición fue real.
    const lib = try helpers.readFileAlloc(alloc, try std.fmt.allocPrint(alloc, "{s}/src/lib.rs", .{proj}));
    try expectContains(lib, "fn load_config(strict: bool, path: &str)");
    // codegraph real encontró los callers de la firma VIEJA y viajaron al modelo.
    const sent = try helpers.readFileAlloc(alloc, log);
    try expectContains(sent, "<edit_radius>");
    try expectContains(sent, "This edit changed the definition of load_config (src/lib.rs:1). 2 direct dependents in 1 file");
    try expectContains(sent, "start:5");
    try expectContains(sent, "restart:9");
    // Y el usuario lo vio.
    const plain = try stripSgr(alloc, captured.items);
    try expectContains(plain, "Grepy(graph impact 'load_config')");
    try expectContains(plain, "2 direct dependents in 1 file");
}
