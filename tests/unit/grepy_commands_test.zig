//! CONTRATO unit:grepy-commands — los comandos que Grepy construye son los
//! que los motores aceptan, y el modelo recibe la búsqueda que pidió.
//!
//! PLAN_GREPY_INDEXACION fases 1–4, verificado contra rg 15.0.0, zg 0.2.2 y
//! codegraph 1.6.2 (exact-shaping, 2026-10-31):
//! - DO_NOT_TRACK en toda la sesión.
//! - Flags de codegraph por op (rechaza con rc 1 los que una op no conoce).
//! - exact: tipo de archivo normalizado, regex rota → literal con aviso,
//!   `\n` con -U, -n con -o, limit 0, multiline sin -C.
//! - concept: limit hasta 30 en zg; semble con su cache propio.
//! - auto: los flags y las señales de código deciden exact.
//! - Veto parcial y sus exenciones (`git grep <rev>`, logs fuera del repo).
const std = @import("std");
const miniswe = @import("miniswe");
const helpers = @import("test_helpers");
const grepy = miniswe.grepy;
const actions_toolcall = miniswe.models.actions_toolcall;
const testing = std.testing;

fn has(h: []const u8, n: []const u8) bool {
    return std.mem.indexOf(u8, h, n) != null;
}

fn expectHas(h: []const u8, n: []const u8) !void {
    if (!has(h, n)) {
        std.debug.print("\nfalta {s}\nen    {s}\n", .{ n, h });
        return error.TestExpectedSubstring;
    }
}

fn expectLacks(h: []const u8, n: []const u8) !void {
    if (has(h, n)) {
        std.debug.print("\nsobra {s}\nen    {s}\n", .{ n, h });
        return error.TestUnexpectedSubstring;
    }
}

test "fase 1: la sesión Grepy hereda DO_NOT_TRACK=1" {
    const env = grepy.sessionEnvDefaults();
    var found = false;
    for (env) |kv| {
        if (std.mem.eql(u8, kv[0], "DO_NOT_TRACK")) {
            try testing.expectEqualStrings("1", kv[1]);
            found = true;
        }
    }
    try testing.expect(found);
}

test "fase 2: cada op de codegraph recibe solo los flags que acepta" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Case = struct { op: grepy.GraphOp, file: bool, limit: bool };
    const cases = [_]Case{
        .{ .op = .node, .file = true, .limit = false },
        .{ .op = .callers, .file = true, .limit = true },
        .{ .op = .callees, .file = true, .limit = true },
        .{ .op = .impact, .file = true, .limit = false },
        .{ .op = .affected, .file = false, .limit = false },
        .{ .op = .explore, .file = false, .limit = false },
    };
    for (cases) |c| {
        const cmd = try grepy.buildCommand(a, .{ .query = "run", .mode = .graph, .graph_op = c.op, .path = "src/a.ts", .limit = 5 });
        try testing.expectEqual(c.file, has(cmd, "--file"));
        try testing.expectEqual(c.limit, has(cmd, "--limit"));
    }
    // affected: la ruta va como posicional, sin duplicarse.
    const aff = try grepy.buildCommand(a, .{ .query = "src/a.ts", .mode = .graph, .graph_op = .affected, .path = "src/a.ts" });
    try testing.expectEqualStrings("codegraph affected 'src/a.ts'", aff);
    const aff2 = try grepy.buildCommand(a, .{ .query = "src/a.ts", .mode = .graph, .graph_op = .affected, .path = "src/b.ts" });
    try testing.expectEqualStrings("codegraph affected 'src/a.ts' 'src/b.ts'", aff2);
    // limit 0 = sin límite.
    const zero = try grepy.buildCommand(a, .{ .query = "run", .mode = .graph, .graph_op = .callers, .limit = 0 });
    try testing.expectEqualStrings("codegraph callers 'run'", zero);
}

test "fase 2: --file relativo a la raíz (codegraph ignora rutas absolutas)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const opts: grepy.BuildOptions = .{ .root = "/repo" };
    const abs = try grepy.buildCommandWith(a, .{ .query = "run", .mode = .graph, .graph_op = .callers, .path = "/repo/src/a.ts" }, opts);
    try testing.expectEqualStrings("codegraph callers --file 'src/a.ts' 'run'", abs);
    // Sesión en subcarpeta: la ruta relativa al cwd se prefija.
    const sub = try grepy.buildCommandWith(a, .{ .query = "run", .mode = .graph, .graph_op = .node, .path = "x.ts" }, .{ .root = "/repo", .cwd_rel = "apps/web" });
    try testing.expectEqualStrings("codegraph node --file 'apps/web/x.ts' 'run'", sub);
}

test "fase 3: file_type se normaliza a tipo de rg o glob" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Case = struct { in: []const u8, glob: bool, out: []const u8 };
    const cases = [_]Case{
        .{ .in = "zig", .glob = false, .out = "zig" },
        .{ .in = "rust", .glob = false, .out = "rust" },
        .{ .in = "rs", .glob = true, .out = "*.rs" },
        .{ .in = ".zig", .glob = true, .out = "*.zig" },
        .{ .in = "*.zig", .glob = true, .out = "*.zig" },
        .{ .in = "tsx", .glob = true, .out = "*.tsx" },
        .{ .in = "src/**/*.ts", .glob = true, .out = "src/**/*.ts" },
    };
    for (cases) |c| {
        switch (try grepy.normalizeFileType(a, c.in)) {
            .type_name => |t| {
                try testing.expect(!c.glob);
                try testing.expectEqualStrings(c.out, t);
            },
            .glob => |g| {
                try testing.expect(c.glob);
                try testing.expectEqualStrings(c.out, g);
            },
        }
    }
    const cmd = try grepy.buildCommand(a, .{ .query = "x", .mode = .exact, .file_type = "*.zig" });
    try expectHas(cmd, "--glob='*.zig'");
    try expectLacks(cmd, " -t ");
    const rs = try grepy.buildCommand(a, .{ .query = "x", .mode = .exact, .file_type = "rs" });
    try expectHas(rs, "--glob='*.rs'");
    // Con include, file_type sobra (rg lo ignora junto a un glob).
    const inc = try grepy.buildCommand(a, .{ .query = "x", .mode = .exact, .file_type = "zig", .include = "*_test.zig" });
    try expectLacks(inc, "-t 'zig'");
    try expectHas(inc, "--glob='*_test.zig'");
}

test "fase 3: exact -n con -o, limit 0, \\n con -U y multiline sin -C" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const o = try grepy.buildCommand(a, .{ .query = "x", .mode = .exact, .only_match = true });
    try expectHas(o, "rg -n ");
    try expectHas(o, " -o");
    const zero = try grepy.buildCommand(a, .{ .query = "x", .mode = .exact, .limit = 0 });
    try expectLacks(zero, "head");
    try expectLacks(zero, "pipefail");
    const nl = try grepy.buildCommand(a, .{ .query = "foo\\nbar", .mode = .exact });
    try expectHas(nl, " -U");
    const ml = try grepy.buildCommand(a, .{ .query = "fn\\s+run", .mode = .exact, .multiline = true, .context = 3 });
    try expectHas(ml, " -U");
    try expectLacks(ml, "-C 3");
    // Sin shaping no hay --json (nadie lo proyectaría); con shaping sí, y
    // el tope lo aplica el arnés contando matches.
    try expectLacks(ml, "--json");
    const shaped = try grepy.buildCommandWith(a, .{ .query = "fn run", .mode = .exact, .multiline = true, .limit = 5 }, .{ .shaped = true });
    try expectHas(shaped, "rg --json");
    try expectHas(shaped, "--sort=path");
    try expectLacks(shaped, "head -n");
    // count/files no admiten --json.
    const cnt = try grepy.buildCommandWith(a, .{ .query = "x", .mode = .exact, .multiline = true, .count = true }, .{ .shaped = true });
    try expectLacks(cnt, "--json");
}

test "fase 3: un regex roto se busca como literal y lo dice; sin metacaracteres no cambia nada" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bad = try grepy.buildCommand(a, .{ .query = "isEnabled(", .mode = .exact });
    try expectHas(bad, "e=$(rg -q -e 'isEnabled(' -- /dev/null 2>&1)");
    try expectHas(bad, "grep -q 'regex parse error'");
    try expectHas(bad, "searched it as literal text");
    try expectHas(bad, " -F -- 'isEnabled('");
    try expectHas(bad, "; else rg -n ");
    // Con limit, pipefail va una sola vez al principio y head en las tres
    // ramas (PCRE2 para look-around, literal para un regex roto, normal).
    const lim = try grepy.buildCommand(a, .{ .query = "a(b", .mode = .exact, .limit = 4 });
    try testing.expect(std.mem.startsWith(u8, lim, "set -o pipefail; e=$("));
    try testing.expectEqual(@as(usize, 3), std.mem.count(u8, lim, "| head -n 4"));
    try expectHas(lim, "rg -P -n ");
    // fixed o sin metacaracteres: el comando histórico.
    const plain = try grepy.buildCommand(a, .{ .query = "load_unified", .mode = .exact });
    try testing.expectEqualStrings("rg -n --hidden --max-columns=4096 --glob='!node_modules/**' --glob='!.git/**' -- 'load_unified'", plain);
    const fixed = try grepy.buildCommand(a, .{ .query = "a(b", .mode = .exact, .fixed = true });
    try expectLacks(fixed, "/dev/null");
}

test "fase 3: el regex roto se reintenta en un shell real (rg presente)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const host_path = if (std.c.getenv("PATH")) |p| std.mem.span(p) else return error.SkipZigTest;
    var env = try helpers.makeEnv(a, &.{.{ "PATH", host_path }});
    defer env.deinit();
    const probe = helpers.runChild(a, &.{ "/bin/sh", "-c", "command -v rg" }, &env) catch return error.SkipZigTest;
    if (probe.code != 0) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    try helpers.writeFile(a, try std.fmt.allocPrint(a, "{s}/a.ts", .{repo}), "if (isEnabled(flag)) run();\n");
    const cmd = try grepy.buildCommand(a, .{ .query = "isEnabled(", .mode = .exact });
    const res = try helpers.runChild(a, &.{ "/bin/sh", "-c", try std.fmt.allocPrint(a, "cd '{s}' && {s}", .{ repo, cmd }) }, &env);
    try expectHas(res.stdout, "[Grepy: the query is not a valid regex");
    try expectHas(res.stdout, "a.ts:1:if (isEnabled(flag)) run();");
}

test "fase 3: filename con tipo filtra el nombre aparte (rg ignora -t junto a un glob)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cmd = try grepy.buildCommand(a, .{ .query = "agent", .mode = .filename, .file_type = "rs" });
    try testing.expectEqualStrings("set -o pipefail; rg --files --glob='*.rs' | rg -- '[^/]*agent[^/]*$'", cmd);
    // Sin tipo: el comando histórico.
    const plain = try grepy.buildCommand(a, .{ .query = "agent", .mode = .filename });
    try testing.expectEqualStrings("rg --files -g '*agent*'", plain);
}

test "fase 3: concept zg respeta limit (hasta 30) y une ruta y glob de tipo" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const lim = try grepy.buildCommand(a, .{ .query = "retry backoff", .mode = .concept, .limit = 5 });
    try testing.expectEqualStrings("zg query --limit 5 'retry backoff'", lim);
    const big = try grepy.buildCommand(a, .{ .query = "retry backoff", .mode = .concept, .limit = 500 });
    try expectHas(big, "--limit 30");
    const glob = try grepy.buildCommand(a, .{ .query = "retry backoff", .mode = .concept, .path = "src", .file_type = "*.rs" });
    try expectHas(glob, "-g 'src/**/*.rs'");
    // Sesión en subcarpeta: el -g es relativo a la raíz.
    const sub = try grepy.buildCommandWith(a, .{ .query = "retry backoff", .mode = .concept, .path = "mod3" }, .{ .root = "/repo", .cwd_rel = "src" });
    try expectHas(sub, "-g 'src/mod3/**'");
}

test "fase 8a: concept con semble usa su cache propio, la raíz y post-filtra" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const opts: grepy.BuildOptions = .{ .root = "/repo", .concept = .semble, .semble = .{ .bin = "/t/bin/semble", .cache_dir = "/c/semble", .hf_home = "/c/hf", .offline = true } };
    const cmd = try grepy.buildCommandWith(a, .{ .query = "where retries back off", .mode = .concept }, opts);
    try testing.expectEqualStrings(
        "SEMBLE_CACHE_LOCATION='/c/semble' HF_HOME='/c/hf' HF_HUB_OFFLINE=1 HF_HUB_DISABLE_TELEMETRY=1 TOKENIZERS_PARALLELISM=false '/t/bin/semble' search -k 30 --format json --max-snippet-lines 10 -- 'where retries back off' '/repo'",
        cmd,
    );
    // Con path nunca se pasa una sub-ruta (crearía otro índice): más k.
    const scoped = try grepy.buildCommandWith(a, .{ .query = "retries", .mode = .concept, .path = "src/net" }, opts);
    try expectHas(scoped, "-k 100");
    try expectLacks(scoped, "src/net");
}

test "PLAN_CONCEPT 1.3/3.4: semble recibe palabras (no `|` ni `\\(`) con los nombres partidos; md pide docs; -k se cambia" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const opts: grepy.BuildOptions = .{ .root = "/repo", .concept = .semble, .semble = .{ .bin = "/t/bin/semble" } };
    // Un regex de nombres (la forma dominante del exact real, mandada a concept).
    const alt = try grepy.buildCommandWith(a, .{ .query = "payDebtTotal\\|payTotalDebt\\|debt charge order", .mode = .concept }, opts);
    try expectHas(alt, "-- 'payDebtTotal payTotalDebt debt charge order pay total' '/repo'");
    try expectLacks(alt, "|");
    const re = try grepy.buildCommandWith(a, .{ .query = "chargeDebt\\(\\s*linkId", .mode = .concept }, opts);
    try expectHas(re, "-- 'chargeDebt linkId charge debt link' '/repo'");
    // Documentación a propósito: `--content docs` (el default `code` es lo que
    // dejó fuera el ruido .md/.html de la era zg).
    const docs = try grepy.buildCommandWith(a, .{ .query = "architecture decision about indexes", .mode = .concept, .file_type = "md" }, opts);
    try expectHas(docs, " --max-snippet-lines 10 --content docs -- ");
    try expectHas(docs, "-k 100");
    const code = try grepy.buildCommandWith(a, .{ .query = "retries", .mode = .concept, .file_type = "ts" }, opts);
    try expectLacks(code, "--content");
    try testing.expect(grepy.sembleContentDocs(.{ .query = "x", .file_type = ".md" }));
    try testing.expect(!grepy.sembleContentDocs(.{ .query = "x", .file_type = "rust" }));
    // El reintento con más resultados cambia solo el -k.
    const base = try grepy.buildCommandWith(a, .{ .query = "where retries back off", .mode = .concept }, opts);
    const more = try grepy.withSembleK(a, base, 60);
    try expectHas(more, " search -k 60 --format json");
    try expectLacks(more, "-k 30");
    try testing.expectEqualStrings("rg -n x", try grepy.withSembleK(a, "rg -n x", 60));
    // El respaldo sin motor también parte los nombres para contar palabras.
    const fb = try grepy.buildCommandWith(a, .{ .query = "payDebtTotal|debtPayment", .mode = .concept }, .{ .concept_unavailable = true });
    try expectHas(fb, "-e 'paydebttotal' -e 'debtpayment' -e 'debt' -e 'total' -e 'payment'");
}

test "fase 8b: el motor de grafo se elige por la ruta y el primario" {
    const cg_only: grepy.BuildOptions = .{};
    try testing.expectEqual(grepy.GraphEngine.codegraph, grepy.graphEngineFor(.{ .query = "run", .path = "src/a.rs" }, cg_only));
    const both: grepy.BuildOptions = .{ .cbm_ready = true };
    try testing.expectEqual(grepy.GraphEngine.cbm, grepy.graphEngineFor(.{ .query = "run", .path = "src/a.rs" }, both));
    try testing.expectEqual(grepy.GraphEngine.cbm, grepy.graphEngineFor(.{ .query = "run", .path = "src/a.zig" }, both));
    try testing.expectEqual(grepy.GraphEngine.codegraph, grepy.graphEngineFor(.{ .query = "run", .path = "src/a.vue" }, both));
    try testing.expectEqual(grepy.GraphEngine.codegraph, grepy.graphEngineFor(.{ .query = "run" }, both));
    const zig_repo: grepy.BuildOptions = .{ .graph_primary = .cbm, .cbm_ready = true, .codegraph_ready = false };
    try testing.expectEqual(grepy.GraphEngine.cbm, grepy.graphEngineFor(.{ .query = "run" }, zig_repo));
    const nothing: grepy.BuildOptions = .{ .codegraph_ready = false };
    try testing.expectEqual(grepy.GraphEngine.none, grepy.graphEngineFor(.{ .query = "run" }, nothing));
}

test "fase 4: entidades HTML del query se decodifican solo si son entidades" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("<Toaster", (try grepy.decodeEntities(a, "&lt;Toaster")).?);
    try testing.expectEqualStrings("a && b", (try grepy.decodeEntities(a, "a &amp;&amp; b")).?);
    try testing.expectEqualStrings("say \"hi\" it's", (try grepy.decodeEntities(a, "say &quot;hi&quot; it&#39;s")).?);
    try testing.expectEqualStrings("A", (try grepy.decodeEntities(a, "&#x41;")).?);
    // Sin entidades, con una desconocida, o con < crudo: no se toca.
    try testing.expect((try grepy.decodeEntities(a, "plain")) == null);
    try testing.expect((try grepy.decodeEntities(a, "&nbsp;x")) == null);
    try testing.expect((try grepy.decodeEntities(a, "<b>&amp;")) == null);
}

test "fase 4: auto — los flags exclusivos y las señales de código deciden exact" {
    const exact_cases = [_][]const u8{
        "function selectSmartCutModel",
        "fn validate_smartcut_proxy_model",
        "new ValidationPipe",
        "pub fn new\\(\\) ->",
        "rate.?limit|usage.?limit|too many requests|429",
        "== \"vertex\"",
        "@Injectable",
        "<Toaster position",
        "class Foo{",
        "foo::bar baz qux",
        "timeout_ms: 30",
    };
    for (exact_cases) |q| {
        if (grepy.resolveMode(.{ .query = q }) != .exact) {
            std.debug.print("\ndebía ser exact: {s}\n", .{q});
            return error.TestUnexpectedResult;
        }
    }
    const concept_cases = [_][]const u8{
        "where the cache split is computed",
        "how to configure config.yaml?",
        "where is the cache (split)?",
        "new user signup flow",
        "class that handles retries",
        "export the PDF report",
        "return value of the parser",
    };
    for (concept_cases) |q| {
        if (grepy.resolveMode(.{ .query = q }) != .concept) {
            std.debug.print("\ndebía ser concept: {s}\n", .{q});
            return error.TestUnexpectedResult;
        }
    }
    // El caso real de la regresión de "literal": fixed sin modo.
    try testing.expectEqual(grepy.Mode.exact, grepy.resolveMode(.{ .query = "The current branch has no upstream", .fixed = true }));
    try testing.expectEqual(grepy.Mode.exact, grepy.resolveMode(.{ .query = "could not read the credits file", .count = true }));
    // graph_op sigue mandando.
    try testing.expectEqual(grepy.Mode.graph, grepy.resolveMode(.{ .query = "run", .graph_op = .callers, .fixed = true }));
}

test "fase 4: el veto deja pasar git grep <rev> y logs fuera del proyecto" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = "/Users/x/repo";
    const v = struct {
        fn f(al: std.mem.Allocator, cmd: []const u8) !?[]const u8 {
            return grepy.bashSearchViolationIn(al, cmd, root);
        }
    }.f;
    try testing.expect((try v(a, "git grep -n foo HEAD~3")) == null);
    try testing.expect((try v(a, "git grep foo origin/main -- src")) == null);
    try testing.expect((try v(a, "git grep -e foo 3551cbd")) == null);
    try testing.expect((try v(a, "grep -n ERROR /tmp/thrifty-run.log")) == null);
    try testing.expect((try v(a, "rg -i panic /var/log/system.log | tail -5")) == null);
    try testing.expect((try v(a, "tail -50 /tmp/x.log; grep -c warn /tmp/x.log")) == null);
    // Lo que Grepy sí cubre sigue vetado.
    try testing.expectEqualStrings("grep", (try v(a, "git grep foo")).?);
    try testing.expectEqualStrings("grep", (try v(a, "grep -rn foo src/")).?);
    try testing.expectEqualStrings("grep", (try v(a, "grep foo /tmp/a.log /Users/x/repo/src/b.ts")).?);
    try testing.expectEqualStrings("grep", (try v(a, "grep foo /Users/x/repo/src")).?);
    try testing.expectEqualStrings("grep", (try v(a, "ls /tmp | xargs grep foo")).?);
    try testing.expectEqualStrings("rg", (try v(a, "rg foo")).?);
    try testing.expectEqualStrings("grep", (try v(a, "grep foo $(ls /tmp)")).?);
    // Filtrar una salida sigue permitido, con o sin raíz.
    try testing.expect((try v(a, "git log --oneline | grep fix")) == null);
}

fn tc(alloc: std.mem.Allocator, id: []const u8, name: []const u8, args: []const u8) !std.json.Value {
    var fnv: std.json.ObjectMap = .empty;
    try fnv.put(alloc, "name", .{ .string = name });
    try fnv.put(alloc, "arguments", .{ .string = args });
    var o: std.json.ObjectMap = .empty;
    try o.put(alloc, "id", .{ .string = id });
    try o.put(alloc, "type", .{ .string = "function" });
    try o.put(alloc, "function", .{ .object = fnv });
    return .{ .object = o };
}

test "fase 4: veto parcial — los calls válidos corren, el vetado recibe el veto" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const calls = [_]std.json.Value{
        try tc(a, "c1", "Grepy", "{\"query\":\"usageOf\",\"mode\":\"exact\"}"),
        try tc(a, "c2", "bash", "{\"command\":\"grep -rn usageOf src/\"}"),
        try tc(a, "c3", "bash", "{\"command\":\"ls\"}"),
    };
    const res = try actions_toolcall.parseToolcallActionsWith(a, &calls, "{{ error }}", null, .{ .forbid_bash_search = true, .partial_veto = true });
    try testing.expect(res == .actions);
    try testing.expectEqual(@as(usize, 3), res.actions.len);
    try testing.expect(res.actions[0].object.get("rejected") == null);
    const rej = helpers.str(res.actions[1].object.get("rejected").?);
    try expectHas(rej, "'grep'");
    try expectHas(rej, "This call was not run");
    try testing.expectEqualStrings("c2", helpers.str(res.actions[1].object.get("tool_call_id").?));
    try testing.expect(res.actions[2].object.get("rejected") == null);
    // Todos vetados: FormatError, como siempre.
    const all_bad = [_]std.json.Value{
        try tc(a, "c1", "bash", "{\"command\":\"grep -rn a src/\"}"),
        try tc(a, "c2", "bash", "{\"command\":\"rg b\"}"),
    };
    const res2 = try actions_toolcall.parseToolcallActionsWith(a, &all_bad, "{{ error }}", null, .{ .forbid_bash_search = true, .partial_veto = true });
    try testing.expect(res2 == .format_error);
    // Sin `partial_veto` (agente batch: no sabe atender `rejected`), la
    // respuesta entera sigue siendo FormatError y nada vetado corre.
    const batch = try actions_toolcall.parseToolcallActionsWith(a, &calls, "{{ error }}", null, .{ .forbid_bash_search = true });
    try testing.expect(batch == .format_error);
}

test "fase 4: con la raíz del proyecto el veto exime y la acción lleva su metadato" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const calls = [_]std.json.Value{
        try tc(a, "c1", "bash", "{\"command\":\"grep -n panic /tmp/run.log\"}"),
        try tc(a, "c2", "Grepy", "{\"query\":\"&lt;Toaster\",\"mode\":\"exact\",\"limit\":3}"),
    };
    const res = try actions_toolcall.parseToolcallActionsWith(a, &calls, "{{ error }}", null, .{ .forbid_bash_search = true, .partial_veto = true, .project_root = "/Users/x/repo", .grepy = .{ .shaped = true } });
    try testing.expect(res == .actions);
    try testing.expect(res.actions[0].object.get("rejected") == null);
    const g = res.actions[1].object;
    try expectHas(helpers.str(g.get("command").?), "-- '<Toaster'");
    try expectHas(helpers.str(g.get("command").?), "--sort=path");
    try testing.expectEqualStrings("exact '<Toaster'", helpers.str(g.get("grepy").?));
    const meta = g.get("grepy_meta").?.object;
    try testing.expectEqualStrings("exact", helpers.str(meta.get("mode").?));
    try testing.expectEqualStrings("rg", helpers.str(meta.get("engine").?));
    try testing.expect(meta.get("shaped").?.bool);
    try testing.expectEqual(@as(i64, 3), meta.get("limit").?.integer);
    try expectHas(helpers.str(meta.get("note").?), "decoded HTML entities");
}

test "fase 4: schema v6d — mode obligatorio, multiline y la descripción medida" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const tool = try actions_toolcall.grepyTool(a);
    const fnv = tool.object.get("function").?.object;
    const params = fnv.get("parameters").?.object;
    const req = params.get("required").?.array.items;
    try testing.expectEqual(@as(usize, 2), req.len);
    try testing.expectEqualStrings("mode", req[1].string);
    try testing.expect(params.get("properties").?.object.get("multiline") != null);
    const desc = helpers.str(fnv.get("description").?);
    try testing.expectEqualStrings(actions_toolcall.grepy_description, desc);
    for ([_][]const u8{ "Always set mode", "Type::method", "multiline: true", "Query in English", "git log -S", "0 callers" }) |frag| {
        try expectHas(desc, frag);
    }
    // La frase de truncado dice lo que el arnés hace de verdad.
    try expectLacks(desc, "16 KB");
    try expectHas(desc, "9,000 characters");
}

test "fase 4: la descripción vigente de Grepy.md es la del código" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const doc = helpers.readFileAlloc(a, "Grepy.md") catch return error.SkipZigTest;
    const open = "<!-- grepy-description:begin -->\n```\n";
    const close = "\n```\n<!-- grepy-description:end -->";
    const s = std.mem.indexOf(u8, doc, open) orelse return error.TestDocBlockMissing;
    const e = std.mem.indexOfPos(u8, doc, s, close) orelse return error.TestDocBlockMissing;
    try testing.expectEqualStrings(actions_toolcall.grepy_description, doc[s + open.len .. e]);
}

test "C10: una ruta fuera del proyecto se reconoce (absoluta, ~ o con .. que sube de más)" {
    try testing.expect(grepy.pathOutsideRoot("/Users/x/otro/src", "/Users/x/repo", ""));
    try testing.expect(!grepy.pathOutsideRoot("/Users/x/repo/src", "/Users/x/repo", ""));
    try testing.expect(!grepy.pathOutsideRoot("/Users/x/repo", "/Users/x/repo", ""));
    try testing.expect(grepy.pathOutsideRoot("/Users/x/repo-2/src", "/Users/x/repo", ""));
    try testing.expect(grepy.pathOutsideRoot("~/otro", "/Users/x/repo", ""));
    try testing.expect(grepy.pathOutsideRoot("../otro", "/Users/x/repo", ""));
    try testing.expect(!grepy.pathOutsideRoot("src/../lib", "/Users/x/repo", ""));
    // Sesión en una subcarpeta: un `..` sigue dentro.
    try testing.expect(!grepy.pathOutsideRoot("../shared", "/Users/x/repo", "apps/web"));
    try testing.expect(grepy.pathOutsideRoot("../../../x", "/Users/x/repo", "apps/web"));
}

test "auditoría A: el veto no se cuela por el patrón ni por flags, y exime lo de fuera" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = "/Users/x/repo";
    // El patrón de git grep nunca es una revisión.
    try testing.expectEqualStrings("grep", (try grepy.bashSearchViolationIn(a, "git grep -n '^pub fn' src/", root)).?);
    try testing.expectEqualStrings("grep", (try grepy.bashSearchViolationIn(a, "git grep -n -e '^const std' -- '*.zig'", root)).?);
    try testing.expectEqualStrings("grep", (try grepy.bashSearchViolationIn(a, "git grep -n deadbeef", root)).?);
    try testing.expect((try grepy.bashSearchViolationIn(a, "git grep -n foo deadbeef1", root)) == null);
    // -E / -r de grep no llevan argumento: el log de fuera se exime.
    try testing.expect((try grepy.bashSearchViolationIn(a, "grep -E 'a|b' /tmp/app.log", root)) == null);
    try testing.expect((try grepy.bashSearchViolationIn(a, "grep -r error /var/log/app", root)) == null);
    try testing.expect((try grepy.bashSearchViolationIn(a, "rg --max-depth 2 TODO /tmp", root)) == null);
    // ...pero `.` (el proyecto) sigue vetado aunque las flags confundan.
    try testing.expectEqualStrings("grep", (try grepy.bashSearchViolationIn(a, "grep -R -E TODO . /dev/null", root)).?);
    try testing.expectEqualStrings("rg", (try grepy.bashSearchViolationIn(a, "rg -eTODO . /dev/null", root)).?);
    // Un ancestro de la raíz la contiene.
    try testing.expectEqualStrings("grep", (try grepy.bashSearchViolationIn(a, "grep -rn TODO /Users/x", root)).?);
    try testing.expectEqualStrings("grep", (try grepy.bashSearchViolationIn(a, "grep -rn TODO /", root)).?);
    // Un prefijo con opciones no esconde una búsqueda después de algo eximido.
    try testing.expectEqualStrings("grep", (try grepy.bashSearchViolationIn(a, "grep -n ERROR /tmp/build.log; nice -n 5 find src -name '*.zig' -exec grep -n TODO {} +", root)).?);
    try testing.expectEqualStrings("grep", (try grepy.bashSearchViolationIn(a, "grep -n x /tmp/a.log; sudo -E grep -rn TODO src", root)).?);
    // Lo que no busca, más lo eximido, pasa.
    try testing.expect((try grepy.bashSearchViolationIn(a, "codegraph status && grep foo /tmp/app.log", root)) == null);
}

test "auditoría A: auto no manda frases a exact ni código a concept" {
    const concept = [_][]const u8{
        "use of unsafe blocks",             "let users reset password",
        "async task cancellation handling", "struct layout for packets",
        "where is the [WIP] banner shown",  "how does it handle timeouts, retries, etc.?",
        "Note: retry logic",                "who uses @deprecated annotations",
        "public API, rate limits",          "module loading, caching",
    };
    for (concept) |q| {
        if (grepy.resolveMode(.{ .query = q }) != .concept) {
            std.debug.print("\ndebía ser concept: {s}\n", .{q});
            return error.TestUnexpectedResult;
        }
    }
    const exact = [_][]const u8{ "class Foo extends Bar", "import React from 'react'", "self.cache = None", "fn main", "[a-z]+_id", "type Props = {" };
    for (exact) |q| {
        if (grepy.resolveMode(.{ .query = q }) != .exact) {
            std.debug.print("\ndebía ser exact: {s}\n", .{q});
            return error.TestUnexpectedResult;
        }
    }
    // `context: 0` (default repetido por el modelo) no decide nada.
    try testing.expectEqual(grepy.Mode.concept, grepy.resolveMode(.{ .query = "where tokens are counted", .context = 0 }));
}

test "auditoría A: rutas ./, include con path, tipos que rg no conoce, globs y look-around" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const zg_dot = try grepy.buildCommand(a, .{ .query = "retry backoff", .mode = .concept, .path = "./src/tui" });
    try expectHas(zg_dot, "-g 'src/tui/**'");
    const zg_inc = try grepy.buildCommand(a, .{ .query = "retry backoff", .mode = .concept, .path = "src/tui", .include = "*.zig" });
    try expectHas(zg_inc, "-g 'src/tui/**/*.zig'");
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, zg_inc, " -g "));
    const cg_dot = try grepy.buildCommand(a, .{ .query = "run", .mode = .graph, .graph_op = .callers, .path = "./src/a.ts" });
    try expectHas(cg_dot, "--file 'src/a.ts'");
    switch (try grepy.normalizeFileType(a, "javascript")) {
        .type_name => |t| try testing.expectEqualStrings("js", t),
        .glob => return error.TestUnexpectedResult,
    }
    switch (try grepy.normalizeFileType(a, "scss")) {
        .glob => |g| try testing.expectEqualStrings("*.scss", g),
        .type_name => return error.TestUnexpectedResult,
    }
    const fname = try grepy.buildCommand(a, .{ .query = "[id]", .mode = .filename });
    try expectHas(fname, "| rg -- '[^/]*\\[id\\][^/]*$'");
    const slash = try grepy.buildCommand(a, .{ .query = "tui/app", .mode = .filename });
    try expectHas(slash, "| rg -- 'tui/app'");
    const look = try grepy.buildCommand(a, .{ .query = "foo(?=bar)", .mode = .exact });
    try expectHas(look, "look-around\\|backreferences");
    try expectHas(look, "rg -P -n ");
    const nl_fixed = try grepy.buildCommand(a, .{ .query = "fn build(\n    alloc", .mode = .exact, .fixed = true });
    try expectHas(nl_fixed, " -F -U");
    const vendor = try grepy.buildCommand(a, .{ .query = "x", .mode = .exact, .path = "./node_modules/pkg" });
    try expectLacks(vendor, "!node_modules/**");
}

test "auditoría A: NUL en el query es error; \"true\" y 5.0 se aceptan" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const nul = [_]std.json.Value{try tc(a, "c1", "Grepy", "{\"query\":\"a\\u0000b\",\"mode\":\"exact\"}")};
    try testing.expect((try actions_toolcall.parseToolcallActionsWith(a, &nul, "{{ error }}", null, .{})) == .format_error);
    const lenient = [_]std.json.Value{try tc(a, "c1", "Grepy", "{\"query\":\"a.b\",\"mode\":\"exact\",\"fixed\":\"true\",\"limit\":5.0}")};
    const res = try actions_toolcall.parseToolcallActionsWith(a, &lenient, "{{ error }}", null, .{});
    const cmd = helpers.str(res.actions[0].object.get("command").?);
    try expectHas(cmd, " -F ");
    try expectHas(cmd, "| head -n 5");
}

test "pendientes 2026-11-01: una ruta que empieza con - va tras `--` (filename y affected)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // filename sin tipo y con tipo.
    try testing.expectEqualStrings("rg --files -g '*x*' -- '-dir'", try grepy.buildCommand(a, .{ .query = "x", .mode = .filename, .path = "-dir" }));
    try testing.expectEqualStrings("set -o pipefail; rg --files --glob='*.rs' -- '--pre=sh' | rg -- '[^/]*x[^/]*$'", try grepy.buildCommand(a, .{ .query = "x", .mode = .filename, .file_type = "rs", .path = "--pre=sh" }));
    // Una ruta normal no cambia (los comandos de siempre siguen iguales).
    try testing.expectEqualStrings("rg --files -g '*x*' 'src'", try grepy.buildCommand(a, .{ .query = "x", .mode = .filename, .path = "src" }));
    // affected: el `--` cubre también la segunda ruta.
    try testing.expectEqualStrings("codegraph affected -- 'src/a.ts' '-b.ts'", try grepy.buildCommand(a, .{ .query = "src/a.ts", .mode = .graph, .graph_op = .affected, .path = "-b.ts" }));
    try testing.expectEqualStrings("codegraph affected -- '-a.ts'", try grepy.buildCommand(a, .{ .query = "-a.ts", .mode = .graph, .graph_op = .affected }));
    try testing.expectEqualStrings("codegraph affected 'src/a.ts' 'src/b.ts'", try grepy.buildCommand(a, .{ .query = "src/a.ts", .mode = .graph, .graph_op = .affected, .path = "src/b.ts" }));
}

test "pendientes 2026-11-01: filename con una carpeta `-dir` en un shell real (rg presente)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const host_path = if (std.c.getenv("PATH")) |p| std.mem.span(p) else return error.SkipZigTest;
    var env = try helpers.makeEnv(a, &.{.{ "PATH", host_path }});
    defer env.deinit();
    const probe = helpers.runChild(a, &.{ "/bin/sh", "-c", "command -v rg" }, &env) catch return error.SkipZigTest;
    if (probe.code != 0) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    try helpers.makeDir(a, try std.fmt.allocPrint(a, "{s}/-dir", .{repo}));
    try helpers.writeFile(a, try std.fmt.allocPrint(a, "{s}/-dir/agent.rs", .{repo}), "fn main() {}\n");
    for ([_]grepy.Args{
        .{ .query = "agent", .mode = .filename, .path = "-dir" },
        .{ .query = "agent", .mode = .filename, .file_type = "rs", .path = "-dir" },
    }) |args| {
        const cmd = try grepy.buildCommand(a, args);
        const res = try helpers.runChild(a, &.{ "/bin/sh", "-c", try std.fmt.allocPrint(a, "cd '{s}' && {s}", .{ repo, cmd }) }, &env);
        if (res.code != 0) std.debug.print("\n--- {s}\n{s}\n", .{ cmd, res.stderr });
        try testing.expectEqual(@as(u8, 0), res.code);
        try expectHas(res.stdout, "-dir/agent.rs");
    }
}
