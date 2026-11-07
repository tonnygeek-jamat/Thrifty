//! Cómo cambia la pantalla del terminal en un resize, por terminal (el
//! reconcile inline de la app lo usa para saber qué filas del documento
//! siguen a la vista y cuáles bajaron del historial).
//!
//! Fuentes (leídas, no recordadas): gnachman/iTerm2 @ 095beb45 y
//! ghostty-org/ghostty @ e0acea27; tmux medido en las rondas 1 y 2 (3.7c).
//! El VT de los contratos (tests/vt_scrollback.zig) reproduce lo mismo.
//!
//! Notación: el último frame inline pintó `old_rows` x `old_cols` con el
//! borde vivo del documento en `edge` (el documento ocupa las filas
//! 1..edge-1, D = edge-1), el cursor en reposo en `cursor_row` (el caret del
//! composer) y la última fila con algo escrito en `last_text_row`. `under(n,
//! cols)` son las filas que ocupan al ancho `cols` las filas pintadas desde
//! el borde hasta la fila `n` (lo de la banda, filas libres incluidas). Cada
//! candidato dice cuántas filas quedan SOBRE eso en la pantalla nueva
//! (`above`: documento y, si el terminal bajó filas del historial, lo de
//! antes) y a qué ancho el terminal muestra las líneas viejas del documento
//! (`view_cols`: el nuevo si re-envolvió, el viejo si no).
//!
//! Ronda 4: el binario mide el caret tras cada resize (sonda CPR) y usa
//! `measuredCandidates`, que no supone cuántas filas bajó o subió el
//! terminal; `candidates` (el modelo) queda para cuando el terminal no
//! contesta. El terminal se nombra por XTVERSION (lo contesta el que recibe
//! la salida) antes que por el entorno.
const std = @import("std");

/// Terminal que hospeda la sesión, para el modelo del resize.
pub const Kind = enum {
    /// Sin datos: el modelo más conservador (repetir filas antes que perderlas).
    unknown,
    tmux,
    iterm2,
    ghostty,
    /// Terminal.app: código cerrado y nada medido, así que usa el modelo
    /// conservador (la variante existe para que el binario lo distinga).
    apple_terminal,
};

/// Lo que el binario sabe del entorno.
pub const EnvFacts = struct {
    tmux: bool = false,
    term: ?[]const u8 = null,
    term_program: ?[]const u8 = null,
    /// Ya no decide solo (ronda 4): un panel de tmux conserva el
    /// LC_TERMINAL=iTerm2 del cliente y el ssh de macOS lo reenvía, así que
    /// con tmux de por medio elegía el modelo de iTerm2 para una grilla de
    /// tmux. Queda para el registro.
    lc_terminal: ?[]const u8 = null,
    /// Nombre que contestó el terminal a XTVERSION (`CSI > 0 q`) en el
    /// arranque, null si no contestó. Lo contesta el que de verdad recibe la
    /// salida: tmux contesta por sí mismo (aunque el entorno diga otra cosa)
    /// y por ssh contesta el terminal de la otra punta.
    xtversion: ?[]const u8 = null,
};

/// Terminal según el entorno, en este orden:
/// 1. $TMUX, o TERM tmux*/screen*: un multiplexor es dueño de la grilla y
///    del historial donde escribe Thrifty (el terminal de afuera no
///    importa; TERM cubre el ssh desde un panel de tmux, donde $TMUX no
///    viaja, y GNU screen, que no contesta XTVERSION).
/// 2. XTVERSION, si contestó: tmux, iTerm2 o ghostty; otro nombre es un
///    terminal sin modelo (desconocido), diga lo que diga el entorno.
/// 3. TERM_PROGRAM: iTerm.app, ghostty, Apple_Terminal, tmux (no viaja por
///    ssh y tmux lo pisa en sus paneles).
/// 4. TERM=xterm-ghostty.
/// 5. Si no, desconocido. LC_TERMINAL solo no basta (ver `EnvFacts`).
pub fn detect(facts: EnvFacts) Kind {
    if (facts.tmux) return .tmux;
    if (facts.term) |term| {
        if (std.mem.startsWith(u8, term, "tmux") or std.mem.startsWith(u8, term, "screen")) return .tmux;
    }
    if (facts.xtversion) |name| return kindFromXtversion(name) orelse .unknown;
    if (facts.term_program) |tp| {
        if (std.mem.eql(u8, tp, "iTerm.app")) return .iterm2;
        if (std.mem.eql(u8, tp, "ghostty")) return .ghostty;
        if (std.mem.eql(u8, tp, "Apple_Terminal")) return .apple_terminal;
        if (std.mem.eql(u8, tp, "tmux")) return .tmux;
    }
    if (facts.term) |term| {
        if (std.mem.eql(u8, term, "xterm-ghostty")) return .ghostty;
    }
    return .unknown;
}

/// Terminal por el nombre de XTVERSION («tmux 3.7c», «iTerm2 3.5.11»,
/// «ghostty 1.1.3»); null si no tiene modelo.
pub fn kindFromXtversion(name: []const u8) ?Kind {
    if (std.ascii.startsWithIgnoreCase(name, "tmux")) return .tmux;
    if (std.ascii.startsWithIgnoreCase(name, "iterm2")) return .iterm2;
    if (std.ascii.startsWithIgnoreCase(name, "ghostty")) return .ghostty;
    return null;
}

/// Consulta XTVERSION que el binario manda junto con la sonda CPR del
/// arranque: los terminales contestan en orden, así que la respuesta (si
/// la hay) llega antes que la de la sonda y no cuesta otra espera.
pub const xtversion_query = "\x1b[>0q";

pub const XtversionReply = struct {
    name: []const u8,
    /// Tramo de `bytes` que ocupa la respuesta entera (para sacarla de las
    /// teclas que se reinyectan).
    start: usize,
    end: usize,
};

/// La respuesta de XTVERSION (`DCS > | nombre ST`, ST = ESC \ o BEL) en
/// `bytes`, si está entera.
pub fn findXtversionReply(bytes: []const u8) ?XtversionReply {
    const start = std.mem.indexOf(u8, bytes, "\x1bP>|") orelse return null;
    const body = start + 4;
    var i = body;
    while (i < bytes.len) : (i += 1) {
        if (bytes[i] == 0x07) return .{ .name = bytes[body..i], .start = start, .end = i + 1 };
        if (bytes[i] == 0x1b) {
            if (i + 1 < bytes.len and bytes[i + 1] == '\\') return .{ .name = bytes[body..i], .start = start, .end = i + 2 };
            return null;
        }
    }
    return null;
}

/// Geometría del último frame inline y la nueva.
pub const Change = struct {
    old_rows: u16,
    old_cols: u16,
    new_rows: u16,
    new_cols: u16,
    /// Borde vivo del documento (la fila de la próxima línea liberada).
    edge: u16,
    /// Fila del cursor en reposo (el caret del composer).
    cursor_row: u16,
    /// Columna del cursor en reposo (1-based).
    cursor_col: u16 = 1,
    /// Última fila con alguna celda escrita (0 = ninguna).
    last_text_row: u16,
};

pub const Candidate = struct {
    /// Filas de la pantalla nueva sobre lo que ocupaba la banda.
    above: u32,
    /// Ancho al que el terminal muestra las líneas viejas del documento.
    view_cols: u16,
};

/// Filas pintadas desde el borde hasta la fila `n` (1-based), al ancho `cols`.
pub const Under = struct {
    ctx: *const anyopaque,
    call: *const fn (ctx: *const anyopaque, n: u32, cols: u16) u32,

    fn at(self: Under, n: u32, cols: u16) u32 {
        return self.call(self.ctx, n, cols);
    }
};

/// iTerm2 appendScreen (VT100ScreenMutableState+Resizing.m:179-204): filas de
/// la pantalla vieja que pasan al buffer de líneas. `u` = usedHeight.
pub fn itermAppendedRows(old_rows: u32, new_rows: u32, u: u32) u32 {
    if (old_rows >= new_rows and old_rows - new_rows >= u) return @max(u, new_rows);
    if (new_rows < old_rows) return u;
    return old_rows;
}

/// Candidatos para lo que el terminal hizo (uno, o dos si no se sabe si
/// re-envolvió: el reconcile toma el más conservador de ambos).
pub fn candidates(kind: Kind, ch: Change, under: Under) [2]?Candidate {
    const h0: u32 = ch.old_rows;
    const h1: u32 = ch.new_rows;
    const d: u32 = if (ch.edge > 1) ch.edge - 1 else 0;
    const c: u32 = ch.cursor_row;
    const u: u32 = @max(c, ch.last_text_row);
    // tmux al encoger come primero las filas bajo el cursor (barra de estado
    // incluida) y recién después sube filas al historial.
    const eaten: u32 = if (h1 < h0) @min(h0 - h1, h0 -| c) else 0;
    switch (kind) {
        // Filas primero (crecer baja `hscrolled` filas del historial, encoger
        // come bajo el cursor), después el reflow anclado abajo: lo de arriba
        // de la banda es lo que no ocupa la banda al ancho nuevo.
        .tmux => return .{ .{ .above = h1 -| under.at(h0 - eaten, ch.new_cols), .view_cols = ch.new_cols }, null },
        // Un solo paso: las filas 1..n re-envueltas y la pantalla llena
        // desde abajo (crecer baja filas del historial esté donde esté el
        // cursor; encoger con U < alto nuevo también las baja).
        .iterm2 => {
            const n = itermAppendedRows(h0, h1, u);
            return .{ .{ .above = h1 -| under.at(n, ch.new_cols), .view_cols = ch.new_cols }, null };
        },
        // Sin reflow (Thrifty reposa en ?7l): las columnas se cortan o
        // rellenan y nada se mueve; crecer solo baja filas si el cursor
        // estaba en la última fila (nunca, en reposo); encoger quita primero
        // filas sin texto del fondo.
        .ghostty => {
            var above = d;
            if (h1 > h0) {
                if (c >= h0) above = d + (h1 - h0);
            } else if (h1 < h0) {
                const k = h0 - h1;
                const trimmed = @min(k, h0 -| u);
                above = d -| (k - trimmed);
            }
            return .{ .{ .above = above, .view_cols = ch.old_cols }, null };
        },
        // Desconocido: que crecer bajó filas y que encoger comió las de bajo
        // el cursor (lo que deja MÁS filas del documento a la vista); con el
        // ancho cambiado, re-envolviera o no.
        .unknown, .apple_terminal => {
            const reflow: Candidate = .{ .above = h1 -| under.at(h0 - eaten, ch.new_cols), .view_cols = ch.new_cols };
            var plain = d;
            if (h1 > h0) {
                plain = d + (h1 - h0);
            } else if (h1 < h0) {
                plain = d -| (h0 - h1 - eaten);
            }
            return .{ reflow, .{ .above = plain, .view_cols = ch.old_cols } };
        },
    }
}

/// Dónde quedó el cursor tras el resize, medido con la sonda CPR (el
/// terminal lleva el cursor con su línea: crecer, encoger y re-envolver lo
/// mueven junto con el contenido).
pub const Measured = struct {
    row: u16,
    col: u16 = 1,
    /// El alto más chico que se vio desde el último frame: si no le cabía
    /// la banda entera (del borde al fondo viejo), el terminal pudo subir
    /// al historial parte de lo que estaba sobre el caret (Ghostty guarda
    /// las filas de abajo al encoger a 4 filas) y que el cursor tenga menos
    /// filas encima que la banda es válido: nada del documento queda a la
    /// vista. Sin eso, la medida no cuadra y vale el modelo.
    min_rows: u16 = 0,
};

/// Candidatos con el cursor MEDIDO (ronda 4): sobre el caret quedan `row-1`
/// filas; de ellas, las de la banda entre el borde y la línea del caret
/// (re-envueltas al ancho nuevo si el terminal re-envuelve, una por fila si
/// no) y el resto es lo que hay sobre la banda. No supone cuántas filas
/// bajó o subió el terminal: eso lo dice la medida (historial corto, una
/// ráfaga de resizes que nadie vio entera, la pantalla de 4 filas...).
/// Queda una sola suposición, si re-envolvió: tmux e iTerm2 sí; Ghostty en
/// reposo (?7l) no, aunque se mide también como si sí (repetir antes que
/// perder si se equivoca); un desconocido, ambas. Un candidato que no
/// cuadra con la medida queda fuera (null).
pub fn measuredCandidates(kind: Kind, ch: Change, m: Measured, under: Under) [2]?Candidate {
    const r: u32 = m.row;
    if (r == 0 or r > ch.new_rows) return .{ null, null };
    const c: u32 = ch.cursor_row;
    const e: u32 = ch.edge;
    // La pantalla fue más baja que la banda pintada (del borde al fondo).
    const squeezed = m.min_rows > 0 and @as(u32, m.min_rows) < (h0_band: {
        const h0: u32 = ch.old_rows;
        break :h0_band if (h0 >= e) h0 - e + 1 else 0;
    });
    const reflow: ?Candidate = blk: {
        var band: u32 = if (c > e) under.at(c - 1, ch.new_cols) else 0;
        // Un caret más allá del ancho nuevo cae en una fila partida de su
        // línea.
        if (ch.new_cols > 0 and ch.cursor_col > ch.new_cols) band += (@as(u32, ch.cursor_col) - 1) / ch.new_cols;
        if (r - 1 < band and !squeezed) break :blk null;
        break :blk .{ .above = (r - 1) -| band, .view_cols = ch.new_cols };
    };
    const plain: ?Candidate = blk: {
        const band: u32 = c -| e;
        if (r - 1 < band and !squeezed) break :blk null;
        break :blk .{ .above = (r - 1) -| band, .view_cols = ch.old_cols };
    };
    return switch (kind) {
        .tmux, .iterm2 => .{ reflow, null },
        .ghostty => .{ plain, reflow },
        .unknown, .apple_terminal => .{ reflow, plain },
    };
}

test "detect: XTVERSION manda fuera de un multiplexor y LC_TERMINAL solo no decide" {
    try std.testing.expectEqual(Kind.tmux, detect(.{ .xtversion = "tmux 3.7c", .term_program = "iTerm.app" }));
    try std.testing.expectEqual(Kind.iterm2, detect(.{ .xtversion = "iTerm2 3.5.11" }));
    try std.testing.expectEqual(Kind.ghostty, detect(.{ .xtversion = "ghostty 1.1.3", .term = "xterm-256color" }));
    try std.testing.expectEqual(Kind.unknown, detect(.{ .xtversion = "kitty(0.35.2)", .term_program = "iTerm.app" }));
    try std.testing.expectEqual(Kind.tmux, detect(.{ .tmux = true, .xtversion = "iTerm2 3.5" }));
    try std.testing.expectEqual(Kind.unknown, detect(.{ .term = "xterm-256color", .lc_terminal = "iTerm2" }));
}

test "findXtversionReply saca el nombre y el tramo" {
    const bytes = "ab\x1bP>|tmux 3.7c\x1b\\cd";
    const r = findXtversionReply(bytes).?;
    try std.testing.expectEqualStrings("tmux 3.7c", r.name);
    try std.testing.expectEqualStrings("ab", bytes[0..r.start]);
    try std.testing.expectEqualStrings("cd", bytes[r.end..]);
    try std.testing.expectEqualStrings("ghostty 1.1", findXtversionReply("\x1bP>|ghostty 1.1\x07").?.name);
    try std.testing.expect(findXtversionReply("\x1bP>|tmux 3") == null);
}

test "itermAppendedRows sigue appendScreen" {
    // Encoger U o más: max(U, alto nuevo).
    try std.testing.expectEqual(@as(u32, 20), itermAppendedRows(40, 20, 15));
    try std.testing.expectEqual(@as(u32, 30), itermAppendedRows(40, 5, 30));
    // Encoger menos que U: U.
    try std.testing.expectEqual(@as(u32, 40), itermAppendedRows(40, 30, 40));
    try std.testing.expectEqual(@as(u32, 13), itermAppendedRows(52, 40, 13));
    // Crecer o solo el ancho: el alto viejo.
    try std.testing.expectEqual(@as(u32, 40), itermAppendedRows(40, 52, 13));
    try std.testing.expectEqual(@as(u32, 40), itermAppendedRows(40, 40, 13));
}
