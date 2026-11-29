//! Cliente HTTP(S) del clon sobre std.http.Client (TLS con CAs del sistema).
//! Un request por llamada, salvo los POST con `keep_alive` (los del modelo),
//! que reusan la conexión del anterior por un pool del proceso (fx:
//! HttpPool). Sin túneles proxy (limitación documentada; `proxyFor` sólo la
//! detecta).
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

/// Recibe el cuerpo de la respuesta por pedazos, en cuanto llegan del socket
/// (streaming SSE). La llamada igual devuelve el cuerpo completo.
pub const BodySink = struct {
    ctx: *anyopaque,
    write: *const fn (ctx: *anyopaque, bytes: []const u8) void,
};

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
    const suffix = ".localhost";
    if (host.len > suffix.len and std.ascii.eqlIgnoreCase(host[host.len - suffix.len ..], suffix)) return true;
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
    const entry = entry_in;
    if (entry.len > 0 and entry[0] == '[') {
        const end = std.mem.indexOfScalar(u8, entry, ']') orelse return entry[1..];
        return entry[1..end];
    }
    if (std.mem.indexOfScalar(u8, entry, ':')) |first_colon| {
        // Solo host:port trae un único ':'; IPv6 sin corchetes lleva más de uno.
        if (std.mem.indexOfScalarPos(u8, entry, first_colon + 1, ':') == null) {
            return entry[0..first_colon];
        }
    }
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
    /// Plazo de INACTIVIDAD en segundos; 0 = sin plazo. Cuenta desde el
    /// arranque y se reinicia con cada avance (cuerpo enviado, cabecera
    /// recibida, cada pedazo del cuerpo leído): un streaming que sigue
    /// mandando bytes nunca vence, una conexión muda sí. Vencido, la llamada
    /// devuelve error.HttpIdleTimeout.
    idle_timeout_seconds: u32 = 0,
    /// Bandera de abort (Esc del usuario). Con ella el request corre como
    /// tarea cancelable: al levantarse, el syscall bloqueado recibe la
    /// cancelación de Io y la llamada devuelve error.Aborted en ~50 ms.
    cancel: ?*const std.atomic.Value(bool) = null,
    /// Solo POST: cada pedazo del cuerpo pasa por aquí al llegar.
    body_sink: ?BodySink = null,
    /// Solo POST: reusa la conexión ociosa del POST anterior al mismo origen
    /// (pool del proceso, como fx). Sin él, cada llamada abre y cierra la
    /// suya: TCP, TLS y las CAs del sistema otra vez.
    keep_alive: bool = false,
};

const FetchResult = anyerror!Response;
const WatchResult = std.Io.Cancelable!void;
const Race = union(enum) { fetch: FetchResult, abort: WatchResult, timeout: WatchResult, idle: WatchResult };

/// Último avance del request (ms del reloj `awake`): lo escribe el fetch y
/// lo lee el vigía de inactividad.
const Activity = struct {
    io: std.Io,
    last_ms: std.atomic.Value(i64),

    fn init(io: std.Io) Activity {
        return .{ .io = io, .last_ms = std.atomic.Value(i64).init(awakeMs(io)) };
    }

    fn touch(self: *Activity) void {
        self.last_ms.store(awakeMs(self.io), .release);
    }
};

fn awakeMs(io: std.Io) i64 {
    return std.Io.Clock.awake.now(io).toMilliseconds();
}

fn touchActivity(activity: ?*Activity) void {
    if (activity) |a| a.touch();
}

/// Vigía de inactividad: duerme en rebanadas de hasta 1 s (cada sleep es
/// punto de cancelación) y termina cuando pasan `seconds` sin avance.
fn watchIdle(io: std.Io, activity: *Activity, seconds: u32) WatchResult {
    const window_ms: i64 = @as(i64, seconds) * std.time.ms_per_s;
    while (true) {
        const left = activity.last_ms.load(.acquire) + window_ms - awakeMs(io);
        if (left <= 0) return;
        try std.Io.sleep(io, std.Io.Duration.fromMilliseconds(@min(left, 1000)), .awake);
    }
}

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
    return race(alloc, &client, threaded.io(), method, url, payload, opts, null);
}

/// Hasta dónde llegó un POST: mientras el cuerpo no salió entero, el
/// servidor no pudo procesarlo y reenviarlo es seguro.
const Progress = enum(u8) { sending, sent, answered };

/// Un request con `client` sobre `io`, con abort y plazo si los hay.
/// `progress` (opcional) avanza cuando el cuerpo terminó de salir y cuando
/// llegó la cabecera de la respuesta.
fn race(
    alloc: std.mem.Allocator,
    client: *std.http.Client,
    io: std.Io,
    method: std.http.Method,
    url: []const u8,
    payload: ?[]const u8,
    opts: Options,
    progress: ?*std.atomic.Value(Progress),
) !Response {
    const need_race = opts.cancel != null or opts.timeout_seconds > 0 or opts.idle_timeout_seconds > 0;
    if (!need_race) return fetchOnce(alloc, client, method, url, payload, opts, progress, null);
    if (opts.cancel) |flag| if (flag.load(.acquire)) return error.Aborted;
    // Carrera fetch vs abort vs plazo total vs inactividad: la primera que
    // termina gana y las demás se cancelan (si gana un vigía, el
    // read/connect bloqueado vuelve con error.Canceled y se descarta). Si no
    // hay unidad de concurrencia, se cae al fetch directo como antes: sin
    // abort y sin plazos.
    var activity = Activity.init(io);
    var buf: [4]Race = undefined;
    var sel = std.Io.Select(Race).init(io, &buf);
    sel.concurrent(.fetch, fetchOnce, .{ alloc, client, method, url, payload, opts, progress, &activity }) catch
        return fetchOnce(alloc, client, method, url, payload, opts, progress, null);
    if (opts.cancel) |flag| {
        sel.concurrent(.abort, watchAbort, .{ io, flag }) catch {
            sel.cancelDiscard();
            return fetchOnce(alloc, client, method, url, payload, opts, progress, null);
        };
    }
    if (opts.timeout_seconds > 0) {
        sel.concurrent(.timeout, watchTimeout, .{ io, opts.timeout_seconds }) catch {
            sel.cancelDiscard();
            return fetchOnce(alloc, client, method, url, payload, opts, progress, null);
        };
    }
    if (opts.idle_timeout_seconds > 0) {
        sel.concurrent(.idle, watchIdle, .{ io, &activity, opts.idle_timeout_seconds }) catch {
            sel.cancelDiscard();
            return fetchOnce(alloc, client, method, url, payload, opts, progress, null);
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
        .idle => {
            sel.cancelDiscard();
            return error.HttpIdleTimeout;
        },
    }
}

const max_response_bytes: usize = 64 * 1024 * 1024;

fn fetchOnce(
    alloc: std.mem.Allocator,
    client: *std.http.Client,
    method: std.http.Method,
    url: []const u8,
    payload: ?[]const u8,
    opts: Options,
    progress: ?*std.atomic.Value(Progress),
    activity: ?*Activity,
) FetchResult {
    if (method == .POST) return postOnce(alloc, client, url, payload orelse "", opts, progress, activity);
    var aw = std.Io.Writer.Allocating.init(alloc);
    errdefer aw.deinit();
    const extra = try alloc.alloc(std.http.Header, opts.headers.len);
    defer alloc.free(extra);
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
    if (aw.written().len > max_response_bytes) return error.ResponseTooLarge;
    return .{ .status = @backingInt(res.status), .body = try aw.toOwnedSlice() };
}

/// Causa de un `error.ReadFailed` del cuerpo. Con el head ya leído, la
/// cancelación de Io (Esc, steering, plazo) o un corte de red fallan en la
/// conexión, no en el protocolo: `bodyErr()` vale null y desenvolverlo con
/// `.?` era un panic (PLAN_PARIDAD_CACHE_DSH §5 B1). Se devuelve el error de
/// cuerpo si lo hay, si no el de la conexión, y si no `ReadFailed`.
fn readFailure(response: *const std.http.Client.Response) anyerror {
    if (response.bodyErr()) |e| return e;
    if (response.request.connection) |conn| {
        if (conn.stream_reader.err) |e| return e;
    }
    return error.ReadFailed;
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
    progress: ?*std.atomic.Value(Progress),
    activity: ?*Activity,
) FetchResult {
    const extra = try alloc.alloc(std.http.Header, opts.headers.len);
    defer alloc.free(extra);
    for (opts.headers, 0..) |h, i| extra[i] = .{ .name = h.name, .value = h.value };

    const uri = try std.Uri.parse(url);
    var req = try client.request(.POST, uri, .{
        .redirect_behavior = .unhandled,
        .headers = .{
            .content_type = .{ .override = opts.content_type },
            .user_agent = .{ .override = opts.user_agent },
            // Con gzip + chunked, el lector descomprimido termina antes del
            // chunk final y std cierra la conexión en vez de devolverla al
            // pool (fx tampoco pide compresión).
            .accept_encoding = if (opts.keep_alive) .{ .override = "identity" } else .default,
        },
        .extra_headers = extra,
    });
    defer req.deinit();
    // Una conexión que falló a medias (envío cortado, abort, plazo, cuerpo
    // incompleto) no vuelve al pool: std no la marca cuando falla el envío y
    // el siguiente request la heredaría muerta (fx 0df95afb).
    errdefer if (req.connection) |conn| {
        conn.closing = true;
    };

    req.transfer_encoding = .{ .content_length = payload.len };
    var body = try req.sendBodyUnflushed(&.{});
    try body.writer.writeAll(payload);
    try body.end();
    try req.connection.?.flush();
    if (progress) |p| p.store(.sent, .release);
    touchActivity(activity);

    var response = try req.receiveHead(&.{});
    if (progress) |p| p.store(.answered, .release);
    touchActivity(activity);
    var retry_after_s: ?u32 = null;
    var it = response.head.iterateHeaders();
    while (it.next()) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, "retry-after")) {
            retry_after_s = std.fmt.parseInt(u32, std.mem.trim(u8, h.value, " \t"), 10) catch null;
        }
    }

    var aw = std.Io.Writer.Allocating.init(alloc);
    errdefer aw.deinit();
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
    // Una lectura por vuelta: el pedazo sale al sink (si lo hay) en cuanto
    // llega, sin esperar al final del cuerpo, y cada pedazo cuenta como
    // avance para el plazo de inactividad (mismo resultado que
    // streamRemaining: se lee hasta EndOfStream).
    while (true) {
        const before = aw.written().len;
        const limit = max_response_bytes -| before;
        _ = reader.stream(&aw.writer, .limited(limit + 1)) catch |err| switch (err) {
            error.EndOfStream => break,
            error.ReadFailed => return readFailure(&response),
            else => |e| return e,
        };
        const written = aw.written();
        if (written.len > max_response_bytes) return error.ResponseTooLarge;
        if (written.len > before) {
            touchActivity(activity);
            if (opts.body_sink) |sink| sink.write(sink.ctx, written[before..]);
        }
    }

    return .{
        .status = @backingInt(response.head.status),
        .body = try aw.toOwnedSlice(),
        .retry_after_s = retry_after_s,
    };
}

pub fn get(alloc: std.mem.Allocator, url: []const u8, opts: Options) !Response {
    return clientFetch(alloc, .GET, url, null, opts);
}

pub fn patch(alloc: std.mem.Allocator, url: []const u8, body: []const u8, opts: Options) !Response {
    return clientFetch(alloc, .PATCH, url, body, opts);
}

pub fn delete(alloc: std.mem.Allocator, url: []const u8, opts: Options) !Response {
    return clientFetch(alloc, .DELETE, url, null, opts);
}

pub fn post(alloc: std.mem.Allocator, url: []const u8, body: []const u8, opts: Options) !Response {
    if (opts.keep_alive) {
        if (acquirePoolFor(url)) |p| {
            defer p.busy.store(false, .release);
            return pooledPost(alloc, p, url, body, opts);
        }
    }
    return clientFetch(alloc, .POST, url, body, opts);
}

/// Inactiva más de esto, la conexión ociosa del pool se descarta en vez de
/// reusarse (fx: 30 s; open.bigmodel.cn la mantiene abierta ≥ 95 s). Los
/// contratos lo bajan para probar el descarte.
pub var pool_idle_ttl_ms: i64 = 30_000;

/// Ranuras independientes de keep-alive por origen: alternar entre orígenes
/// (p. ej. renovación OAuth + proveedor principal, o cambio de modelo) no
/// invalida la conexión TLS caliente del otro origen.
pub const pool_slot_count = 4;

const Pool = struct {
    busy: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    ready: bool = false,
    threaded: std.Io.Threaded = undefined,
    client: std.http.Client = undefined,
    /// Origen (esquema://host:puerto) de la conexión ociosa y cuándo volvió
    /// al pool (ms, reloj real).
    origin_buf: [256]u8 = undefined,
    origin_len: usize = 0,
    last_clean_ms: i64 = 0,

    fn origin(self: *const Pool) []const u8 {
        return self.origin_buf[0..self.origin_len];
    }

    fn noteClean(self: *Pool, origin_now: []const u8) void {
        if (origin_now.len > self.origin_buf.len) return;
        @memcpy(self.origin_buf[0..origin_now.len], origin_now);
        self.origin_len = origin_now.len;
        self.last_clean_ms = awakeMs(self.threaded.io());
    }

    fn ensureReady(self: *Pool) *Pool {
        if (!self.ready) {
            self.threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
            self.client = .{ .allocator = std.heap.smp_allocator, .io = self.threaded.io() };
            self.client.connection_pool.free_size = 1;
            self.ready = true;
        }
        return self;
    }
};

var pool_slots: [pool_slot_count]Pool = @splat(.{});

fn acquirePoolFor(url: []const u8) ?*Pool {
    const target = originOf(url);
    // 1) Afinidad exacta por origen caliente.
    for (&pool_slots) |*slot| {
        if (slot.busy.load(.monotonic)) continue;
        if (slot.ready and slot.origin_len > 0 and std.mem.eql(u8, slot.origin(), target)) {
            if (slot.busy.cmpxchgStrong(false, true, .acquire, .monotonic) == null) {
                return slot.ensureReady();
            }
        }
    }
    // 2) Ranura vacía disponible.
    for (&pool_slots) |*slot| {
        if (slot.busy.load(.monotonic)) continue;
        if (!slot.ready or slot.origin_len == 0) {
            if (slot.busy.cmpxchgStrong(false, true, .acquire, .monotonic) == null) {
                return slot.ensureReady();
            }
        }
    }
    // 3) Reusar la ranura libre más antigua.
    var oldest: ?*Pool = null;
    var oldest_ms: i64 = std.math.maxInt(i64);
    for (&pool_slots) |*slot| {
        if (slot.busy.load(.monotonic)) continue;
        if (slot.last_clean_ms < oldest_ms) {
            oldest_ms = slot.last_clean_ms;
            oldest = slot;
        }
    }
    if (oldest) |slot| {
        if (slot.busy.cmpxchgStrong(false, true, .acquire, .monotonic) == null) {
            return slot.ensureReady();
        }
    }
    for (&pool_slots) |*slot| {
        if (slot.busy.cmpxchgStrong(false, true, .acquire, .monotonic) == null) {
            return slot.ensureReady();
        }
    }
    return null;
}

/// "https://host:puerto" de una URL (sin ruta): lo que comparte una
/// conexión del pool.
fn originOf(url: []const u8) []const u8 {
    const scheme_end = std.mem.indexOf(u8, url, "://") orelse return url;
    const rest = url[scheme_end + 3 ..];
    const slash = std.mem.indexOfScalar(u8, rest, '/') orelse rest.len;
    return url[0 .. scheme_end + 3 + slash];
}

/// Fallas del envío: el cuerpo no salió entero, así que el servidor no pudo
/// procesar el request.
fn isSendError(err: anyerror) bool {
    return switch (err) {
        error.WriteFailed,
        error.BrokenPipe,
        error.ConnectionResetByPeer,
        error.SocketUnconnected,
        => true,
        else => false,
    };
}

/// Una conexión HTTP/1.1 ociosa no tiene nada que leer: si su socket quedó
/// legible (FIN, RST, close_notify de TLS) o trae bytes sin leer, el
/// servidor la cerró (la misma prueba de curl y urllib3).
fn idleConnectionAlive(pool_: *std.http.Client.ConnectionPool) bool {
    const node = pool_.free.last orelse return false;
    const conn: *std.http.Client.Connection = @alignCast(@fieldParentPtr("pool_node", node));
    if (conn.stream_reader.interface.bufferedLen() > 0) return false;
    var fds = [_]std.posix.pollfd{.{ .fd = conn.stream_reader.stream.socket.handle, .events = std.posix.POLL.IN, .revents = 0 }};
    const ready = std.posix.poll(&fds, 0) catch return false;
    return ready == 0;
}

/// Cierra las conexiones ociosas del pool (fx: drainIfStale).
fn dropIdle(pool_: *std.http.Client.ConnectionPool, io: std.Io) void {
    pool_.mutex.lockUncancelable(io);
    defer pool_.mutex.unlock(io);
    while (pool_.free.popFirst()) |node| {
        const conn: *std.http.Client.Connection = @alignCast(@fieldParentPtr("pool_node", node));
        pool_.free_len -= 1;
        conn.destroy(io);
    }
}

/// POST por el pool. Antes de mandar nada, la conexión ociosa se descarta
/// si es de otro origen, si lleva más del TTL sin uso o si el servidor ya
/// la cerró. Reusada, solo se reintenta (una vez, al instante, en una
/// nueva) si se cortó mientras salía el cuerpo: un request incompleto no se
/// procesa. Si el cuerpo ya salió entero, el servidor pudo generar (y
/// cobrar) aunque no responda, así que el error sube a litellm sin reenviar.
fn pooledPost(alloc: std.mem.Allocator, p: *Pool, url: []const u8, payload: []const u8, opts: Options) !Response {
    const io = p.threaded.io();
    const target = originOf(url);
    const conns = &p.client.connection_pool;
    if (conns.free_len > 0) {
        const keep = p.origin_len > 0 and std.mem.eql(u8, p.origin(), target) and
            awakeMs(io) - p.last_clean_ms <= pool_idle_ttl_ms and idleConnectionAlive(conns);
        if (!keep) dropIdle(conns, io);
    }
    const reused = conns.free_len > 0;
    // std fija el reloj de los handshakes al cargar las CAs y valida contra
    // él cada certificado nuevo: en una sesión larga quedaría viejo (fx
    // b7b8af89: TlsInitializationFailed tras renovarse el certificado).
    if (p.client.now != null) p.client.now = std.Io.Clock.real.now(io);
    p.origin_len = 0;
    var progress = std.atomic.Value(Progress).init(.sending);
    const res = race(alloc, &p.client, io, .POST, url, payload, opts, &progress) catch |err| retry: {
        if (!reused or progress.load(.acquire) != .sending or !isSendError(err)) return err;
        if (opts.cancel) |flag| if (flag.load(.acquire)) return err;
        progress.store(.sending, .release);
        break :retry try race(alloc, &p.client, io, .POST, url, payload, opts, &progress);
    };
    // Solo hay algo que reusar si std devolvió la conexión al pool (no lo
    // hace con `Connection: close`, HTTP/1.0 o un cuerpo sin terminar).
    if (conns.free_len > 0) p.noteClean(target);
    return res;
}

test "httpclient Pool: conserva afinidad por origen en múltiples ranuras" {
    const a = acquirePoolFor("https://api.deepseek.com/v1/chat/completions").?;
    a.noteClean("https://api.deepseek.com");
    a.busy.store(false, .release);

    const b = acquirePoolFor("https://oauth2.googleapis.com/token").?;
    try std.testing.expect(b != a);
    b.noteClean("https://oauth2.googleapis.com");
    b.busy.store(false, .release);

    const a_again = acquirePoolFor("https://api.deepseek.com/v1/models").?;
    defer a_again.busy.store(false, .release);
    try std.testing.expectEqual(a, a_again);

    const b_again = acquirePoolFor("https://oauth2.googleapis.com/token").?;
    defer b_again.busy.store(false, .release);
    try std.testing.expectEqual(b, b_again);
}
