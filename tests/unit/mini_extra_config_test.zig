//! CONTRATO unit:mini-extra-config — clon exacto de
//! minisweagent/run/utilities/config.py: configure_if_first_time (gate
//! MSWEA_CONFIGURED), wizard setup con prompts exactos, set_key/unset_key
//! estilo python-dotenv (valores ENTRE COMILLAS SIMPLES) y edit con $EDITOR
//! (default nano). Espejo de tests/run/test_extra_config.py.
const std = @import("std");
const miniswe = @import("miniswe");
const helpers = @import("test_helpers");
const config = miniswe.run.config;

/// IO scripteada igual que la del contrato interactivo.
const ScriptIO = struct {
    alloc: std.mem.Allocator,
    inputs: []const []const u8,
    idx: usize = 0,
    written: std.ArrayList(u8) = .empty,

    fn readLine(ctx: *anyopaque, alloc: std.mem.Allocator) anyerror!?[]const u8 {
        const self: *ScriptIO = @ptrCast(@alignCast(ctx));
        if (self.idx >= self.inputs.len) return null;
        defer self.idx += 1;
        return try alloc.dupe(u8, self.inputs[self.idx]);
    }

    fn write(ctx: *anyopaque, bytes: []const u8) void {
        const self: *ScriptIO = @ptrCast(@alignCast(ctx));
        self.written.appendSlice(self.alloc, bytes) catch {};
    }

    fn io(self: *ScriptIO) config.IO {
        return .{ .ctx = self, .readLine = readLine, .write = write };
    }
};

// ---------- set_key / unset_key (formato dotenv) ----------

test "setKey escribe KEY='value', crea el archivo y conserva las demás claves" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const env_path = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/.env", .{tmp.sub_path[0..]});

    try config.setKey(a, env_path, "MSWEA_MODEL_NAME", "gpt-4");
    try std.testing.expectEqualStrings("MSWEA_MODEL_NAME='gpt-4'\n", try helpers.readFileAlloc(a, env_path));

    // segunda clave: la primera se conserva
    try config.setKey(a, env_path, "ANTHROPIC_API_KEY", "sk-abc123");
    const both = try helpers.readFileAlloc(a, env_path);
    try std.testing.expect(std.mem.indexOf(u8, both, "MSWEA_MODEL_NAME='gpt-4'\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, both, "ANTHROPIC_API_KEY='sk-abc123'\n") != null);

    // sobreescribir en el lugar
    try config.setKey(a, env_path, "MSWEA_MODEL_NAME", "otro-modelo");
    const after = try helpers.readFileAlloc(a, env_path);
    try std.testing.expect(std.mem.indexOf(u8, after, "MSWEA_MODEL_NAME='gpt-4'") == null);
    try std.testing.expect(std.mem.indexOf(u8, after, "MSWEA_MODEL_NAME='otro-modelo'\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, after, "ANTHROPIC_API_KEY='sk-abc123'\n") != null);
}

test "unsetKey elimina la línea; clave o archivo ausentes son no-op" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const env_path = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/.env", .{tmp.sub_path[0..]});
    try helpers.writeFile(a, env_path, "MSWEA_A='1'\nMSWEA_B='2'\n");

    try config.unsetKey(a, env_path, "MSWEA_A");
    const after = try helpers.readFileAlloc(a, env_path);
    try std.testing.expect(std.mem.indexOf(u8, after, "MSWEA_A") == null);
    try std.testing.expect(std.mem.indexOf(u8, after, "MSWEA_B='2'\n") != null);

    // clave inexistente y archivo inexistente: sin error
    try config.unsetKey(a, env_path, "NO_EXISTE");
    const missing = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/nohay.env", .{tmp.sub_path[0..]});
    try config.unsetKey(a, missing, "X");
}

// ---------- configure_if_first_time ----------

test "configureIfFirstTime: MSWEA_CONFIGURED seteado no hace nada" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var io = ScriptIO{ .alloc = a, .inputs = &.{} };
    var env = try helpers.makeEnv(a, &[_][2][]const u8{.{ "MSWEA_CONFIGURED", "true" }});
    try std.testing.expect(!(try config.configureIfFirstTime(a, io.io(), &env)));
    try std.testing.expectEqual(@as(usize, 0), io.written.items.len);
}

test "configureIfFirstTime sin MSWEA_CONFIGURED corre el setup" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const global_dir = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    const env_path = try std.fmt.allocPrint(a, "{s}/.env", .{global_dir});

    var io = ScriptIO{ .alloc = a, .inputs = &.{ "mi-modelo", "" } }; // modelo, key name vacío
    var env = try helpers.makeEnv(a, &[_][2][]const u8{.{ "MSWEA_GLOBAL_CONFIG_DIR", global_dir }});
    try std.testing.expect(try config.configureIfFirstTime(a, io.io(), &env));

    const content = try helpers.readFileAlloc(a, env_path);
    try std.testing.expect(std.mem.indexOf(u8, content, "MSWEA_MODEL_NAME='mi-modelo'\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, content, "MSWEA_CONFIGURED='true'\n") != null);
}

// ---------- setup wizard ----------

test "setup completo: modelo + api key se escriben; mensajes exactos" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const global_dir = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    const env_path = try std.fmt.allocPrint(a, "{s}/.env", .{global_dir});

    var io = ScriptIO{ .alloc = a, .inputs = &.{ "anthropic/claude-opus-4-6-20260205", "ANTHROPIC_API_KEY", "sk-1234567890" } };
    var env = try helpers.makeEnv(a, &[_][2][]const u8{.{ "MSWEA_GLOBAL_CONFIG_DIR", global_dir }});
    try config.setup(a, io.io(), env_path, &env);

    const content = try helpers.readFileAlloc(a, env_path);
    try std.testing.expect(std.mem.indexOf(u8, content, "MSWEA_MODEL_NAME='anthropic/claude-opus-4-6-20260205'\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, content, "ANTHROPIC_API_KEY='sk-1234567890'\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, content, "MSWEA_CONFIGURED='true'\n") != null);

    const w = io.written.items;
    // prompts exactos
    try std.testing.expect(std.mem.indexOf(u8, w, "Enter your default model (e.g., anthropic/claude-opus-4-6-20260205): ") != null);
    try std.testing.expect(std.mem.indexOf(
        u8,
        w,
        "If you already have your API keys set as environment variables, you can ignore the next question.",
    ) != null);
    try std.testing.expect(std.mem.indexOf(u8, w, "Enter your API key name (e.g., ANTHROPIC_API_KEY): ") != null);
    try std.testing.expect(std.mem.indexOf(u8, w, "Enter your API key value (e.g., sk-1234567890): ") != null);
    try std.testing.expect(std.mem.indexOf(u8, w, "Config finished.") != null);
    try std.testing.expect(std.mem.indexOf(u8, w, "mini-extra config setup") != null);
}

test "setup: modelo vacío se salta; api key vacía avisa y sigue configurando" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const global_dir = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    const env_path = try std.fmt.allocPrint(a, "{s}/.env", .{global_dir});

    var io = ScriptIO{ .alloc = a, .inputs = &.{ "", "ANTHROPIC_API_KEY", "" } };
    var env = try helpers.makeEnv(a, &[_][2][]const u8{.{ "MSWEA_GLOBAL_CONFIG_DIR", global_dir }});
    try config.setup(a, io.io(), env_path, &env);

    const content = try helpers.readFileAlloc(a, env_path);
    try std.testing.expect(std.mem.indexOf(u8, content, "MSWEA_MODEL_NAME") == null);
    try std.testing.expect(std.mem.indexOf(u8, content, "ANTHROPIC_API_KEY") == null);
    // MSWEA_CONFIGURED se escribe SIEMPRE, aun sin modelo ni key
    try std.testing.expect(std.mem.indexOf(u8, content, "MSWEA_CONFIGURED='true'\n") != null);
    const w = io.written.items;
    try std.testing.expect(std.mem.indexOf(
        u8,
        w,
        "API key setup not completed. Totally fine if you have your keys as environment variables.",
    ) != null);
}

test "setup: cuerpo del wizard (_SETUP_HELP) con modelos sugeridos y URLs (config.py:34-52)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const global_dir = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    const env_path = try std.fmt.allocPrint(a, "{s}/.env", .{global_dir});

    var io = ScriptIO{ .alloc = a, .inputs = &.{ "", "" } }; // sin modelo, sin key name
    var env = try helpers.makeEnv(a, &[_][2][]const u8{.{ "MSWEA_GLOBAL_CONFIG_DIR", global_dir }});
    try config.setup(a, io.io(), env_path, &env);
    const w = io.written.items;
    // modelos sugeridos y sus API keys
    try std.testing.expect(std.mem.indexOf(u8, w, "anthropic/claude-opus-4-6-20260205") != null);
    try std.testing.expect(std.mem.indexOf(u8, w, "openai/gpt-5.4") != null);
    try std.testing.expect(std.mem.indexOf(u8, w, "gemini/gemini-3-pro-preview") != null);
    try std.testing.expect(std.mem.indexOf(u8, w, "ANTHROPIC_API_KEY") != null);
    try std.testing.expect(std.mem.indexOf(u8, w, "OPENAI_API_KEY") != null);
    try std.testing.expect(std.mem.indexOf(u8, w, "GEMINI_API_KEY") != null);
    // textos y URLs exactos
    try std.testing.expect(std.mem.indexOf(u8, w, "Note: Please always include the provider") != null);
    try std.testing.expect(std.mem.indexOf(u8, w, "You can leave any setting blank to skip it.") != null);
    try std.testing.expect(std.mem.indexOf(u8, w, "https://mini-swe-agent.com/latest/quickstart/") != null);
    try std.testing.expect(std.mem.indexOf(u8, w, "https://swebench.com/") != null);
    // saltó el modelo -> el .env no lleva MSWEA_MODEL_NAME
    try std.testing.expect(std.mem.indexOf(u8, try helpers.readFileAlloc(a, env_path), "MSWEA_MODEL_NAME") == null);
}

// ---------- edit ----------

test "editCommand: [EDITOR, .env] con default nano" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var no_editor = try helpers.makeEnv(a, &[_][2][]const u8{});
    const argv1 = try config.editCommand(a, &no_editor, "/tmp/g/.env");
    try std.testing.expectEqual(@as(usize, 2), argv1.len);
    try std.testing.expectEqualStrings("nano", argv1[0]);
    try std.testing.expectEqualStrings("/tmp/g/.env", argv1[1]);

    var with_editor = try helpers.makeEnv(a, &[_][2][]const u8{.{ "EDITOR", "vim" }});
    const argv2 = try config.editCommand(a, &with_editor, "/tmp/g/.env");
    try std.testing.expectEqualStrings("vim", argv2[0]);
    try std.testing.expectEqualStrings("/tmp/g/.env", argv2[1]);
}

test "set/unset interactivos: prompts cuando faltan argumentos" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const global_dir = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    const env_path = try std.fmt.allocPrint(a, "{s}/.env", .{global_dir});

    var io = ScriptIO{ .alloc = a, .inputs = &.{ "MSWEA_FOO", "bar" } };
    try config.setInteractive(a, io.io(), env_path, null, null);
    try std.testing.expect(std.mem.indexOf(u8, io.written.items, "Enter the key to set: ") != null);
    try std.testing.expect(std.mem.indexOf(u8, io.written.items, "Enter the value for MSWEA_FOO: ") != null);
    try std.testing.expect(std.mem.indexOf(
        u8,
        try helpers.readFileAlloc(a, env_path),
        "MSWEA_FOO='bar'\n",
    ) != null);

    var io2 = ScriptIO{ .alloc = a, .inputs = &.{"MSWEA_FOO"} };
    try config.unsetInteractive(a, io2.io(), env_path, null);
    try std.testing.expect(std.mem.indexOf(u8, io2.written.items, "Enter the key to unset: ") != null);
    try std.testing.expect(std.mem.indexOf(
        u8,
        try helpers.readFileAlloc(a, env_path),
        "MSWEA_FOO",
    ) == null);
}
