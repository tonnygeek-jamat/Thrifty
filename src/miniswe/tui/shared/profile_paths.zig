//! Porte tallado desde fx: src/core/shared/profile_paths.zig (archivo fx
//! completo: 178 líneas). PLAN_TUI.md §2: lo que `debug_trace` usa.
//!
//! `debug_trace.zig` sólo consume `profile_paths.traceLogPath` (fx
//! debug_trace.zig:478-480) para resolver `~/.tx/logs/trace.log` cuando
//! `TX_TRACE=1`. Se conservan VERBATIM: `root_dir_name` (fx:5),
//! `logs_dir_name` (fx:24), `trace_log_file_name` (fx:25) y `traceLogPath`
//! (fx:85-87). Se quita el resto del archivo (fx:6-23, 28-84, 89-104:
//! settings, MCP, auth, sesiones, backups, diagnostics, recordings) porque
//! ningún archivo del arnés lo importa. El test in-file se reduce al
//! subconjunto trace del test de fx:106-178 (líneas fx:171-173); las demás
//! aserciones del test de fx ejercen funciones talladas.
//!
//! OJO fase B: el dir raíz queda `.tx` (verbatim fx:5). Si Thrifty quiere
//! `~/.thrifty/` para sus traces, es una decisión de producto aparte.
//!
//! C3 (PLAN_CARCASA): se añade `recordingsDir` (fx:102-104, VERBATIM) y la
//! constante `recordings_dir_name` (fx:26) que usa: la cinta de grabación
//! del pipeline (workspace/record_tape.zig) escribe sus grabaciones ahí.

const std = @import("std");

const Allocator = std.mem.Allocator;

pub const root_dir_name = ".tx";

const recordings_dir_name = "recordings";

pub fn recordingsDir(alloc: Allocator, home: []const u8) ![]u8 {
    return std.Io.Dir.path.join(alloc, &.{ home, root_dir_name, recordings_dir_name });
}

const logs_dir_name = "logs";
const trace_log_file_name = "trace.log";

pub fn traceLogPath(alloc: Allocator, home: []const u8) ![]u8 {
    return std.Io.Dir.path.join(alloc, &.{ home, root_dir_name, logs_dir_name, trace_log_file_name });
}

test "profile path helpers preserve current default locations" {
    const alloc = std.testing.allocator;

    const trace = try traceLogPath(alloc, "/tmp/fake-home");
    defer alloc.free(trace);
    try std.testing.expectEqualStrings("/tmp/fake-home/.tx/logs/trace.log", trace);
}
