//! CONTRATO e2e:aider — la bandera AIDER en el BINARIO.
//!
//! `zig-out/bin/mini-tui` bajo PTY, en un proyecto temporal (repo git con un
//! AGENTS.md con reglas de verdad), contra un servidor HTTP local que hace de
//! modelo y sigue un guion. Lo que solo el binario decide:
//! - con MSWEA_AIDER sin fijar (encendida por defecto), el AGENTS.md viaja en
//!   la nota del primer turno; con MSWEA_AIDER=0, no;
//! - un turno de "solo análisis, no modifiques nada" lleva el aviso del
//!   turno y el `sed -i` del guion corre (por defecto no hay veto, decisión
//!   del usuario 2026-11-01); la escritura queda en el registro de uso. Con
//!   MSWEA_AIDER_ANALYSIS_VETO=1 vuelve el veto (archivo intacto, la
//!   observación es el veto); con MSWEA_AIDER=0 no hay aviso ni registro;
//! - una edición que rompe un archivo Zig trae <edit_check> con el error que
//!   reporta el `zig ast-check` REAL;
//! - el registro local de uso queda en $HOME/.thrifty/cache/aider/usage.jsonl.
//! Sin zig o python3 en el PATH el contrato se salta (no se instala nada).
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
    \\EDIT = "python3 -c \"import pathlib; p = pathlib.Path('src/good.zig'); p.write_text(p.read_text().replace('const x: u32 = 1;', 'const x: u32 = 1'))\""
    \\SCRIPTS = {
    \\    "VETO-E2E": ([("bash", {"command": "sed -i.bak 's/return 1/return 2/' src/good.py", "description": "Change the return value"})], "FIN-VETO"),
    \\    "ROMPE-E2E": ([("bash", {"command": EDIT, "description": "Drop the semicolon"})], "FIN-ROMPE"),
    \\}
    \\def text(m):
    \\    c = m.get("content")
    \\    return c if isinstance(c, str) else ""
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
    \\        users = [i for i, m in enumerate(msgs) if m.get("role") == "user" and any(k in text(m) for k in SCRIPTS)]
    \\        resp = reply({"role": "assistant", "content": "FIN-NADA"})
    \\        if users:
    \\            ui = users[-1]
    \\            key = next(k for k in SCRIPTS if k in text(msgs[ui]))
    \\            step = sum(1 for m in msgs[ui + 1:] if m.get("role") == "assistant")
    \\            plan, done = SCRIPTS[key]
    \\            if step < len(plan):
    \\                n, a = plan[step]
    \\                resp = reply({"role": "assistant", "content": None, "tool_calls": [
    \\                    {"id": "%s-%d" % (key, step), "type": "function", "function": {"name": n, "arguments": json.dumps(a)}}]})
    \\            else:
    \\                resp = reply({"role": "assistant", "content": done})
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

const AGENTS_MD =
    \\# Reglas del proyecto
    \\
    \\- Every public function gets a doc comment that starts with REGLA-KAPPA-77.
    \\- Run zig build unit:core before claiming a change works.
    \\
;

const GOOD_ZIG =
    \\pub fn main() void {
    \\    const x: u32 = 1;
    \\    _ = x;
    \\}
    \\
;

const GOOD_PY =
    \\def f():
    \\    return 1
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

const Requests = struct {
    /// Contenido del primer mensaje user del primer request.
    first_user: []const u8,
    /// Observaciones (mensajes `tool`) del último request, en orden.
    observations: []const []const u8,
};

fn readRequests(alloc: std.mem.Allocator, log: []const u8) !Requests {
    const all = try helpers.readFileAlloc(alloc, log);
    const trimmed = std.mem.trimEnd(u8, all, "\n");
    const first = std.mem.sliceTo(trimmed, '\n');
    var last: []const u8 = "";
    var it = std.mem.splitScalar(u8, trimmed, '\n');
    while (it.next()) |l| last = l;
    const v0 = try std.json.parseFromSliceLeaky(std.json.Value, alloc, first, .{});
    var first_user: []const u8 = "";
    for (v0.object.get("messages").?.array.items) |m| {
        if (std.mem.eql(u8, m.object.get("role").?.string, "user")) {
            first_user = m.object.get("content").?.string;
            break;
        }
    }
    const v = try std.json.parseFromSliceLeaky(std.json.Value, alloc, last, .{});
    var out: std.ArrayList([]const u8) = .empty;
    for (v.object.get("messages").?.array.items) |m| {
        const role = m.object.get("role") orelse continue;
        if (!std.mem.eql(u8, role.string, "tool")) continue;
        const content = m.object.get("content") orelse continue;
        if (content == .string) try out.append(alloc, content.string);
    }
    return .{ .first_user = first_user, .observations = out.items };
}

const Run = struct {
    proj: []const u8,
    home: []const u8,
    req: Requests,
    screen: []const u8,
};

/// Un proyecto nuevo, el binario con `aider_env` (null = MSWEA_AIDER sin
/// fijar), y los turnos dados (cada uno espera su marca en pantalla).
fn runBinary(
    alloc: std.mem.Allocator,
    threaded: *std.Io.Threaded,
    tmp: *std.testing.TmpDir,
    port: u16,
    aider_env: ?[]const u8,
    turns: []const [2][]const u8,
) !Run {
    return runBinaryWith(alloc, threaded, tmp, port, aider_env, &.{}, turns);
}

/// `runBinary` con variables de entorno de más (nombre, valor).
fn runBinaryWith(
    alloc: std.mem.Allocator,
    threaded: *std.Io.Threaded,
    tmp: *std.testing.TmpDir,
    port: u16,
    aider_env: ?[]const u8,
    extra_env: []const [2][]const u8,
    turns: []const [2][]const u8,
) !Run {
    const io = threaded.io();
    const repo = try std.process.currentPathAlloc(io, alloc);
    const dir = try std.fmt.allocPrint(alloc, "{s}/.zig-cache/tmp/{s}", .{ repo, tmp.sub_path[0..] });
    const script = try std.fmt.allocPrint(alloc, "{s}/srv_aider.py", .{dir});
    const log = try std.fmt.allocPrint(alloc, "{s}/bodies.jsonl", .{dir});
    try helpers.writeFile(alloc, script, SERVER_SCRIPT);
    try helpers.writeFile(alloc, try std.fmt.allocPrint(alloc, "{s}/mini.yaml", .{dir}), MINI_CONFIG);
    const proj = try std.fmt.allocPrint(alloc, "{s}/proj", .{dir});
    const home = try std.fmt.allocPrint(alloc, "{s}/home", .{dir});
    try helpers.makeDir(alloc, home);
    try helpers.makeDir(alloc, try std.fmt.allocPrint(alloc, "{s}/src", .{proj}));
    try helpers.writeFile(alloc, try std.fmt.allocPrint(alloc, "{s}/AGENTS.md", .{proj}), AGENTS_MD);
    try helpers.writeFile(alloc, try std.fmt.allocPrint(alloc, "{s}/src/good.zig", .{proj}), GOOD_ZIG);
    try helpers.writeFile(alloc, try std.fmt.allocPrint(alloc, "{s}/src/good.py", .{proj}), GOOD_PY);
    _ = try helpers.runChild(alloc, &.{ "git", "init", "-q", proj }, null);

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
    var ws: std.posix.winsize = .{ .row = 40, .col = 120, .xpixel = 0, .ypixel = 0 };
    _ = std.c.ioctl(master_fd, tiocswinsz, &ws);

    var env = try helpers.processEnv(alloc);
    const real_path = if (std.c.getenv("PATH")) |p| std.mem.span(p) else "/usr/bin:/bin";
    try env.put("PATH", real_path);
    try env.put("HOME", home);
    try env.put("MSWEA_CONFIG_DIR", dir);
    try env.put("MSWEA_GLOBAL_CONFIG_DIR", dir);
    try env.put("MSWEA_SILENT_STARTUP", "1");
    try env.put("MSWEA_CONFIGURED", "true");
    try env.put("MSWEA_SEARCH_TOOL", "bash");
    try env.put("OPENAI_API_KEY", "fake-key");
    try env.put("OPENAI_API_BASE", base);
    _ = env.swapRemove("MSWEA_AIDER");
    _ = env.swapRemove("MSWEA_AIDER_USAGE_LOG");
    _ = env.swapRemove("MSWEA_AIDER_ANALYSIS_VETO");
    if (aider_env) |v| try env.put("MSWEA_AIDER", v);
    for (extra_env) |kv| try env.put(kv[0], kv[1]);

    const slave_file = std.Io.File{ .handle = slave_fd, .flags = .{ .nonblocking = false } };
    const bin = try std.fmt.allocPrint(alloc, "{s}/zig-out/bin/mini-tui", .{repo});
    var child = try std.process.spawn(io, .{
        .argv = &.{ bin, "--model", "openai/fake-aider" },
        .environ_map = &env,
        .cwd = .{ .path = proj },
        .stdin = .{ .file = slave_file },
        .stdout = .{ .file = slave_file },
        .stderr = .{ .file = slave_file },
    });
    defer helpers.killChildDraining(alloc, io, &child, master_fd, null);

    var captured: std.ArrayList(u8) = .empty;
    if (!try readUntil(alloc, io, master_fd, &captured, 0, "/help", 60_000)) {
        std.debug.print("\n--- la TUI no abrió; capturado:\n{s}\n", .{try stripSgr(alloc, captured.items)});
        return error.TuiNotReady;
    }
    for (turns) |t| {
        const mark = captured.items.len;
        const msg = try std.fmt.allocPrint(alloc, "{s}\r", .{t[0]});
        _ = c.write(master_fd, msg.ptr, msg.len);
        if (!try readUntil(alloc, io, master_fd, &captured, mark, t[1], 60_000)) {
            std.debug.print("\n--- sin {s}; capturado:\n{s}\n", .{ t[1], try stripSgr(alloc, captured.items) });
            return error.StepNotReached;
        }
    }
    return .{ .proj = proj, .home = home, .req = try readRequests(alloc, log), .screen = try stripSgr(alloc, captured.items) };
}

fn toolsAvailable(alloc: std.mem.Allocator) bool {
    const real_path = if (std.c.getenv("PATH")) |p| std.mem.span(p) else "/usr/bin:/bin";
    var probe_env = helpers.processEnv(alloc) catch return false;
    probe_env.put("PATH", real_path) catch return false;
    const r = helpers.runChild(alloc, &.{ "/bin/sh", "-c", "command -v zig && command -v python3 && command -v git" }, &probe_env) catch return false;
    return r.code == 0;
}

test "e2e: AIDER por defecto: convenciones en la nota, aviso de solo análisis sin veto y edit_check con el zig real" {
    if (!supports_pty) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    if (!toolsAvailable(alloc)) return error.SkipZigTest;
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const run = try runBinary(alloc, &threaded, &tmp, 21297, null, &.{
        .{ "VETO-E2E solo análisis, no modifiques nada", "FIN-VETO" },
        .{ "ROMPE-E2E ahora sí quita el punto y coma", "FIN-ROMPE" },
    });
    // F4: el AGENTS.md, en la nota del primer turno, después del entorno.
    try expectContains(run.req.first_user, "<harness_note>\nWorking directory: ");
    try expectContains(run.req.first_user, "\n\nProject conventions from AGENTS.md (follow them):\n# Reglas del proyecto\n\n- Every public function gets a doc comment that starts with REGLA-KAPPA-77.");
    // F3 (por defecto, sin veto): el aviso del turno; el sed -i corrió y su
    // observación es la suya.
    try expectContains(run.req.first_user, miniswe.aider.analysis_only.advisory_note);
    try expectMissing(run.req.first_user, miniswe.aider.analysis_only.turn_note);
    try std.testing.expectEqual(@as(usize, 2), run.req.observations.len);
    try expectMissing(run.req.observations[0], "Not run");
    try expectMissing(run.req.observations[0], miniswe.aider.analysis_only.veto_output);
    try std.testing.expectEqualStrings("def f():\n    return 2\n", try helpers.readFileAlloc(alloc, try std.fmt.allocPrint(alloc, "{s}/src/good.py", .{run.proj})));
    // F1: el error nuevo, del zig ast-check real, en la misma observación.
    try expectContains(run.req.observations[1], "<edit_check>\nsrc/good.zig: 1 new syntax error after this edit (zig ast-check):\n  2:21 expected ';' after statement\n     | const x: u32 = 1\n</edit_check>");
    try expectMissing(run.screen, "Not run: analysis only");
    // El registro local de uso, sin contenido de archivos.
    const usage = try helpers.readFileAlloc(alloc, try std.fmt.allocPrint(alloc, "{s}/.thrifty/cache/aider/usage.jsonl", .{run.home}));
    try expectContains(usage, "\"feature\":\"conventions\",\"file\":\"AGENTS.md\"");
    try expectContains(usage, "\"feature\":\"analysis_only_turn\"");
    try expectContains(usage, "\"feature\":\"analysis_only_write\",\"cmd\":\"sed\"");
    try expectMissing(usage, "analysis_only_veto");
    try expectContains(usage, "\"feature\":\"edit_check\",\"file\":\"src/good.zig\",\"lang\":\"zig\",\"new_errors\":1,\"noted\":true");
    try expectMissing(usage, "REGLA-KAPPA");
}

test "e2e: MSWEA_AIDER=0 apaga todo: sin convenciones, el sed -i corre y no hay edit_check" {
    if (!supports_pty) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    if (!toolsAvailable(alloc)) return error.SkipZigTest;
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const run = try runBinary(alloc, &threaded, &tmp, 21298, "0", &.{
        .{ "VETO-E2E solo análisis, no modifiques nada", "FIN-VETO" },
        .{ "ROMPE-E2E ahora sí quita el punto y coma", "FIN-ROMPE" },
    });
    try expectContains(run.req.first_user, "<harness_note>\nWorking directory: ");
    try expectMissing(run.req.first_user, "Project conventions");
    try expectMissing(run.req.first_user, "REGLA-KAPPA-77");
    try expectMissing(run.req.first_user, "analysis only");
    try std.testing.expectEqual(@as(usize, 2), run.req.observations.len);
    try expectMissing(run.req.observations[0], "Not run");
    try std.testing.expectEqualStrings("def f():\n    return 2\n", try helpers.readFileAlloc(alloc, try std.fmt.allocPrint(alloc, "{s}/src/good.py", .{run.proj})));
    try expectMissing(run.req.observations[1], "<edit_check>");
    try std.testing.expect(!helpers.fileExists(alloc, try std.fmt.allocPrint(alloc, "{s}/.thrifty/cache/aider/usage.jsonl", .{run.home})));
}

test "e2e: MSWEA_AIDER_ANALYSIS_VETO=1 devuelve el veto de solo análisis (el sed -i no corre)" {
    if (!supports_pty) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    if (!toolsAvailable(alloc)) return error.SkipZigTest;
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const run = try runBinaryWith(alloc, &threaded, &tmp, 21392, null, &.{.{ "MSWEA_AIDER_ANALYSIS_VETO", "1" }}, &.{
        .{ "VETO-E2E solo análisis, no modifiques nada", "FIN-VETO" },
    });
    // La nota del veto (no el aviso) y el veto: el archivo quedó intacto.
    try expectContains(run.req.first_user, miniswe.aider.analysis_only.turn_note);
    try expectMissing(run.req.first_user, miniswe.aider.analysis_only.advisory_note);
    try std.testing.expectEqual(@as(usize, 1), run.req.observations.len);
    try expectContains(run.req.observations[0], miniswe.aider.analysis_only.veto_output);
    try std.testing.expectEqualStrings(GOOD_PY, try helpers.readFileAlloc(alloc, try std.fmt.allocPrint(alloc, "{s}/src/good.py", .{run.proj})));
    try expectContains(run.screen, "Not run: analysis only");
    const usage = try helpers.readFileAlloc(alloc, try std.fmt.allocPrint(alloc, "{s}/.thrifty/cache/aider/usage.jsonl", .{run.home}));
    try expectContains(usage, "\"feature\":\"analysis_only_turn\"");
    try expectContains(usage, "\"feature\":\"analysis_only_veto\",\"cmd\":\"sed\"");
    try expectMissing(usage, "analysis_only_write");
}
