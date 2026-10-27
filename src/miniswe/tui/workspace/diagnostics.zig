//! Diagnóstico de render del transcript. TALLADO desde fx:
//! src/core/workspace/diagnostics.zig (archivo fx completo: 95 líneas).
//! PLAN_CARCASA C5.
//!
//! Se conserva VERBATIM la fachada de render que transcript/runtime.zig
//! consume: RenderEvent/render_ring_capacity (fx:24-25) y
//! recordRenderEvent/snapshotRenderEvents (fx:35-41) sobre el
//! render_metrics.zig VERBATIM, más resetForTest (fx:93-95, que llama al
//! reset de render_metrics fx:88). Se talla el resto de fx (métricas de
//! red/tool/compactor/model-catalog): arnés de fx que el cascarón no lleva.

const render_metrics = @import("render_metrics.zig");

pub const RenderEvent = render_metrics.Event;
pub const render_ring_capacity = render_metrics.ring_capacity;

pub fn recordRenderEvent(kind: render_metrics.Kind, comptime fmt: []const u8, args: anytype) void {
    render_metrics.record(kind, fmt, args);
}

pub fn snapshotRenderEvents(out: []RenderEvent) usize {
    return render_metrics.snapshot(out);
}

pub fn resetForTest() void {
    render_metrics.reset();
}
