//! CONTRATO e2e:grepy-lifecycle — el arranque de Grepy en el BINARIO real
//! (PTY), con rg/zg/codegraph falsos que tardan como los reales
//! (PLAN_GREPY_INDEXACION fase 6, preguntas 1 y 2).
//!
//! 1. Primera vez en un repo grande: la TUI abre SIN esperar el build (antes
//!    bloqueaba 6 minutos en el monorepo); el build corre en segundo plano y
//!    termina.
//! 2. Índice viejo (pendingChanges): se avisa cuánto y se sincroniza en
//!    segundo plano (antes nunca se refrescaba). Una llamada graph dentro de
//!    la sesión lleva DO_NOT_TRACK=1.
//! 3. Repo Zig (codegraph sin gramática): Grepy arranca y graph dice que no
//!    hay grafo (antes Thrifty se negaba a arrancar).
//! 4. Base de codegraph corrupta: se aparta y se reconstruye.
//! 5. Repo Zig con codebase-memory-mcp REAL (pendiente del 2026-11-01): el
//!    primer build lo indexa y callers/affected salen de cbm. Corre cuando
//!    cbm está instalado (`~/.thrifty/tools/cbm-0.12.1`, o la ruta en
//!    `THRIFTY_E2E_CBM`); si no, se salta.
const std = @import("std");
const builtin = @import("builtin");
const helpers = @import("test_helpers");
const miniswe = @import("miniswe");

const supports_pty = switch (builtin.target.os.tag) {
    .linux, .macos => true,
    else => false,
};

const SERVER_SCRIPT =
    \\import http.server, json, sys
    \\port, log, call = int(sys.argv[1]), sys.argv[2], sys.argv[3]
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
    \\        if len(body.get("messages", [])) == 2 and call != "none":
    \\            calls = json.loads(call) if call.startswith("[") else None
    \\            tcs = [{"id": "g%d" % i, "type": "function", "function": {"name": "Grepy", "arguments": json.dumps(a)}} for i, a in enumerate(calls)] if calls else [
    \\                {"id": "g1", "type": "function", "function": {"name": "Grepy", "arguments": call}}]
    \\            msg = {"role": "assistant", "content": None, "tool_calls": tcs}
    \\        else:
    \\            msg = {"role": "assistant", "content": "FIN-LIFECYCLE"}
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

/// rg falso: lista archivos como `rg --files` y no encuentra nada más.
const FAKE_RG =
    \\#!/bin/sh
    \\case "$*" in
    \\  *--files*) find . -type f -not -path './.*' | sed 's|^\./||' ;;
    \\  *) exit 1 ;;
    \\esac
    \\
;

/// zg falso: `index` crea el índice.
const FAKE_ZG =
    \\#!/bin/sh
    \\echo "zg $*" >> "$CG_LOG"
    \\[ "$1" = index ] && sleep "${ZG_INDEX_SECS:-0}" && mkdir -p .zvec-grep/index.zvec && printf '{}' > .zvec-grep/manifest.json
    \\[ "$1" = query ] && printf 'ZG-RESULT src/m1.ts:1\n'
    \\exit 0
    \\
;

/// codegraph falso: el status sale de $CG_STATUS (JSON real); `init`
/// tarda $CG_INIT_SECS y deja un índice listo; cada llamada se anota con
/// su DO_NOT_TRACK.
const FAKE_CODEGRAPH =
    \\#!/bin/sh
    \\echo "$* DNT=$DO_NOT_TRACK" >> "$CG_LOG"
    \\case "$1" in
    \\  status) if [ -n "$CODEGRAPH_DIR" ] && [ -f "$CODEGRAPH_DIR/ready" ]; then printf '%s\n' '{"initialized":true,"fileCount":9,"nodeCount":40,"pendingChanges":{"added":0,"modified":0,"removed":0},"index":{"state":"complete","pendingRefs":0}}'; elif [ -f .codegraph/ready ]; then printf '%s\n' '{"initialized":true,"fileCount":9,"nodeCount":40,"pendingChanges":{"added":0,"modified":0,"removed":0},"index":{"state":"complete","pendingRefs":0}}'; else cat "$CG_STATUS"; fi ;;
    \\  init) sleep "$CG_INIT_SECS"; d="${CODEGRAPH_DIR:-.codegraph}"; mkdir -p "$d"; touch "$d/ready"; echo "init-done dir=$d" >> "$CG_LOG" ;;
    \\  sync) sleep 1; touch .codegraph/ready; echo "sync-done" >> "$CG_LOG" ;;
    \\  impact) printf 'Impact of changing "load" \342\200\224 3 affected symbols:\n\nsrc/a.ts\n  function    load:1\n  function    run:5\n  function    main:9\n' ;;
    \\esac
    \\exit 0
    \\
;

const Run = struct {
    alloc: std.mem.Allocator,
    io: std.Io,
    pty: helpers.Pty,
    server: std.process.Child,
    cg_log: []const u8,
    bodies: []const u8,
    proj: []const u8,

    fn deinit(self: *Run) void {
        self.pty.deinit();
        self.server.kill(self.io);
    }

    fn waitFor(self: *Run, needle: []const u8, ms: i64) !bool {
        const t0 = nowMs(self.io);
        while (nowMs(self.io) - t0 < ms) {
            if (std.mem.indexOf(u8, self.pty.captured.items, needle) != null) return true;
            try self.pty.pump(50);
        }
        return std.mem.indexOf(u8, self.pty.captured.items, needle) != null;
    }

    fn waitLog(self: *Run, needle: []const u8, ms: i64) !bool {
        const t0 = nowMs(self.io);
        while (nowMs(self.io) - t0 < ms) {
            const text = helpers.readFileAlloc(self.alloc, self.cg_log) catch "";
            if (std.mem.indexOf(u8, text, needle) != null) return true;
            try self.pty.pump(100);
        }
        return false;
    }

    fn log(self: *Run) []const u8 {
        return helpers.readFileAlloc(self.alloc, self.cg_log) catch "";
    }
};

fn nowMs(io: std.Io) i64 {
    return @intCast(@divTrunc(std.Io.Timestamp.now(io, .real).nanoseconds, std.time.ns_per_ms));
}

const Project = struct {
    /// Archivos .ts que se generan (pequeños).
    ts_files: usize = 0,
    zig_files: usize = 0,
    /// `codegraph status --json` antes de cualquier build.
    status_json: []const u8 = "{\"initialized\":false}",
    with_codegraph_dir: bool = false,
    with_zg_index: bool = false,
    init_secs: u32 = 0,
    /// Argumentos JSON del Grepy que pide el modelo ("none" = sin tool; una
    /// lista JSON = varios Grepy en la misma respuesta).
    call: []const u8 = "none",
    /// Archivos extra (ruta relativa, contenido).
    files: []const [2][]const u8 = &.{},
    /// `MSWEA_GREPY_ENGINES=classic` (solo zg + codegraph falsos).
    classic: bool = true,
    /// codebase-memory-mcp real, enlazado en el HOME aislado.
    cbm_bin: ?[]const u8 = null,
    /// El proyecto como repo git propio (si no, cuelga del de Thrifty, que
    /// ignora `.zig-cache/`).
    git_init: bool = false,
    /// `MSWEA_GREPY_SHADOW` (los tests de siempre: "0", el sync de siempre
    /// sin importar la memoria libre de la máquina).
    shadow: []const u8 = "0",
    /// Lo que tarda `zg index` (el primer build de concept).
    zg_index_secs: u32 = 0,
};

fn start(alloc: std.mem.Allocator, threaded: *std.Io.Threaded, tmp: *std.testing.TmpDir, port: u16, p: Project) !Run {
    const io = threaded.io();
    const repo = try std.process.currentPathAlloc(io, alloc);
    const dir = try std.fmt.allocPrint(alloc, "{s}/.zig-cache/tmp/{s}", .{ repo, tmp.sub_path[0..] });
    const bin_dir = try std.fmt.allocPrint(alloc, "{s}/bin", .{dir});
    const proj = try std.fmt.allocPrint(alloc, "{s}/proj", .{dir});
    try helpers.makeDir(alloc, bin_dir);
    try helpers.makeDir(alloc, try std.fmt.allocPrint(alloc, "{s}/src", .{proj}));
    var i: usize = 0;
    while (i < p.ts_files) : (i += 1) {
        try helpers.writeFile(alloc, try std.fmt.allocPrint(alloc, "{s}/src/m{d}.ts", .{ proj, i }), "export const x = 1;\n");
    }
    i = 0;
    while (i < p.zig_files) : (i += 1) {
        try helpers.writeFile(alloc, try std.fmt.allocPrint(alloc, "{s}/src/m{d}.zig", .{ proj, i }), "pub fn main() void {}\n");
    }
    for (p.files) |f| {
        const fpath = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ proj, f[0] });
        if (std.fs.path.dirname(fpath)) |d| try helpers.makeDir(alloc, d);
        try helpers.writeFile(alloc, fpath, f[1]);
    }
    if (p.git_init) _ = try helpers.runChild(alloc, &.{ "git", "init", "-q", proj }, null);
    if (p.cbm_bin) |cbm| {
        const tools = try std.fmt.allocPrint(alloc, "{s}/.thrifty/tools/cbm-0.12.1", .{dir});
        try helpers.makeDir(alloc, tools);
        _ = try helpers.runChild(alloc, &.{ "ln", "-s", cbm, try std.fmt.allocPrint(alloc, "{s}/codebase-memory-mcp", .{tools}) }, null);
    }
    if (p.with_codegraph_dir) try helpers.makeDir(alloc, try std.fmt.allocPrint(alloc, "{s}/.codegraph", .{proj}));
    if (p.with_zg_index) {
        try helpers.makeDir(alloc, try std.fmt.allocPrint(alloc, "{s}/.zvec-grep/index.zvec", .{proj}));
        try helpers.writeFile(alloc, try std.fmt.allocPrint(alloc, "{s}/.zvec-grep/manifest.json", .{proj}), "{}");
    }
    const status_path = try std.fmt.allocPrint(alloc, "{s}/status.json", .{dir});
    try helpers.writeFile(alloc, status_path, p.status_json);
    const cg_log = try std.fmt.allocPrint(alloc, "{s}/cg.log", .{dir});
    for ([_][2][]const u8{ .{ "rg", FAKE_RG }, .{ "zg", FAKE_ZG }, .{ "codegraph", FAKE_CODEGRAPH } }) |f| {
        const path = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ bin_dir, f[0] });
        try helpers.writeFile(alloc, path, f[1]);
        _ = try helpers.runChild(alloc, &.{ "chmod", "+x", path }, null);
    }
    const script = try std.fmt.allocPrint(alloc, "{s}/srv.py", .{dir});
    const bodies = try std.fmt.allocPrint(alloc, "{s}/bodies.jsonl", .{dir});
    try helpers.writeFile(alloc, script, SERVER_SCRIPT);
    try helpers.writeFile(alloc, try std.fmt.allocPrint(alloc, "{s}/mini.yaml", .{dir}), MINI_CONFIG);
    const port_str = try std.fmt.allocPrint(alloc, "{d}", .{port});
    var server = try std.process.spawn(io, .{
        .argv = &.{ "python3", script, port_str, bodies, p.call },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    errdefer server.kill(io);
    const base = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}", .{port});
    var ready = false;
    var tries: usize = 0;
    while (tries < 200 and !ready) : (tries += 1) {
        if (miniswe.httpclient.get(alloc, try std.fmt.allocPrint(alloc, "{s}/ok", .{base}), .{})) |r| {
            ready = r.status == 200;
        } else |_| std.Io.sleep(io, std.Io.Duration.fromMilliseconds(50), .awake) catch {};
    }
    if (!ready) return error.ServerNotReady;
    var env = try helpers.makeEnv(alloc, &.{
        .{ "PATH", try std.fmt.allocPrint(alloc, "{s}:/usr/bin:/bin", .{bin_dir}) },
        .{ "TMPDIR", "/tmp" },
        .{ "HOME", dir },
        .{ "MSWEA_CONFIG_DIR", dir },
        .{ "MSWEA_GLOBAL_CONFIG_DIR", dir },
        .{ "MSWEA_SILENT_STARTUP", "1" },
        .{ "MSWEA_CONFIGURED", "true" },
        .{ "MSWEA_GREPY_ENGINES", if (p.classic) "classic" else "" },
        .{ "MSWEA_GREPY_SHADOW", p.shadow },
        .{ "ZG_INDEX_SECS", try std.fmt.allocPrint(alloc, "{d}", .{p.zg_index_secs}) },
        .{ "OPENAI_API_KEY", "fake-key" },
        .{ "OPENAI_API_BASE", base },
        .{ "CG_LOG", cg_log },
        .{ "CG_STATUS", status_path },
        .{ "CG_INIT_SECS", try std.fmt.allocPrint(alloc, "{d}", .{p.init_secs}) },
    });
    const bin = try std.fmt.allocPrint(alloc, "{s}/zig-out/bin/mini-tui", .{repo});
    const pty = try helpers.spawnPty(alloc, io, &.{ bin, "--model", "openai/fake-lifecycle", "arranca" }, &env, proj, 40, 120);
    return .{ .alloc = alloc, .io = io, .pty = pty, .server = server, .cg_log = cg_log, .bodies = bodies, .proj = proj };
}

extern "c" fn write(fd: c_int, buf: [*]const u8, n: usize) isize;

fn answerCpr(r: *Run) void {
    const cpr = "\x1b[1;1R";
    if (std.mem.indexOf(u8, r.pty.captured.items, "\x1b[6n") != null) _ = write(r.pty.master, cpr.ptr, cpr.len);
}

test "e2e: primera vez en un repo grande, la TUI abre sin esperar el build y el build termina" {
    if (!supports_pty) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var r = try start(alloc, &threaded, &tmp, 21094, .{ .ts_files = 3100, .init_secs = 4 });
    defer r.deinit();

    if (!try r.waitFor("/help", 15_000)) {
        std.debug.print("\n--- capturado:\n{s}\n", .{r.pty.captured.items});
        return error.TuiNotReady;
    }
    // La TUI ya abrió y el init (4 s) todavía no terminó: no bloqueó.
    try std.testing.expect(std.mem.indexOf(u8, r.log(), "init-done") == null);
    try std.testing.expect(std.mem.indexOf(u8, r.pty.captured.items, "first run here (3100 files)") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.pty.captured.items, "a few seconds") == null);
    answerCpr(&r);
    // El build de fondo corre y termina (con DO_NOT_TRACK).
    try std.testing.expect(try r.waitLog("init-done", 20_000));
    try std.testing.expect(std.mem.indexOf(u8, r.log(), "init -y DNT=1") != null);
}

test "e2e: índice viejo, se avisa cuánto y se sincroniza en segundo plano; graph lleva DO_NOT_TRACK" {
    if (!supports_pty) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var r = try start(alloc, &threaded, &tmp, 21095, .{
        .ts_files = 5,
        .with_codegraph_dir = true,
        .with_zg_index = true,
        .status_json = "{\"initialized\":true,\"fileCount\":12612,\"nodeCount\":205290,\"pendingChanges\":{\"added\":2222,\"modified\":2124,\"removed\":38},\"index\":{\"state\":\"complete\",\"pendingRefs\":0}}",
        .call = "{\"query\":\"load\",\"mode\":\"graph\",\"graph_op\":\"impact\"}",
    });
    defer r.deinit();

    if (!try r.waitFor("/help", 15_000)) {
        std.debug.print("\n--- capturado:\n{s}\n", .{r.pty.captured.items});
        return error.TuiNotReady;
    }
    try std.testing.expect(std.mem.indexOf(u8, r.pty.captured.items, "has 4384 changed files since its last index; refreshing in the background") != null);
    answerCpr(&r);
    try std.testing.expect(try r.waitLog("sync-done", 20_000));
    try std.testing.expect(try r.waitFor("FIN-LIFECYCLE", 20_000));
    // La consulta del modelo (no solo el preflight) llegó con DO_NOT_TRACK.
    try std.testing.expect(std.mem.indexOf(u8, r.log(), "impact load DNT=1") != null);
    // Y el modelo supo que el grafo estaba viejo o refrescándose.
    const sent = try helpers.readFileAlloc(alloc, r.bodies);
    const noted = std.mem.indexOf(u8, sent, "[Grepy: the code graph has not indexed recent changes yet") != null or
        std.mem.indexOf(u8, sent, "[Grepy: the code graph is refreshing") != null;
    if (!noted) std.debug.print("\n--- enviado al modelo:\n{s}\n", .{sent});
    try std.testing.expect(noted);
}

test "e2e: base de codegraph corrupta, se mueve a un lado y se reconstruye (antes no arrancaba)" {
    if (!supports_pty) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var r = try start(alloc, &threaded, &tmp, 21096, .{
        .ts_files = 5,
        .with_codegraph_dir = true,
        .with_zg_index = true,
        .status_json = "Error: file is not a database\nnot a SQLite database",
    });
    defer r.deinit();

    if (!try r.waitFor("/help", 15_000)) {
        std.debug.print("\n--- capturado:\n{s}\n", .{r.pty.captured.items});
        return error.TuiNotReady;
    }
    try std.testing.expect(std.mem.indexOf(u8, r.pty.captured.items, "unsupported language") == null);
    answerCpr(&r);
    try std.testing.expect(try r.waitLog("init-done", 20_000));
    // La base vieja quedó a un lado, no borrada.
    var dir = try std.Io.Dir.cwd().openDir(threaded.io(), r.proj, .{ .iterate = true });
    defer dir.close(threaded.io());
    var it = dir.iterate();
    var moved = false;
    while (try it.next(threaded.io())) |e| {
        if (std.mem.startsWith(u8, e.name, ".codegraph.corrupt-")) moved = true;
    }
    try std.testing.expect(moved);
}

test "e2e: repo Zig, Grepy arranca y graph dice que no hay grafo (antes no arrancaba)" {
    if (!supports_pty) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var r = try start(alloc, &threaded, &tmp, 21097, .{
        .zig_files = 4,
        .with_zg_index = true,
        .status_json = "ℹ Project: x\n⚠ Not initialized\n",
        .call = "{\"query\":\"main\",\"mode\":\"graph\",\"graph_op\":\"callers\"}",
    });
    defer r.deinit();

    if (!try r.waitFor("/help", 15_000)) {
        std.debug.print("\n--- capturado:\n{s}\n", .{r.pty.captured.items});
        return error.TuiNotReady;
    }
    try std.testing.expect(std.mem.indexOf(u8, r.pty.captured.items, "unsupported language") == null);
    answerCpr(&r);
    try std.testing.expect(try r.waitFor("FIN-LIFECYCLE", 20_000));
    const sent = try helpers.readFileAlloc(alloc, r.bodies);
    try std.testing.expect(std.mem.indexOf(u8, sent, "there is no code graph for this project") != null);
    // Nada de init sobre un repo sin código que codegraph entienda.
    try std.testing.expect(std.mem.indexOf(u8, r.log(), "init -y") == null);
}

/// codebase-memory-mcp real: `THRIFTY_E2E_CBM`, o el que Thrifty instala en
/// el HOME del usuario. null si no hay (la e2e se salta).
fn realCbm(alloc: std.mem.Allocator) !?[]const u8 {
    if (std.c.getenv("THRIFTY_E2E_CBM")) |p| {
        const path = std.mem.span(p);
        if (path.len > 0 and miniswe.fsutil.fileExists(alloc, path)) return path;
    }
    const home = std.mem.span(std.c.getenv("HOME") orelse return null);
    const path = try std.fmt.allocPrint(alloc, "{s}/.thrifty/tools/cbm-0.12.1/codebase-memory-mcp", .{home});
    return if (miniswe.fsutil.fileExists(alloc, path)) path else null;
}

const STORE_ZIG =
    \\pub fn save(x: u8) u8 {
    \\    return x + 1;
    \\}
    \\
    \\test "save suma" {
    \\    _ = save(1);
    \\}
    \\
;
const APP_ZIG =
    \\const store = @import("store.zig");
    \\
    \\pub fn run() u8 {
    \\    return store.save(1);
    \\}
    \\
;
const STORE_TEST_ZIG =
    \\const std = @import("std");
    \\const app = @import("../src/app.zig");
    \\
    \\test "run guarda" {
    \\    try std.testing.expectEqual(@as(u8, 2), app.run());
    \\}
    \\
;

test "e2e: repo Zig con cbm real, callers y affected salen de codebase-memory-mcp" {
    if (!supports_pty) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const cbm = (try realCbm(alloc)) orelse return error.SkipZigTest;
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var r = try start(alloc, &threaded, &tmp, 21091, .{
        .files = &.{ .{ "src/store.zig", STORE_ZIG }, .{ "src/app.zig", APP_ZIG }, .{ "tests/store_test.zig", STORE_TEST_ZIG } },
        .with_zg_index = true,
        .git_init = true,
        .classic = false,
        .cbm_bin = cbm,
        .status_json = "ℹ Project: x\n⚠ Not initialized\n",
        .call = "[{\"query\":\"save\",\"mode\":\"graph\",\"graph_op\":\"callers\"},{\"query\":\"src/store.zig\",\"mode\":\"graph\",\"graph_op\":\"affected\"}]",
    });
    defer r.deinit();

    if (!try r.waitFor("/help", 60_000)) {
        std.debug.print("\n--- capturado:\n{s}\n", .{r.pty.captured.items});
        return error.TuiNotReady;
    }
    // Nada de ofrecer instalar: el cbm del HOME aislado ya está. Y aunque
    // zg ya tenía índice, cbm (nuevo) se construye ANTES de abrir: la primera
    // pregunta no recibe "still being built".
    try std.testing.expect(std.mem.indexOf(u8, r.pty.captured.items, "Install now?") == null);
    try std.testing.expect(std.mem.indexOf(u8, r.pty.captured.items, "Grepy index ready") != null);
    answerCpr(&r);
    if (!try r.waitFor("FIN-LIFECYCLE", 60_000)) {
        std.debug.print("\n--- capturado:\n{s}\n", .{r.pty.captured.items});
        return error.NoFinalAnswer;
    }
    const sent = try helpers.readFileAlloc(alloc, r.bodies);
    const want = [_][]const u8{
        // callers: la tabla de cbm con la forma de codegraph (el test
        // interno también llama).
        "2 callers of save:",
        "src/app.zig:3  run (Function)",
        "src/store.zig:5  save suma (Function)",
        // affected: el archivo pedido, el test de tests/ y los propios.
        "Affected test files (1)",
        "their code reaches src/store.zig within 3 calls (codebase-memory-mcp)",
        "tests/store_test.zig",
        "src/store.zig also has its own tests inside the file.",
        "1 other file depends on it: src/app.zig.",
    };
    for (want) |w| {
        if (std.mem.indexOf(u8, sent, w) == null) {
            std.debug.print("\n--- falta «{s}» en lo enviado al modelo:\n{s}\n", .{ w, sent });
            return error.TestExpectedContains;
        }
    }
    try std.testing.expect(std.mem.indexOf(u8, sent, "there is no code graph for this project") == null);
    try std.testing.expect(std.mem.indexOf(u8, sent, "still being built") == null);
    try std.testing.expect(std.mem.indexOf(u8, sent, "rows:") == null);
}

test "e2e: índice muy viejo con memoria de sobra, rebuild en sombra y rename (sin sync)" {
    if (!supports_pty) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var r = try start(alloc, &threaded, &tmp, 21092, .{
        .ts_files = 5,
        .with_codegraph_dir = true,
        .with_zg_index = true,
        .shadow = "1",
        .init_secs = 1,
        .status_json = "{\"initialized\":true,\"fileCount\":12612,\"nodeCount\":205290,\"pendingChanges\":{\"added\":2222,\"modified\":2124,\"removed\":38},\"index\":{\"state\":\"complete\",\"pendingRefs\":0}}",
    });
    defer r.deinit();

    if (!try r.waitFor("/help", 15_000)) {
        std.debug.print("\n--- capturado:\n{s}\n", .{r.pty.captured.items});
        return error.TuiNotReady;
    }
    answerCpr(&r);
    // El init va a la carpeta de sombra; el índice viejo no se toca hasta el rename.
    try std.testing.expect(try r.waitLog("init-done dir=.codegraph-shadow", 20_000));
    const ready = try std.fmt.allocPrint(alloc, "{s}/.codegraph/ready", .{r.proj});
    const shadow = try std.fmt.allocPrint(alloc, "{s}/.codegraph-shadow", .{r.proj});
    var waited: usize = 0;
    while (!miniswe.fsutil.fileExists(alloc, ready) and waited < 10_000) : (waited += 100) try r.pty.pump(100);
    try std.testing.expect(miniswe.fsutil.fileExists(alloc, ready));
    try std.testing.expect(!miniswe.fsutil.fileExists(alloc, shadow));
    // Ni sync ni restos del índice viejo.
    try std.testing.expect(std.mem.indexOf(u8, r.log(), "sync -q") == null);
    var dir = try std.Io.Dir.cwd().openDir(threaded.io(), r.proj, .{ .iterate = true });
    defer dir.close(threaded.io());
    var it = dir.iterate();
    while (try it.next(threaded.io())) |e| try std.testing.expect(!std.mem.startsWith(u8, e.name, ".codegraph.old-"));
}

test "e2e: concept durante el primer build espera al índice y contesta con él (antes, el respaldo de texto)" {
    if (!supports_pty) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var r = try start(alloc, &threaded, &tmp, 21093, .{
        .ts_files = 3100,
        .zg_index_secs = 3,
        .call = "{\"query\":\"where does the client retry requests with backoff\",\"mode\":\"concept\"}",
    });
    defer r.deinit();

    if (!try r.waitFor("/help", 15_000)) {
        std.debug.print("\n--- capturado:\n{s}\n", .{r.pty.captured.items});
        return error.TuiNotReady;
    }
    answerCpr(&r);
    if (!try r.waitFor("FIN-LIFECYCLE", 40_000)) {
        std.debug.print("\n--- capturado:\n{s}\n", .{r.pty.captured.items});
        return error.NoFinalAnswer;
    }
    const sent = try helpers.readFileAlloc(alloc, r.bodies);
    const want = [_][]const u8{ "ZG-RESULT src/m1.ts:1", "[Grepy: waited " };
    for (want) |w| {
        if (std.mem.indexOf(u8, sent, w) == null) {
            std.debug.print("\n--- falta «{s}» en lo enviado al modelo:\n{s}\n", .{ w, sent });
            return error.TestExpectedContains;
        }
    }
    try std.testing.expect(std.mem.indexOf(u8, sent, "still being built") == null);
    try std.testing.expect(std.mem.indexOf(u8, r.log(), "zg index") != null);
}
