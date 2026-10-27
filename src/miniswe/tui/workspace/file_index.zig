//! Porte TALLADO desde fx: src/core/workspace/file_index.zig (archivo fx
//! completo: 4343 líneas). PLAN_CARCASA C2.
//!
//! El composer verbatim (file_completion_state.zig) consume de aquí sólo
//! tipos de datos: `max_path_len` (fx:26), `CandidateKind` (fx:41-44),
//! `Candidate` (fx:46-49), `MatchSpan` (fx:51-54), `SearchResult`
//! (fx:56-60), `SearchError` (fx:62) y `ReadableRevision` (fx:101-108).
//! Se conservan VERBATIM esas declaraciones. Se talla TODO el resto de fx
//! (el índice de archivos con escaneo de filesystem, generaciones, caché y
//! filtros): es maquinaria del arnés de fx que el cascarón no lleva. El
//! arnés de Thrifty alimenta las filas del picker vía
//! file_completion_state.stage() cuando lo necesite; sin alimentarlas, el
//! completado de archivos permanece vacío e inerte.

pub const max_path_len: u32 = 2048;

pub const CandidateKind = enum(u8) {
    file,
    directory,
};

pub const Candidate = struct {
    path: []const u8,
    kind: CandidateKind,
};

pub const MatchSpan = struct {
    byte_start: u16,
    byte_end: u16,
};

pub const SearchResult = struct {
    path: []const u8,
    kind: CandidateKind,
    matched_spans: []const MatchSpan,
};

pub const SearchError = error{ NoSpaceLeft, InvalidIndexData };

pub const State = enum(u8) {
    idle = 0,
    loading = 1,
    ready = 2,
    failed = 3,
};

/// Value-only identity of one readable prefix; it grants no borrowed lifetime.
pub const ReadableRevision = struct {
    scope_epoch: u64 = 0,
    generation: usize = 0,
    count: usize = 0,
    state: State = .idle,
};
