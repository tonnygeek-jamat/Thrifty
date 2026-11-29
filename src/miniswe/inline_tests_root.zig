//! Raíz de los tests in-file bajo src/miniswe que no pertenecen a las
//! raíces históricas `tui-harness` y `tui-runtime-tests`.
test {
    _ = @import("aider/edit_check.zig");
    _ = @import("edit_file.zig");
    _ = @import("todo.zig");
    _ = @import("grepy_query.zig");
    _ = @import("grepy.zig");
    _ = @import("grepy_shape.zig");
    _ = @import("grepy_cbm_sql.zig");
    _ = @import("grepy_semble_daemon.zig");
    _ = @import("httpclient.zig");
    _ = @import("procrun.zig");
    _ = @import("regexlite.zig");
    _ = @import("models/error_text.zig");
    _ = @import("models/litellm.zig");
    _ = @import("models/model_registry.zig");
    _ = @import("models/provider_routes.zig");
    _ = @import("models/vertex_auth.zig");
    _ = @import("models/gemini_cache.zig");
    _ = @import("tui/app/grid_reply.zig");
    _ = @import("tui/app/response_extract.zig");
    _ = @import("tui/app/text_sanitize.zig");
    _ = @import("tui/app/ui_messages.zig");
    _ = @import("tui/assistant/block_spacing.zig");
    _ = @import("tui/compaction/budget.zig");
    _ = @import("tui/compaction/ledger.zig");
    _ = @import("tui/compaction/lint.zig");
    _ = @import("tui/compaction/records.zig");
    _ = @import("tui/compaction/slice.zig");
    _ = @import("tui/compaction/state.zig");
    _ = @import("tui/compaction/summary.zig");
    _ = @import("tui/compaction/view.zig");
    _ = @import("tui/execution/command_guard.zig");
    _ = @import("tui/execution/edit_watch.zig");
    _ = @import("tui/execution/parallel_execution.zig");
    _ = @import("tui/execution/shell_lex.zig");
    _ = @import("tui/images/clipboard_image.zig");
    _ = @import("tui/workspace/file_search.zig");
}
