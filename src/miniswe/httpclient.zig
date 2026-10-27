//! Cliente HTTP(S) del clon sobre std.http.Client (TLS con CAs del sistema).
//! Un request por llamada: sin pool entre llamadas (simplicidad del clon).
const std = @import("std");

pub const Response = struct { status: u16, body: []const u8 };

pub const Header = struct { name: []const u8, value: []const u8 };

pub const Options = struct {
    headers: []const Header = &.{},
    content_type: []const u8 = "application/json",
    user_agent: []const u8 = "mini-swe-agent-zig/2.4.6",
    timeout_seconds: u32 = 120,
};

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
