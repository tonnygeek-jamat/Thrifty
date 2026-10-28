//! Cliente HTTP(S) del clon sobre std.http.Client (TLS con CAs del sistema).
//! Un request por llamada: sin pool entre llamadas (simplicidad del clon).
const std = @import("std");

pub const Response = struct { status: u16, body: []const u8 };

pub const Header = struct { name: []const u8, value: []const u8 };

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
    var aw = std.Io.Writer.Allocating.init(alloc);
    const extra = try alloc.alloc(std.http.Header, opts.headers.len);
    for (opts.headers, 0..) |h, i| extra[i] = .{ .name = h.name, .value = h.value };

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

pub fn get(alloc: std.mem.Allocator, url: []const u8, opts: Options) !Response {
    return clientFetch(alloc, .GET, url, null, opts);
}

pub fn post(alloc: std.mem.Allocator, url: []const u8, body: []const u8, opts: Options) !Response {
    return clientFetch(alloc, .POST, url, body, opts);
}
