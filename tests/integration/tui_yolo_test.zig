//! CONTRATO integration:tui-yolo — full access con piezas reales.
//!
//! ThriftyApp + modelo real por HTTP (servidor falso) + bash local:
//! - con `full_access` el `rm -rf victim` que pide el modelo corre de verdad
//!   sin pasar por la confirmación, y el footer dice "full access";
//! - sin él, el mismo comando se frena (el directorio sobrevive) y
//!   `/yolo on` a mitad de sesión lo deja pasar en el turno siguiente.
//! Grepy con un `npm` falso en PATH:
//! - `.assume_yes` instala las dos dependencias sin leer stdin;
//! - `.ask` sigue preguntando [Y/n] (stdin vacío = no, sigue con bash).
const std = @import("std");
const builtin = @import("builtin");
const helpers = @import("test_helpers");
const miniswe = @import("miniswe");
const tui = miniswe.tui;
const litellm = miniswe.models.litellm;
const testing = std.testing;

/// Cada mensaje del usuario recibe la misma tool call destructiva; cada
/// resultado de herramienta, la respuesta final numerada.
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

const supports_shell = switch (builtin.target.os.tag) {
    .linux, .macos => true,
    else => false,
};

const libc = struct {
    extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
    extern "c" fn unsetenv(name: [*:0]const u8) c_int;
};

const CountingHook = struct {
    calls: usize = 0,

    fn hook(ctx: *anyopaque, _: []const u8) bool {
        const self: *CountingHook = @ptrCast(@alignCast(ctx));
        self.calls += 1;
        return false;
    }
};

fn neverCancel(_: *anyopaque) bool {
    return false;
}

fn submit(app: *tui.app.ThriftyApp, text: []const u8) !void {
    for (text) |b| try app.ingestByte(b);
    try app.ingestByte('\r');
}

fn hintRow(alloc: std.mem.Allocator, app: *tui.app.ThriftyApp, model: []const u8) ![]const u8 {
    var frame = try app.renderFooter();
    defer frame.deinit(alloc);
    for (frame.rows.items) |row| {
        if (std.mem.indexOf(u8, row.text.items, model) != null) return try alloc.dupe(u8, row.text.items);
    }
    return error.NoHintRow;
}

fn expectContains(haystack: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, haystack, needle) == null) {
        std.debug.print("\n--- no se encontró: «{s}»\n--- en:\n{s}\n", .{ needle, haystack });
        return error.TestExpectedContains;
    }
}

const Fixture = struct {
    alloc: std.mem.Allocator,
    threaded: std.Io.Threaded,
    dir: []const u8,
    victim: []const u8,
    server: std.process.Child,

    fn init(alloc: std.mem.Allocator, sub_path: []const u8, port: []const u8) !*Fixture {
        const self = try alloc.create(Fixture);
        self.alloc = alloc;
        self.threaded = std.Io.Threaded.init(alloc, .{});
        const io = self.threaded.io();
        const repo = try std.process.currentPathAlloc(io, alloc);
        self.dir = try std.fmt.allocPrint(alloc, "{s}/.zig-cache/tmp/{s}", .{ repo, sub_path });
        self.victim = try std.fmt.allocPrint(alloc, "{s}/victim", .{self.dir});
        try helpers.makeDir(alloc, self.victim);
        try helpers.writeFile(alloc, try std.fmt.allocPrint(alloc, "{s}/keep.txt", .{self.victim}), "no me borres\n");
        const script = try std.fmt.allocPrint(alloc, "{s}/srv_yolo.py", .{self.dir});
        try helpers.writeFile(alloc, script, SERVER_SCRIPT);
        self.server = try std.process.spawn(io, .{
            .argv = &.{ "python3", script, port },
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
        });
        const base = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{s}", .{port});
        var ready = false;
        var tries: usize = 0;
        while (tries < 200 and !ready) : (tries += 1) {
            if (miniswe.httpclient.get(alloc, try std.fmt.allocPrint(alloc, "{s}/ok", .{base}), .{})) |r| {
                ready = r.status == 200;
            } else |_| std.Io.sleep(io, std.Io.Duration.fromMilliseconds(50), .awake) catch {};
        }
        if (!ready) return error.ServerNotReady;
        return self;
    }

    fn deinit(self: *Fixture) void {
        self.server.kill(self.threaded.io());
        self.threaded.deinit();
    }

    fn app(self: *Fixture, port: []const u8, hook: *CountingHook, full_access: bool) !*tui.app.ThriftyApp {
        return self.appWith(port, hook, true, full_access);
    }

    fn appWith(self: *Fixture, port: []const u8, hook: *CountingHook, confirm_mode: bool, full_access: bool) !*tui.app.ThriftyApp {
        const alloc = self.alloc;
        var env = try helpers.makeEnv(alloc, &.{
            .{ "OPENAI_API_BASE", try std.fmt.allocPrint(alloc, "http://127.0.0.1:{s}", .{port}) },
            .{ "OPENAI_API_KEY", "fake-key" },
        });
        var base_cfg: std.json.ObjectMap = .empty;
        try base_cfg.put(alloc, "cost_tracking", .{ .string = "ignore_errors" });
        const cfg: std.json.Value = .{ .object = base_cfg };
        const model = try miniswe.models.getModel(alloc, "openai/fake", &cfg, &env, .{});
        switch (model) {
            .litellm => |m| m.runtime = litellm.defaultRuntime(),
            .litellm_textbased => |m| m.inner.runtime = litellm.defaultRuntime(),
            else => {},
        }
        return tui.app.ThriftyApp.init(alloc, .{
            .model = model,
            .model_name = "openai/fake",
            .model_label = "openai/fake",
            .env = .{ .local = try miniswe.environments.local.LocalEnvironment.init(alloc, .{ .cwd = self.dir }) },
            .cwd = self.dir,
            .rows = 30,
            .cols = 100,
            .step_limit = 0,
            .confirm_mode = confirm_mode,
            .full_access = full_access,
            .confirm_hook = CountingHook.hook,
            .confirm_ctx = hook,
            .cancel_hook = neverCancel,
        });
    }
};

test "full access: el rm -rf del modelo corre sin confirmación" {
    if (!supports_shell) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const fx = try Fixture.init(alloc, tmp.sub_path[0..], "20960");
    defer fx.deinit();

    var hook = CountingHook{};
    const app = try fx.app("20960", &hook, true);
    defer app.deinit();
    try expectContains(try hintRow(alloc, app, "fake"), "full access");

    try submit(app, "borra victim");
    const transcript = try app.transcriptTextForTesting(alloc);
    try expectContains(transcript, "listo-yolo-1");
    try testing.expectEqual(@as(usize, 0), hook.calls);
    try testing.expect(std.mem.indexOf(u8, transcript, "Rejected by user") == null);
    try testing.expect(!helpers.fileExists(alloc, fx.victim));
}

test "sin full access el rm -rf se frena y /yolo on lo deja pasar" {
    if (!supports_shell) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const fx = try Fixture.init(alloc, tmp.sub_path[0..], "20961");
    defer fx.deinit();

    var hook = CountingHook{};
    const app = try fx.app("20961", &hook, false);
    defer app.deinit();
    try expectContains(try hintRow(alloc, app, "fake"), "ask · ");

    // Guard intacto: el hook rechaza y el directorio sobrevive.
    try submit(app, "borra victim");
    try expectContains(try app.transcriptTextForTesting(alloc), "listo-yolo-1");
    try testing.expectEqual(@as(usize, 1), hook.calls);
    try expectContains(try app.transcriptTextForTesting(alloc), "Rejected by user");
    try testing.expect(helpers.fileExists(alloc, fx.victim));

    // /yolo on en caliente: el mismo comando ya no pregunta.
    try submit(app, "/yolo on");
    try expectContains(try hintRow(alloc, app, "fake"), "full access");
    try submit(app, "borra victim");
    try expectContains(try app.transcriptTextForTesting(alloc), "listo-yolo-2");
    try testing.expectEqual(@as(usize, 1), hook.calls);
    try testing.expect(!helpers.fileExists(alloc, fx.victim));
}

test "arrancando en yolo por defecto (confirm_mode=false, full_access=true), /yolo exige confirmación" {
    if (!supports_shell) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const fx = try Fixture.init(alloc, tmp.sub_path[0..], "20990");
    defer fx.deinit();

    var hook = CountingHook{};
    const app = try fx.appWith("20990", &hook, false, true);
    defer app.deinit();
    try expectContains(try hintRow(alloc, app, "fake"), "full access");

    // /yolo sin argumentos lo apaga y pasa a pedir confirmación.
    try submit(app, "/yolo");
    try expectContains(try hintRow(alloc, app, "fake"), "ask · ");
    try submit(app, "borra victim");
    try expectContains(try app.transcriptTextForTesting(alloc), "listo-yolo-1");
    try testing.expectEqual(@as(usize, 1), hook.calls);
    try expectContains(try app.transcriptTextForTesting(alloc), "Rejected by user");
    try testing.expect(helpers.fileExists(alloc, fx.victim));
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

const FAKE_TOOL =
    \\#!/bin/sh
    \\exit 0
    \\
;

fn setEnv(alloc: std.mem.Allocator, name: []const u8, value: []const u8) !void {
    const n = try alloc.dupeSentinel(u8, name, 0);
    const v = try alloc.dupeSentinel(u8, value, 0);
    if (libc.setenv(n, v, 1) != 0) return error.SetenvFailed;
}

test "Grepy: full access instala sin leer stdin; ask sigue preguntando" {
    if (!supports_shell) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var threaded = std.Io.Threaded.init(alloc, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const repo = try std.process.currentPathAlloc(io, alloc);
    const dir = try std.fmt.allocPrint(alloc, "{s}/.zig-cache/tmp/{s}", .{ repo, tmp.sub_path[0..] });
    const bin_dir = try std.fmt.allocPrint(alloc, "{s}/bin", .{dir});
    const stage = try std.fmt.allocPrint(alloc, "{s}/stage", .{dir});
    const npm_log = try std.fmt.allocPrint(alloc, "{s}/npm.log", .{dir});
    try helpers.makeDir(alloc, bin_dir);
    try helpers.makeDir(alloc, stage);
    try helpers.writeFile(alloc, try std.fmt.allocPrint(alloc, "{s}/npm", .{bin_dir}), FAKE_NPM);
    try helpers.writeFile(alloc, try std.fmt.allocPrint(alloc, "{s}/zg", .{stage}), FAKE_TOOL);
    try helpers.writeFile(alloc, try std.fmt.allocPrint(alloc, "{s}/codegraph", .{stage}), FAKE_TOOL);
    _ = try helpers.runChild(alloc, &.{ "chmod", "+x", try std.fmt.allocPrint(alloc, "{s}/npm", .{bin_dir}) }, null);

    // PATH sintético (sin zg/codegraph del host) y stdin en /dev/null: si el
    // camino yolo leyera stdin vería EOF y declinaría en vez de colgarse o
    // comerse el protocolo del test runner.
    const old_path = if (std.c.getenv("PATH")) |p| try alloc.dupe(u8, std.mem.span(p)) else null;
    defer if (old_path) |p| {
        setEnv(alloc, "PATH", p) catch {};
    } else {
        _ = libc.unsetenv("PATH");
    };
    try setEnv(alloc, "PATH", try std.fmt.allocPrint(alloc, "{s}:/usr/bin:/bin", .{bin_dir}));
    try setEnv(alloc, "NPM_LOG", npm_log);
    try setEnv(alloc, "STAGE", stage);
    try setEnv(alloc, "FAKE_BIN", bin_dir);
    defer {
        _ = libc.unsetenv("NPM_LOG");
        _ = libc.unsetenv("STAGE");
        _ = libc.unsetenv("FAKE_BIN");
    }
    const saved_stdin = std.c.dup(0);
    try testing.expect(saved_stdin >= 0);
    defer {
        _ = std.c.dup2(saved_stdin, 0);
        _ = std.c.close(saved_stdin);
    }
    const devnull = try std.posix.openatZ(std.posix.AT.FDCWD, "/dev/null", .{ .ACCMODE = .RDONLY }, 0);
    _ = std.c.dup2(devnull, 0);
    _ = std.c.close(devnull);

    // Full access: las dos dependencias, sin prompt.
    try testing.expectEqual(miniswe.grepy.BinaryOutcome.ready, try miniswe.grepy.ensureBinariesWith(alloc, .assume_yes));
    const log = try helpers.readFileAlloc(alloc, npm_log);
    try expectContains(log, "install -g " ++ miniswe.grepy.engine_package);
    try expectContains(log, "install -g " ++ miniswe.grepy.graph_package);
    try testing.expect(helpers.fileExists(alloc, try std.fmt.allocPrint(alloc, "{s}/zg", .{bin_dir})));
    try testing.expect(helpers.fileExists(alloc, try std.fmt.allocPrint(alloc, "{s}/codegraph", .{bin_dir})));

    // Sin full access vuelve a preguntar: stdin vacío es "no" y se sigue
    // con el buscador bash, sin instalar nada.
    _ = try helpers.runChild(alloc, &.{
        "rm",                                                "-f",
        try std.fmt.allocPrint(alloc, "{s}/zg", .{bin_dir}), try std.fmt.allocPrint(alloc, "{s}/codegraph", .{bin_dir}),
        npm_log,
    }, null);
    try testing.expectEqual(miniswe.grepy.BinaryOutcome.declined, try miniswe.grepy.ensureBinariesWith(alloc, .ask));
    try testing.expect(!helpers.fileExists(alloc, npm_log));
}
