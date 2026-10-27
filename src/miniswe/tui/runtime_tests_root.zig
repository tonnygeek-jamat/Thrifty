//! Raíz del paso unit:tui-runtime-tests (PLAN_CARCASA C5): corre la suite
//! fx del TranscriptRuntime en un binario propio. Su test de poda de 50k
//! detalles mide un límite de tiempo (<1s) que en el binario del harness
//! completo no es realista; solo en módulo aparte (como lo corre fx) mide
//! lo que debe medir. La suite es VERBATIM de fx (transcript/runtime_tests.zig).

test {
    _ = @import("transcript/runtime_tests.zig");
}
