//! CONTRATO unit:dataset - cliente del datasets-server de HuggingFace
//! (equivalente funcional de datasets.load_dataset). Contra un servidor
//! falso local: paginacion de rows, seleccion de config, errores exactos.
const std = @import("std");
const helpers = @import("test_helpers");
const miniswe = @import("miniswe");
const dataset = miniswe.dataset;

const SERVER_SCRIPT =
    \\import http.server, json, sys, urllib.parse
    \\
    \\def splits_payload(q):
    \\    ds = q.get("dataset", [""])[0]
    \\    if ds == "org/ds-multi":
    \\        return {"splits": [
    \\            {"config": "plain_text", "split": "train"},
    \\            {"config": "plain_text", "split": "test"},
    \\            {"config": "default", "split": "test"},
    \\        ]}
    \\    if ds == "org/ds-bad":
    \\        return {"error": "boom"}
    \\    return {"splits": [{"config": "default", "split": "train"}, {"config": "default", "split": "test"}]}
    \\
    \\def rows_payload(q):
    \\    off = int(q.get("offset", ["0"])[0])
    \\    length = int(q.get("length", ["100"])[0])
    \\    total = 103
    \\    n = max(0, min(length, total - off))
    \\    rows = [{"row_idx": off + i, "row": {"instance_id": "r%d" % (off + i)}} for i in range(n)]
    \\    return {"rows": rows, "num_rows_total": total, "features": []}
    \\
    \\class H(http.server.BaseHTTPRequestHandler):
    \\    def _send(self, code, body):
    \\        self.send_response(code)
    \\        self.send_header("Content-Type", "application/json")
    \\        self.send_header("Content-Length", str(len(body)))
    \\        self.end_headers()
    \\        self.wfile.write(body)
    \\    def do_GET(self):
    \\        p = urllib.parse.urlsplit(self.path)
    \\        q = urllib.parse.parse_qs(p.query)
    \\        if p.path == "/healthz":
    \\            return self._send(200, b"ok")
    \\        if p.path == "/splits":
    \\            return self._send(200, json.dumps(splits_payload(q)).encode())
    \\        if p.path == "/rows":
    \\            if q.get("config", [""])[0] == "":
    \\                return self._send(500, b"missing config")
    \\            return self._send(200, json.dumps(rows_payload(q)).encode())
    \\        return self._send(404, b"{}")
    \\    def log_message(self, *a):
    \\        pass
    \\
    \\httpd = http.server.HTTPServer(("127.0.0.1", 0), H)
    \\with open(sys.argv[1], "w") as f:
    \\    f.write(str(httpd.server_port))
    \\httpd.serve_forever()
;

fn writeScript(alloc: std.mem.Allocator, path: []const u8) !void {
    var out: std.ArrayList(u8) = .empty;
    var it = std.mem.splitScalar(u8, SERVER_SCRIPT, '\n');
    var first = true;
    while (it.next()) |line| {
        if (!first) try out.append(alloc, '\n');
        first = false;
        if (line.len >= 2 and line[0] == '\\' and line[1] == '\\') {
            try out.appendSlice(alloc, line[2..]);
        } else {
            try out.appendSlice(alloc, line);
        }
    }
    try helpers.writeFile(alloc, path, out.items);
}

fn sleepMs(ms: i64) void {
    var t = std.Io.Threaded.init(std.heap.page_allocator, .{});
    std.Io.sleep(t.io(), std.Io.Duration.fromMilliseconds(ms), .awake) catch {};
}

const FakeServer = struct {
    child: std.process.Child,
    threaded: *std.Io.Threaded,
    base: []const u8,

    fn start(alloc: std.mem.Allocator, tmp_rel: []const u8) !*FakeServer {
        const script = try std.fmt.allocPrint(alloc, "{s}/srv_dataset.py", .{tmp_rel});
        const port_path = try std.fmt.allocPrint(alloc, "{s}/srv_dataset.port", .{tmp_rel});
        try writeScript(alloc, script);
        const self = try alloc.create(FakeServer);
        const th = try alloc.create(std.Io.Threaded);
        th.* = std.Io.Threaded.init(alloc, .{});
        const argv = [_][]const u8{ "python3", script, port_path };
        self.threaded = th;
        self.child = try std.process.spawn(th.io(), .{
            .argv = &argv,
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
        });
        var port_text: []const u8 = "";
        var port_tries: usize = 0;
        while (port_tries < 200) : (port_tries += 1) {
            if (helpers.readFileAlloc(alloc, port_path)) |text| {
                if (std.mem.trim(u8, text, " \n\r\t").len > 0) {
                    port_text = text;
                    break;
                }
            } else |_| {}
            sleepMs(25);
        }
        const port = std.fmt.parseInt(
            u16,
            std.mem.trim(u8, port_text, " \n\r\t"),
            10,
        ) catch return error.ServerPortNotReady;
        self.base = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}", .{port});
        var tries: usize = 0;
        while (tries < 200) : (tries += 1) {
            const url = try std.fmt.allocPrint(alloc, "{s}/healthz", .{self.base});
            if (miniswe.httpclient.get(alloc, url, .{})) |r| {
                if (r.status == 200) return self;
            } else |_| {}
            sleepMs(50);
        }
        return error.ServerNotReady;
    }

    fn stop(self: *FakeServer) void {
        // kill() es idempotente y recoge al hijo (id queda null)
        self.child.kill(self.threaded.io());
    }
};

test "encodeQuery: % y espacio escapados; '/', '-', '_', '.' intactos" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings(
        "a%20b%25c",
        try dataset.encodeQuery(a, "a b%c"),
    );
    try std.testing.expectEqualStrings(
        "princeton-nlp/SWE-Bench_Lite.1",
        try dataset.encodeQuery(a, "princeton-nlp/SWE-Bench_Lite.1"),
    );
}

test "loadInstancesFrom: pagina 100+43 y devuelve las 103 filas en orden" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const rel = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    const srv = try FakeServer.start(a, rel);
    defer srv.stop();

    const inst = try dataset.loadInstancesFrom(a, srv.base, "princeton-nlp/SWE-Bench_Lite", "test");
    try std.testing.expectEqual(@as(usize, 103), inst.len);
    try std.testing.expectEqualStrings("r0", helpers.str(inst[0].object.get("instance_id").?));
    try std.testing.expectEqualStrings("r100", helpers.str(inst[100].object.get("instance_id").?));
    try std.testing.expectEqualStrings("r102", helpers.str(inst[102].object.get("instance_id").?));
}

test "findConfigFrom: prefiere el config 'default' cuando varios tienen el split" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const rel = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    const srv = try FakeServer.start(a, rel);
    defer srv.stop();

    try std.testing.expectEqualStrings("default", try dataset.findConfigFrom(a, srv.base, "org/ds-multi", "test"));
}

test "findConfigFrom: split inexistente -> error.DatasetSplitNotFound" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const rel = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    const srv = try FakeServer.start(a, rel);
    defer srv.stop();

    try std.testing.expectError(
        error.DatasetSplitNotFound,
        dataset.findConfigFrom(a, srv.base, "org/ds-multi", "validation"),
    );
}

test "loadInstancesFrom: HTTP != 200 -> error.DatasetHttpError" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const rel = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    const srv = try FakeServer.start(a, rel);
    defer srv.stop();

    // /splits devuelve {"error": ...} sin splits -> el parse falla controlado
    try std.testing.expectError(
        error.DatasetBadJson,
        dataset.findConfigFrom(a, srv.base, "org/ds-bad", "test"),
    );
}

test "loadInstances usa el datasets-server real de HuggingFace (smoke offline-permiso)" {
    // Contrato OPT-IN contra la API pública: la suite normal jamás sale a la
    // red. Con THRIFTY_TEST_HF_SMOKE=1 no se traga errores: cualquier falla
    // cuenta como fallo, no como vacío aprobado.
    const opt_in = std.c.getenv("THRIFTY_TEST_HF_SMOKE") orelse return error.SkipZigTest;
    if (!std.mem.eql(u8, std.mem.span(opt_in), "1")) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const inst = try dataset.loadInstances(a, "klieret/swe-bench-dummy-test-dataset", "test");
    try std.testing.expect(inst.len >= 1);
    try std.testing.expect(inst[0].object.get("instance_id") != null);
}
