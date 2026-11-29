//! Binario mini-tui: el cascarón TUI de fx alojando al agente de Thrifty.
//! El cascarón (raw mode, decoder, event loop, frames) viene del árbol
//! tui/ portado de fx; el huésped es un paso del agente por submit.
const std = @import("std");
const miniswe = @import("miniswe");
const cli = miniswe.run.cli;
const tui = miniswe.tui;
const litellm = miniswe.models.litellm;

const HELP =
    "Usage: thrifty [OPTIONS]   (binario: mini-tui)\n" ++
    "       thrifty [OPTIONS] [PROMPT]\n" ++
    "       thrifty sessions [--all] [-n N]\n" ++
    "       thrifty sessions rm <id|prefijo>\n" ++
    "       thrifty sessions export <id|prefijo> [--json] [RUTA]\n" ++
    "       thrifty sessions prune [--all] [--days N] [--keep N] [--dry-run]\n" ++
    "\n" ++
    "  Thrifty: cascarón TUI (fx) con el agente de mini-swe-agent.\n" ++
    "  Requiere un TTY real en stdin.\n" ++
    "\n" ++
    "Options:\n" ++
    "  --version            Muestra la versión y sale\n" ++
    "  -m, --model TEXT     Modelo (default: MSWEA_MODEL_NAME)\n" ++
    "  -c, --continue       Restaura la sesión más reciente de este directorio\n" ++
    "  -r, --resume [ID]    Restaura la sesión ID (o un prefijo único);\n" ++
    "                       sin ID abre la lista para elegir\n" ++
    "  --yolo               Full access: ningún comando pide confirmación\n" ++
    "                       (ni rm -rf, git push --force, sudo…) y Grepy se\n" ++
    "                       instala sin preguntar (default; alias: --full-access).\n" ++
    "                       --no-yolo lo apaga; en sesión, /yolo [on|off] lo cambia\n" ++
    "  --multitask          Las lecturas de un mismo paso corren en paralelo\n" ++
    "                       (default; lo que escribe va solo y en orden)\n" ++
    "  --no-multitask       Todo en serie. También THRIFTY_MULTITASK=0 o\n" ++
    "                       agent.multitask: false en el mini.yaml\n" ++
    "  --help\n" ++
    "\n  PROMPT               Pregunta inicial: se envía cuando la TUI queda lista\n" ++
    "\n" ++
    "Sessions:\n" ++
    "  sessions             Lista las sesiones de este directorio (id, edad, turnos, título)\n" ++
    "    --all, -a          ...de todos los directorios\n" ++
    "    -n, --limit N      Cuántas mostrar (default 20)\n" ++
    "  sessions rm          Borra una sesión (respeta el candado si está abierta)\n" ++
    "  sessions export      Exporta una sesión como markdown (o --json) a RUTA/stdout\n" ++
    "  sessions prune       Borra por edad y/o conserva las N más recientes\n" ++
    "    --days N           Solo sesiones sin actualizar hace N días o más\n" ++
    "    --keep N           Conserva las N más recientes del scope\n" ++
    "    --dry-run          Solo reporta lo que borraría\n" ++
    "\n" ++
    "  Cada sesión se guarda paso a paso en ~/.thrifty/sessions/sessions.db\n" ++
    "  (THRIFTY_SESSIONS_DIR la cambia de lugar).\n" ++
    "\n" ++
    "Esperas y reintentos:\n" ++
    "  Los comandos del modelo no tienen límite de tiempo (sleep, builds y tests\n" ++
    "  largos terminan normal; Esc los corta). environment.tui_timeout: N en el\n" ++
    "  mini.yaml les pone un tope de N s.\n" ++
    "  THRIFTY_HTTP_TIMEOUT          s sin recibir nada del modelo antes de cortar (600)\n" ++
    "  THRIFTY_HTTP_TOTAL_TIMEOUT    tope total de una respuesta (3600; 0 = sin tope)\n" ++
    "  THRIFTY_AUTO_RETRY_WINDOW     tras un fallo transitorio (timeout, conexión, 5xx)\n" ++
    "                                la TUI reintenta el paso sola durante N s (28800 = 8 h;\n" ++
    "                                0 = apagado). Esc cancela la espera\n" ++
    "  THRIFTY_AUTO_RETRY_BASE_DELAY espera base entre reintentos: ×1, ×2, ×4, ×8, ×20 (15)\n";

/// Directorio del historial: THRIFTY_SESSIONS_DIR, o ~/.thrifty/sessions.
/// Sin HOME no hay historial: nunca se escribe en el directorio de trabajo.
fn sessionsDir(a: std.mem.Allocator, env: anytype) !?[]const u8 {
    if (env.get("THRIFTY_SESSIONS_DIR")) |dir| {
        if (dir.len > 0) return dir;
    }
    const home = env.get("HOME") orelse return null;
    if (home.len == 0) return null;
    return try std.fmt.allocPrint(a, "{s}/.thrifty/sessions", .{home});
}

/// `TX_THEME=light|dark` fija el tema sin preguntarle al terminal (como fx).
/// Se lee del entorno del proceso (incluye el .env global): el getenv del io
/// de la TUI no tiene entorno instalado en el binario y la ignoraba.
fn themeOverride(env: anytype) ?bool {
    const value = env.get("TX_THEME") orelse return null;
    if (std.ascii.eqlIgnoreCase(value, "light")) return true;
    if (std.ascii.eqlIgnoreCase(value, "dark")) return false;
    return null;
}

/// `thrifty sessions ...`: lista, borra o poda el historial; sale sin TUI.
fn runSessionsCommand(a: std.mem.Allocator, io: *cli.CliIo, env: anytype, args: []const []const u8) !u8 {
    if (args.len > 0 and (std.mem.eql(u8, args[0], "rm") or std.mem.eql(u8, args[0], "remove"))) {
        return runSessionsRemove(a, io, env, args[1..]);
    }
    if (args.len > 0 and std.mem.eql(u8, args[0], "prune")) {
        return runSessionsPrune(a, io, env, args[1..]);
    }
    if (args.len > 0 and std.mem.eql(u8, args[0], "export")) {
        return runSessionsExport(a, io, env, args[1..]);
    }
    return runSessionsList(a, io, env, args);
}

fn openSessionsStore(a: std.mem.Allocator, env: anytype) !?tui.session_history.Store {
    const dir = (try sessionsDir(a, env)) orelse {
        std.debug.print("Error: sin HOME ni THRIFTY_SESSIONS_DIR no hay historial de sesiones\n", .{});
        return null;
    };
    var store = tui.session_history.Store.open(a, dir) catch |err| {
        std.debug.print("Error: no se pudo abrir el historial de sesiones ({s})\n", .{@errorName(err)});
        return null;
    };
    _ = store.importLegacyJson(a) catch 0;
    return store;
}

fn runSessionsList(a: std.mem.Allocator, io: *cli.CliIo, env: anytype, args: []const []const u8) !u8 {
    var all = false;
    var limit: usize = 20;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--all") or std.mem.eql(u8, arg, "-a")) {
            all = true;
        } else if (std.mem.eql(u8, arg, "-n") or std.mem.eql(u8, arg, "--limit")) {
            if (i + 1 >= args.len) {
                std.debug.print("Error: {s} espera un número (por ejemplo: {s} 50)\n", .{ arg, arg });
                return 2;
            }
            i += 1;
            limit = std.fmt.parseInt(usize, args[i], 10) catch {
                std.debug.print("Error: -n espera un número: {s}\n", .{args[i]});
                return 2;
            };
        } else if (std.mem.startsWith(u8, arg, "--limit=") or std.mem.startsWith(u8, arg, "-n=")) {
            const value = arg[std.mem.indexOfScalar(u8, arg, '=').? + 1 ..];
            limit = std.fmt.parseInt(usize, value, 10) catch {
                std.debug.print("Error: {s} espera un número: {s}\n", .{ arg, value });
                return 2;
            };
        } else {
            std.debug.print("Error: No such option: {s}\n", .{arg});
            return 2;
        }
    }
    var maybe_store = try openSessionsStore(a, env);
    if (maybe_store == null) return 1;
    var store = &maybe_store.?;
    defer store.close(a);
    const cwd = try miniswe.fsutil.getCwd(a);
    const scope: ?[]const u8 = if (all) null else cwd;
    const metas = try store.listRecent(a, .{ .cwd = scope, .limit = limit });
    const text = try tui.session_list.render(a, metas, .{
        .cwd = cwd,
        .all = all,
        .total = try store.count(scope),
        .now_ms = tui.app.ThriftyApp.nowMillisForTesting(),
        .home = env.get("HOME"),
    });
    io.write(text);
    return 0;
}

fn runSessionsRemove(a: std.mem.Allocator, io: *cli.CliIo, env: anytype, args: []const []const u8) !u8 {
    const query: []const u8 = if (args.len == 1 and args[0].len > 0)
        args[0]
    else if (args.len == 2 and std.mem.eql(u8, args[0], "--") and args[1].len > 0)
        args[1]
    else {
        std.debug.print("Usage: thrifty sessions rm <id|prefijo>\n", .{});
        return 2;
    };
    var maybe_store = try openSessionsStore(a, env);
    if (maybe_store == null) return 1;
    var store = &maybe_store.?;
    defer store.close(a);
    const id = switch (try store.resolve(a, query)) {
        .found => |found| found,
        .none => {
            std.debug.print("Error: no hay ninguna sesión «{s}».\n", .{query});
            return 1;
        },
        .ambiguous => |n| {
            std.debug.print("Error: «{s}» coincide con {d} sesiones; escribe más caracteres del id.\n", .{ query, n });
            return 1;
        },
    };
    defer a.free(id);
    store.remove(a, id) catch |err| {
        if (err == error.SessionLocked) {
            std.debug.print("Error: la sesión {s} está abierta en otra terminal; ciérrala antes de borrarla.\n", .{id});
        } else {
            std.debug.print("Error: no se pudo borrar la sesión {s} ({s}).\n", .{ id, @errorName(err) });
        }
        return 1;
    };
    io.print("Sesión {s} borrada.\n", .{id});
    return 0;
}

fn runSessionsPrune(a: std.mem.Allocator, io: *cli.CliIo, env: anytype, args: []const []const u8) !u8 {
    var all = false;
    var days: ?u32 = null;
    var keep: ?usize = null;
    var dry_run = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--all") or std.mem.eql(u8, arg, "-a")) {
            all = true;
        } else if (std.mem.eql(u8, arg, "--dry-run")) {
            dry_run = true;
        } else if (std.mem.eql(u8, arg, "--days")) {
            if (i + 1 >= args.len) return 2;
            i += 1;
            days = std.fmt.parseInt(u32, args[i], 10) catch {
                std.debug.print("Error: --days espera un número: {s}\n", .{args[i]});
                return 2;
            };
        } else if (std.mem.startsWith(u8, arg, "--days=")) {
            const val = arg["--days=".len..];
            days = std.fmt.parseInt(u32, val, 10) catch {
                std.debug.print("Error: --days espera un número: {s}\n", .{val});
                return 2;
            };
        } else if (std.mem.eql(u8, arg, "--keep")) {
            if (i + 1 >= args.len) return 2;
            i += 1;
            keep = std.fmt.parseInt(usize, args[i], 10) catch {
                std.debug.print("Error: --keep espera un número: {s}\n", .{args[i]});
                return 2;
            };
        } else if (std.mem.startsWith(u8, arg, "--keep=")) {
            const val = arg["--keep=".len..];
            keep = std.fmt.parseInt(usize, val, 10) catch {
                std.debug.print("Error: --keep espera un número: {s}\n", .{val});
                return 2;
            };
        } else {
            std.debug.print("Error: No such option: {s}\n", .{arg});
            return 2;
        }
    }
    if (days == null and keep == null) {
        std.debug.print("Error: prune necesita --days N y/o --keep N.\n", .{});
        return 2;
    }
    var maybe_store = try openSessionsStore(a, env);
    if (maybe_store == null) return 1;
    var store = &maybe_store.?;
    defer store.close(a);
    const cwd = try miniswe.fsutil.getCwd(a);
    const report = store.prune(a, .{
        .cwd = if (all) null else cwd,
        .older_than_days = days,
        .keep = keep,
        .dry_run = dry_run,
    }) catch |err| {
        std.debug.print("Error: no se pudo podar el historial ({s}).\n", .{@errorName(err)});
        return 1;
    };
    io.print(
        "Sesiones {s}: {d} consideradas, {d} {s}, {d} abiertas y sin tocar.\n",
        .{ if (all) "de todos los directorios" else "de este directorio", report.considered, report.removed, if (dry_run) "a borrar" else "borradas", report.skipped_locked },
    );
    return 0;
}

fn safeExportText(alloc: std.mem.Allocator, text: []const u8) ![]const u8 {
    var needs = false;
    for (text) |byte| needs = needs or byte == 0x1b or (byte < 0x20 and byte != '\n' and byte != '\t') or byte == 0x7f;
    if (!needs) return text;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    for (text) |byte| {
        if (byte == 0x1b) {
            try out.appendSlice(alloc, "\\x1b");
        } else if (byte == 0x7f) {
            try out.appendSlice(alloc, "\\x7f");
        } else if (byte < 0x20 and byte != '\n' and byte != '\t') {
            var buf: [4]u8 = undefined;
            try out.appendSlice(alloc, std.fmt.bufPrint(&buf, "\\x{x:0>2}", .{byte}) catch "?");
        } else {
            try out.append(alloc, byte);
        }
    }
    return out.toOwnedSlice(alloc);
}

fn runSessionsExport(a: std.mem.Allocator, io: *cli.CliIo, env: anytype, args: []const []const u8) !u8 {
    var as_json = false;
    var positional: std.ArrayList([]const u8) = .empty;
    defer positional.deinit(a);
    for (args) |arg| {
        if (std.mem.eql(u8, arg, "--json")) {
            as_json = true;
        } else if (arg.len > 0 and arg[0] == '-') {
            std.debug.print("Error: opción desconocida para sessions export: {s}\n", .{arg});
            return 2;
        } else {
            try positional.append(a, arg);
        }
    }
    if (positional.items.len < 1 or positional.items.len > 2) {
        std.debug.print("Usage: thrifty sessions export <id|prefijo> [--json] [RUTA]\n", .{});
        return 2;
    }

    var maybe_store = try openSessionsStore(a, env);
    if (maybe_store == null) return 1;
    var store = &maybe_store.?;
    defer store.close(a);
    const id = switch (try store.resolve(a, positional.items[0])) {
        .found => |found| found,
        .none => {
            std.debug.print("Error: no hay ninguna sesión «{s}».\n", .{positional.items[0]});
            return 1;
        },
        .ambiguous => |n| {
            std.debug.print("Error: «{s}» coincide con {d} sesiones; escribe más caracteres del id.\n", .{ positional.items[0], n });
            return 1;
        },
    };
    defer a.free(id);
    var loaded = (try store.load(a, id)) orelse {
        std.debug.print("Error: la sesión {s} desapareció al exportarla.\n", .{id});
        return 1;
    };
    defer loaded.deinit(a);

    const bytes = if (as_json) try sessionJsonExport(a, loaded) else try sessionMarkdownExport(a, loaded);
    defer a.free(bytes);
    if (positional.items.len == 2) {
        miniswe.fsutil.writeFile(a, positional.items[1], bytes) catch |err| {
            std.debug.print("Error: no se pudo escribir {s} ({s}).\n", .{ positional.items[1], @errorName(err) });
            return 1;
        };
    } else {
        io.write(bytes);
    }
    return 0;
}

fn sessionJsonExport(a: std.mem.Allocator, loaded: tui.session_history.Loaded) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    const w = &out.writer;
    try w.writeAll("{\"id\":");
    try std.json.Stringify.encodeJsonString(loaded.meta.id, .{}, w);
    try w.writeAll(",\"cwd\":");
    try std.json.Stringify.encodeJsonString(loaded.meta.cwd, .{}, w);
    if (loaded.meta.title) |title| {
        try w.writeAll(",\"title\":");
        try std.json.Stringify.encodeJsonString(title, .{}, w);
    }
    try w.writeAll(",\"model\":");
    try std.json.Stringify.encodeJsonString(loaded.meta.model, .{}, w);
    try w.writeAll(",\"effort\":");
    try std.json.Stringify.encodeJsonString(loaded.meta.effort, .{}, w);
    try w.print(",\"created_at_ms\":{d},\"updated_at_ms\":{d},\"message_count\":{d},\"user_turns\":{d}", .{
        loaded.meta.created_at_ms,
        loaded.meta.updated_at_ms,
        loaded.meta.message_count,
        loaded.meta.user_turns,
    });
    if (loaded.compaction) |compaction| {
        try w.writeAll(",\"compaction\":");
        try std.json.Stringify.encodeJsonString(compaction, .{}, w);
    }
    try w.writeAll(",\"messages\":[");
    for (loaded.bodies, 0..) |body, index| {
        if (index > 0) try w.writeAll(",");
        var scanner = std.json.Scanner.initCompleteInput(a, body);
        defer scanner.deinit();
        const valid_json = blk: {
            while (true) {
                const tok = scanner.next() catch break :blk false;
                if (tok == .end_of_document) break :blk true;
            }
        };
        if (valid_json and body.len > 0) {
            try w.writeAll(body);
        } else {
            try std.json.Stringify.encodeJsonString(body, .{}, w);
        }
    }
    try w.writeAll("]}\n");
    return out.toOwnedSlice();
}

fn appendSafeExport(a: std.mem.Allocator, out: *std.ArrayList(u8), text: []const u8) !void {
    const safe = try safeExportText(a, text);
    defer if (safe.ptr != text.ptr) a.free(safe);
    try out.appendSlice(a, safe);
}

fn sessionMarkdownExport(a: std.mem.Allocator, loaded: tui.session_history.Loaded) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    try out.appendSlice(a, "# Thrifty session ");
    try appendSafeExport(a, &out, loaded.meta.id);
    try out.appendSlice(a, "\n\n- workspace: `");
    try appendSafeExport(a, &out, loaded.meta.cwd);
    try out.appendSlice(a, "`\n- model: `");
    try appendSafeExport(a, &out, loaded.meta.model);
    try out.appendSlice(a, "`\n- effort: `");
    try appendSafeExport(a, &out, loaded.meta.effort);
    try out.print(a, "`\n- turns: {d}\n\n", .{loaded.meta.user_turns});
    if (loaded.compaction) |compaction| {
        try out.appendSlice(a, "## Contexto compactado\n\n```json\n");
        try appendSafeExport(a, &out, compaction);
        try out.appendSlice(a, "\n```\n\n");
    }
    for (loaded.bodies) |body| {
        const value = std.json.parseFromSliceLeaky(std.json.Value, a, body, .{}) catch {
            try out.appendSlice(a, "```json\n");
            try appendSafeExport(a, &out, body);
            try out.appendSlice(a, "\n```\n\n");
            continue;
        };
        const role_value = if (value == .object) value.object.get("role") else null;
        const role = if (role_value) |role| (if (role == .string) role.string else "message") else "message";
        const content_value = if (value == .object) value.object.get("content") else null;
        const content = content_value orelse @as(std.json.Value, .null);
        try out.appendSlice(a, "## ");
        try appendSafeExport(a, &out, role);
        try out.appendSlice(a, "\n\n");
        if (content == .string) {
            try appendSafeExport(a, &out, content.string);
            try out.appendSlice(a, "\n\n");
        } else {
            try out.appendSlice(a, "```json\n");
            try appendSafeExport(a, &out, body);
            try out.appendSlice(a, "\n```\n\n");
        }
    }
    return out.toOwnedSlice(a);
}

fn panicHandler(msg: []const u8, first_trace_addr: ?usize) noreturn {
    tui.exit_guard.restoreAbnormal();
    std.debug.defaultPanic(msg, first_trace_addr);
}

pub const panic = std.debug.FullPanic(panicHandler);

fn warnIfProxyModelRequest(
    alloc: std.mem.Allocator,
    model_name: []const u8,
    model_cfg: std.json.Value,
    env: *const std.process.Environ.Map,
) !void {
    var base: ?[]const u8 = null;
    if (model_cfg == .object) {
        for ([_][]const u8{ "api_base", "base_url" }) |key| {
            const value = model_cfg.object.get(key) orelse continue;
            if (value == .string and value.string.len > 0) {
                base = value.string;
                break;
            }
        }
        if (base == null) {
            if (model_cfg.object.get("model_kwargs")) |kwargs| {
                if (kwargs == .object) {
                    for ([_][]const u8{ "api_base", "base_url" }) |key| {
                        const value = kwargs.object.get(key) orelse continue;
                        if (value == .string and value.string.len > 0) {
                            base = value.string;
                            break;
                        }
                    }
                }
            }
        }
    }
    const effective_base = base orelse litellm.providerBaseUrl(model_name, @constCast(env));
    const probe_url = try litellm.chatCompletionsUrl(alloc, effective_base);
    const hit = miniswe.httpclient.proxyFor(probe_url, env) orelse return;
    std.debug.print("Warning: {s} is set, but Thrifty does not use proxies yet; model requests go direct.\n", .{hit.var_name});
}

fn validateTemplate(
    alloc: std.mem.Allocator,
    src: []const u8,
    config_path: []const u8,
    key: []const u8,
    samples: []const []const u8,
) !void {
    if (try miniswe.template.check(alloc, src)) |problem| {
        std.debug.print("Error: Thrifty: {s}: {s}: line {d}: {s}\n", .{ config_path, key, problem.line, problem.reason });
        std.debug.print("  {s}\n", .{problem.near});
        return error.InvalidTemplate;
    }
    for (samples) |sample| {
        const vars = std.json.parseFromSliceLeaky(std.json.Value, alloc, sample, .{}) catch return error.InvalidTemplate;
        _ = miniswe.template.render(alloc, src, vars) catch |err| {
            if (err == error.OutOfMemory) return err;
            std.debug.print("Error: Thrifty: {s}: {s}: test render failed: {s}\n", .{ config_path, key, @errorName(err) });
            return error.InvalidTemplate;
        };
    }
}

pub fn main(init: std.process.Init.Minimal) u8 {
    miniswe.procrun.ensureOpenFileLimit();
    const a = std.heap.c_allocator;
    return run(a, init) catch |err| {
        std.debug.print("Error: {s}\n", .{@errorName(err)});
        return 1;
    };
}

fn run(a: std.mem.Allocator, init: std.process.Init.Minimal) !u8 {
    const argv = try cli.collectArgs(a, init.args);

    // --help/-h ANTES de cualquier carga de config global: `env -i mini-tui
    // --help` no debe morir con NoHomeDirectory (PLAN_TUI.md §3.8).
    for (argv[1..]) |s| {
        if (std.mem.eql(u8, s, "--")) break;
        if (std.mem.eql(u8, s, "-h") or std.mem.eql(u8, s, "--help")) {
            const io = try cli.CliIo.init(a);
            io.write(HELP);
            return 0;
        }
        if (std.mem.eql(u8, s, "--version") or std.mem.eql(u8, s, "-v")) {
            const io = try cli.CliIo.init(a);
            io.print("thrifty {s}\n", .{miniswe.version});
            return 0;
        }
    }
    // Señales fatales (TERM, HUP, INT, QUIT) desde el principio: cerrar la
    // pestaña o un Ctrl-C durante el preflight de Grepy también termina los
    // grupos de npm/codegraph/zg; ya en la sesión, además restaura el tty.
    tui.exit_guard.installSignalHandlers();

    const io = try cli.CliIo.init(a);
    var env = try cli.processEnvMap(a);
    const gcf = try miniswe.globalConfigFile(a, &env);
    if (std.fs.path.dirname(gcf)) |gd| miniswe.fsutil.makeDirPath(a, gd) catch {};
    try miniswe.loadGlobalDotenv(a, gcf, &env, false);

    // `thrifty sessions`: listado y salida, sin banner, TTY ni preflight.
    if (argv.len > 1 and std.mem.eql(u8, argv[1], "sessions")) {
        return runSessionsCommand(a, io, &env, argv[2..]);
    }
    if (!miniswe.silentStartup(&env)) {
        io.print("This is mini-swe-agent version {s}.\n", .{miniswe.version});
        io.print("Loading global config from '{s}'\n", .{gcf});
    }

    // Identidad estable de la sesión para el gateway local (cliproxy): ata la
    // afinidad de credencial y la clave de prompt cache entre turnos. Una por
    // proceso; `THRIFTY_CACHE_SESSION` en el entorno tiene prioridad.
    // La clave por proceso es el respaldo: la TUI la reemplaza por la de la
    // sesión (thrifty-<id>) salvo que el usuario haya fijado la suya.
    const user_cache_key = env.get("THRIFTY_CACHE_SESSION") != null;
    if (env.get("THRIFTY_CACHE_SESSION") == null) {
        var seed: [8]u8 = undefined;
        miniswe.fsutil.randomBytes(&seed);
        const cache_seed = try std.fmt.allocPrint(a, "thrifty-{x}", .{&seed});
        env.put("THRIFTY_CACHE_SESSION", cache_seed) catch {};
    }
    // Títulos de paso ("⏺ Read the project memory index"): el modelo describe
    // cada comando. Solo la TUI lo pide; THRIFTY_DESCRIBE_COMMANDS=0 lo apaga.
    if (env.get("THRIFTY_DESCRIBE_COMMANDS") == null) env.put("THRIFTY_DESCRIBE_COMMANDS", "1") catch {};

    var model_name: ?[]const u8 = null;
    var resume_request: ?tui.app.ResumeRequest = null;
    var yolo_override = true;
    // Multitask: --multitask/--no-multitask > THRIFTY_MULTITASK >
    // agent.multitask > encendido. Un valor que no se entiende avisa y no
    // cambia nada (antes "yes" lo apagaba en silencio).
    var multitask_override: ?bool = null;
    if (env.get("THRIFTY_MULTITASK")) |v| {
        multitask_override = tui.parallel_execution.parseSwitch(v);
        if (multitask_override == null) {
            std.debug.print("aviso: THRIFTY_MULTITASK={s} no se entiende (usa on/off, 1/0, true/false); se ignora\n", .{v});
        }
    }
    var initial_prompt: ?[]const u8 = null;
    var after_double_dash = false;
    var i: usize = 1;
    while (i < argv.len) : (i += 1) {
        const s = argv[i];
        if (!after_double_dash and std.mem.eql(u8, s, "--")) {
            after_double_dash = true;
            continue;
        }
        if (after_double_dash) {
            if (initial_prompt != null) {
                io.print("Error: sólo puede haber un PROMPT posicional; usa comillas si contiene espacios\n", .{});
                return 2;
            }
            initial_prompt = s;
            continue;
        }
        if (std.mem.eql(u8, s, "--yolo") or std.mem.eql(u8, s, "--full-access") or std.mem.eql(u8, s, "--yolo=true")) {
            yolo_override = true;
            continue;
        }
        if (std.mem.eql(u8, s, "--no-yolo") or std.mem.eql(u8, s, "--yolo=false")) {
            yolo_override = false;
            continue;
        }
        if (std.mem.eql(u8, s, "--multitask")) {
            multitask_override = true;
            continue;
        }
        if (std.mem.eql(u8, s, "--no-multitask")) {
            multitask_override = false;
            continue;
        }
        if (std.mem.eql(u8, s, "--version") or std.mem.eql(u8, s, "-v")) {
            io.print("thrifty {s}\n", .{miniswe.version});
            return 0;
        }
        if (std.mem.eql(u8, s, "-m") or std.mem.eql(u8, s, "--model")) {
            if (i + 1 >= argv.len) {
                io.print("Error: {s} necesita el nombre del modelo (por ejemplo: {s} zai/glm-5.3-flash)\n", .{ s, s });
                return 2;
            }
            i += 1;
            model_name = argv[i];
            continue;
        }
        if (std.mem.startsWith(u8, s, "--model=")) {
            const value = s["--model=".len..];
            if (value.len == 0) {
                io.print("Error: --model= necesita el nombre del modelo (por ejemplo: --model=zai/glm-5.3-flash)\n", .{});
                return 2;
            }
            model_name = value;
            continue;
        }
        if (std.mem.eql(u8, s, "-c") or std.mem.eql(u8, s, "--continue")) {
            resume_request = .latest;
            continue;
        }
        if (std.mem.eql(u8, s, "-r") or std.mem.eql(u8, s, "--resume")) {
            // El id es opcional: sin él se abre la lista para elegir.
            if (i + 1 < argv.len and argv[i + 1].len > 0 and argv[i + 1][0] != '-') {
                i += 1;
                resume_request = if (std.mem.eql(u8, argv[i], "last")) .latest else .{ .id = argv[i] };
            } else {
                resume_request = .picker;
            }
            continue;
        }
        if (s.len > 0 and s[0] != '-') {
            if (initial_prompt != null) {
                io.print("Error: sólo puede haber un PROMPT posicional; usa comillas si contiene espacios\n", .{});
                return 2;
            }
            initial_prompt = s;
            continue;
        }
        io.print("Error: opción desconocida: {s} · usa --help\n", .{s});
        return 2;
    }

    // Historial de sesiones: se abre una vez antes de la TUI para importar
    // el formato anterior y para que un `-r <id>` mal escrito falle aquí,
    // con el terminal intacto, en vez de dentro de la sesión.
    const sessions_dir = try sessionsDir(a, &env);
    if (sessions_dir) |dir| {
        if (tui.session_history.Store.open(a, dir)) |opened| {
            var store = opened;
            defer store.close(a);
            _ = store.importLegacyJson(a) catch 0;
            if (resume_request) |request| switch (request) {
                .id => |query| switch (try store.resolve(a, query)) {
                    .found => {},
                    .none => {
                        std.debug.print("Error: no hay ninguna sesión «{s}». `thrifty sessions` lista las guardadas.\n", .{query});
                        return 1;
                    },
                    .ambiguous => |n| {
                        std.debug.print("Error: «{s}» coincide con {d} sesiones; escribe más caracteres del id.\n", .{ query, n });
                        return 1;
                    },
                },
                else => {},
            };
        } else |_| {}
    } else if (resume_request != null) {
        std.debug.print("Error: sin HOME ni THRIFTY_SESSIONS_DIR no hay historial de sesiones que restaurar\n", .{});
        return 1;
    }

    // Config pura antes de Grepy y antes de tocar el terminal: una plantilla
    // inválida debe ser un error de arranque legible, no un fallo a mitad de
    // turno ni un terminal a medio restaurar.
    var config_spec: []const u8 = "mini";
    if (env.get("MSWEA_CONFIG_DIR") == null) {
        if (miniswe.globalConfigDir(a, &env)) |gdir| {
            defer a.free(gdir);
            const global_yaml = std.fmt.allocPrint(a, "{s}/mini.yaml", .{gdir}) catch null;
            if (global_yaml) |gy| {
                defer a.free(gy);
                if (miniswe.fsutil.fileExists(a, gy)) {
                    config_spec = try a.dupe(u8, gy);
                } else {
                    config_spec = "builtin:mini.yaml";
                }
            } else {
                config_spec = "builtin:mini.yaml";
            }
        } else |_| {
            config_spec = "builtin:mini.yaml";
        }
    }
    var search_tool = miniswe.models.litellm.parseSearchTool(env.get("MSWEA_SEARCH_TOOL") orelse "grepy");
    const config = miniswe.config.getConfigFromSpec(a, config_spec, &env) catch |err| {
        std.debug.print("Error: no se pudo cargar la configuración {s} ({s}) · revisa el YAML y MSWEA_CONFIG_DIR\n", .{ config_spec, @errorName(err) });
        return 1;
    };
    const empty_obj = std.json.Value{ .object = std.json.ObjectMap.empty };
    var model_cfg = if (config == .object) config.object.get("model") orelse empty_obj else empty_obj;
    if (model_cfg != .object) model_cfg = empty_obj;
    const supports_grepy = miniswe.models.supportsGrepyTool(&model_cfg);
    if (!supports_grepy) search_tool = .bash;
    var model_obj = try model_cfg.object.clone(a);
    if (model_obj.get("cost_tracking") == null) {
        try model_obj.put(a, "cost_tracking", .{ .string = "ignore_errors" });
    }
    const tui_format_err =
        \\Tool call error:
        \\
        \\<error>
        \\{{error}}
        \\</error>
        \\
        \\Please correct the tool call format and arguments.
    ;
    try model_obj.put(a, "format_error_template", .{ .string = tui_format_err });
    model_cfg = .{ .object = model_obj };
    const raw_observation = if (model_cfg == .object) model_cfg.object.get("observation_template") else null;
    const observation_template = if (raw_observation != null and raw_observation.? == .string and raw_observation.?.string.len > 0)
        raw_observation.?.string
    else
        litellm.DEFAULT_OBSERVATION_TEMPLATE;
    validateTemplate(
        a,
        observation_template,
        config_spec,
        "model.observation_template",
        &.{"{\"output\":{\"output\":\"x\",\"returncode\":0,\"exception_info\":\"\"}}"},
    ) catch return 1;
    validateTemplate(
        a,
        tui_format_err,
        config_spec,
        "model.format_error_template",
        &.{
            "{\"error\":\"boom\",\"actions\":[],\"has_tool_calls\":false}",
            "{\"error\":\"boom\",\"actions\":[],\"has_tool_calls\":true}",
            "{\"error\":\"boom\",\"actions\":[],\"has_tool_calls\":false,\"finish_reason\":\"length\"}",
        },
    ) catch return 1;

    // Estado del terminal real: se comprueba antes de tocar nada para que
    // ejecuciones no interactivas (ej. echo hola | thrifty) salgan de inmediato
    // sin alterar el sistema ni crear índices.
    var state: tui.shell_runtime.TerminalState = .{ .stdin_fd = 0 };
    const tmux_env = env.get("TMUX");
    state.ensureInteractive() catch |e| {
        if (e == error.NotATerminal) {
            std.debug.print("Error: NotATerminal (mini-tui requiere un TTY en stdin)\n", .{});
            return 1;
        }
        return e;
    };
    // Gate de Grepy (MSWEA_SEARCH_TOOL), PLAN_GREPY_INDEXACION fase 6c:
    // los binarios se instalan (avisando) y los índices NUNCA se construyen
    // bloqueando: la detección cuesta ≤3 s y lo que falte o esté viejo lo
    // construye el indexador de fondo mientras la sesión ya corre.
    var grepy_started: ?miniswe.grepy_setup.Started = null;
    if (search_tool == .grepy) {
        const policy: miniswe.grepy.InstallPolicy = if (yolo_override) .assume_yes else .ask;
        const home = env.get("HOME") orelse "";
        const gpaths = try miniswe.grepy_setup.Paths.init(a, home);
        const genvp = try miniswe.grepy_indexer.childEnv(a);
        // concept: semble (ganó el versus) si hay con qué instalarlo; si no,
        // zg como siempre.
        const classic = miniswe.grepy_setup.classicEngines(env.get("MSWEA_GREPY_ENGINES"));
        const semble_ok = !classic and miniswe.grepy_setup.sembleCandidate(a, genvp, gpaths) and
            miniswe.grepy_setup.ensureSemble(a, genvp, gpaths, policy);
        // 1) Motor instalado (se instala solo si falta, avisando en terminal).
        // Con --yolo (full access) tampoco se pregunta [Y/n] por instalar.
        const binaries = miniswe.grepy.ensureBinariesFor(a, policy, !semble_ok) catch |e| {
            std.debug.print("Grepy could not verify this project: {s}\n", .{@errorName(e)});
            std.debug.print("Tip: Disable Grepy (MSWEA_SEARCH_TOOL=bash) and try again.\n", .{});
            return 1;
        };
        if (binaries == .failed) return 1;
        // Rechazar la instalación es terminar ahí: nada se indexa (antes el
        // índice se construía igual).
        if (binaries == .declined) search_tool = .bash;
        if (search_tool == .grepy) {
            if (!miniswe.grepy_setup.which(a, genvp, "rg")) {
                std.debug.print("Grepy needs ripgrep for exact searches. Install ripgrep (or disable Grepy).\n", .{});
                return 1;
            }
            grepy_started = miniswe.grepy_setup.start(a, .{ .policy = policy, .home = home, .cwd = try miniswe.fsutil.getCwd(a), .semble_ok = semble_ok, .classic = classic, .shadow = miniswe.grepy_setup.shadowPolicy(env.get("MSWEA_GREPY_SHADOW")) }) catch |e| {
                std.debug.print("Grepy could not verify this project: {s}\n", .{@errorName(e)});
                std.debug.print("Tip: Disable Grepy (MSWEA_SEARCH_TOOL=bash) and try again.\n", .{});
                return 1;
            };
        }
    }
    if (supports_grepy) {
        try model_obj.put(a, "search_tool", .{ .string = if (search_tool == .grepy) "grepy" else "bash" });
        if (search_tool == .grepy and !std.mem.eql(u8, env.get("MSWEA_EDIT_TOOL") orelse "1", "0")) {
            try model_obj.put(a, "edit_tool", .{ .bool = true });
        }
        if (!std.mem.eql(u8, env.get("MSWEA_TODO_TOOL") orelse "1", "0")) {
            try model_obj.put(a, "todo_tool", .{ .bool = true });
        }
    } else {
        _ = model_obj.orderedRemove("search_tool");
    }
    model_cfg = .{ .object = model_obj };
    // Al salir, lo que el indexador esté corriendo se aborta; la próxima
    // sesión detecta lo que quedó a medias y lo repara.
    defer if (grepy_started) |g| {
        miniswe.grepy_runtime.setCurrent(null);
        g.indexer.stop();
        g.runtime.deinit();
    };
    // Ventana de contexto REAL del modelo (CONTRATO_CACHE_TOKENS §ventana):
    // `model.context_window` del config, con `MSWEA_CONTEXT_WINDOW` como
    // override. Si no se conoce, no se inventa denominador: el statusline
    // publica sólo lo usado.
    const explicit_context_window: ?u32 = blk: {
        if (model_cfg == .object) {
            if (model_cfg.object.get("context_window")) |v| {
                if (v == .integer and v.integer > 0) break :blk @intCast(@min(v.integer, std.math.maxInt(u32)));
            }
        }
        if (env.get("MSWEA_CONTEXT_WINDOW")) |s| {
            break :blk std.fmt.parseInt(u32, s, 10) catch null;
        }
        break :blk null;
    };
    const context_window: ?u32 = if (explicit_context_window) |w| w else blk: {
        // Tabla de ventanas VERIFICADAS (docs.z.ai / models.dev): el default
        // `zai/glm-5.3-flash` son 1M, no 200k. Sin dato verificado no hay
        // denominador.
        const resolved = miniswe.models.getModelName(a, model_name, &model_cfg, &env) catch null;
        if (resolved) |name| break :blk miniswe.models.context_windows.lookup(name);
        break :blk null;
    };
    const agent_cfg = if (config == .object) config.object.get("agent") orelse empty_obj else empty_obj;
    const agent_conf = miniswe.agents.default.AgentConfig.fromValue(a, agent_cfg) catch |err| {
        std.debug.print("Error: la sección agent de {s} es inválida ({s})\n", .{ config_spec, @errorName(err) });
        return 1;
    };
    const effective_multitask: bool = if (multitask_override) |m|
        m
    else if (agent_conf.multitask) |m|
        m
    else
        true;
    const model = miniswe.models.getModel(a, model_name, &model_cfg, &env, .{ .multitask = effective_multitask }) catch |err| {
        std.debug.print("Error: no se pudo construir el modelo {s} ({s}) · revisa provider, ruta y mini.yaml\n", .{ model_name orelse "(default)", @errorName(err) });
        return 1;
    };
    switch (model) {
        .litellm => |m| m.runtime = litellm.defaultRuntime(),
        .litellm_textbased => |m| m.inner.runtime = litellm.defaultRuntime(),
        else => {},
    }
    const proxy_model_name: []const u8 = if (model_name) |n| n else switch (model) {
        .litellm => |m| m.opts.model_name,
        .litellm_textbased => |m| m.inner.opts.model_name,
        .litellm_response => |m| m.opts.model_name,
        else => "thrifty",
    };
    try warnIfProxyModelRequest(a, proxy_model_name, model_cfg, &env);

    const cwd = try miniswe.fsutil.getCwd(a);

    // Etiqueta real del modelo para el prompt y el footer (finding #model-name-template):
    const model_label: []const u8 = if (model_name) |n| n else switch (model) {
        .litellm => |m| m.opts.model_name,
        .litellm_textbased => |m| m.inner.opts.model_name,
        .litellm_response => |m| m.opts.model_name,
        else => "thrifty",
    };

    // Thrifty UX (post-entrega 6): loop del agente con estatus visible —
    // entorno local (bash del arnés) + system prompt para que el modelo use
    // tool calls de verdad.
    const effective_format_error = tui.format_error.resolve(agent_conf.tui_format_error_template);
    validateTemplate(
        a,
        effective_format_error,
        config_spec,
        "agent.tui_format_error_template",
        &.{
            "{\"error\":\"boom\",\"actions\":[],\"has_tool_calls\":false}",
            "{\"error\":\"boom\",\"actions\":[],\"has_tool_calls\":true}",
            "{\"error\":\"boom\",\"actions\":[],\"has_tool_calls\":false,\"finish_reason\":\"length\"}",
        },
    ) catch return 1;
    const effective_system = agent_conf.tui_system_template orelse tui.system_prompt.default_template;
    validateTemplate(
        a,
        effective_system,
        config_spec,
        "agent.tui_system_template",
        &.{"{\"cwd\":\"/tmp\",\"system\":\"Darwin\",\"timeout\":0,\"locale\":\"es_MX\"}"},
    ) catch return 1;
    if (search_tool == .grepy) {
        if (agent_conf.search_template) |search_tpl| {
            validateTemplate(
                a,
                search_tpl,
                config_spec,
                "agent.search_template",
                &.{"{\"cwd\":\"/tmp\",\"system\":\"Darwin\",\"timeout\":0,\"locale\":\"es_MX\"}"},
            ) catch return 1;
        }
    }
    var default_env: std.json.ObjectMap = .empty;
    try default_env.put(a, "PAGER", .{ .string = "cat" });
    try default_env.put(a, "MANPAGER", .{ .string = "cat" });
    try default_env.put(a, "LESS", .{ .string = "-R" });
    try default_env.put(a, "PIP_PROGRESS_BAR", .{ .string = "off" });
    try default_env.put(a, "TQDM_DISABLE", .{ .string = "1" });
    // Con Grepy, toda la sesión lleva DO_NOT_TRACK=1: codegraph encolaba
    // telemetría en cada consulta y la mandaba en cada sync (solo el
    // preflight lo tenía). El `environment.env` del usuario sigue mandando.
    if (search_tool == .grepy) {
        for (miniswe.grepy.sessionEnvDefaults()) |kv| try default_env.put(a, kv[0], .{ .string = kv[1] });
    }
    // Los comandos del modelo no tienen límite de tiempo en la TUI (un
    // `sleep 7200` o un build largo terminan normal; Esc los corta):
    // `environment.tui_timeout` les pone uno. `environment.timeout` (30 s)
    // queda para el agente batch. Los comandos del propio arnés y Grepy
    // llevan su tope (app.harness_command_timeout_s).
    var env_opts: miniswe.environments.local.Options = .{
        .cwd = cwd,
        .timeout = 0,
        .env = .{ .object = default_env },
    };
    if (config == .object) {
        if (config.object.get("environment")) |ec| {
            if (ec == .object) {
                const parsed_opts = try miniswe.environments.localOptsFromValue(a, ec);
                if (parsed_opts.cwd.len > 0) env_opts.cwd = parsed_opts.cwd;
                env_opts.timeout = miniswe.environments.tuiTimeoutFromValue(ec);
                if (parsed_opts.env == .object) {
                    var merged_env = try parsed_opts.env.object.clone(a);
                    var defaults_it = default_env.iterator();
                    while (defaults_it.next()) |entry| {
                        if (merged_env.get(entry.key_ptr.*) == null) {
                            try merged_env.put(a, entry.key_ptr.*, entry.value_ptr.*);
                        }
                    }
                    env_opts.env = .{ .object = merged_env };
                }
            }
        }
    }
    const local_env = miniswe.environments.local.LocalEnvironment.init(a, env_opts) catch |err| {
        std.debug.print("Error: no se pudo preparar el entorno local ({s}) · revisa environment.cwd y permisos\n", .{@errorName(err)});
        return 1;
    };
    // El format error de la TUI, no el batch del YAML («Every response needs
    // a bash tool call… COMPLETE_TASK»): ese contradice el system prompt.
    const format_error_template = tui.format_error.resolve(agent_conf.tui_format_error_template);
    tui.format_error.apply(model, format_error_template);
    // Variables del entorno real (cwd, system, timeout, locale): el prompt le
    // dice al modelo lo que antes averiguaba con pwd/ls o a golpe de errores.
    var template_vars = try local_env.getTemplateVars(a);
    try template_vars.object.put(a, "task", .{ .string = "" });
    try template_vars.object.put(a, "n_model_calls", .{ .integer = 0 });
    try template_vars.object.put(a, "model_cost", .{ .float = 0 });
    try template_vars.object.put(a, "elapsed_seconds", .{ .integer = 0 });
    try template_vars.object.put(a, "model_name", .{ .string = model_label });
    // La nota de multitask solo sirve a modelos que piden varias tool calls
    // por respuesta (el parser de texto rechaza más de un comando).
    try template_vars.object.put(a, "multitask", .{ .bool = effective_multitask and model.returnsToolCalls() });
    try template_vars.object.put(a, "grepy", .{ .bool = search_tool == .grepy });
    // El prompt de la TUI (charla vs trabajo, entorno, cierre del turno), no
    // el system_template batch de mini-swe-agent.
    var system_prompt = try tui.system_prompt.render(a, agent_conf.tui_system_template, template_vars);
    // El entorno real (cwd, sistema, locale, timeout) va como nota de harness
    // del PRIMER turno, no dentro del system prompt: así el prefijo del cache
    // no depende del proyecto y el proveedor lo reusa entre sesiones.
    const environment_note = try tui.system_prompt.environmentNote(a, template_vars);
    // AIDER (src/miniswe/aider.zig): encendida por defecto, MSWEA_AIDER=0 la
    // apaga. Independiente de Grepy (solo los mapas de archivos nombrados
    // necesitan además MSWEA_GREPY_READS).
    const aider_on = !std.mem.eql(u8, env.get("MSWEA_AIDER") orelse "1", "0");
    // F4: las convenciones del proyecto (AGENTS.md, CONVENTIONS.md o
    // CLAUDE.md: la primera con contenido real, recortada) viajan en la nota
    // del turno, después del entorno, cuando no están ya en lo que se manda:
    // el primer turno y, si una compactación las sacó, el siguiente; /resume
    // no las repite (la app decide; revisión 2026-11-01).
    var aider_conv_file: []const u8 = "";
    var aider_conv_bytes: usize = 0;
    var aider_conv_truncated = false;
    var aider_conv_note: []const u8 = "";
    if (aider_on) {
        if (try miniswe.aider.conventions.find(a, cwd, env.get("HOME"))) |found| {
            const block = try miniswe.aider.conventions.render(a, found);
            aider_conv_file = found.rel_path;
            aider_conv_bytes = block.len;
            aider_conv_truncated = miniswe.aider.conventions.truncated(found);
            aider_conv_note = block;
        }
    }
    // Con Grepy encendido el prompt explica el unico buscador permitido.
    if (search_tool == .grepy) {
        if (agent_conf.search_template) |search_block| {
            const rendered = try miniswe.template.render(a, search_block, template_vars);
            system_prompt = try std.fmt.allocPrint(a, "{s}\n{s}", .{ system_prompt, rendered });
        }
    }

    try state.captureOriginalTermios();
    tui.exit_guard.armTermios(0, state.original_termios);
    try state.enableRawMode();
    tui.exit_guard.noteRawMode(true);
    defer {
        state.disableRawMode();
        tui.exit_guard.noteRawMode(false);
    }

    // Layout del terminal real (mismo tipo types.Layout en ambas ramas).
    const layout = state.queryLayout(4) catch tui.terminal.layoutFromSize(24, 80, 4) catch unreachable;
    io.write(tui.terminal.interactiveModeEnableSequence(tmux_env));
    tui.exit_guard.armModesFor(1, tmux_env != null);
    // Lo que todavía puede fallar con el terminal armado (ThriftyApp.init, el
    // primer frame) sale restaurándolo. Corre antes que el defer de termios
    // (LIFO); después del event loop no quedan returns de error.
    errdefer {
        io.write(tui.exit_guard.startupAbortRestoreSequence(tmux_env != null));
        tui.exit_guard.noteNormalRestoreDone();
    }
    // MODELO INLINE de fx (FIX POST-ENTREGA 25): la sesión vive en el buffer
    // PRIMARIO — sin ?1049h. La conversación se imprime al scrollback nativo
    // del terminal (buscable, copiable, tmux) y la TUI solo posee la franja
    // inferior. El probe CPR pregunta dónde dejó el shell el cursor (y
    // rescata las teclas que lleguen mientras tanto).
    // XTVERSION va antes de la sonda (ronda 4): los terminales contestan en
    // orden, así que su respuesta llega antes que la de la sonda (entre las
    // teclas a reinyectar, de donde se saca) y no cuesta otra espera. La
    // contesta quien de verdad recibe la salida (tmux por sí mismo): con eso
    // se elige el modelo del resize aunque el entorno no diga nada.
    io.write(tui.resize_model.xtversion_query);
    var probe = tui.startup_probe.probeLiveRow(io, 0, tui.startup_probe.fallback_row_after_clear);
    var xtversion_buf: [64]u8 = undefined;
    var xtversion_name: ?[]const u8 = null;
    if (tui.resize_model.findXtversionReply(probe.forwarded[0..probe.forwarded_len])) |reply| {
        const name_len = @min(reply.name.len, xtversion_buf.len);
        @memcpy(xtversion_buf[0..name_len], reply.name[0..name_len]);
        xtversion_name = xtversion_buf[0..name_len];
        const rest = probe.forwarded_len - reply.end;
        std.mem.copyForwards(u8, probe.forwarded[reply.start .. reply.start + rest], probe.forwarded[reply.end..probe.forwarded_len]);
        probe.forwarded_len = reply.start + rest;
    }
    // Tema del terminal: OSC 11/COLORFGBG con valla DA y timeout corto. Se
    // pregunta DESPUÉS del probe CPR para no comerse prompt/teclas iniciales;
    // la preferencia guardada por /theme puede sobreescribirla en App.init.
    tui.render.setColorProfile(tui.render.colorProfileForValues(
        env.get("NO_COLOR"),
        env.get("CLICOLOR_FORCE"),
        env.get("COLORTERM"),
        env.get("TERM_PROGRAM"),
    ));
    const theme_light = themeOverride(&env) orelse tui.render.detectTheme(a, &state).light;
    // Arranque limpio estilo fx (startup_scrollback): las filas del shell se
    // EMPUJAN al scrollback con saltos de línea y el welcome cae en la fila
    // 1. Nada se borra: el historial del shell, el banner y los avisos de
    // Grepy siguen ahí al hacer scroll. Sin respuesta de la sonda se empuja
    // la pantalla entera.
    tui.startup_probe.writeLaunchScrollbackPush(io, layout.rows, if (probe.answered) probe.row else null);

    const FrameWriter = struct {
        io: *cli.CliIo,
        fn write(ctx: *anyopaque, bytes: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            // El frame ya llega POSICIONADO por el app (CUP por fila
            // absoluta + cursor del composer). Con contenido se envuelve en
            // synchronized updates (fx terminal_diff: ?2026) para que un
            // terminal lento nunca muestre el frame a medias. Tras una señal
            // o un crash ya no se pinta: la restauración es lo último.
            if (bytes.len == 0 or tui.exit_guard.frozen()) return;
            self.io.writeWrapped("\x1b[?2026h", bytes, "\x1b[?2026l");
        }
    };

    // Resize (post-entrega 13): sondeo de TIOCGWINSZ por commit de frame,
    // más la marca de SIGWINCH (ronda 4: una ráfaga que vuelve al tamaño de
    // antes entre dos lecturas igual movió la pantalla).
    tui.resize_signal.install();
    const SizeProbe = struct {
        state: *tui.shell_runtime.TerminalState,

        fn signaled(_: *anyopaque) bool {
            return tui.resize_signal.take();
        }
        fn read(ctx: *anyopaque) ?tui.app.Layout {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.state.queryDimensions()) |dims| {
                if (dims.rows <= 4) {
                    return .{
                        .rows = dims.rows,
                        .cols = dims.cols,
                        .content_bottom = 0,
                        .divider_top_row = 0,
                        .input_row = 0,
                        .divider_bottom_row = 0,
                        .hint_row = 0,
                    };
                }
                return tui.terminal.layoutFromSize(dims.rows, dims.cols, 4) catch null;
            } else |_| {
                return self.state.queryLayout(4) catch null;
            }
        }
    };
    var size_probe = SizeProbe{ .state = &state };
    var frame_writer = FrameWriter{ .io = io };
    const JobCtl = struct {
        state: *tui.shell_runtime.TerminalState,
        io: *cli.CliIo,
        tmux: ?[]const u8,

        fn suspendNow(ctx: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            tui.exit_guard.suspendCycle(self.state, self.io, self.tmux, productionStop);
        }

        fn productionStop() void {
            // La señal tiene disposición de shell (los handlers de
            // exit_guard no tocan TSTP): el proceso se detiene aquí.
            std.posix.raise(.TSTP) catch {};
        }
    };
    var job_ctl = JobCtl{ .state = &state, .io = io, .tmux = tmux_env };
    // Fábrica de modelos para /model y /effort: reconstruye el Model del
    // arnés con el nombre y el reasoning effort elegidos (model_kwargs).
    const ModelFactoryCtx = struct {
        alloc: std.mem.Allocator,
        model_cfg: *const std.json.Value,
        env: *const @TypeOf(env),
        /// /model, /effort y el resume que cambia de modelo no vuelven al
        /// format error batch del YAML.
        format_error_template: []const u8,
        multitask: bool,
    };
    var factory_ctx = ModelFactoryCtx{
        .alloc = a,
        .model_cfg = &model_cfg,
        .env = &env,
        .format_error_template = format_error_template,
        .multitask = effective_multitask,
    };
    const ModelFactory = struct {
        fn make(ctx_ptr: *anyopaque, alloc: std.mem.Allocator, name: []const u8, effort: []const u8) anyerror!miniswe.models.Model {
            const ctx: *ModelFactoryCtx = @ptrCast(@alignCast(ctx_ptr));
            // El effort va en model_kwargs (lo que viaja en el request); la
            // config compartida no se toca.
            const cfg = try miniswe.models.configWithReasoningEffort(alloc, ctx.model_cfg.*, effort);
            const rebuilt = try miniswe.models.getModel(alloc, name, &cfg, ctx.env, .{ .multitask = ctx.multitask });
            switch (rebuilt) {
                .litellm => |m| m.runtime = litellm.defaultRuntime(),
                .litellm_textbased => |m| m.inner.runtime = litellm.defaultRuntime(),
                else => {},
            }
            tui.format_error.apply(rebuilt, ctx.format_error_template);
            return rebuilt;
        }
    };

    const auto_retry = tui.app.autoRetryOptionsFromEnv(&env);
    var app = try tui.app.ThriftyApp.init(a, .{
        .replies = &.{},
        .cwd = cwd,
        // Pasos legibles: "⏺ <qué hace>", comando, resultado y diffs.
        .tool_rows = .detailed,
        // Guard destructivo: solo rm -r, sudo, curl|sh y similares piden
        // aprobación. `mode: confirm` ya no frena los comandos benignos.
        .confirm_mode = agent_conf.guard_destructive and !yolo_override,
        // Full access por defecto (--no-yolo o /yolo lo apagan): cero confirmaciones y "full access" en el footer.
        .full_access = yolo_override,
        // Cola del razonamiento en vivo bajo «• Thinking» (request en
        // streaming); `agent.show_thinking: false` o /thinking off la apagan.
        .show_thinking = agent_conf.show_thinking,
        .multitask = effective_multitask,
        // Con Grepy codegraph está listo (preflight): tras editar una firma
        // el arnés corre su radio sin esperar a que el modelo lo pida.
        .edit_radius = search_tool == .grepy,
        // Grepy en la lectura (grepy_read): MSWEA_GREPY_READS=0 lo apaga.
        .grepy_reads = search_tool == .grepy and !std.mem.eql(u8, env.get("MSWEA_GREPY_READS") orelse "1", "0"),
        // Lo que la sesión escribe despierta al indexador de fondo.
        .grepy_kick = if (grepy_started) |g| .{ .ctx = g.indexer, .call = miniswe.grepy_indexer.Indexer.kickOpaque } else null,
        // Cada turno compara la huella git (cambios de fuera de la sesión).
        .grepy_turn = if (grepy_started) |g| .{ .ctx = g.indexer, .call = miniswe.grepy_indexer.Indexer.turnOpaque } else null,
        // Orientación de concept al empezar el turno (MSWEA_GREPY_ORIENTATION=0 la apaga).
        .grepy_orientation = !std.mem.eql(u8, env.get("MSWEA_GREPY_ORIENTATION") orelse "1", "0"),
        // Registro local de uso de Grepy (MSWEA_GREPY_USAGE_LOG=0 lo apaga).
        .grepy_usage_path = if (grepy_started != null and !std.mem.eql(u8, env.get("MSWEA_GREPY_USAGE_LOG") orelse "1", "0"))
            (if (env.get("HOME")) |h| try std.fmt.allocPrint(a, "{s}/.thrifty/cache/grepy/usage.jsonl", .{h}) else "")
        else
            "",
        // AIDER: edit_check, mapas de archivos nombrados, solo análisis y
        // convenciones (MSWEA_AIDER=0 la apaga).
        .aider = aider_on,
        // Registro local de uso de AIDER (MSWEA_AIDER_USAGE_LOG=0 lo apaga).
        .aider_usage_path = if (aider_on and !std.mem.eql(u8, env.get("MSWEA_AIDER_USAGE_LOG") orelse "1", "0"))
            (if (env.get("HOME")) |h| try std.fmt.allocPrint(a, "{s}/.thrifty/cache/aider/usage.jsonl", .{h}) else "")
        else
            "",
        .aider_conventions_file = aider_conv_file,
        .aider_conventions_bytes = aider_conv_bytes,
        .aider_conventions_truncated = aider_conv_truncated,
        .aider_conventions_note = aider_conv_note,
        // AIDER F3: por defecto un turno de "solo análisis" lleva solo el
        // aviso y nada se veta (decisión del usuario 2026-11-01: el veto
        // frenaba scripts de Python que solo inspeccionaban y, sin él,
        // ningún modelo escribió). MSWEA_AIDER_ANALYSIS_VETO=1 devuelve el
        // veto.
        .aider_analysis_veto = aider_on and std.mem.eql(u8, env.get("MSWEA_AIDER_ANALYSIS_VETO") orelse "0", "1"),
        .model = model,
        .env = .{ .local = local_env },
        .system_prompt = system_prompt,
        .initial_harness_note = environment_note,
        .ui_locale = tui.system_prompt.localeFromVars(template_vars.object),
        // Semántica del original: 0 = SIN límite (default.py step_limit=0).
        .step_limit = if (agent_conf.step_limit > 0) @intCast(agent_conf.step_limit) else 0,
        // max_consecutive_format_errors llega del mini.yaml. Como en el
        // agente batch, 0 significa SIN límite (aquí representado con el
        // tope de usize en vez de una segunda bandera).
        .format_error_limit = if (agent_conf.max_consecutive_format_errors > 0)
            std.math.cast(usize, agent_conf.max_consecutive_format_errors) orelse std.math.maxInt(usize)
        else
            std.math.maxInt(usize),
        .cost_limit = agent_conf.cost_limit,
        // Reintento automático del paso tras un fallo transitorio de la API
        // (THRIFTY_AUTO_RETRY_WINDOW, 8 h por defecto; 0 lo apaga).
        .auto_retry_window_s = auto_retry.window_s,
        .auto_retry_base_delay_s = auto_retry.base_delay_s,
        .rows = layout.rows,
        .cols = layout.cols,
        // Tras el empuje el cursor queda en home: la sesión arranca en la
        // fila 1, contestara o no la sonda.
        .start_row = tui.startup_probe.fallback_row_after_clear,
        // Dentro de tmux el reconcile de un resize sabe que tmux borra las
        // filas bajo el cursor antes de subir filas al historial.
        .tmux = tmux_env != null,
        // Fuera de tmux, cada terminal cambia la pantalla a su manera en un
        // resize (iTerm2 re-envuelve y baja filas del historial, Ghostty no):
        // se deduce de XTVERSION (lo contesta quien recibe la salida: tmux
        // aunque $TMUX no esté), TERM y TERM_PROGRAM; LC_TERMINAL solo ya no
        // decide (un panel de tmux y el ssh lo arrastran). Sin datos, el
        // modelo conservador.
        .terminal = tui.resize_model.detect(.{
            .tmux = tmux_env != null,
            .term = env.get("TERM"),
            .term_program = env.get("TERM_PROGRAM"),
            .lc_terminal = env.get("LC_TERMINAL"),
            .xtversion = xtversion_name,
        }),
        // Ronda 4: tras cada resize, esperar a que el tamaño se asiente (100
        // ms, como fx) y medir dónde quedó el cursor antes de repintar; sin
        // respuesta, el modelo, con el empuje topado por lo que el arranque
        // subió al historial.
        .resize_measure = true,
        .resize_settle_ms = 100,
        .launch_history_rows = tui.startup_probe.launchPushCount(layout.rows, if (probe.answered) probe.row else null),
        .model_label = model_label,
        .model_name = model_label,
        .model_factory = .{ .ctx = &factory_ctx, .make = ModelFactory.make },
        .context_window = context_window,
        .explicit_context_window = explicit_context_window,
        .job_control = .{ .ctx = &job_ctl, .suspend_now = JobCtl.suspendNow },
        .size_probe = .{ .ctx = &size_probe, .read = SizeProbe.read, .signaled = SizeProbe.signaled },
        .frame_sink = .{ .ctx = &frame_writer, .write = FrameWriter.write },
        // Historial de sesiones con candado entre terminales.
        .sessions_dir = sessions_dir orelse "",
        .lock_sessions = true,
        .session_cache_key = !user_cache_key,
        // El header con el robot de Thrifty y el cwd con `~`.
        .welcome_art = true,
        .home = env.get("HOME") orelse "",
        .initial_theme_light = theme_light,
        .record_frame_log = false,
    });
    defer app.deinit();

    var should_exit = false;

    // Pintado inicial: el welcome header (robot + "𝒕hrifty vX", modelo, cwd,
    // "Run /help...") y el composer aparecen apenas arranca la sesión, en la
    // fila 1 tras el empuje al scrollback, sin esperar teclas.
    {
        const cb0 = app.callbacks(&should_exit);
        try cb0.commit_frame(cb0.ctx);
    }

    // Teclas que llegaron durante el probe CPR del arranque: nada se
    // descarta, se reinyectan al composer como si hubieran llegado después.
    for (probe.forwarded[0..probe.forwarded_len]) |b| {
        app.ingestByte(b) catch {};
    }

    // -c / -r: la sesión elegida se restaura bajo el welcome. Con -m el
    // modelo lo fija el usuario; si no, vuelve el de la sesión.
    if (resume_request) |request| {
        app.resumeAtStartup(request, model_name == null) catch |err| {
            std.debug.print("Error: resume: {s}\n", .{@errorName(err)});
        };
    }
    if (initial_prompt != null and !should_exit and !app.exitRequested()) {
        const prompt = initial_prompt.?;
        app.submitPromptLiteral(prompt) catch |err| {
            std.debug.print("Error: prompt inicial: {s}\n", .{@errorName(err)});
        };
    }

    var loop_err: ?anyerror = null;
    if (!should_exit and !app.exitRequested()) {
        _ = tui.event_loop.run(&state, &should_exit, 100, app.callbacks(&should_exit)) catch |err| {
            loop_err = err;
        };
    }

    // Salida INLINE (fx shutdownInteractiveShell): primero la restauración
    // de modos (normalExitRestoreSequence, sin ?1049l — la sesión nunca
    // entró a la pantalla alterna y la conversación queda en el scrollback
    // nativo — más la limpieza final SGR 0, ?7h, ?25h: sin ella el shell
    // queda sin autowrap tras /quit o Ctrl+C). DESPUÉS se borra la franja y
    // el cursor queda en el borde del documento: el ?6l de la restauración
    // manda el cursor a home (tmux, xterm, Ghostty) y, escrita al final,
    // dejaba el aviso de la sesión y el prompt del shell encima del
    // transcript visible. Sin '\n' extra: el aviso cae pegado al documento.
    //
    // Antes de todo, un resize que todavía no se repintó (/quit justo
    // después de cambiar el tamaño) se asienta y se mide: la franja se borra
    // desde el borde de verdad del documento (ronda 5).
    app.settleResizeBeforeExit();
    io.write(tui.exit_guard.normalExitRestoreSequence(tmux_env != null));
    tui.exit_guard.noteNormalRestoreDone();
    app.prepareInlineExit();
    if (loop_err) |err| {
        std.debug.print("Error: event loop: {s}\n", .{@errorName(err)});
        return 1;
    }
    // Cómo volver: el id queda a la vista en el scrollback del shell.
    const exit_persist = app.persistOnExit();
    if (exit_persist.id) |id| {
        if (exit_persist.incomplete) {
            if (exit_persist.err_msg) |msg| {
                io.print("\x1b[33msesión {s} guardada de forma incompleta: {s} · para intentar seguir: thrifty -r {s}\x1b[0m\n", .{ id, msg, id });
            } else {
                io.print("\x1b[33msesión {s} guardada de forma incompleta · para intentar seguir: thrifty -r {s}\x1b[0m\n", .{ id, id });
            }
        } else {
            io.print("\x1b[2msesión {s} guardada · para seguir: thrifty -r {s}\x1b[0m\n", .{ id, id });
        }
    }
    return 0;
}

/// Rechazo definitivo: el proyecto no tiene simbolos que codegraph entienda.
fn refuseUnsupported(files: u64, nodes: u64) void {
    std.debug.print("Grepy cannot search this project: codegraph found no code symbols here ({d} files, {d} symbols; unsupported language). Disable Grepy (MSWEA_SEARCH_TOOL=bash) and try again.\n", .{ files, nodes });
}
