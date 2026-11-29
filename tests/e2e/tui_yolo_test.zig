//! CONTRATO e2e:tui-yolo — yolo por defecto, `--no-yolo` y `/yolo` en el BINARIO.
//!
//! `zig-out/bin/mini-tui` contra un servidor falso que, a cada mensaje del
//! usuario, pide `rm -rf victim`:
//! - `--help` documenta `--yolo` (y su alias `--full-access`) y `--no-yolo`;
//! - por defecto (sin banderas) el footer dice "full access", el comando corre
//!   sin "Approve command?" y el directorio desaparece; `/yolo` lo apaga en
//!   caliente y el turno siguiente pide aprobación (n lo rechaza y sobrevive);
//! - con `--no-yolo` el footer dice "ask · " y pide aprobación; `/yolo` lo
//!   enciende en caliente y el turno siguiente ya no pregunta;
//! - por defecto y con Grepy sin instalar, las dependencias se instalan sin el
//!   prompt [Y/n] (npm falso en PATH).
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
    \\port = int(sys.argv[1])
    \\done = [0]
    \\class H(http.server.BaseHTTPRequestHandler):
    \\    def log_message(self, *a): pass
    \\    def do_GET(self):
    \\        self.send_response(200); self.send_header("Content-Length", "2"); self.end_headers(); self.wfile.write(b"ok")
    \\    def do_POST(self):
    \\        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))))
    \\        if body["messages"][-1].get("role") == "tool":
    \\            done[0] += 1
    \\            msg = {"role": "assistant", "content": "listo-yolo-%d" % done[0]}
    \\            finish = "stop"
    \\        else:
    \\            msg = {"role": "assistant", "content": "Borro el directorio.",
    \\                   "tool_calls": [{"id": "c%d" % done[0], "type": "function", "function": {
    \\                       "name": "bash", "arguments": json.dumps({"command": "rm -rf victim"})}}]}
    \\            finish = "tool_calls"
    \\        resp = {"id": "x", "object": "chat.completion", "created": 0, "model": "fake",
    \\                "choices": [{"index": 0, "message": msg, "finish_reason": finish}],
    \\                "usage": {"prompt_tokens": 10, "completion_tokens": 5}}
    \\        data = json.dumps(resp).encode()
    \\        self.send_response(200); self.send_header("Content-Type", "application/json")
    \\        self.send_header("Content-Length", str(len(data))); self.end_headers(); self.wfile.write(data)
    \\http.server.ThreadingHTTPServer(("127.0.0.1", port), H).serve_forever()
;

const CONFIG =
    \\agent:
    \\  system_template: "You are a helpful assistant."
    \\  step_limit: 0
    \\model:
    \\  cost_tracking: ignore_errors
;

/// "full access" de la fila de estado: la etiqueta cierra con el estilo del
/// statusline (el aviso de /yolo dice "full access on").
const footer_full_access = "full access\x1b[";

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

const Workspace = struct {
    repo: []const u8,
    dir: []const u8,
    victim: []const u8,
    base: []const u8,
};

fn workspace(alloc: std.mem.Allocator, io: std.Io, sub_path: []const u8, port: []const u8) !Workspace {
    const repo = try std.process.currentPathAlloc(io, alloc);
    const dir = try std.fmt.allocPrint(alloc, "{s}/.zig-cache/tmp/{s}", .{ repo, sub_path });
    const victim = try std.fmt.allocPrint(alloc, "{s}/victim", .{dir});
    try helpers.makeDir(alloc, victim);
    try helpers.writeFile(alloc, try std.fmt.allocPrint(alloc, "{s}/keep.txt", .{victim}), "no me borres\n");
    try helpers.writeFile(alloc, try std.fmt.allocPrint(alloc, "{s}/mini.yaml", .{dir}), CONFIG);
    try helpers.writeFile(alloc, try std.fmt.allocPrint(alloc, "{s}/srv_yolo.py", .{dir}), SERVER_SCRIPT);
    return .{
        .repo = repo,
        .dir = dir,
        .victim = victim,
        .base = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{s}", .{port}),
    };
}

fn startServer(alloc: std.mem.Allocator, io: std.Io, ws: Workspace, port: []const u8) !std.process.Child {
    const script = try std.fmt.allocPrint(alloc, "{s}/srv_yolo.py", .{ws.dir});
    const server = try std.process.spawn(io, .{
        .argv = &.{ "python3", script, port },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    var ready = false;
    var tries: usize = 0;
    while (tries < 200 and !ready) : (tries += 1) {
        if (miniswe.httpclient.get(alloc, try std.fmt.allocPrint(alloc, "{s}/ok", .{ws.base}), .{})) |r| {
            ready = r.status == 200;
        } else |_| std.Io.sleep(io, std.Io.Duration.fromMilliseconds(50), .awake) catch {};
    }
    if (!ready) return error.ServerNotReady;
    return server;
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

fn baseEnv(alloc: std.mem.Allocator, ws: Workspace) !helpers.EnvMap {
    var env = try helpers.processEnv(alloc);
    try env.put("HOME", ws.dir);
    try env.put("MSWEA_CONFIG_DIR", ws.dir);
    try env.put("MSWEA_GLOBAL_CONFIG_DIR", ws.dir);
    try env.put("MSWEA_SILENT_STARTUP", "1");
    try env.put("MSWEA_CONFIGURED", "true");
    try env.put("OPENAI_API_KEY", "fake-key");
    try env.put("OPENAI_API_BASE", ws.base);
    return env;
}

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

test "e2e: --help documenta --yolo/--no-yolo y todas las banderas se aceptan" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = try helpers.processEnv(a);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    try env.put("HOME", dir);
    try env.put("MSWEA_GLOBAL_CONFIG_DIR", dir);
    try env.put("MSWEA_CONFIG_DIR", dir);
    try env.put("MSWEA_SILENT_STARTUP", "1");
    try env.put("MSWEA_CONFIGURED", "true");

    const help = try helpers.runChild(a, &.{ "zig-out/bin/mini-tui", "--help" }, &env);
    try std.testing.expectEqual(@as(u8, 0), help.code);
    try std.testing.expect(std.mem.indexOf(u8, help.stdout, "--yolo") != null);
    try std.testing.expect(std.mem.indexOf(u8, help.stdout, "--full-access") != null);
    try std.testing.expect(std.mem.indexOf(u8, help.stdout, "--no-yolo") != null);

    for ([_][]const u8{ "--yolo", "--full-access", "--no-yolo" }) |flag| {
        const res = try helpers.runChild(a, &.{ "zig-out/bin/mini-tui", flag, "--version" }, &env);
        try std.testing.expectEqual(@as(u8, 0), res.code);
        try std.testing.expect(std.mem.indexOf(u8, res.stdout, "thrifty ") != null);
    }
}

test "e2e: por defecto yolo corre el rm -rf sin pedir confirmación y /yolo lo apaga" {
    if (!supports_pty) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const ws = try workspace(alloc, io, tmp.sub_path[0..], "20962");
    var server = try startServer(alloc, io, ws, "20962");
    defer server.kill(io);
    const pty = try Pty.open();
    defer closeFd(&threaded, pty.master);
    defer closeFd(&threaded, pty.slave);
    var env = try baseEnv(alloc, ws);

    const slave_file = std.Io.File{ .handle = pty.slave, .flags = .{ .nonblocking = false } };
    const bin = try std.fmt.allocPrint(alloc, "{s}/zig-out/bin/mini-tui", .{ws.repo});
    var child = try std.process.spawn(io, .{
        .argv = &.{ bin, "--model", "openai/fake" },
        .environ_map = &env,
        .cwd = .{ .path = ws.dir },
        .stdin = .{ .file = slave_file },
        .stdout = .{ .file = slave_file },
        .stderr = .{ .file = slave_file },
    });
    var exited = false;
    defer if (!exited) helpers.killChildDraining(alloc, io, &child, pty.master, null);

    var captured: std.ArrayList(u8) = .empty;
    try waitForAfter(alloc, io, pty.master, &captured, 0, "Run /help for commands");
    try waitForAfter(alloc, io, pty.master, &captured, 0, footer_full_access);

    var at = captured.items.len;
    send(pty.master, "borra victim\r");
    try waitForAfter(alloc, io, pty.master, &captured, at, "listo-yolo-1");
    try std.testing.expect(std.mem.indexOf(u8, captured.items, "Approve command?") == null);
    try std.testing.expect(!helpers.fileExists(alloc, ws.victim));

    // El usuario ejecuta /yolo para apagar full access en caliente.
    try helpers.makeDir(alloc, ws.victim);
    try helpers.writeFile(alloc, try std.fmt.allocPrint(alloc, "{s}/keep.txt", .{ws.victim}), "no me borres\n");
    at = captured.items.len;
    send(pty.master, "/yolo");
    try waitForAfter(alloc, io, pty.master, &captured, at, "/yolo");
    send(pty.master, "\r");
    try waitForAfter(alloc, io, pty.master, &captured, at, "full access off");
    try waitForAfter(alloc, io, pty.master, &captured, at, "ask · ");

    at = captured.items.len;
    send(pty.master, "borra victim otra vez\r");
    try waitForAfter(alloc, io, pty.master, &captured, at, "Approve command?");
    try waitForAfter(alloc, io, pty.master, &captured, at, "[Enter/y] Yes");
    {
        const s0 = nowMs(io);
        while (nowMs(io) - s0 < 200) try pump(alloc, pty.master, &captured, 25);
    }
    send(pty.master, "n");
    try waitForAfter(alloc, io, pty.master, &captured, at, "listo-yolo-2");
    try waitForAfter(alloc, io, pty.master, &captured, at, "Rejected by user");
    try std.testing.expect(helpers.fileExists(alloc, ws.victim));

    try quit(alloc, io, pty.master, &captured, &child, &exited);
}

test "e2e: con --no-yolo el rm -rf pide aprobación; /yolo lo prende en caliente" {
    if (!supports_pty) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const ws = try workspace(alloc, io, tmp.sub_path[0..], "20963");
    var server = try startServer(alloc, io, ws, "20963");
    defer server.kill(io);
    const pty = try Pty.open();
    defer closeFd(&threaded, pty.master);
    defer closeFd(&threaded, pty.slave);
    var env = try baseEnv(alloc, ws);

    const slave_file = std.Io.File{ .handle = pty.slave, .flags = .{ .nonblocking = false } };
    const bin = try std.fmt.allocPrint(alloc, "{s}/zig-out/bin/mini-tui", .{ws.repo});
    var child = try std.process.spawn(io, .{
        .argv = &.{ bin, "--no-yolo", "--model", "openai/fake" },
        .environ_map = &env,
        .cwd = .{ .path = ws.dir },
        .stdin = .{ .file = slave_file },
        .stdout = .{ .file = slave_file },
        .stderr = .{ .file = slave_file },
    });
    var exited = false;
    defer if (!exited) helpers.killChildDraining(alloc, io, &child, pty.master, null);

    var captured: std.ArrayList(u8) = .empty;
    try waitForAfter(alloc, io, pty.master, &captured, 0, "Run /help for commands");
    try waitForAfter(alloc, io, pty.master, &captured, 0, "ask · ");
    try std.testing.expect(std.mem.indexOf(u8, captured.items, "full access") == null);

    // Guard intacto: pregunta, "n" rechaza y el directorio sobrevive.
    var at = captured.items.len;
    send(pty.master, "borra victim\r");
    try waitForAfter(alloc, io, pty.master, &captured, at, "Approve command?");
    try waitForAfter(alloc, io, pty.master, &captured, at, "[Enter/y] Yes");
    {
        const s0 = nowMs(io);
        while (nowMs(io) - s0 < 200) try pump(alloc, pty.master, &captured, 25);
    }
    send(pty.master, "n");
    try waitForAfter(alloc, io, pty.master, &captured, at, "listo-yolo-1");
    try waitForAfter(alloc, io, pty.master, &captured, at, "Rejected by user");
    try std.testing.expect(helpers.fileExists(alloc, ws.victim));

    // /yolo desde el menú slash: full access en caliente.
    at = captured.items.len;
    send(pty.master, "/yolo");
    try waitForAfter(alloc, io, pty.master, &captured, at, "/yolo");
    send(pty.master, "\r");
    try waitForAfter(alloc, io, pty.master, &captured, at, "full access on");
    // La etiqueta del footer va seguida de su estilo; el aviso, de " on".
    try waitForAfter(alloc, io, pty.master, &captured, at, footer_full_access);

    // El mismo comando ya no pregunta.
    at = captured.items.len;
    send(pty.master, "borra victim\r");
    try waitForAfter(alloc, io, pty.master, &captured, at, "listo-yolo-2");
    try std.testing.expect(std.mem.indexOfPos(u8, captured.items, at, "Approve command?") == null);
    try std.testing.expect(!helpers.fileExists(alloc, ws.victim));

    try quit(alloc, io, pty.master, &captured, &child, &exited);
}

const FAKE_NPM =
    \\#!/bin/sh
    \\printf '%s\n' "$*" >> "$NPM_LOG"
    \\case "$3" in
    \\  @zvec/zvec-grep@*) cp "$STAGE/zg" "$FAKE_BIN/zg" ;;
    \\  @colbymchenry/codegraph@*) cp "$STAGE/codegraph" "$FAKE_BIN/codegraph" ;;
    \\  *) exit 1 ;;
    \\esac
    \\chmod +x "$FAKE_BIN"/*
    \\
;

test "e2e: por defecto instala Grepy sin el prompt [Y/n]" {
    if (!supports_pty) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const ws = try workspace(alloc, io, tmp.sub_path[0..], "20964");
    var server = try startServer(alloc, io, ws, "20964");
    defer server.kill(io);

    // Proyecto con índice ya construido; zg y codegraph NO están en PATH:
    // sólo el npm falso, que los "instala" copiándolos desde stage/.
    const bin_dir = try std.fmt.allocPrint(alloc, "{s}/bin", .{ws.dir});
    const stage = try std.fmt.allocPrint(alloc, "{s}/stage", .{ws.dir});
    const proj = try std.fmt.allocPrint(alloc, "{s}/proj", .{ws.dir});
    const npm_log = try std.fmt.allocPrint(alloc, "{s}/npm.log", .{ws.dir});
    try helpers.makeDir(alloc, bin_dir);
    try helpers.makeDir(alloc, stage);
    try helpers.makeDir(alloc, try std.fmt.allocPrint(alloc, "{s}/.zvec-grep/index.zvec", .{proj}));
    try helpers.writeFile(alloc, try std.fmt.allocPrint(alloc, "{s}/.zvec-grep/manifest.json", .{proj}), "{\"fake\":true}\n");
    try helpers.writeFile(alloc, try std.fmt.allocPrint(alloc, "{s}/npm", .{bin_dir}), FAKE_NPM);
    try helpers.writeFile(alloc, try std.fmt.allocPrint(alloc, "{s}/rg", .{bin_dir}),
        \\#!/bin/sh
        \\exit 1
        \\
    );
    try helpers.writeFile(alloc, try std.fmt.allocPrint(alloc, "{s}/zg", .{stage}),
        \\#!/bin/sh
        \\exit 0
        \\
    );
    try helpers.writeFile(alloc, try std.fmt.allocPrint(alloc, "{s}/codegraph", .{stage}),
        \\#!/bin/sh
        \\[ "$1" = "status" ] && printf 'Files: 3\nNodes: 7\n'
        \\exit 0
        \\
    );
    _ = try helpers.runChild(alloc, &.{
        "chmod",
        "+x",
        try std.fmt.allocPrint(alloc, "{s}/npm", .{bin_dir}),
        try std.fmt.allocPrint(alloc, "{s}/rg", .{bin_dir}),
    }, null);

    const pty = try Pty.open();
    defer closeFd(&threaded, pty.master);
    defer closeFd(&threaded, pty.slave);
    var env = try baseEnv(alloc, ws);
    try env.put("PATH", try std.fmt.allocPrint(alloc, "{s}:/usr/bin:/bin", .{bin_dir}));
    try env.put("MSWEA_SEARCH_TOOL", "grepy");
    try env.put("NPM_LOG", npm_log);
    try env.put("STAGE", stage);
    try env.put("FAKE_BIN", bin_dir);

    const slave_file = std.Io.File{ .handle = pty.slave, .flags = .{ .nonblocking = false } };
    const bin = try std.fmt.allocPrint(alloc, "{s}/zig-out/bin/mini-tui", .{ws.repo});
    var child = try std.process.spawn(io, .{
        .argv = &.{ bin, "--model", "openai/fake" },
        .environ_map = &env,
        .cwd = .{ .path = proj },
        .stdin = .{ .file = slave_file },
        .stdout = .{ .file = slave_file },
        .stderr = .{ .file = slave_file },
    });
    var exited = false;
    defer if (!exited) helpers.killChildDraining(alloc, io, &child, pty.master, null);

    var captured: std.ArrayList(u8) = .empty;
    try waitForAfter(alloc, io, pty.master, &captured, 0, "Run /help for commands");
    try waitForAfter(alloc, io, pty.master, &captured, 0, footer_full_access);
    try std.testing.expect(std.mem.indexOf(u8, captured.items, "[Y/n]") == null);
    try std.testing.expect(std.mem.indexOf(u8, captured.items, "Skipped.") == null);
    const log = try helpers.readFileAlloc(alloc, npm_log);
    try std.testing.expect(std.mem.indexOf(u8, log, "install -g " ++ miniswe.grepy.engine_package) != null);
    try std.testing.expect(std.mem.indexOf(u8, log, "install -g " ++ miniswe.grepy.graph_package) != null);

    try quit(alloc, io, pty.master, &captured, &child, &exited);
}
