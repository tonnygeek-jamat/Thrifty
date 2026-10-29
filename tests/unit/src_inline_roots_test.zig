//! CONTRATO unit:src-inline-roots — ningún test in-file queda sin raíz.
const std = @import("std");
const helpers = @import("test_helpers");
const testing = std.testing;

test "la raíz src-inline trae los archivos que el harness históricamente olvidaba" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source = try helpers.readFileAlloc(a, "src/miniswe/inline_tests_root.zig");

    const required = [_][]const u8{
        "models/litellm.zig",
        "models/model_registry.zig",
        "tui/assistant/block_spacing.zig",
        "tui/compaction/budget.zig",
        "tui/compaction/ledger.zig",
        "tui/compaction/lint.zig",
        "tui/compaction/records.zig",
        "tui/compaction/slice.zig",
        "tui/compaction/state.zig",
        "tui/compaction/summary.zig",
        "tui/compaction/view.zig",
        "tui/images/clipboard_image.zig",
        "tui/workspace/file_search.zig",
    };
    for (required) |rel| {
        const import = try std.fmt.allocPrint(a, "@import(\"{s}\")", .{rel});
        try testing.expect(std.mem.indexOf(u8, source, import) != null);
    }

    // La suite pesada del TranscriptRuntime conserva su binario propio.
    try testing.expect(std.mem.indexOf(u8, source, "tui/transcript/runtime_tests.zig") == null);
}
