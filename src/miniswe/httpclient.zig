//! Cliente HTTP(S) del clon sobre std.http.Client (TLS con CAs del sistema).
//! Un request por llamada: sin pool entre llamadas (simplicidad del clon) y
//! sin túneles proxy (limitación documentada; `proxyFor` sólo la detecta).
const std = @import("std");

pub const EnvMap = std.process.Environ.Map;

pub const Response = struct {
    status: u16,
    body: []const u8,
    /// Cabecera Retry-After (segundos) de la respuesta, si venía con un
    /// entero válido (politica-reintentos). El GET no la lee.
    retry_after_s: ?u32 = null,
};

pub const Header = struct { name: []const u8, value: []const u8 };

pub const ProxyHit = struct {
    var_name: []const u8,
    value: []const u8,
};

fn nonEmptyEnv(env: *const EnvMap, names: []const []const u8) ?ProxyHit {
    for (names) |name| {
        const value = env.get(name) orelse continue;
        if (value.len == 0) continue;
        return .{ .var_name = name, .value = value };
    }
    return null;
}

fn hostOf(uri: std.Uri) []const u8 {
    const host = uri.host orelse return "";
    const raw = switch (host) {
        .raw => |h| h,
        .percent_encoded => |h| h,
    };
    if (raw.len >= 2 and raw[0] == '[' and raw[raw.len - 1] == ']') return raw[1 .. raw.len - 1];
    return raw;
}

fn localHost(host: []const u8) bool {
    if (std.ascii.eqlIgnoreCase(host, "localhost") or std.ascii.eqlIgnoreCase(host, "::1")) return true;
    if (std.mem.endsWith(u8, host, ".localhost")) return true;
    var octets: [4]u8 = undefined;
    var count: usize = 0;
    var parts = std.mem.splitScalar(u8, host, '.');
    while (parts.next()) |part| {
        if (count == octets.len) return false;
        octets[count] = std.fmt.parseInt(u8, part, 10) catch return false;
        count += 1;
    }
    if (count != 4) return false;
    return octets[0] == 127;
}

fn noProxyEntry(entry_in: []const u8) []const u8 {
    var entry = entry_in;
    if (entry.len > 0 and entry[0] == '[') {
        const end = std.mem.indexOfScalar(u8, entry, ']') orelse return entry[1..];
        return entry[1..end];
    }
    if (std.mem.indexOfScalar(u8, entry, ':')) |colon| return entry[0..colon];
    return entry;
}

fn noProxyMatches(host: []const u8, list: []const u8) bool {
    var entries = std.mem.tokenizeAny(u8, list, ", \t");
    while (entries.next()) |dirty| {
        var entry = std.mem.trim(u8, dirty, " \t");
        if (entry.len == 0) continue;
        if (entry.len == 1 and entry[0] == '*') return true;
        if (entry.len > 0 and entry[0] == '.') entry = entry[1..];
        if (entry.len == 0) continue;
        entry = noProxyEntry(entry);
        if (entry.len == 0) continue;
        if (std.ascii.eqlIgnoreCase(host, entry)) return true;
        if (host.len > entry.len and host[host.len - entry.len - 1] == '.' and
            std.ascii.eqlIgnoreCase(host[host.len - entry.len ..], entry)) return true;
    }
    return false;
}

/// Proxy del entorno que aplicaría a `url` según curl. Thrifty todavía no
/// atraviesa proxies: esta detección alimenta el aviso y el error de conexión,
/// sin cambiar el transporte directo ni romper cliproxy en loopback.
pub fn proxyFor(url: []const u8, env: *const EnvMap) ?ProxyHit {
    const uri = std.Uri.parse(url) catch return null;
    const https = std.ascii.eqlIgnoreCase(uri.scheme, "https");
    const http = std.ascii.eqlIgnoreCase(uri.scheme, "http");
    if (!https and !http) return null;
    const hit = nonEmptyEnv(env, if (https)
        &.{ "HTTPS_PROXY", "https_proxy", "ALL_PROXY", "all_proxy" }
    else
        &.{ "HTTP_PROXY", "http_proxy", "ALL_PROXY", "all_proxy" }) orelse return null;
    const host = hostOf(uri);
    if (localHost(host)) return null;
    const no_proxy = nonEmptyEnv(env, &.{ "NO_PROXY", "no_proxy" });
    if (no_proxy != null and noProxyMatches(host, no_proxy.?.value)) return null;
    return hit;
}

pub const Options = struct {
    headers: []const Header = &.{},
    content_type: []const u8 = "application/json",
    user_agent: []const u8 = "mini-swe-agent-zig/2.4.6",
    /// Plazo total del request en segundos; 0 = sin plazo. Vencido, la
    /// llamada devuelve error.HttpTimeout (std.http no trae timeout propio:
    /// corre como tercer competidor de la carrera, igual que el abort).
    timeout_seconds: u32 = 0,
    /// Bandera de abort (Esc del usuario). Con ella el request corre como
    /// tarea cancelable: al levantarse, el syscall bloqueado recibe la
    /// cancelación de Io y la llamada devuelve error.Aborted en ~50 ms.
    cancel: ?*const std.atomic.Value(bool) = null,
};

const FetchResult = anyerror!Response;
const WatchResult = std.Io.Cancelable!void;
const Race = union(enum) { fetch: FetchResult, abort: WatchResult, timeout: WatchResult };

/// Vigía del abort: duerme en rebanadas cortas (cada sleep es punto de
/// cancelación) y termina en cuanto la bandera se levanta.
fn watchAbort(io: std.Io, flag: *const std.atomic.Value(bool)) WatchResult {
    while (!flag.load(.acquire)) {
        try std.Io.sleep(io, std.Io.Duration.fromMilliseconds(40), .awake);
    }
}

/// Vigía del plazo: un solo sleep (punto de cancelación); si termina antes
/// que el fetch, el plazo venció.
fn watchTimeout(io: std.Io, seconds: u32) WatchResult {
    try std.Io.sleep(io, std.Io.Duration.fromSeconds(seconds), .awake);
}

fn clientFetch(
    alloc: std.mem.Allocator,
    method: std.http.Method,
    url: []const u8,
    payload: ?[]const u8,
    opts: Options,
) !Response {
    var threaded = std.Io.Threaded.init(alloc, .{});
    defer threaded.deinit();
    var client = std.http.Client{ .allocator = alloc, .io = threaded.io() };
    defer client.deinit();
    const need_race = opts.cancel != null or opts.timeout_seconds > 0;
    if (!need_race) return fetchOnce(alloc, &client, method, url, payload, opts);
    if (opts.cancel) |flag| if (flag.load(.acquire)) return error.Aborted;
    // Carrera fetch vs abort vs plazo: la primera que termina gana y las
    // demás se cancelan (si gana el abort o el plazo, el read/connect
    // bloqueado vuelve con error.Canceled y se descarta). Si no hay unidad
    // de concurrencia, se cae al fetch directo como antes: sin abort y sin
    // plazo.
    const io = threaded.io();
    var buf: [3]Race = undefined;
    var sel = std.Io.Select(Race).init(io, &buf);
    sel.concurrent(.fetch, fetchOnce, .{ alloc, &client, method, url, payload, opts }) catch
        return fetchOnce(alloc, &client, method, url, payload, opts);
    if (opts.cancel) |flag| {
        sel.concurrent(.abort, watchAbort, .{ io, flag }) catch {
            sel.cancelDiscard();
            return fetchOnce(alloc, &client, method, url, payload, opts);
        };
    }
    if (opts.timeout_seconds > 0) {
        sel.concurrent(.timeout, watchTimeout, .{ io, opts.timeout_seconds }) catch {
            sel.cancelDiscard();
            return fetchOnce(alloc, &client, method, url, payload, opts);
        };
    }
    const first = sel.await() catch {
        sel.cancelDiscard();
        return error.Aborted;
    };
    switch (first) {
        .fetch => |res| {
            sel.cancelDiscard();
            return res;
        },
        .abort => {
            sel.cancelDiscard();
            return error.Aborted;
        },
        .timeout => {
            sel.cancelDiscard();
            return error.HttpTimeout;
        },
    }
}

fn fetchOnce(
    alloc: std.mem.Allocator,
    client: *std.http.Client,
    method: std.http.Method,
    url: []const u8,
    payload: ?[]const u8,
    opts: Options,
) FetchResult {
    if (method == .POST) return postOnce(alloc, client, url, payload orelse "", opts);
    var aw = std.Io.Writer.Allocating.init(alloc);
    const extra = try alloc.alloc(std.http.Header, opts.headers.len);
    for (opts.headers, 0..) |h, i| extra[i] = .{ .name = h.name, .value = h.value };

    // El GET sigue por client.fetch: dataset.zig necesita sus redirecciones.
    const res = try client.fetch(.{
        .location = .{ .url = url },
        .method = method,
        .payload = payload,
        .extra_headers = extra,
        .response_writer = &aw.writer,
        .headers = .{
            .content_type = .{ .override = opts.content_type },
            .user_agent = .{ .override = opts.user_agent },
        },
    });
    return .{ .status = @backingInt(res.status), .body = try alloc.dupe(u8, aw.written()) };
}

/// POST con lectura de Retry-After (politica-reintentos). Copia acotada de
/// std.http.Client.fetch de Zig 0.17 (lib/std/http/Client.zig:1807-1869):
/// mismo request(.POST) con redirect_behavior=.unhandled (lo que fetch ya
/// usa para POST), transfer_encoding content_length, sendBodyUnflushed +
/// writeAll + end + flush, receiveHead y la MISMA descompresión (identity,
/// gzip, deflate, zstd). La única diferencia: recorre las cabeceras de la
/// respuesta ANTES de abrir el reader (readerDecompressing invalida los
/// strings del head) y copia Retry-After a un entero.
fn postOnce(
    alloc: std.mem.Allocator,
    client: *std.http.Client,
    url: []const u8,
    payload: []const u8,
    opts: Options,
) FetchResult {
    const extra = try alloc.alloc(std.http.Header, opts.headers.len);
    for (opts.headers, 0..) |h, i| extra[i] = .{ .name = h.name, .value = h.value };

    const uri = try std.Uri.parse(url);
    var req = try client.request(.POST, uri, .{
        .redirect_behavior = .unhandled,
        .headers = .{
            .content_type = .{ .override = opts.content_type },
            .user_agent = .{ .override = opts.user_agent },
        },
        .extra_headers = extra,
    });
    defer req.deinit();

    req.transfer_encoding = .{ .content_length = payload.len };
    var body = try req.sendBodyUnflushed(&.{});
    try body.writer.writeAll(payload);
    try body.end();
    try req.connection.?.flush();

    var response = try req.receiveHead(&.{});
    var retry_after_s: ?u32 = null;
    var it = response.head.iterateHeaders();
    while (it.next()) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, "retry-after")) {
            retry_after_s = std.fmt.parseInt(u32, std.mem.trim(u8, h.value, " \t"), 10) catch null;
        }
    }

    var aw = std.Io.Writer.Allocating.init(alloc);
    const decompress_buffer: []u8 = switch (response.head.content_encoding) {
        .identity => &.{},
        .zstd => try alloc.alloc(u8, std.compress.zstd.default_window_len),
        .deflate, .gzip => try alloc.alloc(u8, std.compress.flate.max_window_len),
        .compress => return error.UnsupportedCompressionMethod,
    };
    defer if (decompress_buffer.len > 0) alloc.free(decompress_buffer);
    var transfer_buffer: [64]u8 = undefined;
    var decompress: std.http.Decompress = undefined;
    const reader = response.readerDecompressing(&transfer_buffer, &decompress, decompress_buffer);
    _ = reader.streamRemaining(&aw.writer) catch |err| switch (err) {
        error.ReadFailed => return response.bodyErr().?,
        else => |e| return e,
    };

    return .{
        .status = @backingInt(response.head.status),
        .body = try alloc.dupe(u8, aw.written()),
        .retry_after_s = retry_after_s,
    };
}

pub fn get(alloc: std.mem.Allocator, url: []const u8, opts: Options) !Response {
    return clientFetch(alloc, .GET, url, null, opts);
}

pub fn post(alloc: std.mem.Allocator, url: []const u8, body: []const u8, opts: Options) !Response {
    return clientFetch(alloc, .POST, url, body, opts);
}
