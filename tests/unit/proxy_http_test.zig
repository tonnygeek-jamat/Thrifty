//! CONTRATO unit:proxy-http — Thrifty no atraviesa proxies, pero sabe decir
//! cuándo el entorno pediría uno y cuándo NO_PROXY/loopback lo excluye.
const std = @import("std");
const miniswe = @import("miniswe");
const httpclient = miniswe.httpclient;

const testing = std.testing;

fn env(a: std.mem.Allocator, pairs: []const [2][]const u8) !std.process.Environ.Map {
    var out = std.process.Environ.Map.init(a);
    for (pairs) |pair| try out.put(pair[0], pair[1]);
    return out;
}

fn hitVar(hit: ?httpclient.ProxyHit) ?[]const u8 {
    return if (hit) |h| h.var_name else null;
}

test "la matriz scheme/variable respeta mayúsculas, minúsculas y ALL_PROXY" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var https = try env(a, &.{.{ "HTTPS_PROXY", "http://proxy.example:3128" }});
    try testing.expectEqualStrings("HTTPS_PROXY", hitVar(httpclient.proxyFor("https://api.z.ai/v1", &https)).?);

    var https_lower = try env(a, &.{.{ "https_proxy", "http://proxy.example:3128" }});
    try testing.expectEqualStrings("https_proxy", hitVar(httpclient.proxyFor("https://api.z.ai/v1", &https_lower)).?);

    var only_https = try env(a, &.{.{ "HTTPS_PROXY", "http://proxy.example:3128" }});
    try testing.expect(hitVar(httpclient.proxyFor("http://api.z.ai/v1", &only_https)) == null);

    var all = try env(a, &.{.{ "ALL_PROXY", "http://proxy.example:3128" }});
    try testing.expectEqualStrings("ALL_PROXY", hitVar(httpclient.proxyFor("http://api.z.ai/v1", &all)).?);
}

test "los valores vacíos se ignoran" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var empty = try env(a, &.{.{ "HTTPS_PROXY", "" }});
    try testing.expect(httpclient.proxyFor("https://api.z.ai/v1", &empty) == null);
}

test "loopback nunca pide proxy" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var e = try env(a, &.{.{ "HTTPS_PROXY", "http://proxy.example:3128" }});
    for ([_][]const u8{
        "https://localhost/v1",
        "https://api.localhost/v1",
        "http://127.0.0.1:20423/v1",
        "http://127.8.8.8/v1",
        "http://[::1]:20423/v1",
    }) |url| try testing.expect(httpclient.proxyFor(url, &e) == null);
}

test "NO_PROXY admite sufijo, puerto y wildcard" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var suffix = try env(a, &.{
        .{ "HTTPS_PROXY", "http://proxy.example:3128" },
        .{ "NO_PROXY", ".ejemplo.com, api.z.ai" },
    });
    try testing.expect(httpclient.proxyFor("https://a.ejemplo.com/v1", &suffix) == null);
    try testing.expect(httpclient.proxyFor("https://api.z.ai:8443/v1", &suffix) == null);
    try testing.expect(hitVar(httpclient.proxyFor("https://otro.z.ai/v1", &suffix)) != null);

    var wildcard = try env(a, &.{
        .{ "HTTP_PROXY", "http://proxy.example:3128" },
        .{ "no_proxy", "*" },
    });
    try testing.expect(httpclient.proxyFor("http://api.z.ai/v1", &wildcard) == null);

    var ipv6 = try env(a, &.{
        .{ "HTTP_PROXY", "http://proxy.example:3128" },
        .{ "NO_PROXY", "[2001:db8::1]:8080" },
    });
    try testing.expect(httpclient.proxyFor("http://[2001:db8::1]:8080/v1", &ipv6) == null);
    try testing.expect(httpclient.proxyFor("http://127.0.0.1/v1", &ipv6) == null);

    var not_loopback = try env(a, &.{.{ "HTTP_PROXY", "http://proxy.example:3128" }});
    try testing.expect(hitVar(httpclient.proxyFor("http://127.0.0.999/v1", &not_loopback)) != null);
}
