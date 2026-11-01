//! AIDER — registro local de uso (una línea JSON por evento).
//!
//! El binario lo escribe en `$HOME/.thrifty/cache/aider/usage.jsonl`
//! (`MSWEA_AIDER_USAGE_LOG=0` lo apaga) y `tools/aider/usage.py` lo resume:
//! cuántas veces actuó cada función, cuántos errores de edit_check se
//! arreglaron después, cuántos comandos vetó el modo de solo análisis (con
//! el veto encendido) y cuántos escribieron en un turno de solo análisis
//! (sin veto, el default): en el proyecto, y aparte fuera de él.
//!
//! Nunca lleva contenido de archivos ni secretos: rutas relativas, tamaños,
//! tiempos y, para los vetos y las escrituras de solo análisis, solo el
//! programa (`cmdSummary`).
//!
//! Módulo PURO: arma la línea; el arnés (app.zig) la anexa con
//! `fsutil.appendFile` y su tope de bytes.
const std = @import("std");

const Allocator = std.mem.Allocator;

/// Tope del archivo: al pasarlo se rota a `.1` (fsutil.appendFile).
pub const max_bytes: u64 = 4 * 1024 * 1024;
/// (Compatibilidad) tope histórico del resumen de un veto; hoy el resumen
/// es solo el programa (`cmdSummary`), mucho más corto.
pub const max_cmd_bytes: usize = 80;

pub const Feature = enum {
    edit_check,
    edit_check_resolved,
    mention_map,
    map_repeat_avoided,
    analysis_only_turn,
    analysis_only_veto,
    conventions,
    /// Un comando escribió en el PROYECTO en un turno de solo análisis sin
    /// veto (el default): solo el programa y cuántos archivos del proyecto,
    /// nunca rutas ni argumentos. Solo cuenta lo que edit_watch ve (los
    /// archivos que el comando nombra).
    analysis_only_write,
    /// Lo mismo, FUERA del proyecto (un script de prueba en /tmp): no cambia
    /// el proyecto y no cuenta como `analysis_only_write` (revisión
    /// 2026-11-01, F3-W1). Solo el programa y cuántos archivos; nunca las
    /// rutas (las de afuera son absolutas).
    analysis_only_outside_write,
};

/// Lo que se registra de un evento. Los campos en null no se escriben.
pub const Event = struct {
    feature: Feature,
    /// Ruta relativa al proyecto (nunca su contenido).
    file: ?[]const u8 = null,
    lang: ?[]const u8 = null,
    /// edit_check: errores nuevos (0 = la edición quedó sin errores nuevos).
    new_errors: ?usize = null,
    /// edit_check: la nota viajó en la observación (false = el tope del
    /// turno o ya se había dado).
    noted: ?bool = null,
    ms: ?u64 = null,
    lines: ?usize = null,
    chars: ?usize = null,
    /// edit_check_resolved: pasos del modelo entre el aviso y el arreglo.
    steps: ?usize = null,
    bytes: ?usize = null,
    truncated: ?bool = null,
    /// mention_map / map_repeat_avoided: de dónde salió (o dónde se evitó)
    /// el mapa.
    source: ?[]const u8 = null,
    /// analysis_only_veto: el programa vetado (`cmdSummary`);
    /// analysis_only_write / analysis_only_outside_write: el programa que
    /// escribió.
    cmd: ?[]const u8 = null,
    /// analysis_only_write: cuántos archivos del proyecto cambió el comando
    /// (edit_watch); analysis_only_outside_write: cuántos de afuera.
    files: ?usize = null,
};

const Record = struct {
    ts: f64,
    session: []const u8,
    feature: []const u8,
    file: ?[]const u8 = null,
    lang: ?[]const u8 = null,
    new_errors: ?usize = null,
    noted: ?bool = null,
    ms: ?u64 = null,
    lines: ?usize = null,
    chars: ?usize = null,
    steps: ?usize = null,
    bytes: ?usize = null,
    truncated: ?bool = null,
    source: ?[]const u8 = null,
    cmd: ?[]const u8 = null,
    files: ?usize = null,
};

/// Una línea JSON terminada en '\n'. Las cadenas que no son UTF-8 válido se
/// reemplazan por "?" (el registro nunca rompe el JSON).
pub fn line(a: Allocator, ts: f64, session: []const u8, ev: Event) ![]u8 {
    const rec: Record = .{
        .ts = ts,
        .session = valid(session),
        .feature = @tagName(ev.feature),
        .file = if (ev.file) |f| valid(f) else null,
        .lang = ev.lang,
        .new_errors = ev.new_errors,
        .noted = ev.noted,
        .ms = ev.ms,
        .lines = ev.lines,
        .chars = ev.chars,
        .steps = ev.steps,
        .bytes = ev.bytes,
        .truncated = ev.truncated,
        .source = ev.source,
        .cmd = if (ev.cmd) |c| valid(c) else null,
        .files = ev.files,
    };
    var out: std.Io.Writer.Allocating = .init(a);
    errdefer out.deinit();
    std.json.Stringify.value(rec, .{ .emit_null_optional_fields = false }, &out.writer) catch return error.OutOfMemory;
    out.writer.writeByte('\n') catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

fn valid(s: []const u8) []const u8 {
    return if (std.unicode.utf8ValidateSlice(s)) s else "?";
}

/// El comando para el registro: SOLO el nombre del programa (sin ruta),
/// nunca argumentos, cuerpos de heredoc ni redirecciones: ahí viajan
/// contraseñas, tokens y contenido de archivos, y ninguna lista de palabras
/// los reconoce a todos (revisión 2026-11-01). Las asignaciones de cabeza
/// (`API_KEY=… cmd`) se saltan. Un nombre que no parece un programa (más de
/// `max_program_bytes`, o con caracteres fuera de [A-Za-z0-9._+-]) queda
/// como "?". tools/aider/usage.py cuenta los vetos por programa.
pub fn cmdSummary(a: Allocator, cmd: []const u8) ![]u8 {
    var it = std.mem.tokenizeAny(u8, cmd, " \t\r\n");
    while (it.next()) |word| {
        if (isAssignment(word)) continue;
        const base = if (std.mem.lastIndexOfScalar(u8, word, '/')) |s| word[s + 1 ..] else word;
        if (!programLike(base)) break;
        return a.dupe(u8, base);
    }
    return a.dupe(u8, "?");
}

/// Largo máximo de un nombre de programa que se registra.
pub const max_program_bytes: usize = 24;

fn programLike(s: []const u8) bool {
    if (s.len == 0 or s.len > max_program_bytes) return false;
    var letter = false;
    for (s) |c| {
        if (std.ascii.isAlphabetic(c)) {
            letter = true;
        } else if (!(std.ascii.isDigit(c) or c == '.' or c == '_' or c == '+' or c == '-')) return false;
    }
    return letter and s[0] != '-';
}

/// `NOMBRE=valor` (asignación de cabeza del shell).
fn isAssignment(word: []const u8) bool {
    const eq = std.mem.indexOfScalar(u8, word, '=') orelse return false;
    if (eq == 0) return false;
    if (!(std.ascii.isAlphabetic(word[0]) or word[0] == '_')) return false;
    for (word[0..eq]) |c| if (!(std.ascii.isAlphanumeric(c) or c == '_')) return false;
    return true;
}
