//! CONTRATO unit:log — src/miniswe/utils/log.zig: logger "minisweagent" con
//! handler de archivo con formato de FileHandler de log.py:
//! "<asctime> - <name> - <LEVEL> - <message>" (separadores ' - ').
//! Espejo de minisweagent/utils/log.py.
const std = @import("std");
const miniswe = @import("miniswe");
const helpers = @import("test_helpers");
const log = miniswe.log;

test "levelName mapea a los nombres de logging de Python" {
    try std.testing.expectEqualStrings("DEBUG", log.levelName(.debug));
    try std.testing.expectEqualStrings("INFO", log.levelName(.info));
    try std.testing.expectEqualStrings("WARNING", log.levelName(.warning));
    try std.testing.expectEqualStrings("ERROR", log.levelName(.err));
    try std.testing.expectEqualStrings("CRITICAL", log.levelName(.critical));
}

test "addFileHandler + logf escribe línea con formato de FileHandler" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const rel = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    const log_path = try std.fmt.allocPrint(a, "{s}/mini.log", .{rel});
    _ = try log.addFileHandler(a, log_path);

    log.logf(.info, "agent", "hello world", .{});
    log.logf(.warning, "litellm_model", "retried {d} times", .{3});
    log.logf(.critical, "models", "cost calc failed", .{});

    const content = try helpers.readFileAlloc(a, log_path);
    // formato FileHandler de log.py: "%(asctime)s - %(name)s - %(levelname)s - %(message)s"
    try std.testing.expect(std.mem.indexOf(u8, content, " - agent - INFO - hello world") != null);
    try std.testing.expect(std.mem.indexOf(u8, content, " - litellm_model - WARNING - retried 3 times") != null);
    try std.testing.expect(std.mem.indexOf(u8, content, " - models - CRITICAL - cost calc failed") != null);
    // asctime al inicio de línea (AAAA-MM-DD HH:MM:SS,mmm)
    try std.testing.expect(std.mem.indexOf(u8, content, " - agent - INFO -") != null);
}

test "LOGGER_NAME es minisweagent" {
    try std.testing.expectEqualStrings("minisweagent", log.LOGGER_NAME);
}

test "consoleLine: formato del handler de consola (log.py:16)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // "%(name)s: %(levelname)s: %(message)s" (RichHandler con formatter)
    try std.testing.expectEqualStrings("agent: WARNING: reintentando", try log.consoleLine(a, "agent", .warning, "reintentando"));
    try std.testing.expectEqualStrings("litellm_model: ERROR: boom", try log.consoleLine(a, "litellm_model", .err, "boom"));
}

test "addFileHandler anuncia Logging to '<path>' (log.py:29, print_path=True)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const log_path = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/mini3.log", .{tmp.sub_path[0..]});
    const line = try log.addFileHandler(a, log_path);
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(a, "Logging to '{s}'", .{log_path}), line);
}
