//! Arranque de Grepy en una sesión (PLAN_GREPY_INDEXACION fase 6c).
//!
//! Antes: un preflight todo-o-nada que construía los índices bloqueando la
//! terminal y nunca refrescaba uno existente. Ahora:
//! 1. Binarios: rg y codegraph como siempre; para concept, semble si hay
//!    `uv` (ganó el versus) y si no zg; cbm solo si el proyecto tiene Zig o
//!    Rust. Todo instalado en `~/.thrifty/tools`, con [Y/n] o `--yolo`.
//! 2. Detección real y barata (≤3 s): `codegraph status --json`, el índice
//!    de semble, la estampa de cbm y una huella git.
//! 3. La sesión arranca YA; el indexador de fondo construye o refresca.
const std = @import("std");
const builtin = @import("builtin");
const grepy = @import("grepy.zig");
const grepy_state = @import("grepy_state.zig");
const grepy_runtime = @import("grepy_runtime.zig");
const grepy_indexer = @import("grepy_indexer.zig");
const grepy_cbm = @import("grepy_cbm.zig");
const grepy_semble_daemon = @import("grepy_semble_daemon.zig");
const procrun = @import("procrun.zig");
const fsutil = @import("fsutil.zig");

const Allocator = std.mem.Allocator;

pub const semble_package = "semble==0.7.3";
pub const semble_default_model = "minishlab/blink-code-16M-int8";
pub const cbm_version = "0.12.1";

/// sha256 publicados del release 0.12.1 de codebase-memory-mcp.
const CbmAsset = struct { name: []const u8, sha256: []const u8 };
fn cbmAsset() ?CbmAsset {
    return switch (builtin.os.tag) {
        .macos => switch (builtin.cpu.arch) {
            .aarch64 => .{ .name = "codebase-memory-mcp-darwin-arm64.tar.gz", .sha256 = "9bfcbe38414b47969a3e1d1c1999f5357409387c86fa3d24221b5458267660d2" },
            .x86_64 => .{ .name = "codebase-memory-mcp-darwin-amd64.tar.gz", .sha256 = "ca6e64397a8ae80cec898a8205a6aa16750ac798acc05a0c3ed983837944a581" },
            else => null,
        },
        .linux => switch (builtin.cpu.arch) {
            .aarch64 => .{ .name = "codebase-memory-mcp-linux-arm64-portable.tar.gz", .sha256 = "ed0f1f548cd79b121c401c2e9f7841c189a001af26d3768368088c24f6a53533" },
            .x86_64 => .{ .name = "codebase-memory-mcp-linux-amd64-portable.tar.gz", .sha256 = "8c3d0341064301e78ecc84cf7348d4e2c6562a0f57448243ea560aaa34de36c1" },
            else => null,
        },
        else => null,
    };
}

pub const Paths = struct {
    tools: []const u8,
    cache: []const u8,
    semble_bin: []const u8,
    cbm_dir: []const u8,
    cbm_bin: []const u8,

    pub fn init(alloc: Allocator, home: []const u8) !Paths {
        const tools = try std.fmt.allocPrint(alloc, "{s}/.thrifty/tools", .{home});
        const cbm_dir = try std.fmt.allocPrint(alloc, "{s}/cbm-{s}", .{ tools, cbm_version });
        return .{
            .tools = tools,
            .cache = try std.fmt.allocPrint(alloc, "{s}/.thrifty/cache/grepy", .{home}),
            .semble_bin = try std.fmt.allocPrint(alloc, "{s}/bin/semble", .{tools}),
            .cbm_dir = cbm_dir,
            .cbm_bin = try std.fmt.allocPrint(alloc, "{s}/codebase-memory-mcp", .{cbm_dir}),
        };
    }
};

fn shq(alloc: Allocator, s: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.append(alloc, '\'');
    for (s) |ch| {
        if (ch == '\'') try out.appendSlice(alloc, "'\\''") else try out.append(alloc, ch);
    }
    try out.append(alloc, '\'');
    return out.items;
}

/// Comando de instalación de semble en la carpeta propia de Thrifty.
pub fn sembleInstallCommand(alloc: Allocator, p: Paths) ![]const u8 {
    return std.fmt.allocPrint(alloc, "UV_TOOL_DIR={s} UV_TOOL_BIN_DIR={s} uv tool install --python '>=3.10' '{s}'", .{
        try shq(alloc, try std.fmt.allocPrint(alloc, "{s}/uv", .{p.tools})),
        try shq(alloc, try std.fmt.allocPrint(alloc, "{s}/bin", .{p.tools})),
        semble_package,
    });
}

/// Descarga del release fijado, verificación del sha256 y extracción. Nada
/// de instaladores que toquen la configuración de otros clientes MCP.
pub fn cbmInstallCommand(alloc: Allocator, p: Paths) !?[]const u8 {
    const asset = cbmAsset() orelse return null;
    const sum_cmd = if (builtin.os.tag == .macos) "shasum -a 256 -c -" else "sha256sum -c -";
    return try std.fmt.allocPrint(
        alloc,
        "set -e; mkdir -p {s}; t=$(mktemp -d {s}/.cbm-install.XXXXXX); trap 'rm -rf \"$t\"' EXIT; cd \"$t\"; curl -fsSL -o cbm.tgz 'https://github.com/DeusData/codebase-memory-mcp/releases/download/v{s}/{s}'; printf '%s  cbm.tgz\\n' '{s}' | {s} >/dev/null; tar xzf cbm.tgz; rm -f cbm.tgz; chmod +x codebase-memory-mcp; rm -rf {s}; mv \"$t\" {s}; trap - EXIT",
        .{ try shq(alloc, p.tools), try shq(alloc, p.tools), cbm_version, asset.name, asset.sha256, sum_cmd, try shq(alloc, p.cbm_dir), try shq(alloc, p.cbm_dir) },
    );
}

fn run(alloc: Allocator, envp: []const ?[*:0]const u8, cwd: []const u8, cmd: []const u8, timeout_s: u32) procrun.SessionResult {
    return procrun.runSession(alloc, &[_][]const u8{ "/bin/sh", "-c", cmd }, cwd, envp, timeout_s, true) catch .{ .returncode = -1, .output = "", .timed_out = false };
}

pub fn which(alloc: Allocator, envp: []const ?[*:0]const u8, name: []const u8) bool {
    const r = run(alloc, envp, "", std.fmt.allocPrint(alloc, "command -v {s} >/dev/null 2>&1", .{name}) catch return false, 10);
    return r.returncode == 0;
}

fn confirm(what: []const u8, cmd_view: []const u8, policy: grepy.InstallPolicy) bool {
    if (grepy.preapprovedInstall(policy)) |ok| {
        std.debug.print("Full access: installing {s} without asking:\n  {s}\n", .{ what, cmd_view });
        return ok;
    }
    std.debug.print("Thrifty wants to install {s}:\n  {s}\nInstall now? [Y/n] ", .{ what, cmd_view });
    var buf: [64]u8 = undefined;
    const got = std.posix.read(0, &buf) catch return false;
    if (got == 0) return false;
    const first = buf[0];
    return first == '\n' or first == '\r' or first == 'y' or first == 'Y';
}

/// semble listo para usar (instalado ahora o antes). Un "no" se recuerda
/// para no preguntar en cada sesión (borrar el marcador lo revierte).
pub fn ensureSemble(alloc: Allocator, envp: []const ?[*:0]const u8, p: Paths, policy: grepy.InstallPolicy) bool {
    if (fsutil.fileExists(alloc, p.semble_bin)) return true;
    const declined = std.fmt.allocPrint(alloc, "{s}/.semble-declined", .{p.tools}) catch return false;
    if (fsutil.fileExists(alloc, declined)) return false;
    if (!which(alloc, envp, "uv")) return false;
    if (!confirm("Grepy's concept engine (semble 0.7.3, local; ~70 MB plus a 17 MB int8 model)", "uv tool install semble==0.7.3   (into ~/.thrifty/tools)", policy)) {
        fsutil.makeDirPath(alloc, p.tools) catch {};
        fsutil.writeFile(alloc, declined, "declined\n") catch {};
        std.debug.print("Skipped. Grepy keeps zg for concept searches (delete {s} to be asked again).\n", .{declined});
        return false;
    }
    const cmd = sembleInstallCommand(alloc, p) catch return false;
    const res = run(alloc, envp, "", cmd, 600);
    if (res.returncode != 0 or !fsutil.fileExists(alloc, p.semble_bin)) {
        std.debug.print("semble install failed (exit {d}); Grepy keeps zg for concept searches.\n{s}\n", .{ res.returncode, res.output });
        return false;
    }
    std.debug.print("\u{2713} semble installed.\n", .{});
    return true;
}

pub fn ensureCbm(alloc: Allocator, envp: []const ?[*:0]const u8, p: Paths, policy: grepy.InstallPolicy) bool {
    if (fsutil.fileExists(alloc, p.cbm_bin)) return true;
    const declined = std.fmt.allocPrint(alloc, "{s}/.cbm-declined", .{p.tools}) catch return false;
    if (fsutil.fileExists(alloc, declined)) return false;
    if (!which(alloc, envp, "curl") or !which(alloc, envp, "tar")) return false;
    const cmd = (cbmInstallCommand(alloc, p) catch return false) orelse return false;
    if (!confirm("Grepy's code graph for Zig and Rust (codebase-memory-mcp 0.12.1, local; ~110 MB download)", "pinned GitHub release, sha256-verified, into ~/.thrifty/tools", policy)) {
        fsutil.makeDirPath(alloc, p.tools) catch {};
        fsutil.writeFile(alloc, declined, "declined\n") catch {};
        std.debug.print("Skipped. Zig/Rust projects get Grepy without graph for its callers (delete {s} to be asked again).\n", .{declined});
        return false;
    }
    const res = run(alloc, envp, "", cmd, 900);
    if (res.returncode != 0 or !fsutil.fileExists(alloc, p.cbm_bin)) {
        std.debug.print("codebase-memory-mcp install failed (exit {d}).\n{s}\n", .{ res.returncode, res.output });
        return false;
    }
    std.debug.print("\u{2713} codebase-memory-mcp installed.\n", .{});
    return true;
}

/// ¿Hay semble ya instalado o con qué instalarlo? Decide si zg hace falta.
pub fn sembleCandidate(alloc: Allocator, envp: []const ?[*:0]const u8, p: Paths) bool {
    if (fsutil.fileExists(alloc, p.semble_bin)) return true;
    const declined = std.fmt.allocPrint(alloc, "{s}/.semble-declined", .{p.tools}) catch return false;
    if (fsutil.fileExists(alloc, declined)) return false;
    return which(alloc, envp, "uv");
}

/// Exclusiones locales (no versionadas) para que un build interrumpido no
/// deje `?? .codegraph/` en `git status`. Solo agrega lo que falta.
pub fn ensureGitExcludes(alloc: Allocator, root: []const u8) void {
    // `--git-path` resuelve worktrees y submódulos (donde `.git` es un
    // archivo).
    const envp = grepy_indexer.childEnv(alloc) catch return;
    const r = run(alloc, envp, root, "git rev-parse --git-path info/exclude 2>/dev/null", 10);
    if (r.returncode != 0) return;
    var path = std.mem.trim(u8, r.output, " \r\n");
    if (path.len == 0) return;
    if (path[0] != '/') path = std.fmt.allocPrint(alloc, "{s}/{s}", .{ root, path }) catch return;
    ensureExcludesAt(alloc, path);
}

/// Agrega a `path` (un `info/exclude`) las entradas de Grepy que falten.
pub fn ensureExcludesAt(alloc: Allocator, path: []const u8) void {
    const cur: []const u8 = fsutil.readFileAlloc(alloc, path) catch |e| switch (e) {
        error.FileNotFound => "",
        // Otro error de lectura: no se sobrescribe a ciegas.
        else => return,
    };
    var add: std.ArrayList(u8) = .empty;
    for ([_][]const u8{ ".codegraph/", ".codegraph.corrupt-*", ".codegraph-shadow/", ".codegraph.old-*", ".zvec-grep/", ".sembleignore" }) |pat| {
        var it = std.mem.splitScalar(u8, cur, '\n');
        const present = while (it.next()) |l| {
            if (std.mem.eql(u8, std.mem.trim(u8, l, " \r"), pat)) break true;
        } else false;
        if (!present) add.print(alloc, "{s}\n", .{pat}) catch return;
    }
    if (add.items.len == 0) return;
    if (std.fs.path.dirname(path)) |dir| fsutil.makeDirPath(alloc, dir) catch return;
    const sep: []const u8 = if (cur.len > 0 and cur[cur.len - 1] != '\n') "\n" else "";
    const text = std.fmt.allocPrint(alloc, "{s}{s}# Grepy (Thrifty)\n{s}", .{ cur, sep, add.items }) catch return;
    fsutil.writeFile(alloc, path, text) catch {};
}

// ---------------------------------------------------------------------------
// `.sembleignore` (PLAN_CONCEPT_SEMBLE 1.1). semble honra `.gitignore` y
// `.sembleignore`, no `.git/info/exclude` ni el excludesFile global: en este
// checkout el harness pone los worktrees en `.claude/worktrees/` (excluidos
// solo en info/exclude) y semble indexaba 539 copias de 1 097 archivos; 15
// de 30 hits eran gemelos. El archivo lleva lo que git excluye localmente
// más los índices de Grepy, y solo se escribe si cambia (y solo si es
// nuestro: uno hecho a mano no se toca).
// ---------------------------------------------------------------------------

pub const semble_ignore_header = "# Grepy (Thrifty): local git excludes and Grepy's own indexes, for semble.";

/// Patrones fijos: copias del árbol e índices (los mismos que
/// `grepy_shape.noise_dirs` descarta de los resultados).
pub const semble_ignore_fixed = [_][]const u8{
    ".claude/worktrees/", ".worktrees/", ".codegraph/", ".codegraph-shadow/", ".codegraph.corrupt-*/",
    ".codegraph.old-*/",  ".zvec-grep/", ".dsh-tmp/",   ".sembleignore",
};

/// Contenido del `.sembleignore`: cabecera, los fijos y los patrones de
/// `info/exclude` y del excludesFile global (sin comentarios ni repetidos).
pub fn sembleIgnoreContent(alloc: Allocator, info_exclude: []const u8, global_excludes: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(alloc, semble_ignore_header);
    try out.appendSlice(alloc, "\n# semble reads .gitignore and this file; it does not read .git/info/exclude.\n");
    var seen: std.ArrayList([]const u8) = .empty;
    for (semble_ignore_fixed) |p| {
        try seen.append(alloc, p);
        try out.print(alloc, "{s}\n", .{p});
    }
    for ([_][]const u8{ info_exclude, global_excludes }) |src| {
        var it = std.mem.splitScalar(u8, src, '\n');
        while (it.next()) |l0| {
            const l = std.mem.trim(u8, l0, " \t\r");
            if (l.len == 0 or l[0] == '#') continue;
            // Un patrón que niega (`!x`) podría volver a meter ruido: se copia
            // igual, es lo que el usuario quiso para git.
            const dup = for (seen.items) |s| {
                if (std.mem.eql(u8, s, l)) break true;
            } else false;
            if (dup) continue;
            try seen.append(alloc, l);
            try out.print(alloc, "{s}\n", .{l});
        }
    }
    return out.items;
}

/// ¿Este `.sembleignore` lo escribió Grepy (o no existe)? Uno del usuario
/// no se pisa.
pub fn sembleIgnoreOurs(existing: ?[]const u8) bool {
    const cur = existing orelse return true;
    return std.mem.startsWith(u8, cur, semble_ignore_header);
}

/// Escribe `<root>/.sembleignore` si falta o cambió (y es nuestro).
pub fn ensureSembleIgnore(alloc: Allocator, root: []const u8) void {
    const envp = grepy_indexer.childEnv(alloc) catch return;
    const ex = run(alloc, envp, root, "git rev-parse --git-path info/exclude 2>/dev/null", 10);
    var info_text: []const u8 = "";
    if (ex.returncode == 0) {
        var p = std.mem.trim(u8, ex.output, " \r\n");
        if (p.len > 0) {
            if (p[0] != '/') p = std.fmt.allocPrint(alloc, "{s}/{s}", .{ root, p }) catch return;
            info_text = fsutil.readFileAlloc(alloc, p) catch "";
        }
    }
    var global_text: []const u8 = "";
    const gx = run(alloc, envp, root, "f=$(git config --get core.excludesFile 2>/dev/null); [ -n \"$f\" ] || f=\"${XDG_CONFIG_HOME:-$HOME/.config}/git/ignore\"; case \"$f\" in \"~\"*) f=\"$HOME${f#\\~}\";; esac; [ -f \"$f\" ] && cat \"$f\"; true", 10);
    if (gx.returncode == 0) global_text = gx.output;
    const want = sembleIgnoreContent(alloc, info_text, global_text) catch return;
    const path = std.fmt.allocPrint(alloc, "{s}/.sembleignore", .{root}) catch return;
    const existing: ?[]const u8 = fsutil.readFileAlloc(alloc, path) catch null;
    if (!sembleIgnoreOurs(existing)) return;
    if (existing) |cur| if (std.mem.eql(u8, cur, want)) return;
    fsutil.writeFile(alloc, path, want) catch {};
}

/// #44: el marcador que dice que el modelo de semble quedó completo en la
/// cache (se escribe tras un warm que terminó bien). Antes bastaba con que
/// existiera `hf/hub`, que huggingface_hub crea al EMPEZAR la descarga: una
/// primera descarga cortada dejaba HF_HUB_OFFLINE=1 para siempre.
pub fn sembleModelOkPath(alloc: Allocator, hf_home: []const u8) ![]const u8 {
    return std.fmt.allocPrint(alloc, "{s}/.thrifty-model-ok", .{hf_home});
}

/// ¿Está completo en `hf_home` el modelo `want_model`? Si el marcador contiene
/// otro modelo (p. ej. al actualizar de `potion-code-16M-v2` a
/// `blink-code-16M-int8`), permite red una vez para descargar los 17 MB nuevos.
pub fn sembleModelCached(alloc: Allocator, hf_home: []const u8, want_model: []const u8) bool {
    const mark = sembleModelOkPath(alloc, hf_home) catch return false;
    defer alloc.free(mark);
    const body = fsutil.readFileAlloc(alloc, mark) catch return false;
    defer alloc.free(body);
    const trimmed = std.mem.trim(u8, body, " \t\r\n");
    if (want_model.len == 0) return trimmed.len > 0;
    return std.mem.eql(u8, trimmed, want_model);
}

/// Raíz de los índices: el primer ancestro con un índice, sin pasar del
/// toplevel de git ni de $HOME (P8); si no hay, el propio cwd.
pub fn boundedRoot(alloc: Allocator, envp: []const ?[*:0]const u8, cwd: []const u8, home: []const u8) ![]const u8 {
    const top_res = run(alloc, envp, cwd, "git rev-parse --show-toplevel 2>/dev/null", 10);
    const top = if (top_res.returncode == 0) std.mem.trim(u8, top_res.output, " \r\n") else "";
    var cur = try alloc.dupe(u8, cwd);
    while (true) {
        // Un índice en el HOME no se hereda en sus subcarpetas.
        const at_home = home.len > 0 and std.mem.eql(u8, cur, home) and !std.mem.eql(u8, cwd, home);
        if (!at_home) for ([_][]const u8{ "/.zvec-grep/manifest.json", "/.codegraph/codegraph.db" }) |marker| {
            const test_path = try std.fmt.allocPrint(alloc, "{s}{s}", .{ cur, marker });
            if (fsutil.fileExists(alloc, test_path)) return cur;
        };
        if (top.len > 0 and std.mem.eql(u8, cur, top)) break;
        if (home.len > 0 and std.mem.eql(u8, cur, home)) break;
        const parent = std.fs.path.dirname(cur) orelse break;
        if (parent.len == cur.len) break;
        cur = try alloc.dupe(u8, parent);
    }
    return alloc.dupe(u8, cwd);
}

fn relFrom(root: []const u8, cwd: []const u8) []const u8 {
    if (std.mem.eql(u8, root, cwd)) return "";
    if (std.mem.startsWith(u8, cwd, root) and cwd.len > root.len and cwd[root.len] == '/') return cwd[root.len + 1 ..];
    return "";
}

/// Memoria disponible (macOS `vm_stat`, Linux /proc/meminfo); null si no
/// se sabe (entonces no hay rebuild en sombra).
fn freeMemory(alloc: Allocator, envp: []const ?[*:0]const u8) ?u64 {
    const vm = run(alloc, envp, "", "vm_stat 2>/dev/null", 5);
    if (vm.returncode == 0) if (grepy_state.parseVmStatAvailable(vm.output)) |n| return n;
    const mi = fsutil.readFileAlloc(alloc, "/proc/meminfo") catch return null;
    return grepy_state.parseMemInfoAvailable(mi);
}

fn daemonAlive(alloc: Allocator, root: []const u8) bool {
    const pid_path = std.fmt.allocPrint(alloc, "{s}/.codegraph/daemon.pid", .{root}) catch return false;
    const text = fsutil.readFileAlloc(alloc, pid_path) catch return false;
    // codegraph lo escribe como JSON (`{"pid": N, …}`); un entero suelto
    // también vale.
    const pid: std.c.pid_t = blk: {
        if (std.fmt.parseInt(std.c.pid_t, std.mem.trim(u8, text, " \r\n"), 10)) |n| break :blk n else |_| {}
        const v = std.json.parseFromSliceLeaky(std.json.Value, alloc, text, .{}) catch return false;
        if (v != .object) return false;
        const p = v.object.get("pid") orelse return false;
        if (p != .integer) return false;
        break :blk std.math.cast(std.c.pid_t, p.integer) orelse return false;
    };
    if (pid <= 0) return false;
    if (std.c.kill(pid, @fromBackingInt(@intCast(0))) == 0) return true;
    return std.c.errno(-1) == .PERM;
}

pub const Started = struct {
    runtime: *grepy_runtime.Runtime,
    indexer: *grepy_indexer.Indexer,
};

pub const StartOptions = struct {
    policy: grepy.InstallPolicy = .ask,
    home: []const u8,
    cwd: []const u8,
    /// semble ya resuelto por el llamador (antes de instalar zg).
    semble_ok: bool = false,
    /// `MSWEA_GREPY_ENGINES=classic`: solo zg y codegraph, como antes de
    /// semble y cbm.
    classic: bool = false,
    /// `MSWEA_GREPY_SHADOW`: rebuild en sombra de codegraph (`auto` mide la
    /// memoria libre).
    shadow: ShadowPolicy = .auto,
};

pub const ShadowPolicy = enum { auto, on, off };

/// `MSWEA_GREPY_SHADOW`: `0`/`off` nunca, `1`/`on` siempre que haya muchos
/// pendientes, cualquier otra cosa `auto`.
pub fn shadowPolicy(value: ?[]const u8) ShadowPolicy {
    const v = std.mem.trim(u8, value orelse return .auto, " \t");
    if (std.mem.eql(u8, v, "0") or std.ascii.eqlIgnoreCase(v, "off")) return .off;
    if (std.mem.eql(u8, v, "1") or std.ascii.eqlIgnoreCase(v, "on")) return .on;
    return .auto;
}

/// Hasta este tamaño el primer build bloquea (segundos, como siempre): la
/// primera pregunta ya encuentra el índice. Más grande, va en segundo plano.
/// Archivos viejos al arrancar, para la nota de graph. Los pendientes de
/// codegraph ya cuentan los cambios del árbol; un cbm o zg viejo solo suma
/// uno sin nombre cuando nada más lo contó (antes daba 208 con 207 reales).
pub fn startupStaleCount(cg_health: ?grepy_state.Health, cg_pending: u64, cbm_state: grepy_indexer.EngineState, zg_state: grepy_indexer.EngineState) usize {
    var n: usize = 0;
    if (cg_health) |h| switch (h) {
        .stale => n = @max(@as(usize, @intCast(@min(cg_pending, std.math.maxInt(usize)))), 1),
        .partial => n = 1,
        else => {},
    };
    if (n == 0 and (cbm_state == .stale or zg_state == .stale)) n = 1;
    return n;
}

pub const blocking_build_max_files: u64 = 3000;

/// Qué índice nuevo se construye en segundo plano (cbm o semble), para el
/// aviso de un repo grande que ya tenía otros índices.
pub fn newEngineNotice(missing: grepy_indexer.Plan) ?[]const u8 {
    var graph = false;
    var concept = false;
    for (missing.items()) |s| switch (s) {
        .cbm_index => graph = true,
        .semble_build => concept = true,
        else => {},
    };
    if (graph and concept) return "code graph for Zig/Rust and the concept index";
    if (graph) return "code graph for Zig/Rust";
    if (concept) return "concept index";
    return null;
}

/// `MSWEA_GREPY_ENGINES`: `classic` apaga semble y cbm.
pub fn classicEngines(value: ?[]const u8) bool {
    const v = value orelse return false;
    return std.mem.eql(u8, std.mem.trim(u8, v, " \t"), "classic");
}

/// Detecta, arma el runtime y lanza el indexador. Nunca construye
/// bloqueando: lo que falte se construye en segundo plano.
pub fn start(alloc: Allocator, opts: StartOptions) !Started {
    const gpa = std.heap.smp_allocator;
    const envp = try grepy_indexer.childEnv(alloc);
    const p = try Paths.init(alloc, opts.home);
    const root0 = try boundedRoot(alloc, envp, opts.cwd, opts.home);
    const real_res = run(alloc, envp, root0, "pwd -P", 10);
    const root = if (real_res.returncode == 0) std.mem.trim(u8, real_res.output, " \r\n") else root0;
    const cwd_real_res = run(alloc, envp, opts.cwd, "pwd -P", 10);
    const cwd_real = if (cwd_real_res.returncode == 0) std.mem.trim(u8, cwd_real_res.output, " \r\n") else opts.cwd;
    const key = try grepy_state.rootKey(alloc, root);

    // Lenguajes: qué motores de grafo hacen falta.
    // Dentro de una carpeta que el git de afuera ignora, git lista vacío con
    // rc 0: entonces cuenta rg.
    const ls = run(alloc, envp, root, "out=$(git ls-files --cached --others --exclude-standard 2>/dev/null); if [ -n \"$out\" ]; then printf '%s\\n' \"$out\"; else rg --files 2>/dev/null; fi", 30);
    var counts = grepy_state.countLangs(ls.output);
    // Si listar tardó más que el tope, el repo es grande: nada de build
    // bloqueante, y codegraph se usa si está instalado.
    if (ls.timed_out) {
        counts.total = blocking_build_max_files + 1;
        counts.cg_code = @max(counts.cg_code, 1);
        counts.codegraph = @max(counts.codegraph, 1);
    }

    // El home o la raíz del disco no se indexan (semble indexaría todo el
    // HOME): exact y filename funcionan, concept y graph piden abrir un
    // proyecto.
    const home_or_root = std.mem.eql(u8, root, "/") or (opts.home.len > 0 and std.mem.eql(u8, std.mem.trimEnd(u8, root, "/"), std.mem.trimEnd(u8, opts.home, "/")));
    if (home_or_root) std.debug.print("Grepy: not indexing your home directory; open a project folder for concept and graph searches (exact and filename work).\n", .{});
    const rt = try gpa.create(grepy_runtime.Runtime);
    rt.* = try grepy_runtime.Runtime.init(gpa, root, relFrom(root, cwd_real));
    rt.dominant_ext = counts.dominant_ext;
    rt.zg_index = fsutil.fileExists(alloc, try std.fmt.allocPrint(alloc, "{s}/.zvec-grep/index.zvec", .{root}));

    // concept.
    var semble_state: grepy_indexer.EngineState = .unused;
    var setup: grepy_indexer.Setup = .{
        .root = try gpa.dupe(u8, root),
        .lock_path = try std.fmt.allocPrint(gpa, "{s}/locks/{s}.lock", .{ p.cache, key }),
        .cbm_stamp_path = try std.fmt.allocPrint(gpa, "{s}/{s}/cbm-stamp.json", .{ p.cache, key }),
        .semble_stamp_path = try std.fmt.allocPrint(gpa, "{s}/{s}/semble-stamp.json", .{ p.cache, key }),
    };
    const fp = grepy_indexer.workingTreeFingerprint(alloc, root, envp) catch 0;
    if (opts.semble_ok and !home_or_root) {
        const hf = try std.fmt.allocPrint(gpa, "{s}/hf", .{p.cache});
        const sc = try std.fmt.allocPrint(gpa, "{s}/semble", .{p.cache});
        const env_model = if (std.c.getenv("SEMBLE_MODEL_NAME")) |m| std.mem.trim(u8, std.mem.span(m), " \t\r\n") else "";
        const chosen_model = if (env_model.len > 0) try gpa.dupe(u8, env_model) else semble_default_model;
        const py_bin = (try grepy_semble_daemon.semblePythonForTools(gpa, p.tools)) orelse "";
        const sock_p = if (py_bin.len > 0) try grepy_semble_daemon.socketPathFor(gpa, sc) else "";
        rt.semble = .{
            .bin = try gpa.dupe(u8, p.semble_bin),
            .cache_dir = sc,
            .hf_home = hf,
            .model = chosen_model,
            .sock_path = sock_p,
            .python_bin = py_bin,
        };
        rt.concept_semble = true;
        setup.use_semble = true;
        setup.semble = rt.semble;
        setup.semble_index_dir = try grepy_state.sembleIndexDir(gpa, sc, root);
        // Sin red solo cuando un warm anterior terminó bien para ESTE modelo (#44).
        if (sembleModelCached(alloc, hf, chosen_model)) rt.semble_offline.store(true, .release);
        // Lo que git excluye localmente no es una respuesta de concept (1.1).
        ensureGitExcludes(alloc, root);
        ensureSembleIgnore(alloc, root);
        const meta_path = try std.fmt.allocPrint(alloc, "{s}/metadata.json", .{setup.semble_index_dir});
        if (fsutil.fileExists(alloc, meta_path)) {
            const meta_txt = fsutil.readFileAlloc(alloc, meta_path) catch "";
            const model_matches = meta_txt.len == 0 or std.mem.indexOf(u8, meta_txt, chosen_model) != null;
            if (model_matches) {
                rt.setReady(.semble, true);
                const stamp = grepy_indexer.readStamp(alloc, setup.semble_stamp_path);
                semble_state = if (stamp != null and stamp.?.fp == fp and fp != 0) .ready else .stale;
                var warm_semble = rt.semble;
                warm_semble.offline = rt.semble_offline.load(.acquire);
                grepy_semble_daemon.spawnBackground(alloc, envp, warm_semble);
            } else {
                // El índice anterior fue creado con otro modelo (p. ej. potion-code-16M-v2):
                // reindexar con blink-code-16M-int8 antes de declararlo listo.
                semble_state = .missing;
            }
        } else semble_state = .missing;
    }
    if (rt.zg_index) rt.setReady(.zg, true);
    // zg hace concept cuando semble no: se construye o refresca como semble.
    var zg_state: grepy_indexer.EngineState = .unused;
    setup.zg_stamp_path = try std.fmt.allocPrint(gpa, "{s}/{s}/zg-stamp.json", .{ p.cache, key });
    if (!opts.semble_ok and !home_or_root and which(alloc, envp, "zg")) {
        setup.use_zg = true;
        if (!rt.zg_index) {
            zg_state = .missing;
        } else if (grepy_indexer.readStamp(alloc, setup.zg_stamp_path)) |stamp| {
            zg_state = if (stamp.fp == fp and fp != 0) .ready else .stale;
        } else {
            // Índice de una versión anterior de Thrifty: se verifica una vez
            // (`zg index` sin cambios cuesta 2-20 s, en segundo plano).
            zg_state = .stale;
        }
    }

    // graph: cbm para Zig/Rust.
    var cbm_state: grepy_indexer.EngineState = .unused;
    if (!opts.classic and !home_or_root and counts.cbm > 0 and ensureCbm(alloc, envp, p, opts.policy)) {
        rt.cbm = .{
            .bin = try gpa.dupe(u8, p.cbm_bin),
            .cache_dir = try std.fmt.allocPrint(gpa, "{s}/cbm", .{p.cache}),
            .project = try grepy_cbm.projectName(gpa, root),
        };
        setup.use_cbm = true;
        setup.cbm = rt.cbm;
        if (grepy_indexer.readStamp(alloc, setup.cbm_stamp_path)) |stamp| {
            rt.setReady(.cbm, true);
            cbm_state = if (stamp.fp == fp and fp != 0) .ready else .stale;
        } else cbm_state = .missing;
    }

    // graph: codegraph para TS/JS/Vue (y lo que ya tenga índice).
    const cg_db = try std.fmt.allocPrint(alloc, "{s}/.codegraph", .{root});
    const has_cg_dir = fsutil.fileExists(alloc, cg_db);
    var cg_health: ?grepy_state.Health = null;
    var cg_pending: u64 = 0;
    // El status se consulta siempre que codegraph esté instalado (≤3 s): un
    // índice puede existir aunque la carpeta no esté donde se espera.
    const cg_installed = which(alloc, envp, "codegraph");
    var probed: ?grepy_state.Health = null;
    if (cg_installed) {
        // Un lock de codegraph con pid muerto (lo mataron) no es otro escritor.
        const busy = has_cg_dir and (grepy_indexer.codegraphLockAlive(alloc, root) or daemonAlive(alloc, root));
        const st = run(alloc, envp, root, "codegraph status --json", 20);
        if (has_cg_dir or grepy_state.codegraphMatchesRoot(alloc, st.output, root)) {
            probed = grepy_state.codegraphHealth(alloc, st.output, busy);
            cg_pending = grepy_state.codegraphPending(alloc, st.output);
        } else {
            probed = .missing;
            cg_pending = 0;
        }
    }
    const cg_known = if (probed) |h| (h != .missing and h != .unreadable) else false;
    if (cg_installed and !home_or_root and (counts.cg_code > 0 or has_cg_dir or cg_known)) {
        setup.use_codegraph = true;
        cg_health = probed orelse .missing;
        if (cg_health.? == .unreadable and !has_cg_dir) cg_health = .missing;
        switch (cg_health.?) {
            .ready, .stale, .partial, .busy => rt.setReady(.codegraph, true),
            .no_symbols => setup.use_codegraph = false,
            // El status no respondió (carga, timeout) pero el índice existe:
            // se usa tal cual; las consultas dirán si falla.
            .unreadable => if (has_cg_dir) rt.setReady(.codegraph, true),
            .missing, .corrupt => {},
        }
        // Carpeta de solo lectura: no hay dónde construir el grafo.
        if (cg_health.? == .missing and !fsutil.dirWritable(root)) {
            setup.use_codegraph = false;
            cg_health = null;
        }
    }
    const cg_symbols = rt.isReady(.codegraph) or (setup.use_codegraph and cg_health != null and cg_health.? == .missing);
    rt.setGraphPrimary(grepy_state.primaryGraph(counts, cg_symbols, setup.use_cbm));
    if (!setup.use_codegraph and !setup.use_cbm) rt.setGraphPrimary(.none);

    // Rebuild en sombra: solo vale la pena (y solo se mide la memoria) con
    // muchos pendientes.
    const free_mem: ?u64 = switch (opts.shadow) {
        .off => null,
        .on => std.math.maxInt(u64),
        .auto => if (cg_pending >= grepy_state.shadow_rebuild_min_pending) freeMemory(alloc, envp) else null,
    };
    const plan_in: grepy_indexer.PlanInput = .{
        .semble = semble_state,
        .zg = zg_state,
        .cbm = cbm_state,
        .codegraph = if (setup.use_codegraph) cg_health else null,
        .codegraph_pending = cg_pending,
        .free_mem = free_mem,
        .codegraph_daemon = has_cg_dir and daemonAlive(alloc, root),
    };
    const plan = grepy_indexer.planSteps(plan_in);
    const split = grepy_indexer.splitPlan(plan_in);

    // Lo que ya está viejo al arrancar cuenta como sucio: graph lleva su
    // nota hasta que el indexador lo ponga al día.
    const stale_at_start = startupStaleCount(cg_health, cg_pending, cbm_state, zg_state);
    if (stale_at_start > 0) rt.markDirtyUnnamed(stale_at_start);

    // Avisos honestos (antes de pintar la TUI).
    const first_run = (semble_state == .missing or zg_state == .missing) and
        (cg_health == null or cg_health.? == .missing) and (cbm_state == .unused or cbm_state == .missing);
    if (plan.len > 0) ensureGitExcludes(alloc, root);
    const small = counts.total <= blocking_build_max_files;
    if (first_run and plan.len > 0) {
        if (!small) std.debug.print("{s}\n", .{try grepy_state.firstBuildNotice(alloc, counts.total, opts.semble_ok, rt.graphPrimary())});
    } else if (cg_health) |h| switch (h) {
        .stale => std.debug.print("Grepy: the code graph has {d} changed files since its last index; refreshing in the background.\n", .{cg_pending}),
        .partial => std.debug.print("Grepy: the last code graph build was interrupted; repairing it in the background.\n", .{}),
        .corrupt => std.debug.print("Grepy: the code graph database is unreadable; rebuilding it in the background (the old one is kept as .codegraph.corrupt-*).\n", .{}),
        .unreadable => std.debug.print("Grepy: could not read the code graph status; using the graph as it is.\n", .{}),
        .busy => std.debug.print("Grepy: another session is updating the code graph; using it as it is.\n", .{}),
        .missing => if (plan.len > 0 and !small) std.debug.print("Grepy: building the code graph in the background.\n", .{}),
        .ready, .no_symbols => {},
    };
    // Un motor nuevo en un repo grande que ya tenía índices (cbm o semble
    // tras actualizar Thrifty): antes se construía sin decir nada.
    if (!first_run and !small) if (newEngineNotice(split.missing)) |what| {
        std.debug.print("Grepy: building the {s} in the background ({d} files); it is used when it finishes.\n", .{ what, counts.total });
    };

    grepy_runtime.setCurrent(rt);
    // Repo chico: lo que falta (un motor sin índice) se construye antes de
    // abrir la TUI, unos segundos con aviso y tiempo; lo viejo se refresca
    // después en segundo plano.
    if (small and split.missing.len > 0) {
        std.debug.print("\u{23f3} Building the Grepy index ({d} files)...\n", .{counts.total});
        const started = fsutil.nowF64();
        const blocking = try grepy_indexer.Indexer.init(gpa, rt, setup, split.missing, fp);
        switch (blocking.runInitialNow()) {
            .ok => std.debug.print("\u{2713} Grepy index ready \u{00b7} {d:.1}s\n", .{fsutil.nowF64() - started}),
            .skipped => std.debug.print("Grepy: another Thrifty session is building this index; it will be used when it finishes.\n", .{}),
            .failed => std.debug.print("Grepy: part of the index could not be built ({d:.1}s); exact and filename work, and the rest is retried in the background.\n", .{fsutil.nowF64() - started}),
        }
        // Lo viejo sigue viejo: su nota de frescura vuelve (el build limpio
        // la había borrado) hasta que el indexador lo refresque.
        if (split.rest.len > 0 and stale_at_start > 0 and !rt.isDirty()) rt.markDirtyUnnamed(stale_at_start);
        if (blocking.retry_failed) blocking.kick();
        blocking.initial = split.rest;
        try blocking.start();
        return .{ .runtime = rt, .indexer = blocking };
    }
    const indexer = try grepy_indexer.Indexer.init(gpa, rt, setup, plan, fp);
    try indexer.start();
    return .{ .runtime = rt, .indexer = indexer };
}
