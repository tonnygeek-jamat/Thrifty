//! CONTRATO e2e:tui-grepy-default — el camino por defecto (Grepy) en el
//! BINARIO real, sin depender de las herramientas instaladas del host.
//!
//! Se inyectan rg/zg/codegraph falsos en un PATH temporal y un índice ya
//! construido. La clave del contrato es que el entorno NO define
//! MSWEA_SEARCH_TOOL: la selección de Grepy debe venir del default real.
//! El modelo hace una tool call Grepy; el binario tiene que ofrecer el tool,
//! traducirlo a rg y ejecutar el binario falso del test.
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
    \\        with open(log, "a") as f: f.write(json.dumps(body) + "\\n")
    \\        if len(body.get("messages", [])) == 2:
    \\            args = json.dumps({"query": "needle", "mode": "exact"})
    \\            msg = {"role": "assistant", "content": None, "tool_calls": [
    \\                {"id": "grepy-1", "type": "function", "function": {"name": "Grepy", "arguments": args}}]}
    \\        else:
    \\            msg = {"role": "assistant", "content": "FIN-GREPY-DEFAULT"}
    \\        data = json.dumps(reply(msg)).encode()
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

fn nowMs(io: std.Io) i64 {
    return @intCast(@divTrunc(std.Io.Timestamp.now(io, .real).nanoseconds, std.time.ns_per_ms));
}

fn expectContains(haystack: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, haystack, needle) == null) {
        std.debug.print("\n--- no se encontró: «{s}»\n--- en:\n{s}\n", .{ needle, haystack });
        return error.TestExpectedContains;
    }
}

fn readUntil(alloc: std.mem.Allocator, io: std.Io, fd: c_int, out: *std.ArrayList(u8), needle: []const u8) !bool {
    const started = nowMs(io);
    while (nowMs(io) - started < 30_000) {
        var fds = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
        const n = std.posix.poll(&fds, 50) catch return false;
        if (n > 0) {
            var buf: [8192]u8 = undefined;
            const got = std.posix.read(fd, &buf) catch 0;
            if (got > 0) try out.appendSlice(alloc, buf[0..got]);
        }
        if (std.mem.indexOf(u8, out.items, needle) != null) return true;
    }
    return false;
}

test "e2e: sin MSWEA_SEARCH_TOOL el binario arranca en Grepy y ejecuta el tool" {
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
    const bin_dir = try std.fmt.allocPrint(alloc, "{s}/bin", .{dir});
    const proj = try std.fmt.allocPrint(alloc, "{s}/proj", .{dir});
    try helpers.makeDir(alloc, bin_dir);
    try helpers.makeDir(alloc, proj);
    try helpers.makeDir(alloc, try std.fmt.allocPrint(alloc, "{s}/.zvec-grep/index.zvec", .{proj}));
    try helpers.writeFile(alloc, try std.fmt.allocPrint(alloc, "{s}/.zvec-grep/manifest.json", .{proj}), "{\"fake\":true}\n");

    const script = try std.fmt.allocPrint(alloc, "{s}/srv_grepy.py", .{dir});
    const bodies = try std.fmt.allocPrint(alloc, "{s}/bodies.jsonl", .{dir});
    const rg_log = try std.fmt.allocPrint(alloc, "{s}/rg.log", .{dir});
    try helpers.writeFile(alloc, script, SERVER_SCRIPT);
    try helpers.writeFile(alloc, try std.fmt.allocPrint(alloc, "{s}/mini.yaml", .{dir}), MINI_CONFIG);
    try helpers.writeFile(alloc, try std.fmt.allocPrint(alloc, "{s}/bin/rg", .{dir}),
        \\#!/bin/sh
        \\printf '%s\n' "$*" >> "$RG_LOG"
        \\printf 'GREPY-FAKE-RESULT\n'
        \\
    );
    try helpers.writeFile(alloc, try std.fmt.allocPrint(alloc, "{s}/bin/zg", .{dir}),
        \\#!/bin/sh
        \\exit 0
        \\
    );
    try helpers.writeFile(alloc, try std.fmt.allocPrint(alloc, "{s}/bin/codegraph", .{dir}),
        \\#!/bin/sh
        \\printf 'DO_NOT_TRACK=%s\n' "$DO_NOT_TRACK" >> "$RG_LOG"
        \\[ "$1" = "status" ] && printf 'Files: 3\nNodes: 7\n'
        \\exit 0
        \\
    );
    _ = try helpers.runChild(alloc, &.{
        "chmod",                                                    "+x",
        try std.fmt.allocPrint(alloc, "{s}/bin/rg", .{dir}),        try std.fmt.allocPrint(alloc, "{s}/bin/zg", .{dir}),
        try std.fmt.allocPrint(alloc, "{s}/bin/codegraph", .{dir}),
    }, null);

    var server = try std.process.spawn(io, .{
        .argv = &.{ "python3", script, "20949", bodies },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    defer server.kill(io);
    const base = "http://127.0.0.1:20949";
    var ready = false;
    var tries: usize = 0;
    while (tries < 200 and !ready) : (tries += 1) {
        if (miniswe.httpclient.get(alloc, base ++ "/ok", .{})) |r| {
            ready = r.status == 200;
        } else |_| std.Io.sleep(io, std.Io.Duration.fromMilliseconds(50), .awake) catch {};
    }
    try std.testing.expect(ready);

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

    // Deliberadamente sintético y SIN MSWEA_SEARCH_TOOL: Grepy tiene que ser
    // la elección default, no una variable inyectada por el arnés.
    var env = try helpers.makeEnv(alloc, &.{
        .{ "PATH", try std.fmt.allocPrint(alloc, "{s}:/usr/bin:/bin", .{bin_dir}) },
        .{ "TMPDIR", "/tmp" },
        .{ "HOME", dir },
        .{ "MSWEA_CONFIG_DIR", dir },
        .{ "MSWEA_GLOBAL_CONFIG_DIR", dir },
        .{ "MSWEA_SILENT_STARTUP", "1" },
        .{ "MSWEA_CONFIGURED", "true" },
        .{ "OPENAI_API_KEY", "fake-key" },
        .{ "OPENAI_API_BASE", base },
        .{ "RG_LOG", rg_log },
    });

    const slave_file = std.Io.File{ .handle = slave_fd, .flags = .{ .nonblocking = false } };
    const bin = try std.fmt.allocPrint(alloc, "{s}/zig-out/bin/mini-tui", .{repo});
    var child = try std.process.spawn(io, .{
        .argv = &.{ bin, "--model", "openai/fake-grepy-default", "busca needle" },
        .environ_map = &env,
        .cwd = .{ .path = proj },
        .stdin = .{ .file = slave_file },
        .stdout = .{ .file = slave_file },
        .stderr = .{ .file = slave_file },
    });
    defer helpers.killChildDraining(alloc, io, &child, master_fd, null);

    var captured: std.ArrayList(u8) = .empty;
    if (!try readUntil(alloc, io, master_fd, &captured, "/help")) return error.TuiNotReady;
    // Camino real de cursor position report: el usuario responde la sonda
    // CPR en vez de dejar que la TUI use su fallback de fila.
    try std.testing.expect(std.mem.indexOf(u8, captured.items, "\x1b[6n") != null);
    const cpr = "\x1b[1;1R";
    _ = c.write(master_fd, cpr.ptr, cpr.len);
    // El prompt ya llegó como argumento posicional: el binario debe enviarlo
    // justo después de que el CPR y la restauración de sesión quedan listos.
    if (!try readUntil(alloc, io, master_fd, &captured, "FIN-GREPY-DEFAULT")) {
        std.debug.print("\n--- capturado:\n{s}\n", .{captured.items});
        return error.ReplyNotShown;
    }

    const sent = try helpers.readFileAlloc(alloc, bodies);
    const first_line = std.mem.sliceTo(sent, '\n');
    try expectContains(first_line, "\"name\": \"Grepy\"");
    try std.testing.expect(std.mem.indexOf(u8, first_line, "\"name\": \"bash\"") != null);
    const ran = try helpers.readFileAlloc(alloc, rg_log);
    try expectContains(ran, "DO_NOT_TRACK=1");
    try expectContains(ran, "-- needle");
    try expectContains(captured.items, "GREPY-FAKE-RESULT");
    try expectContains(captured.items, "Grepy");
}
