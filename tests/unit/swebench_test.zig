//! CONTRATO unit:swebench — clon exacto de minisweagent/run/benchmarks/swebench.py
//! (funciones puras: DATASET_MAPPING, get_swebench_docker_image_name con mangle
//! __->_1776_, filter_instances con shuffle determinista seed 42 (MT19937 de
//! Python), get_sb_environment (copia del config, docker:// para
//! singularity/contree, env_startup_command jinja), preds.json, resume,
//! formato de estado de ProgressTrackingAgent).
//! Espejo de tests/run/test_swebench.py.
const std = @import("std");
const miniswe = @import("miniswe");
const helpers = @import("test_helpers");
const swebench = miniswe.run.swebench;

fn inst(alloc: std.mem.Allocator, src: []const u8) !std.json.Value {
    return helpers.parseJson(alloc, src);
}

fn expectIds(a: std.mem.Allocator, instances: []const std.json.Value, expected: []const []const u8) !void {
    try std.testing.expectEqual(expected.len, instances.len);
    for (expected, instances) |e, v| {
        try std.testing.expectEqualStrings(e, helpers.str(v.object.get("instance_id").?));
    }
    _ = a;
}

// ---------- DATASET_MAPPING ----------

test "datasetFor: mapping exacto de subsets; desconocido pasa tal cual" {
    try std.testing.expectEqualStrings("princeton-nlp/SWE-Bench", swebench.datasetFor("full"));
    try std.testing.expectEqualStrings("princeton-nlp/SWE-Bench_Verified", swebench.datasetFor("verified"));
    try std.testing.expectEqualStrings("princeton-nlp/SWE-Bench_Lite", swebench.datasetFor("lite"));
    try std.testing.expectEqualStrings("princeton-nlp/SWE-Bench_Multimodal", swebench.datasetFor("multimodal"));
    try std.testing.expectEqualStrings("swe-bench/SWE-Bench_Multilingual", swebench.datasetFor("multilingual"));
    try std.testing.expectEqualStrings("SWE-bench/SWE-smith", swebench.datasetFor("smith"));
    try std.testing.expectEqualStrings("klieret/swe-bench-dummy-test-dataset", swebench.datasetFor("_test"));
    try std.testing.expectEqualStrings("nebius/SWE-rebench", swebench.datasetFor("rebench"));
    // valor no mapeado se usa como path literal del dataset
    try std.testing.expectEqualStrings("mi/org__dataset", swebench.datasetFor("mi/org__dataset"));
}

// ---------- imagen docker ----------

test "imageForInstance: image_name explícito gana" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const v = try inst(a, "{\"image_name\":\"custom/image:tag\",\"instance_id\":\"test__repo__1\"}");
    try std.testing.expectEqualStrings("custom/image:tag", try swebench.imageForInstance(a, v));
}

test "imageForInstance: fallback a docker_image y construcción con mangle _1776_" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // sin image_name -> docker_image
    const v1 = try inst(a, "{\"docker_image\":\"fallback/img:1\",\"instance_id\":\"x__1\"}");
    try std.testing.expectEqualStrings("fallback/img:1", try swebench.imageForInstance(a, v1));
    // image_name null -> construcción
    const v2 = try inst(a, "{\"image_name\":null,\"instance_id\":\"django__django__4.0\"}");
    try std.testing.expectEqualStrings(
        "docker.io/swebench/sweb.eval.x86_64.django_1776_django_1776_4.0:latest",
        try swebench.imageForInstance(a, v2),
    );
    // caso pineado por upstream
    const v3 = try inst(a, "{\"instance_id\":\"swe-agent__test-repo__1\"}");
    try std.testing.expectEqualStrings(
        "docker.io/swebench/sweb.eval.x86_64.swe-agent_1776_test-repo_1776_1:latest",
        try swebench.imageForInstance(a, v3),
    );
    // varios doble-guion-bajo seguidos
    const v4 = try inst(a, "{\"instance_id\":\"project__sub__module__version__1.2.3\"}");
    try std.testing.expectEqualStrings(
        "docker.io/swebench/sweb.eval.x86_64.project_1776_sub_1776_module_1776_version_1776_1.2.3:latest",
        try swebench.imageForInstance(a, v4),
    );
}

// ---------- filter_instances ----------

fn makeInstances(a: std.mem.Allocator, comptime n: usize, comptime zero_pad: bool) ![]std.json.Value {
    const out = try a.alloc(std.json.Value, n);
    for (0..n) |i| {
        const id = if (zero_pad)
            try std.fmt.allocPrint(a, "repo{d:0>2}__test{d}", .{ i, i })
        else
            try std.fmt.allocPrint(a, "repo{d}__test{d}", .{ i, i });
        var o: std.json.ObjectMap = .empty;
        try o.put(a, "instance_id", .{ .string = id });
        out[i] = .{ .object = o };
    }
    return out;
}

test "filterInstances sin filtros devuelve la lista tal cual" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const instances = try makeInstances(a, 3, false);
    const out = try swebench.filterInstances(a, instances, "", "", false);
    try expectIds(a, out, &.{ "repo0__test0", "repo1__test1", "repo2__test2" });
}

test "filterInstances: filtro regex (re.match: prefijo) y combinado con slice" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src = try helpers.parseJson(a,
        \\[
        \\ {"instance_id":"django__test1"},
        \\ {"instance_id":"flask__test2"},
        \\ {"instance_id":"django__test3"},
        \\ {"instance_id":"django__test4"},
        \\ {"instance_id":"requests__test5"}
        \\]
    );
    const out1 = try swebench.filterInstances(a, src.array.items, "django__.*", "", false);
    try expectIds(a, out1, &.{ "django__test1", "django__test3", "django__test4" });
    const out2 = try swebench.filterInstances(a, src.array.items, "django__.*", "1:3", false);
    try expectIds(a, out2, &.{ "django__test3", "django__test4" });
    // sin matches
    const out3 = try swebench.filterInstances(a, src.array.items, "nonexistent__.*", "", false);
    try std.testing.expectEqual(@as(usize, 0), out3.len);
    // re.match está ANCLADO al inicio (swebench.py:189): "test1" NO matchea
    // "django__test1" aunque lo contenga; un impl "contains" fallaría aquí
    const out4 = try swebench.filterInstances(a, src.array.items, "test1", "", false);
    try std.testing.expectEqual(@as(usize, 0), out4.len);
    // prefijo suelto: matchea todas las django__
    const out5 = try swebench.filterInstances(a, src.array.items, "django__test", "", false);
    try std.testing.expectEqual(@as(usize, 3), out5.len);
}

test "filterInstances: slices 2:5, 3:, :2 y '5' (un solo número = primeros N)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ten = try makeInstances(a, 10, false);
    const out1 = try swebench.filterInstances(a, ten, "", "2:5", false);
    try expectIds(a, out1, &.{ "repo2__test2", "repo3__test3", "repo4__test4" });
    const five = try makeInstances(a, 5, false);
    const out2 = try swebench.filterInstances(a, five, "", "3:", false);
    try expectIds(a, out2, &.{ "repo3__test3", "repo4__test4" });
    const out3 = try swebench.filterInstances(a, five, "", ":2", false);
    try expectIds(a, out3, &.{ "repo0__test0", "repo1__test1" });
    const out4 = try swebench.filterInstances(a, five, "", "2", false);
    try expectIds(a, out4, &.{ "repo0__test0", "repo1__test1" });
}

test "filterInstances con shuffle: orden EXACTO de random.seed(42) (MT19937 de Python)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const instances = try makeInstances(a, 10, true);
    const out = try swebench.filterInstances(a, instances, "", "", true);
    // Python: sorted(by instance_id) + random.seed(42) + random.shuffle.
    // Orden exacto calculado con CPython 3.x — reproducirlo exige implementar
    // MT19937 + el algoritmo shuffle de CPython (ver PLAN.md).
    try expectIds(a, out, &.{
        "repo07__test7", "repo03__test3", "repo02__test2", "repo08__test8",
        "repo05__test5", "repo06__test6", "repo09__test9", "repo04__test4",
        "repo00__test0", "repo01__test1",
    });
    // determinista: dos llamadas dan el mismo orden
    const out2 = try swebench.filterInstances(a, instances, "", "", true);
    try expectIds(a, out2, &.{
        "repo07__test7", "repo03__test3", "repo02__test2", "repo08__test8",
        "repo05__test5", "repo06__test6", "repo09__test9", "repo04__test4",
        "repo00__test0", "repo01__test1",
    });
}

test "filterInstances: lista vacía y shuffle+slice juntos" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const out = try swebench.filterInstances(a, &[_]std.json.Value{}, ".*", "0:5", true);
    try std.testing.expectEqual(@as(usize, 0), out.len);
}

// ---------- get_sb_environment ----------

test "sbEnvironmentConfig: default docker con imagen directa; NO muta el config compartido" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const config = try helpers.parseJson(a, "{\"environment\":{\"environment_class\":\"docker\"}}");
    const instance = try inst(a, "{\"instance_id\":\"repo1__test1\",\"image_name\":\"custom/image:tag\"}");
    const out = try swebench.sbEnvironmentConfig(a, config, instance);
    try std.testing.expectEqualStrings("docker", helpers.str(out.object.get("environment_class").?));
    try std.testing.expectEqualStrings("custom/image:tag", helpers.str(out.object.get("image").?));
    // el config original queda intacto (se comparte entre hilos)
    try std.testing.expect(config.object.get("environment").?.object.get("image") == null);
}

test "sbEnvironmentConfig: sin environment_class en config -> docker; singularity/contree llevan docker://" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const instance = try inst(a, "{\"instance_id\":\"x__1\"}");
    const cfg_no_class = try helpers.parseJson(a, "{\"environment\":{\"timeout\": 60}}");
    const out1 = try swebench.sbEnvironmentConfig(a, cfg_no_class, instance);
    try std.testing.expectEqualStrings("docker", helpers.str(out1.object.get("environment_class").?));
    try std.testing.expectEqualStrings(
        "docker.io/swebench/sweb.eval.x86_64.x_1776_1:latest",
        helpers.str(out1.object.get("image").?),
    );
    // singularity/contree reciben el prefijo docker://
    for ([_][]const u8{ "singularity", "contree" }) |cls| {
        const cfg = try helpers.parseJson(a, try std.fmt.allocPrint(a, "{{\"environment\":{{\"environment_class\":\"{s}\"}}}}", .{cls}));
        const out = try swebench.sbEnvironmentConfig(a, cfg, instance);
        try std.testing.expect(std.mem.startsWith(u8, helpers.str(out.object.get("image").?), "docker://docker.io/swebench/"));
    }
    // swerex_modal recibe la imagen tal cual (como docker)
    const cfg_modal = try helpers.parseJson(a, "{\"environment\":{\"environment_class\":\"swerex_modal\"}}");
    const outm = try swebench.sbEnvironmentConfig(a, cfg_modal, instance);
    try std.testing.expect(std.mem.startsWith(u8, helpers.str(outm.object.get("image").?), "docker.io/"));
    // clases que no son contenedor (p.ej. local) NO reciben imagen
    const cfg_local = try helpers.parseJson(a, "{\"environment\":{\"environment_class\":\"local\"}}");
    const outl = try swebench.sbEnvironmentConfig(a, cfg_local, instance);
    try std.testing.expect(outl.object.get("image") == null);
}

test "startupCommandFor: jinja StrictUndefined con TODOS los campos de la instancia" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const config = try helpers.parseJson(a,
        \\{"run":{"env_startup_command":"echo {{instance_id}} && conda activate {{env_name}}"}}
    );
    const instance = try inst(a, "{\"instance_id\":\"repo1__test1\",\"env_name\":\"testbed\"}");
    try std.testing.expectEqualStrings(
        "echo repo1__test1 && conda activate testbed",
        (try swebench.startupCommandFor(a, config, instance)).?,
    );
    // sin run.env_startup_command -> null
    const config2 = try helpers.parseJson(a, "{}");
    try std.testing.expect((try swebench.startupCommandFor(a, config2, instance)) == null);
}

test "startupErrorText: prefijo y contenido del output" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const out = try helpers.parseJson(a, "{\"output\":\"boom\",\"returncode\":1}");
    const msg = try swebench.startupErrorText(a, out);
    try std.testing.expect(std.mem.startsWith(u8, msg, "Error executing startup command: "));
    try std.testing.expect(std.mem.indexOf(u8, msg, "boom") != null);
}

// ---------- preds.json ----------

test "updatePredsFile: archivo nuevo, acumula y sobreescribe; indent=2" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const preds = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/preds.json", .{tmp.sub_path[0..]});

    try swebench.updatePredsFile(a, preds, "test__instance__1", "test_model", "test_result");
    var data = try helpers.parseJson(a, try helpers.readFileAlloc(a, preds));
    try helpers.expectJsonEq(try helpers.parseJson(a,
        \\{"test__instance__1":{"model_name_or_path":"test_model","instance_id":"test__instance__1","model_patch":"test_result"}}
    ), data);
    // indent=2
    const raw = try helpers.readFileAlloc(a, preds);
    try std.testing.expect(std.mem.startsWith(u8, raw, "{\n  \""));

    try swebench.updatePredsFile(a, preds, "new__instance", "new_model", "new_result");
    data = try helpers.parseJson(a, try helpers.readFileAlloc(a, preds));
    try std.testing.expectEqual(@as(usize, 2), data.object.count());
    try std.testing.expectEqualStrings(
        "new_result",
        helpers.str(data.object.get("new__instance").?.object.get("model_patch").?),
    );
    try std.testing.expectEqualStrings(
        "test_result",
        helpers.str(data.object.get("test__instance__1").?.object.get("model_patch").?),
    );

    // sobreescribir una instancia existente
    try swebench.updatePredsFile(a, preds, "new__instance", "other_model", "other_result");
    data = try helpers.parseJson(a, try helpers.readFileAlloc(a, preds));
    try std.testing.expectEqualStrings(
        "other_model",
        helpers.str(data.object.get("new__instance").?.object.get("model_name_or_path").?),
    );
}

test "removeFromPredsFile: existente, inexistente y sin archivo" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const preds = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/preds.json", .{tmp.sub_path[0..]});

    try helpers.writeFile(a, preds,
        \\{"instance1":{"model_name_or_path":"model1","instance_id":"instance1","model_patch":"result1"},
        \\ "instance2":{"model_name_or_path":"model2","instance_id":"instance2","model_patch":"result2"}}
    );
    try swebench.removeFromPredsFile(a, preds, "instance1");
    var data = try helpers.parseJson(a, try helpers.readFileAlloc(a, preds));
    try std.testing.expect(data.object.get("instance1") == null);
    try std.testing.expect(data.object.get("instance2") != null);

    // instancia inexistente: no cambia nada (y no truena)
    try swebench.removeFromPredsFile(a, preds, "nonexistent");
    data = try helpers.parseJson(a, try helpers.readFileAlloc(a, preds));
    try std.testing.expect(data.object.get("instance2") != null);

    // sin archivo: no-op sin error
    const missing = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/no-existe.json", .{tmp.sub_path[0..]});
    try swebench.removeFromPredsFile(a, missing, "any");
    try std.testing.expect(!helpers.fileExists(a, missing));
}

test "dropExisting: resume contra preds.json salvo redo_existing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const preds = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/preds.json", .{tmp.sub_path[0..]});
    try helpers.writeFile(a, preds,
        \\{"repo0__test0":{"model_name_or_path":"m","instance_id":"repo0__test0","model_patch":""}}
    );
    const instances = try makeInstances(a, 3, false);

    const kept = try swebench.dropExisting(a, instances, preds, false);
    try expectIds(a, kept, &.{ "repo1__test1", "repo2__test2" });
    const all = try swebench.dropExisting(a, instances, preds, true);
    try expectIds(a, all, &.{ "repo0__test0", "repo1__test1", "repo2__test2" });
    // sin preds.json no se filtra nada
    const fresh = try swebench.dropExisting(a, instances, try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/otro.json", .{tmp.sub_path[0..]}), false);
    try expectIds(a, fresh, &.{ "repo0__test0", "repo1__test1", "repo2__test2" });
}

// ---------- estado de progreso (ProgressTrackingAgent) ----------

test "stepStatus: formato exacto 'Step {n+1:3d} (${cost:.2f})'" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Python: f"Step {self.n_calls + 1:3d} (${self.cost:.2f})" ANTES de step()
    try std.testing.expectEqualStrings("Step   1 ($0.00)", try swebench.stepStatus(a, 0, 0.0));
    try std.testing.expectEqualStrings("Step   2 ($1.00)", try swebench.stepStatus(a, 1, 1.0));
    try std.testing.expectEqualStrings("Step  42 ($12.50)", try swebench.stepStatus(a, 41, 12.5));
    try std.testing.expectEqualStrings("Step 100 ($0.05)", try swebench.stepStatus(a, 99, 0.05));
}
