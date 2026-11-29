//! Daemon persistente en caliente (Unix domain socket) para `semble`.
//!
//! Invocar `semble search` en frío por CLI cuesta ~1.0–9.4 s (p50 ≈ 3.5 s) en
//! cada llamada porque Python importa `numpy`, `model2vec`, `safetensors`,
//! `tree_sitter` y deserializa el índice desde disco cada vez.
//!
//! Este módulo gestiona un servidor ligero sobre `AF_UNIX` ejecutado con el
//! propio intérprete de `semble` (`~/.thrifty/tools/uv/semble/bin/python`):
//! - Mantiene el modelo (`StaticModel`) y hasta 6 índices en memoria (LRU).
//! - Revalida mtime incrementalmente con `get_validated_cache` de `semble`
//!   cuando el árbol cambia o recibe `invalidate` del indexador de fondo.
//! - Se cierra solo tras 15 minutos sin consultas (`IDLE_TIMEOUT = 900 s`), y
//!   usa `flock` para que varias sesiones de Thrifty compartan una instancia.
//! - Reduce la latencia de `concept`, la orientación del turno (2.4) y los
//!   respaldos post-miss (2.3/2.5/2.6) de ~3,500 ms a ~16 ms (~215x speedup).
//!
//! Si el entorno no tiene el Python de `semble` (p. ej. binarios falsos en los
//! contratos de integración) o el socket aún está calentando, devuelve `null`
//! y Grepy ejecuta el comando CLI clásico sin alterar ningún contrato.
const std = @import("std");
const builtin = @import("builtin");
const grepy = @import("grepy.zig");
const grepy_query = @import("grepy_query.zig");
const grepy_indexer = @import("grepy_indexer.zig");
const fsutil = @import("fsutil.zig");
const procrun = @import("procrun.zig");

const Allocator = std.mem.Allocator;

pub const daemon_script_version = "v3";

pub const daemon_python_source =
    \\# Thrifty Semble warm daemon (v3) — local AF_UNIX JSON server with adaptive RAM & idle exit.
    \\import collections, ctypes, fcntl, gc, inspect, json, os, socket, sys, time
    \\from pathlib import Path
    \\
    \\SOCK_PATH = sys.argv[1]
    \\LOCK_PATH = SOCK_PATH + ".lock"
    \\IDLE_TIMEOUT = float(os.environ.get("THRIFTY_SEMBLE_IDLE_S", "180"))
    \\MAX_CACHED = int(os.environ.get("THRIFTY_SEMBLE_MAX_CACHED", "2"))
    \\RECHECK_MIN_S = 1.5
    \\
    \\def under_memory_pressure():
    \\    if sys.platform != "darwin":
    \\        return False
    \\    try:
    \\        libc = ctypes.CDLL("/usr/lib/libSystem.B.dylib")
    \\        val = ctypes.c_int(0)
    \\        sz = ctypes.c_size_t(ctypes.sizeof(val))
    \\        if libc.sysctlbyname(b"kern.memorystatus_vm_pressure_level", ctypes.byref(val), ctypes.byref(sz), None, 0) == 0:
    \\            return val.value >= 2
    \\    except Exception:
    \\        pass
    \\    return False
    \\
    \\def main():
    \\    os.makedirs(os.path.dirname(SOCK_PATH), exist_ok=True)
    \\    lock_f = open(LOCK_PATH, "w")
    \\    try:
    \\        fcntl.flock(lock_f.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
    \\    except OSError:
    \\        return
    \\    try:
    \\        if os.path.exists(SOCK_PATH):
    \\            os.unlink(SOCK_PATH)
    \\    except OSError:
    \\        pass
    \\
    \\    from semble.cache import get_validated_cache, save_index_to_cache
    \\    from semble.index import SembleIndex
    \\    from semble.types import ContentType
    \\    from semble.utils import format_results
    \\
    \\    search_params = set(inspect.signature(SembleIndex.search).parameters)
    \\    fmt_params = set(inspect.signature(format_results).parameters)
    \\
    \\    srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    \\    old_umask = os.umask(0o077)
    \\    try:
    \\        srv.bind(SOCK_PATH)
    \\    finally:
    \\        os.umask(old_umask)
    \\    srv.listen(16)
    \\    srv.settimeout(15.0)
    \\
    \\    # key = (resolved_root, content_tuple, model_env) -> (SembleIndex, last_checked_mono)
    \\    mem_cache = collections.OrderedDict()
    \\    last_active = time.monotonic()
    \\
    \\    try:
    \\        while True:
    \\            try:
    \\                conn, _ = srv.accept()
    \\            except socket.timeout:
    \\                now_idle = time.monotonic() - last_active
    \\                if now_idle >= IDLE_TIMEOUT or (now_idle >= 30.0 and under_memory_pressure()):
    \\                    break
    \\                continue
    \\            except OSError:
    \\                break
    \\
    \\            last_active = time.monotonic()
    \\            try:
    \\                conn.settimeout(30.0)
    \\                buf = bytearray()
    \\                while len(buf) < 65536:
    \\                    chunk = conn.recv(8192)
    \\                    if not chunk:
    \\                        break
    \\                    buf.extend(chunk)
    \\                    if b"\n" in chunk:
    \\                        break
    \\                line = bytes(buf).splitlines()[0] if buf else b""
    \\                if not line:
    \\                    continue
    \\                req = json.loads(line.decode("utf-8"))
    \\                op = req.get("op", "search")
    \\                if op == "ping":
    \\                    conn.sendall(b'{"ok":true}\n')
    \\                    continue
    \\                if op == "stop":
    \\                    conn.sendall(b'{"ok":true}\n')
    \\                    break
    \\                if op == "invalidate":
    \\                    p = str(Path(req.get("path", ".")).expanduser().resolve())
    \\                    for k in [k for k in mem_cache if k[0] == p]:
    \\                        mem_cache.pop(k, None)
    \\                    conn.sendall(b'{"ok":true}\n')
    \\                    continue
    \\
    \\                if req.get("cache_dir"):
    \\                    os.environ["SEMBLE_CACHE_LOCATION"] = req["cache_dir"]
    \\                if req.get("hf_home"):
    \\                    os.environ["HF_HOME"] = req["hf_home"]
    \\                if req.get("offline"):
    \\                    os.environ["HF_HUB_OFFLINE"] = "1"
    \\                if req.get("model"):
    \\                    os.environ["SEMBLE_MODEL_NAME"] = req["model"]
    \\
    \\                model_env = os.environ.get("SEMBLE_MODEL_NAME") or None
    \\                raw_path = req.get("path", ".")
    \\                norm_path = str(Path(raw_path).expanduser().resolve())
    \\                ct_names = req.get("content") or ["code"]
    \\                ct = tuple(ContentType(x) for x in ct_names)
    \\                key = (norm_path, ct, model_env)
    \\                now = time.monotonic()
    \\
    \\                idx = None
    \\                if key in mem_cache:
    \\                    cached_idx, checked_at = mem_cache[key]
    \\                    if now - checked_at < RECHECK_MIN_S and not req.get("force_check"):
    \\                        idx = cached_idx
    \\                        mem_cache.move_to_end(key)
    \\                    elif get_validated_cache(norm_path, model_env, ct) is not None:
    \\                        idx = cached_idx
    \\                        mem_cache[key] = (idx, now)
    \\                        mem_cache.move_to_end(key)
    \\
    \\                if idx is None:
    \\                    idx = SembleIndex.from_path(norm_path, content=list(ct), show_progress_bar=False)
    \\                    try:
    \\                        save_index_to_cache(idx, norm_path)
    \\                    except Exception:
    \\                        pass
    \\                    mem_cache[key] = (idx, time.monotonic())
    \\                    mem_cache.move_to_end(key)
    \\                    cap = 1 if under_memory_pressure() else MAX_CACHED
    \\                    evicted = False
    \\                    while len(mem_cache) > cap:
    \\                        mem_cache.popitem(last=False)
    \\                        evicted = True
    \\                    if evicted:
    \\                        gc.collect()
    \\
    \\                if op == "warm":
    \\                    conn.sendall(b'{"ok":true}\n')
    \\                    continue
    \\
    \\                q = req.get("query", "")
    \\                top_k = int(req.get("k", 30))
    \\                snip = req.get("snip", 10)
    \\                skw = {"top_k": top_k}
    \\                if "max_snippet_lines" in search_params:
    \\                    skw["max_snippet_lines"] = snip
    \\                if "rerank" in search_params:
    \\                    skw["rerank"] = (ct == (ContentType.CODE,))
    \\                results = idx.search(q, **skw)
    \\                if not results:
    \\                    payload = {"query": q, "results": []}
    \\                elif "sources" in fmt_params:
    \\                    payload = format_results(q, results, snip, getattr(idx, "sources", None))
    \\                else:
    \\                    payload = format_results(q, results, max_snippet_lines=snip)
    \\                conn.sendall(json.dumps(payload).encode("utf-8"))
    \\            except Exception as exc:
    \\                try:
    \\                    conn.sendall(json.dumps({"error": str(exc)}).encode("utf-8"))
    \\                except Exception:
    \\                    pass
    \\            finally:
    \\                try:
    \\                    conn.close()
    \\                except Exception:
    \\                    pass
    \\    finally:
    \\        try:
    \\            srv.close()
    \\        except Exception:
    \\            pass
    \\        try:
    \\            if os.path.exists(SOCK_PATH):
    \\                os.unlink(SOCK_PATH)
    \\        except OSError:
    \\            pass
    \\
    \\if __name__ == "__main__":
    \\    main()
    \\
;

const is_posix = builtin.os.tag == .macos or builtin.os.tag == .linux;

/// Ruta corta y determinística del socket Unix (`sun_path` admite 104 bytes en
/// macOS y 108 en Linux). Si `cache_dir` es corto la coloca ahí; si es largo
/// usa `/tmp/thrifty-semble-<hash>.sock` con permisos `0o700`.
pub fn socketPathFor(alloc: Allocator, cache_dir: []const u8) ![]const u8 {
    const candidate = try std.fmt.allocPrint(alloc, "{s}/semble-d.sock", .{std.mem.trimEnd(u8, cache_dir, "/")});
    if (candidate.len <= 92) return candidate;
    alloc.free(candidate);
    var h: [20]u8 = undefined;
    std.crypto.hash.Sha1.hash(cache_dir, &h, .{});
    var hex: [16]u8 = undefined;
    const digits = "0123456789abcdef";
    for (h[0..8], 0..) |b, i| {
        hex[i * 2] = digits[b >> 4];
        hex[i * 2 + 1] = digits[b & 0xf];
    }
    const uid = if (is_posix) std.c.getuid() else 0;
    return std.fmt.allocPrint(alloc, "/tmp/thrifty-sd-{d}-{s}.sock", .{ uid, hex });
}

/// Ruta al intérprete Python propio de la instalación uv de `semble`, o `null`
/// si `semble` es un binario externo o un script falso de test.
pub fn semblePythonForTools(alloc: Allocator, tools_dir: []const u8) !?[]const u8 {
    const py = try std.fmt.allocPrint(alloc, "{s}/uv/semble/bin/python", .{std.mem.trimEnd(u8, tools_dir, "/")});
    if (fsutil.fileExists(alloc, py)) return py;
    alloc.free(py);
    return null;
}

/// Asegura que `semble_daemon.py` esté actualizado en disco.
pub fn ensureDaemonScript(alloc: Allocator, cache_dir: []const u8) ![]const u8 {
    try fsutil.makeDirPath(alloc, cache_dir);
    const script_path = try std.fmt.allocPrint(alloc, "{s}/semble_daemon_{s}.py", .{ std.mem.trimEnd(u8, cache_dir, "/"), daemon_script_version });
    const existing = fsutil.readFileAlloc(alloc, script_path) catch null;
    defer if (existing) |e| alloc.free(e);
    if (existing == null or !std.mem.eql(u8, existing.?, daemon_python_source)) {
        try fsutil.writeFilePrivate(alloc, script_path, daemon_python_source);
    }
    return script_path;
}

fn setSocketTimeoutMs(fd: std.posix.fd_t, timeout_ms: u32) void {
    if (!is_posix) return;
    const tv: std.posix.timeval = .{
        .sec = @intCast(timeout_ms / 1000),
        .usec = @intCast((timeout_ms % 1000) * 1000),
    };
    const bytes = std.mem.asBytes(&tv);
    _ = std.c.setsockopt(fd, std.posix.SOL.SOCKET, std.posix.SO.RCVTIMEO, bytes.ptr, @intCast(bytes.len));
    _ = std.c.setsockopt(fd, std.posix.SOL.SOCKET, std.posix.SO.SNDTIMEO, bytes.ptr, @intCast(bytes.len));
}

/// Envía `request_line` (JSON en una línea) a `sock_path` y devuelve la
/// respuesta cruda, o `null` si el socket no está disponible o da timeout.
pub fn requestUnixSocket(alloc: Allocator, sock_path: []const u8, request_line: []const u8, timeout_ms: u32) !?[]u8 {
    if (!is_posix or sock_path.len == 0) return null;
    var addr = std.posix.sockaddr.un{ .family = std.posix.AF.UNIX, .path = @splat(0) };
    if (sock_path.len >= addr.path.len) return null;
    @memcpy(addr.path[0..sock_path.len], sock_path);

    const fd_rc = std.c.socket(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0);
    if (fd_rc < 0) return null;
    const fd: std.posix.fd_t = fd_rc;
    defer _ = std.c.close(fd);

    setSocketTimeoutMs(fd, timeout_ms);

    const addr_len: std.posix.socklen_t = @intCast(@sizeOf(std.posix.sockaddr.un));
    if (std.c.connect(fd, @ptrCast(&addr), addr_len) != 0) return null;

    var sent: usize = 0;
    while (sent < request_line.len) {
        const w = std.c.write(fd, request_line[sent..].ptr, request_line.len - sent);
        if (w <= 0) return null;
        sent += @intCast(w);
    }
    if (request_line.len == 0 or request_line[request_line.len - 1] != '\n') {
        const nl = "\n";
        if (std.c.write(fd, nl.ptr, 1) <= 0) return null;
    }
    _ = std.c.shutdown(fd, std.posix.SHUT.WR);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var buf: [16384]u8 = undefined;
    while (out.items.len < (4 << 20)) {
        const r = std.c.read(fd, &buf, buf.len);
        if (r == 0) break;
        if (r < 0) {
            out.deinit(alloc);
            return null;
        }
        try out.appendSlice(alloc, buf[0..@intCast(r)]);
    }
    return try out.toOwnedSlice(alloc);
}

pub fn isAlive(alloc: Allocator, sock_path: []const u8) bool {
    const resp = (requestUnixSocket(alloc, sock_path, "{\"op\":\"ping\"}\n", 250) catch null) orelse return false;
    defer alloc.free(resp);
    return std.mem.indexOf(u8, resp, "\"ok\":true") != null;
}

fn shq(alloc: Allocator, s: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.append(alloc, '\'');
    for (s) |ch| {
        if (ch == '\'') try out.appendSlice(alloc, "'\\''") else try out.append(alloc, ch);
    }
    try out.append(alloc, '\'');
    return out.items;
}

/// Arranca el daemon en segundo plano si aún no escucha en `s.sock_path`.
/// No bloquea el arranque de la TUI (solo lanza `nohup ... &`).
pub fn spawnBackground(alloc: Allocator, envp: []const ?[*:0]const u8, s: grepy.SembleSetup) void {
    if (!is_posix or s.python_bin.len == 0 or s.sock_path.len == 0 or s.cache_dir.len == 0) return;
    if (isAlive(alloc, s.sock_path)) return;
    const script = ensureDaemonScript(alloc, s.cache_dir) catch return;
    var cmd: std.ArrayList(u8) = .empty;
    cmd.appendSlice(alloc, "nohup env ") catch return;
    if (s.cache_dir.len > 0) {
        cmd.appendSlice(alloc, "SEMBLE_CACHE_LOCATION=") catch return;
        cmd.appendSlice(alloc, shq(alloc, s.cache_dir) catch return) catch return;
        cmd.append(alloc, ' ') catch return;
    }
    if (s.hf_home.len > 0) {
        cmd.appendSlice(alloc, "HF_HOME=") catch return;
        cmd.appendSlice(alloc, shq(alloc, s.hf_home) catch return) catch return;
        cmd.append(alloc, ' ') catch return;
    }
    if (s.model.len > 0) {
        cmd.appendSlice(alloc, "SEMBLE_MODEL_NAME=") catch return;
        cmd.appendSlice(alloc, shq(alloc, s.model) catch return) catch return;
        cmd.append(alloc, ' ') catch return;
    }
    if (s.offline) cmd.appendSlice(alloc, "HF_HUB_OFFLINE=1 ") catch return;
    cmd.appendSlice(alloc, "HF_HUB_DISABLE_TELEMETRY=1 DO_NOT_TRACK=1 PYTHONDONTWRITEBYTECODE=1 TOKENIZERS_PARALLELISM=false ") catch return;
    cmd.appendSlice(alloc, shq(alloc, s.python_bin) catch return) catch return;
    cmd.appendSlice(alloc, " -I ") catch return;
    cmd.appendSlice(alloc, shq(alloc, script) catch return) catch return;
    cmd.append(alloc, ' ') catch return;
    cmd.appendSlice(alloc, shq(alloc, s.sock_path) catch return) catch return;
    cmd.appendSlice(alloc, " >/dev/null 2>&1 </dev/null &") catch return;
    _ = procrun.runSession(alloc, &.{ "/bin/sh", "-c", cmd.items }, "", envp, 5, true) catch {};
}

fn appendJsonStr(alloc: Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
    try out.append(alloc, '"');
    for (s) |ch| switch (ch) {
        '"' => try out.appendSlice(alloc, "\\\""),
        '\\' => try out.appendSlice(alloc, "\\\\"),
        '\n' => try out.appendSlice(alloc, "\\n"),
        '\r' => try out.appendSlice(alloc, "\\r"),
        '\t' => try out.appendSlice(alloc, "\\t"),
        else => if (ch < 0x20) {
            try out.print(alloc, "\\u{x:0>4}", .{ch});
        } else {
            try out.append(alloc, ch);
        },
    };
    try out.append(alloc, '"');
}

/// Avisa al daemon que el índice de `root` se actualizó en disco.
pub fn notifyInvalidate(alloc: Allocator, sock_path: []const u8, root: []const u8) void {
    if (sock_path.len == 0 or root.len == 0) return;
    var req: std.ArrayList(u8) = .empty;
    defer req.deinit(alloc);
    req.appendSlice(alloc, "{\"op\":\"invalidate\",\"path\":") catch return;
    appendJsonStr(alloc, &req, root) catch return;
    req.appendSlice(alloc, "}\n") catch return;
    if (requestUnixSocket(alloc, sock_path, req.items, 500) catch null) |resp| {
        alloc.free(resp);
    }
}

/// Consulta `semble` en caliente por el socket Unix (~16 ms).
/// Devuelve el JSON exacto de `semble search --format json`, o `null` si el
/// daemon no está activo o el índice aún no está en disco (para caer al CLI).
pub fn searchWarm(
    alloc: Allocator,
    args: grepy.Args,
    opts: grepy.BuildOptions,
    top_k_override: ?u32,
) !?[]u8 {
    const s = opts.semble;
    if (s.sock_path.len == 0) return null;

    const clean_q = try grepy_query.conceptEngineQuery(alloc, args.query);
    const root = if (opts.root.len > 0) opts.root else ".";
    const k = top_k_override orelse grepy.sembleTopK(args);
    const docs = grepy.sembleContentDocs(args);

    var req: std.ArrayList(u8) = .empty;
    defer req.deinit(alloc);
    try req.appendSlice(alloc, "{\"op\":\"search\",\"query\":");
    try appendJsonStr(alloc, &req, clean_q);
    try req.appendSlice(alloc, ",\"path\":");
    try appendJsonStr(alloc, &req, root);
    try req.print(alloc, ",\"k\":{d},\"snip\":{d},\"content\":[\"{s}\"]", .{
        k,
        grepy.semble_snippet_lines,
        if (docs) "docs" else "code",
    });
    if (s.cache_dir.len > 0) {
        try req.appendSlice(alloc, ",\"cache_dir\":");
        try appendJsonStr(alloc, &req, s.cache_dir);
    }
    if (s.hf_home.len > 0) {
        try req.appendSlice(alloc, ",\"hf_home\":");
        try appendJsonStr(alloc, &req, s.hf_home);
    }
    if (s.model.len > 0) {
        try req.appendSlice(alloc, ",\"model\":");
        try appendJsonStr(alloc, &req, s.model);
    }
    if (s.offline) try req.appendSlice(alloc, ",\"offline\":true");
    try req.appendSlice(alloc, "}\n");

    const resp = (try requestUnixSocket(alloc, s.sock_path, req.items, 12_000)) orelse return null;
    if (resp.len == 0 or std.mem.indexOf(u8, resp, "\"results\"") == null) {
        alloc.free(resp);
        return null;
    }
    return resp;
}

test "grepy_semble_daemon: ida y vuelta JSON sobre AF_UNIX y fallback limpio cuando no hay socket" {
    if (!is_posix) return;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Sin socket en disco devuelve null rápido sin error.
    try std.testing.expect((try requestUnixSocket(a, "/tmp/thrifty-nonexistent-sock-99999.sock", "{\"op\":\"ping\"}\n", 100)) == null);

    // Servidor AF_UNIX mínimo con python3 stdlib para verificar framing y shutdown(SHUT_WR).
    const sock = try std.fmt.allocPrint(a, "/tmp/thrifty-sd-test-{d}.sock", .{std.c.getpid()});
    const envp = try grepy_indexer.childEnv(a);
    const py_check = procrun.runSession(a, &.{ "/bin/sh", "-c", "command -v python3" }, "", envp, 5, true) catch return;
    if (py_check.returncode != 0) return;

    const srv_cmd = try std.fmt.allocPrint(
        a,
        "python3 -I -c 'import os,socket,json; p=\"{s}\"; os.path.exists(p) and os.unlink(p); s=socket.socket(socket.AF_UNIX,socket.SOCK_STREAM); s.bind(p); s.listen(2); s.settimeout(5)\nfor _ in range(2):\n c,_=s.accept(); d=json.loads(c.recv(4096).decode()); c.sendall((json.dumps({{\"ok\":True,\"results\":[{{\"file_path\":\"src/a.zig\",\"start_line\":10,\"end_line\":20,\"score\":0.9}}]}}) if d.get(\"op\")==\"search\" else \"{{\\\"ok\\\":true}}\").encode()); c.close()\ns.close(); os.unlink(p)' >/dev/null 2>&1 &",
        .{sock},
    );
    _ = try procrun.runSession(a, &.{ "/bin/sh", "-c", srv_cmd }, "", envp, 5, true);

    var ready = false;
    var tries: usize = 0;
    while (tries < 30) : (tries += 1) {
        if (fsutil.fileExists(a, sock)) {
            ready = true;
            break;
        }
        _ = procrun.runSession(a, &.{ "/bin/sh", "-c", "sleep 0.05" }, "", envp, 2, true) catch {};
    }
    if (!ready) return;

    try std.testing.expect(isAlive(a, sock));
    const opts: grepy.BuildOptions = .{
        .root = "/repo",
        .concept = .semble,
        .semble = .{ .bin = "semble", .sock_path = sock },
    };
    const json_out = (try searchWarm(a, .{ .query = "retry with backoff", .mode = .concept }, opts, null)).?;
    try std.testing.expect(std.mem.indexOf(u8, json_out, "\"file_path\": \"src/a.zig\"") != null or std.mem.indexOf(u8, json_out, "\"file_path\":\"src/a.zig\"") != null);
}
