//! Emulador VT mínimo CON scrollback para los contratos de la banda inline
//! (tui-banda-borde-vivo, tui-banda-sin-huecos).
//!
//! El Grid de fx (`tui.vt`) no modela el scrollback, y ahí es justo donde la
//! banda asentada dejaba sus filas en blanco: cada fila que sale por arriba
//! de la pantalla queda aquí en `scrollback`, en orden.
//!
//! Soporta lo que escribe la TUI: texto UTF-8 (ancho 1 o 2), CR, LF (con
//! `onlcr` también vuelve a la columna 1, como la disciplina de línea de un
//! PTY con OPOST|ONLCR), BS, HT, autowrap diferido (?7h/?7l),
//! CUP/CUU/CUD/CUF/CUB/CHA/VPA/CNL/CPL, ED 0/1/2/3, EL 0/1/2, ECH, DL, IL,
//! DCH, ICH, SU/SD, DECSTBM, IND/NEL/RI, DECSC/DECRC, pantalla alterna
//! (?1049/?1047/?47) y el homing del cursor al cambiar DECOM (?6h/?6l, como
//! tmux y xterm). ED 2 no empuja la pantalla al scrollback (como xterm; el
//! reconcile usa ED 0 desde home justamente para no empujar). SGR solo se
//! sigue para contar borrados hechos con fondo o video inverso activos
//! (BCE); el resto de CSI se ignora y OSC/DCS/APC/PM/SOS se saltan hasta
//! BEL/ST.
//!
//! Modo tmux (opcional, contratos tui-historial-limpio): `scroll_on_clear`
//! reproduce la opción homónima de tmux (encendida por defecto): un ED 0
//! con el cursor en (1,1), o un ED 2, empuja al scrollback las filas hasta
//! la última con algo escrito antes de borrar (screen_write_clearendofscreen
//! → grid_view_clear_history). `resize` reproduce screen_resize_y de tmux
//! sin reflow: al encoger borra primero filas bajo el cursor y después
//! empuja las de arriba al scrollback; al crecer BAJA del scrollback tantas
//! filas como creció (solo las que llegaron scrolleando, no las empujadas
//! por un borrado) y el cursor baja con ellas. Con `eat_only_blank` el
//! encogido solo borra filas en blanco del fondo (Ghostty y compañía); con
//! `reflow_narrow` angostar parte las filas anchas como el reflow de tmux.
//!
//! Modelos de resize de otros terminales (opcionales, `resize_model`; el
//! de siempre es `.tmux`), según el código citado en cada función:
//! - `.iterm2` (gnachman/iTerm2 @ 095beb45, VT100ScreenMutableState+Resizing.m
//!   reallySetSize): las filas 1..n de la pantalla (n según la última fila
//!   usada U y el cursor) van al buffer de líneas junto al historial, las
//!   líneas lógicas (las filas con wrap suave se unen) se re-envuelven al
//!   ancho nuevo y la pantalla nueva son las ÚLTIMAS filas, ancladas abajo.
//!   Crecer siempre baja filas del historial; encoger con U < alto nuevo
//!   también las baja.
//! - `.ghostty` (ghostty-org/ghostty @ e0acea27, PageList.zig resize sin
//!   reflow, el estado de Thrifty en reposo con ?7l): las columnas se cortan
//!   o rellenan (el historial también se corta); al encoger se quitan
//!   primero filas sin texto del fondo (nunca la del cursor) y después las
//!   de arriba suben al historial; al crecer solo baja filas del historial
//!   si el cursor estaba en la última fila, si no entran filas en blanco
//!   abajo.
//! Para esos modelos cada celda sabe si se escribió (`set`: iTerm2 y
//! Ghostty distinguen una celda borrada de un espacio escrito) y cada fila
//! si siguió con wrap suave en la siguiente (`wrapped`).
//!
//! Respuestas (ronda 4): como un terminal de verdad, a cada DSR 6 contesta
//! la posición del cursor en `replies` (y XTVERSION / DA1 si se le piden);
//! el contrato se las entrega a la app como entrada.
const std = @import("std");

pub const Cell = struct {
    cp: u21 = ' ',
    /// 1 o 2 columnas; 0 = segunda mitad de un carácter ancho.
    width: u2 = 1,
    /// Escrita (un espacio escrito también); falsa = borrada o nunca tocada.
    set: bool = false,
};

/// Cómo cambia la pantalla en un `resize` (ver el encabezado).
pub const ResizeModel = enum { tmux, iterm2, ghostty };

const State = enum { ground, esc, csi, osc, string, skip1 };

pub const Vt = struct {
    alloc: std.mem.Allocator,
    rows: u16,
    cols: u16,
    /// LF también hace CR (lo que hace el PTY con los '\n' del wire).
    onlcr: bool,
    primary: []Cell,
    alt: []Cell,
    in_alt: bool = false,
    /// Filas que salieron por arriba de la pantalla primaria, sin los
    /// blancos del final. Memoria de `alloc`.
    scrollback: std.ArrayList([]u8) = .empty,
    /// Por fila del historial: siguió con wrap suave en la siguiente.
    history_wrapped: std.ArrayList(bool) = .empty,
    /// Por fila de la pantalla primaria: el texto siguió con wrap suave en
    /// la fila de abajo (iTerm2 EOL_SOFT, la marca de wrap de Ghostty).
    wrapped: []bool,
    /// Modelo del `resize` (ver el encabezado).
    resize_model: ResizeModel = .tmux,
    row: u16 = 1,
    col: u16 = 1,
    pending_wrap: bool = false,
    autowrap: bool = true,
    cursor_visible: bool = true,
    top: u16 = 1,
    bottom: u16,
    saved_row: u16 = 1,
    saved_col: u16 = 1,
    alt_saved_row: u16 = 1,
    alt_saved_col: u16 = 1,
    bg_active: bool = false,
    reverse: bool = false,
    /// Borrados (ED/EL/ECH/DL/IL) hechos con un fondo o video inverso
    /// abierto: con BCE el terminal pintaría ese fondo en las celdas.
    styled_erases: usize = 0,
    /// tmux scroll-on-clear (ver el encabezado). Apagado: como xterm.
    scroll_on_clear: bool = false,
    /// Filas del final del scrollback que llegaron scrolleando (tmux
    /// `hscrolled`): las únicas que un `resize` que crece baja a pantalla.
    hscrolled: usize = 0,
    /// Veces que un borrado empujó filas al scrollback (modo tmux).
    clear_pushes: usize = 0,
    /// `resize` que encoge: tmux borra TODAS las filas bajo el cursor antes
    /// de subir filas al historial; con esto solo borra las que están en
    /// blanco (Ghostty y los terminales que anclan el fondo).
    eat_only_blank: bool = false,
    /// `resize` que angosta: como tmux, las filas más anchas que el ancho
    /// nuevo se parten en varias (sin esto se cortan) y la pantalla queda
    /// anclada abajo.
    reflow_narrow: bool = false,
    /// Lo que el terminal contesta por la entrada (ronda 4): la posición del
    /// cursor a cada DSR 6 (`ESC [ fila ; col R`, como todos los terminales)
    /// y, si se piden, XTVERSION y DA1. El contrato las lee y se las pasa a
    /// la app como bytes de entrada. Memoria de `alloc`.
    replies: std.ArrayList(u8) = .empty,
    /// Nombre que contesta a XTVERSION (`CSI > 0 q` → `DCS > | nombre ST`);
    /// null = no contesta (como Terminal.app).
    xtversion: ?[]const u8 = null,
    /// Contesta DA1 (`CSI c` → `CSI ? 62 ; 22 c`).
    answer_da: bool = false,
    state: State = .ground,
    seq: [256]u8 = undefined,
    seq_len: usize = 0,
    str_esc: bool = false,
    utf8: [4]u8 = undefined,
    utf8_len: u3 = 0,
    utf8_need: u3 = 0,

    pub fn init(alloc: std.mem.Allocator, rows: u16, cols: u16, onlcr: bool) !Vt {
        const n = @as(usize, rows) * cols;
        const primary = try alloc.alloc(Cell, n);
        @memset(primary, .{});
        const alt = try alloc.alloc(Cell, n);
        @memset(alt, .{});
        const wrapped = try alloc.alloc(bool, rows);
        @memset(wrapped, false);
        return .{
            .alloc = alloc,
            .rows = rows,
            .cols = cols,
            .onlcr = onlcr,
            .primary = primary,
            .alt = alt,
            .wrapped = wrapped,
            .bottom = rows,
        };
    }

    pub fn deinit(self: *Vt) void {
        for (self.scrollback.items) |line| self.alloc.free(line);
        self.scrollback.deinit(self.alloc);
        self.history_wrapped.deinit(self.alloc);
        self.replies.deinit(self.alloc);
        self.alloc.free(self.primary);
        self.alloc.free(self.alt);
        self.alloc.free(self.wrapped);
    }

    /// Fila al final del historial (con su marca de wrap suave).
    fn pushHistory(self: *Vt, text: []u8, soft: bool) !void {
        try self.scrollback.append(self.alloc, text);
        try self.history_wrapped.append(self.alloc, soft);
    }

    /// Saca la última fila del historial (memoria del llamador).
    fn popHistory(self: *Vt) ?[]u8 {
        const line = self.scrollback.pop() orelse return null;
        _ = self.history_wrapped.pop();
        return line;
    }

    /// Marca de wrap suave de la fila `row` de la pantalla primaria.
    fn setWrapped(self: *Vt, row: u16, soft: bool) void {
        if (!self.in_alt) self.wrapped[row - 1] = soft;
    }

    /// La fila `row` de la pantalla primaria siguió con wrap suave.
    pub fn rowWrapped(self: *const Vt, row: u16) bool {
        return self.wrapped[row - 1];
    }

    fn cells(self: *Vt) []Cell {
        return if (self.in_alt) self.alt else self.primary;
    }

    fn cellAt(self: *Vt, row: u16, col: u16) *Cell {
        return &self.cells()[(@as(usize, row) - 1) * self.cols + (col - 1)];
    }

    fn rowSlice(self: *Vt, row: u16) []Cell {
        const start = (@as(usize, row) - 1) * self.cols;
        return self.cells()[start .. start + self.cols];
    }

    pub fn feed(self: *Vt, bytes: []const u8) !void {
        for (bytes) |b| try self.step(b);
    }

    fn step(self: *Vt, b: u8) !void {
        switch (self.state) {
            .ground => try self.ground(b),
            .esc => try self.escDispatch(b),
            .csi => {
                if (b >= 0x40 and b <= 0x7e) {
                    self.state = .ground;
                    try self.csiDispatch(self.seq[0..self.seq_len], b);
                } else if (b == 0x1b) {
                    self.state = .esc;
                } else if (b < 0x20) {
                    try self.control(b);
                } else if (self.seq_len < self.seq.len) {
                    self.seq[self.seq_len] = b;
                    self.seq_len += 1;
                }
            },
            .osc, .string => {
                if (self.str_esc) {
                    self.str_esc = false;
                    if (b == '\\') {
                        self.state = .ground;
                        return;
                    }
                    // ESC abrió otra secuencia: la cadena terminó ahí.
                    return self.escDispatch(b);
                }
                if (b == 0x07) {
                    self.state = .ground;
                } else if (b == 0x1b) {
                    self.str_esc = true;
                }
            },
            .skip1 => self.state = .ground,
        }
    }

    fn ground(self: *Vt, b: u8) !void {
        if (self.utf8_need > 0) {
            if (b & 0xc0 == 0x80) {
                self.utf8[self.utf8_len] = b;
                self.utf8_len += 1;
                if (self.utf8_len == self.utf8_need) {
                    const cp = std.unicode.utf8Decode(self.utf8[0..self.utf8_len]) catch 0xfffd;
                    self.utf8_need = 0;
                    self.utf8_len = 0;
                    try self.print(cp);
                }
                return;
            }
            self.utf8_need = 0;
            self.utf8_len = 0;
            try self.print(0xfffd);
        }
        if (b < 0x20 or b == 0x7f) return self.control(b);
        if (b < 0x80) return self.print(b);
        const need = std.unicode.utf8ByteSequenceLength(b) catch return self.print(0xfffd);
        self.utf8[0] = b;
        self.utf8_len = 1;
        self.utf8_need = @intCast(need);
    }

    fn control(self: *Vt, b: u8) !void {
        switch (b) {
            0x08 => {
                if (self.col > 1) self.col -= 1;
                self.pending_wrap = false;
            },
            0x09 => {
                const next = ((self.col - 1) / 8 + 1) * 8 + 1;
                self.col = @intCast(@min(next, self.cols));
                self.pending_wrap = false;
            },
            0x0a, 0x0b, 0x0c => {
                if (self.onlcr) self.col = 1;
                self.pending_wrap = false;
                try self.index();
            },
            0x0d => {
                self.col = 1;
                self.pending_wrap = false;
            },
            0x1b => {
                self.state = .esc;
            },
            else => {},
        }
    }

    fn escDispatch(self: *Vt, b: u8) !void {
        self.state = .ground;
        switch (b) {
            '[' => {
                self.state = .csi;
                self.seq_len = 0;
            },
            ']' => {
                self.state = .osc;
                self.str_esc = false;
            },
            'P', '_', '^', 'X' => {
                self.state = .string;
                self.str_esc = false;
            },
            '(', ')', '*', '+', '-', '.', '/', '#', '%' => self.state = .skip1,
            '7' => {
                self.saved_row = self.row;
                self.saved_col = self.col;
            },
            '8' => {
                self.row = @min(self.saved_row, self.rows);
                self.col = @min(self.saved_col, self.cols);
                self.pending_wrap = false;
            },
            'D' => try self.index(),
            'E' => {
                self.col = 1;
                try self.index();
            },
            'M' => self.reverseIndex(),
            'c' => {
                @memset(self.cells(), .{});
                if (!self.in_alt) @memset(self.wrapped, false);
                self.row = 1;
                self.col = 1;
                self.top = 1;
                self.bottom = self.rows;
                self.autowrap = true;
                self.pending_wrap = false;
            },
            else => {},
        }
    }

    fn params(raw: []const u8, out: *[16]u32) usize {
        var n: usize = 0;
        var it = std.mem.splitScalar(u8, raw, ';');
        while (it.next()) |part| {
            if (n == out.len) break;
            const head = if (std.mem.indexOfScalar(u8, part, ':')) |i| part[0..i] else part;
            out[n] = std.fmt.parseInt(u32, head, 10) catch 0;
            n += 1;
        }
        return n;
    }

    fn csiDispatch(self: *Vt, raw: []const u8, final: u8) !void {
        // XTVERSION (CSI > 0 q): el nombre del terminal en un DCS.
        if (raw.len > 0 and raw[0] == '>' and final == 'q') {
            if (self.xtversion) |name| try self.replies.print(self.alloc, "\x1bP>|{s}\x1b\\", .{name});
            return;
        }
        if (raw.len > 0 and (raw[0] == '>' or raw[0] == '<' or raw[0] == '=')) return;
        // DA1 (CSI c / CSI 0 c).
        if (final == 'c' and (raw.len == 0 or std.mem.eql(u8, raw, "0"))) {
            if (self.answer_da) try self.replies.appendSlice(self.alloc, "\x1b[?62;22c");
            return;
        }
        // DSR 6 (CSI 6 n): la posición del cursor, siempre.
        if (final == 'n' and std.mem.eql(u8, raw, "6")) {
            try self.replies.print(self.alloc, "\x1b[{d};{d}R", .{ self.row, self.col });
            return;
        }
        for (raw) |c| if (c >= 0x20 and c <= 0x2f) return;
        var p: [16]u32 = @splat(0);
        if (raw.len > 0 and raw[0] == '?') {
            const n = params(raw[1..], &p);
            if (final == 'h' or final == 'l') {
                for (p[0..n]) |mode| try self.setMode(mode, final == 'h');
            }
            return;
        }
        const n = params(raw, &p);
        const p0: u32 = if (n > 0) p[0] else 0;
        const p1: u32 = if (n > 1) p[1] else 0;
        const count: u16 = @intCast(@min(@max(p0, 1), 10_000));
        switch (final) {
            'H', 'f' => self.cup(@max(p0, 1), @max(p1, 1)),
            'A' => self.cup(@as(u32, self.row) -| count, self.col),
            'B', 'e' => self.cup(@as(u32, self.row) + count, self.col),
            'C', 'a' => self.cup(self.row, @as(u32, self.col) + count),
            'D' => self.cup(self.row, @as(u32, self.col) -| count),
            'E' => self.cup(@as(u32, self.row) + count, 1),
            'F' => self.cup(@as(u32, self.row) -| count, 1),
            'G', '`' => self.cup(self.row, @max(p0, 1)),
            'd' => self.cup(@max(p0, 1), self.col),
            'J' => try self.eraseDisplay(p0),
            'K' => self.eraseLine(p0),
            'X' => self.eraseChars(count),
            'M' => self.deleteLines(count),
            'L' => self.insertLines(count),
            'P' => self.deleteChars(count),
            '@' => self.insertChars(count),
            'S' => try self.scrollUp(count),
            'T' => self.scrollDown(count),
            'r' => {
                const t: u16 = @intCast(@min(@max(p0, 1), self.rows));
                const b: u16 = if (p1 == 0) self.rows else @intCast(@min(p1, self.rows));
                if (t < b) {
                    self.top = t;
                    self.bottom = b;
                }
                self.cup(1, 1);
            },
            'm' => self.sgr(p[0..@max(n, 1)]),
            's' => {
                self.saved_row = self.row;
                self.saved_col = self.col;
            },
            'u' => {
                self.row = @min(self.saved_row, self.rows);
                self.col = @min(self.saved_col, self.cols);
                self.pending_wrap = false;
            },
            else => {},
        }
    }

    fn setMode(self: *Vt, mode: u32, on: bool) !void {
        switch (mode) {
            7 => {
                self.autowrap = on;
                if (!on) self.pending_wrap = false;
            },
            25 => self.cursor_visible = on,
            // DECOM: tmux y xterm llevan el cursor a home al cambiarlo.
            6 => {
                self.row = if (on) self.top else 1;
                self.col = 1;
                self.pending_wrap = false;
            },
            1049, 1047, 47 => {
                if (on and !self.in_alt) {
                    if (mode == 1049) {
                        self.alt_saved_row = self.row;
                        self.alt_saved_col = self.col;
                    }
                    self.in_alt = true;
                    @memset(self.alt, .{});
                } else if (!on and self.in_alt) {
                    self.in_alt = false;
                    if (mode == 1049) {
                        self.row = self.alt_saved_row;
                        self.col = self.alt_saved_col;
                    }
                }
                self.pending_wrap = false;
            },
            else => {},
        }
    }

    fn sgr(self: *Vt, p: []const u32) void {
        var i: usize = 0;
        while (i < p.len) : (i += 1) {
            const v = p[i];
            switch (v) {
                0 => {
                    self.bg_active = false;
                    self.reverse = false;
                },
                7 => self.reverse = true,
                27 => self.reverse = false,
                40...47, 100...107 => self.bg_active = true,
                49 => self.bg_active = false,
                38, 48 => {
                    if (v == 48) self.bg_active = true;
                    if (i + 1 < p.len and p[i + 1] == 5) {
                        i += 2;
                    } else if (i + 1 < p.len and p[i + 1] == 2) {
                        i += 4;
                    }
                },
                else => {},
            }
        }
    }

    fn noteErase(self: *Vt) void {
        if (self.bg_active or self.reverse) self.styled_erases += 1;
    }

    fn cup(self: *Vt, row: u32, col: u32) void {
        self.row = @intCast(@min(@max(row, 1), self.rows));
        self.col = @intCast(@min(@max(col, 1), self.cols));
        self.pending_wrap = false;
    }

    fn blankRow(self: *Vt, row: u16) void {
        @memset(self.rowSlice(row), .{});
        self.setWrapped(row, false);
    }

    fn eraseDisplay(self: *Vt, mode: u32) !void {
        self.noteErase();
        self.pending_wrap = false;
        if (self.scroll_on_clear and !self.in_alt and
            (mode == 2 or (mode == 0 and self.row == 1 and self.col == 1)))
        {
            try self.clearIntoHistory();
            return;
        }
        switch (mode) {
            0 => {
                self.eraseLine(0);
                var r = self.row + 1;
                while (r <= self.rows) : (r += 1) self.blankRow(r);
            },
            1 => {
                self.eraseLine(1);
                var r: u16 = 1;
                while (r < self.row) : (r += 1) self.blankRow(r);
            },
            2 => {
                @memset(self.cells(), .{});
                if (!self.in_alt) @memset(self.wrapped, false);
            },
            3 => if (!self.in_alt) {
                for (self.scrollback.items) |line| self.alloc.free(line);
                self.scrollback.clearRetainingCapacity();
                self.history_wrapped.clearRetainingCapacity();
                self.hscrolled = 0;
            },
            else => {},
        }
    }

    /// tmux grid_view_clear_history: las filas hasta la última usada van al
    /// scrollback y la pantalla queda en blanco; nada del historial vuelve a
    /// bajar en un resize (hscrolled = 0). Sin filas usadas, solo borra.
    fn clearIntoHistory(self: *Vt) !void {
        var last: u16 = 0;
        var r: u16 = 1;
        while (r <= self.rows) : (r += 1) {
            for (self.rowSlice(r)) |cell| {
                if (cell.cp != ' ' or cell.width != 1) {
                    last = r;
                    break;
                }
            }
        }
        r = 1;
        while (r <= last) : (r += 1) try self.pushHistory(try self.rowText(self.alloc, r), self.wrapped[r - 1]);
        @memset(self.primary, .{});
        @memset(self.wrapped, false);
        // Con la pantalla vacía tmux solo borra (vuelve antes de tocar
        // hscrolled: un resize posterior sigue bajando esas filas).
        if (last > 0) {
            self.clear_pushes += 1;
            self.hscrolled = 0;
        }
    }

    /// Fila de celdas de `cols` columnas con el texto `text` (cortado al
    /// ancho; un carácter ancho que no cabe entero queda fuera).
    fn cellsFromText(out: []Cell, text: []const u8) void {
        @memset(out, .{});
        var col: usize = 0;
        var view = std.unicode.Utf8View.init(text) catch return;
        var it = view.iterator();
        while (it.nextCodepoint()) |cp| {
            const w = cpWidth(cp);
            if (w == 0) continue;
            if (col + w > out.len) break;
            out[col] = .{ .cp = cp, .width = w, .set = true };
            if (w == 2) out[col + 1] = .{ .cp = 0, .width = 0, .set = true };
            col += w;
        }
    }

    /// Cambio de tamaño según `resize_model` (ver el encabezado). Solo en la
    /// pantalla primaria.
    pub fn resize(self: *Vt, rows: u16, cols: u16) !void {
        switch (self.resize_model) {
            .tmux => try self.resizeTmux(rows, cols),
            .iterm2 => try self.resizeIterm2(rows, cols),
            .ghostty => try self.resizeGhostty(rows, cols),
        }
    }

    /// Cambio de tamaño como tmux (screen_resize_y), sin reflow: las
    /// columnas se cortan o se rellenan; al encoger se borran primero filas
    /// bajo el cursor y después las de arriba suben al scrollback; al crecer
    /// bajan del scrollback hasta `hscrolled` filas y el resto entra en
    /// blanco abajo. Solo en la pantalla primaria.
    fn resizeTmux(self: *Vt, rows: u16, cols: u16) !void {
        std.debug.assert(!self.in_alt);
        const old_cols = self.cols;
        // Las filas de la pantalla, al ancho viejo.
        var screen: std.ArrayList([]Cell) = .empty;
        defer {
            for (screen.items) |row| self.alloc.free(row);
            screen.deinit(self.alloc);
        }
        var r: u16 = 1;
        while (r <= self.rows) : (r += 1) try screen.append(self.alloc, try self.alloc.dupe(Cell, self.rowSlice(r)));
        var cursor_row: i32 = self.row;
        // 1) El alto (tmux screen_resize_y).
        if (rows < self.rows) {
            var needed: usize = self.rows - rows;
            var below: usize = self.rows - self.row;
            if (self.eat_only_blank) {
                var blank: usize = 0;
                while (blank < below and textIsBlank(screen.items[screen.items.len - 1 - blank])) blank += 1;
                below = blank;
            }
            const eat = @min(below, needed);
            var k: usize = 0;
            while (k < eat) : (k += 1) self.alloc.free(screen.pop().?);
            needed -= eat;
            k = 0;
            while (k < needed) : (k += 1) {
                const row = screen.orderedRemove(0);
                defer self.alloc.free(row);
                try self.pushHistory(try textOfCells(self.alloc, row), false);
                self.hscrolled += 1;
            }
            cursor_row -= @intCast(needed);
        } else if (rows > self.rows) {
            const needed: usize = rows - self.rows;
            const pull = @min(needed, @min(self.hscrolled, self.scrollback.items.len));
            var k: usize = 0;
            while (k < pull) : (k += 1) {
                const line = self.popHistory().?;
                defer self.alloc.free(line);
                const row = try self.alloc.alloc(Cell, old_cols);
                cellsFromText(row, line);
                try screen.insert(self.alloc, 0, row);
            }
            self.hscrolled -= pull;
            cursor_row += @intCast(pull);
            while (screen.items.len < rows) {
                const row = try self.alloc.alloc(Cell, old_cols);
                @memset(row, .{});
                try screen.append(self.alloc, row);
            }
        }
        // 2) El ancho: cada fila se corta o se rellena; con `reflow_narrow`
        // (tmux) al angostar las filas más anchas se parten en varias y la
        // pantalla queda anclada abajo: lo que sobra sube al historial.
        var fitted: std.ArrayList([]Cell) = .empty;
        defer {
            for (fitted.items) |row| self.alloc.free(row);
            fitted.deinit(self.alloc);
        }
        var cursor_index: i32 = cursor_row - 1;
        for (screen.items, 0..) |old, i| {
            const used = usedWidth(old);
            const parts: usize = if (self.reflow_narrow and cols < old_cols and used > cols) (used + cols - 1) / cols else 1;
            if (@as(i32, @intCast(i)) < cursor_row - 1) cursor_index += @intCast(parts - 1);
            var p: usize = 0;
            var from: usize = 0;
            while (p < parts) : (p += 1) {
                const row = try self.alloc.alloc(Cell, cols);
                @memset(row, .{});
                var to: usize = @min(from + cols, old.len);
                // Un carácter ancho que no entra entero pasa a la fila siguiente.
                if (to < old.len and to > from and old[to - 1].width == 2) to -= 1;
                @memcpy(row[0 .. to - from], old[from..to]);
                try fitted.append(self.alloc, row);
                from = to;
            }
        }
        while (fitted.items.len > rows) {
            const row = fitted.orderedRemove(0);
            defer self.alloc.free(row);
            try self.pushHistory(try textOfCells(self.alloc, row), false);
            self.hscrolled += 1;
            cursor_index -= 1;
        }
        while (fitted.items.len < rows) {
            const row = try self.alloc.alloc(Cell, cols);
            @memset(row, .{});
            try fitted.append(self.alloc, row);
        }
        try self.install(fitted.items, null, rows, cols);
        self.row = @intCast(std.math.clamp(cursor_index + 1, 1, @as(i32, rows)));
        self.col = @min(self.col, cols);
        self.pending_wrap = false;
    }

    /// Pantalla nueva de `rows` x `cols` con `screen` (filas de `cols`
    /// celdas, a lo sumo `rows`; las que faltan entran en blanco abajo) y sus
    /// marcas de wrap suave (null = ninguna). La alterna queda en blanco.
    fn install(self: *Vt, screen: []const []Cell, soft: ?[]const bool, rows: u16, cols: u16) !void {
        const n = @as(usize, rows) * cols;
        self.alloc.free(self.primary);
        self.alloc.free(self.alt);
        self.alloc.free(self.wrapped);
        self.primary = try self.alloc.alloc(Cell, n);
        @memset(self.primary, .{});
        self.alt = try self.alloc.alloc(Cell, n);
        @memset(self.alt, .{});
        self.wrapped = try self.alloc.alloc(bool, rows);
        @memset(self.wrapped, false);
        for (screen[0..@min(screen.len, rows)], 0..) |row, i| {
            @memcpy(self.primary[i * cols .. (i + 1) * cols], row[0..cols]);
            if (soft) |flags| self.wrapped[i] = flags[i];
        }
        self.rows = rows;
        self.cols = cols;
        self.top = 1;
        self.bottom = rows;
    }

    /// iTerm2 (095beb45) reallySetSize, VT100ScreenMutableState+Resizing.m
    /// 1380: U = usedHeight (VT100Grid.m:754, la última fila con alguna celda
    /// escrita o la del cursor); appendScreen (Resizing.m:179-204) pasa las
    /// filas 1..n al buffer de líneas con n = max(U, alto nuevo) si se encoge
    /// U o más, U si se encoge menos, y el alto viejo al crecer o al cambiar
    /// solo el ancho (las filas n+1.. son blancas y se descartan). Las filas
    /// con wrap suave (EOL_SOFT) forman una línea lógica; el largo de una
    /// línea dura es su última celda escrita (VT100Grid.m:845). Todo se
    /// re-envuelve al ancho nuevo (LineBlock.mm:1541, un carácter ancho que
    /// no cabe baja a la fila siguiente) y restoreScreenFromLineBuffer
    /// (VT100Grid.m:2388) llena la pantalla DESDE ABAJO con las últimas
    /// filas; con menos filas queda arriba y en blanco abajo. El cursor sigue
    /// a su línea (LineBuffer.m:1258-1297). El historial también queda
    /// re-envuelto.
    fn resizeIterm2(self: *Vt, rows: u16, cols: u16) !void {
        std.debug.assert(!self.in_alt);
        const a = self.alloc;
        const h0 = self.rows;
        var last_used: u16 = 0;
        var r: u16 = 1;
        while (r <= h0) : (r += 1) {
            if (rowUsed(self.rowSlice(r))) last_used = r;
        }
        const u: u16 = @max(self.row, last_used);
        const n: u16 = if (h0 >= rows and h0 - rows >= u) @max(u, rows) else if (rows < h0) u else h0;

        // Líneas lógicas: el historial y las filas 1..n.
        var lines: std.ArrayList(std.ArrayList(Cell)) = .empty;
        defer {
            for (lines.items) |*line| line.deinit(a);
            lines.deinit(a);
        }
        var open = false;
        for (self.scrollback.items, 0..) |text, i| {
            if (!open) try lines.append(a, .empty);
            const row = try a.alloc(Cell, @max(textCells(text), 1));
            defer a.free(row);
            cellsFromText(row, text);
            try lines.items[lines.items.len - 1].appendSlice(a, row[0..usedLen(row)]);
            open = self.history_wrapped.items[i];
        }
        var cursor_line: usize = 0;
        var cursor_off: usize = 0;
        r = 1;
        while (r <= n) : (r += 1) {
            if (!open) try lines.append(a, .empty);
            const line = &lines.items[lines.items.len - 1];
            const row = self.rowSlice(r);
            if (r == self.row) {
                cursor_line = lines.items.len - 1;
                cursor_off = line.items.len + (self.col - 1);
            }
            try line.appendSlice(a, row[0..usedLen(row)]);
            open = r < n and self.wrapped[r - 1];
        }

        // Re-envuelto al ancho nuevo.
        var out: std.ArrayList([]Cell) = .empty;
        var out_soft: std.ArrayList(bool) = .empty;
        defer {
            for (out.items) |row| a.free(row);
            out.deinit(a);
            out_soft.deinit(a);
        }
        var cursor_abs: usize = 0;
        var cursor_col: u16 = 1;
        for (lines.items, 0..) |line, li| {
            var row = try a.alloc(Cell, cols);
            @memset(row, .{});
            var used: usize = 0;
            var k: usize = 0;
            while (k < line.items.len) {
                const cell = line.items[k];
                if (cell.width == 0) {
                    k += 1;
                    continue;
                }
                const w: usize = cell.width;
                if (used + w > cols) {
                    try out.append(a, row);
                    try out_soft.append(a, true);
                    row = try a.alloc(Cell, cols);
                    @memset(row, .{});
                    used = 0;
                }
                if (li == cursor_line and (k == cursor_off or (w == 2 and k + 1 == cursor_off))) {
                    cursor_abs = out.items.len;
                    cursor_col = @intCast(used + 1);
                }
                row[used] = cell;
                if (w == 2) row[used + 1] = .{ .cp = 0, .width = 0, .set = true };
                used += w;
                k += 1;
            }
            if (li == cursor_line and cursor_off >= line.items.len) {
                // Más allá del texto: misma fila (recortado al ancho).
                cursor_abs = out.items.len;
                cursor_col = @intCast(@min(used + (cursor_off - line.items.len) + 1, cols));
            }
            try out.append(a, row);
            try out_soft.append(a, false);
        }

        // Historial: lo que no entra arriba; pantalla: las últimas filas.
        const total = out.items.len;
        const hist_n: usize = if (total > rows) total - rows else 0;
        for (self.scrollback.items) |line| a.free(line);
        self.scrollback.clearRetainingCapacity();
        self.history_wrapped.clearRetainingCapacity();
        for (out.items[0..hist_n], out_soft.items[0..hist_n]) |row, soft| try self.pushHistory(try textOfCells(a, row), soft);
        self.hscrolled = self.scrollback.items.len;
        try self.install(out.items[hist_n..], out_soft.items[hist_n..], rows, cols);
        self.row = if (cursor_abs >= hist_n) @intCast(@min(cursor_abs - hist_n + 1, rows)) else 1;
        self.col = cursor_col;
        self.pending_wrap = false;
    }

    /// Ghostty (e0acea27) Terminal.resize (Terminal.zig:4770) con DECAWM
    /// apagado, el estado de Thrifty en reposo: sin reflow, primero las
    /// columnas (PageList.zig:2821-2858: se cortan en TODAS las filas,
    /// historial incluido, o se rellenan) y después las filas
    /// (resizeWithoutReflow): al encoger, trimTrailingBlankRows
    /// (PageList.zig:3218-3276) quita del fondo filas sin texto (una celda
    /// borrada no es texto, un espacio escrito sí) hasta toparse con texto o
    /// con la fila del cursor, y lo que falta sube de arriba al historial (si
    /// el cursor se va con ellas queda en (1,1), Screen.zig:936-970); al
    /// crecer (PageList.zig:2909-2970) solo baja filas del historial si el
    /// cursor estaba en la última fila, si no entran filas en blanco abajo y
    /// nada se mueve.
    fn resizeGhostty(self: *Vt, rows: u16, cols: u16) !void {
        std.debug.assert(!self.in_alt);
        const a = self.alloc;
        // 1) Columnas: se cortan o rellenan, historial incluido.
        if (cols < self.cols) {
            for (self.scrollback.items) |*line| {
                const row = try a.alloc(Cell, cols);
                defer a.free(row);
                cellsFromText(row, line.*);
                const cut = try textOfCells(a, row);
                a.free(line.*);
                line.* = cut;
            }
        }
        var screen: std.ArrayList([]Cell) = .empty;
        defer {
            for (screen.items) |row| a.free(row);
            screen.deinit(a);
        }
        var r: u16 = 1;
        while (r <= self.rows) : (r += 1) {
            const old = self.rowSlice(r);
            const row = try a.alloc(Cell, cols);
            @memset(row, .{});
            var to: usize = @min(old.len, cols);
            if (to < old.len and to > 0 and old[to - 1].width == 2) to -= 1;
            @memcpy(row[0..to], old[0..to]);
            try screen.append(a, row);
        }
        var cursor_row: i32 = self.row;
        var cursor_col: u16 = @min(self.col, cols);
        // 2) Filas.
        if (rows < self.rows) {
            const k: usize = self.rows - rows;
            var trimmed: usize = 0;
            while (trimmed < k) {
                const at = screen.items.len - 1;
                if (at + 1 == @as(usize, @intCast(cursor_row)) or rowUsed(screen.items[at])) break;
                a.free(screen.pop().?);
                trimmed += 1;
            }
            const push = k - trimmed;
            var i: usize = 0;
            while (i < push) : (i += 1) {
                const row = screen.orderedRemove(0);
                defer a.free(row);
                try self.pushHistory(try textOfCells(a, row), false);
            }
            cursor_row -= @intCast(push);
            if (cursor_row < 1) {
                cursor_row = 1;
                cursor_col = 1;
            }
        } else if (rows > self.rows) {
            const k: usize = rows - self.rows;
            if (self.row == self.rows) {
                const pull = @min(k, self.scrollback.items.len);
                var i: usize = 0;
                while (i < pull) : (i += 1) {
                    const line = self.popHistory().?;
                    defer a.free(line);
                    const row = try a.alloc(Cell, cols);
                    cellsFromText(row, line);
                    try screen.insert(a, 0, row);
                }
                cursor_row += @intCast(pull);
            }
        }
        try self.install(screen.items, null, rows, cols);
        self.row = @intCast(std.math.clamp(cursor_row, 1, @as(i32, rows)));
        self.col = cursor_col;
        self.pending_wrap = false;
    }

    fn eraseLine(self: *Vt, mode: u32) void {
        self.noteErase();
        self.pending_wrap = false;
        const line = self.rowSlice(self.row);
        switch (mode) {
            0 => @memset(line[self.col - 1 ..], .{}),
            1 => @memset(line[0..self.col], .{}),
            2 => @memset(line, .{}),
            else => {},
        }
        // Un borrado hasta el borde derecho deja la línea dura (iTerm2
        // VT100Grid.m:1291-1294).
        if (mode == 0 or mode == 2) self.setWrapped(self.row, false);
    }

    fn eraseChars(self: *Vt, n: u16) void {
        self.noteErase();
        const line = self.rowSlice(self.row);
        const end = @min(@as(usize, self.col - 1) + n, self.cols);
        @memset(line[self.col - 1 .. end], .{});
    }

    fn deleteChars(self: *Vt, n: u16) void {
        const line = self.rowSlice(self.row);
        const at: usize = self.col - 1;
        const k = @min(@as(usize, n), self.cols - at);
        std.mem.copyForwards(Cell, line[at .. self.cols - k], line[at + k ..]);
        @memset(line[self.cols - k ..], .{});
    }

    fn insertChars(self: *Vt, n: u16) void {
        const line = self.rowSlice(self.row);
        const at: usize = self.col - 1;
        const k = @min(@as(usize, n), self.cols - at);
        std.mem.copyBackwards(Cell, line[at + k ..], line[at .. self.cols - k]);
        @memset(line[at .. at + k], .{});
    }

    fn deleteLines(self: *Vt, n: u16) void {
        if (self.row < self.top or self.row > self.bottom) return;
        self.noteErase();
        const k = @min(n, self.bottom - self.row + 1);
        var r = self.row;
        while (r + k <= self.bottom) : (r += 1) {
            @memcpy(self.rowSlice(r), self.rowSlice(r + k));
            self.setWrapped(r, !self.in_alt and self.wrapped[r + k - 1]);
        }
        while (r <= self.bottom) : (r += 1) self.blankRow(r);
        self.col = 1;
        self.pending_wrap = false;
    }

    fn insertLines(self: *Vt, n: u16) void {
        if (self.row < self.top or self.row > self.bottom) return;
        self.noteErase();
        const k = @min(n, self.bottom - self.row + 1);
        var r = self.bottom;
        while (r >= self.row + k) : (r -= 1) {
            @memcpy(self.rowSlice(r), self.rowSlice(r - k));
            self.setWrapped(r, !self.in_alt and self.wrapped[r - k - 1]);
        }
        r = self.row;
        while (r < self.row + k) : (r += 1) self.blankRow(r);
        self.col = 1;
        self.pending_wrap = false;
    }

    fn scrollUp(self: *Vt, n: u16) !void {
        var i: u16 = 0;
        while (i < n) : (i += 1) {
            if (self.top == 1 and !self.in_alt) {
                try self.pushHistory(try self.rowText(self.alloc, 1), self.wrapped[0]);
                self.hscrolled += 1;
            }
            var r = self.top;
            while (r < self.bottom) : (r += 1) {
                @memcpy(self.rowSlice(r), self.rowSlice(r + 1));
                self.setWrapped(r, !self.in_alt and self.wrapped[r]);
            }
            self.blankRow(self.bottom);
        }
    }

    fn scrollDown(self: *Vt, n: u16) void {
        var i: u16 = 0;
        while (i < n) : (i += 1) {
            var r = self.bottom;
            while (r > self.top) : (r -= 1) {
                @memcpy(self.rowSlice(r), self.rowSlice(r - 1));
                self.setWrapped(r, !self.in_alt and self.wrapped[r - 2]);
            }
            self.blankRow(self.top);
        }
    }

    fn index(self: *Vt) !void {
        if (self.row == self.bottom) {
            try self.scrollUp(1);
        } else if (self.row < self.rows) {
            self.row += 1;
        }
    }

    fn reverseIndex(self: *Vt) void {
        if (self.row == self.top) {
            self.scrollDown(1);
        } else if (self.row > 1) {
            self.row -= 1;
        }
    }

    fn print(self: *Vt, cp: u21) !void {
        const w = cpWidth(cp);
        if (w == 0) return;
        if (self.pending_wrap) {
            self.pending_wrap = false;
            if (self.autowrap) {
                // EOL_SOFT: el glyph se imprime en estado de wrap pendiente
                // (iTerm2 VT100Grid.m:1597-1607).
                self.setWrapped(self.row, true);
                self.col = 1;
                try self.index();
            }
        }
        if (w == 2 and self.col == self.cols) {
            if (!self.autowrap) return;
            self.cellAt(self.row, self.col).* = .{};
            self.setWrapped(self.row, true);
            self.col = 1;
            try self.index();
        }
        // Pisar media celda de un carácter ancho borra la otra mitad.
        const here = self.cellAt(self.row, self.col);
        if (here.width == 0 and self.col > 1) self.cellAt(self.row, self.col - 1).* = .{};
        if (here.width == 2 and w == 1 and self.col < self.cols) self.cellAt(self.row, self.col + 1).* = .{};
        here.* = .{ .cp = cp, .width = @intCast(w), .set = true };
        if (w == 2) self.cellAt(self.row, self.col + 1).* = .{ .cp = 0, .width = 0, .set = true };
        const last: u16 = self.col + @as(u16, @intCast(w)) - 1;
        if (last >= self.cols) {
            self.col = self.cols;
            self.pending_wrap = self.autowrap;
        } else {
            self.col = last + 1;
        }
    }

    /// Texto de la fila `row` de la pantalla visible, sin blancos al final.
    pub fn rowText(self: *Vt, alloc: std.mem.Allocator, row: u16) ![]u8 {
        return textOfCells(alloc, self.rowSlice(row));
    }

    /// Scrollback + las filas 1..`last_row` de la pantalla (texto recortado).
    pub fn history(self: *Vt, alloc: std.mem.Allocator, last_row: u16) ![][]const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        for (self.scrollback.items) |line| try out.append(alloc, try alloc.dupe(u8, line));
        var r: u16 = 1;
        while (r <= @min(last_row, self.rows)) : (r += 1) try out.append(alloc, try self.rowText(alloc, r));
        return out.toOwnedSlice(alloc);
    }

    /// Última fila visible que abre con el separador "────" del footer.
    pub fn lastSeparatorRow(self: *Vt, alloc: std.mem.Allocator) !?u16 {
        var r: u16 = self.rows;
        while (r >= 1) : (r -= 1) {
            const text = try self.rowText(alloc, r);
            defer alloc.free(text);
            if (std.mem.startsWith(u8, text, "────")) return r;
            if (r == 1) break;
        }
        return null;
    }

    /// Primera fila visible que contiene `needle`.
    pub fn findRow(self: *Vt, alloc: std.mem.Allocator, needle: []const u8) !?u16 {
        var r: u16 = 1;
        while (r <= self.rows) : (r += 1) {
            const text = try self.rowText(alloc, r);
            defer alloc.free(text);
            if (std.mem.indexOf(u8, text, needle) != null) return r;
        }
        return null;
    }
};

/// Columnas hasta la última celda escrita de la fila.
fn usedWidth(row: []const Cell) usize {
    var n = row.len;
    while (n > 0 and row[n - 1].cp == ' ' and row[n - 1].width == 1) n -= 1;
    return n;
}

/// Celdas hasta la última escrita (la segunda mitad de un ancho incluida):
/// el largo de una línea dura para iTerm2 (VT100Grid.m:845-861).
fn usedLen(row: []const Cell) usize {
    var n = row.len;
    while (n > 0 and !row[n - 1].set) n -= 1;
    return n;
}

/// Alguna celda escrita (iTerm2 usedHeight, Ghostty Cell.hasTextAny).
fn rowUsed(row: []const Cell) bool {
    for (row) |cell| {
        if (cell.set) return true;
    }
    return false;
}

/// Columnas que ocupa `text` (para dimensionar una fila del historial).
fn textCells(text: []const u8) usize {
    var n: usize = 0;
    var view = std.unicode.Utf8View.init(text) catch return text.len;
    var it = view.iterator();
    while (it.nextCodepoint()) |cp| n += cpWidth(cp);
    return n;
}

fn textIsBlank(row: []const Cell) bool {
    for (row) |cell| {
        if (cell.cp != ' ' or cell.width != 1) return false;
    }
    return true;
}

/// Texto de una fila de celdas, sin blancos al final.
fn textOfCells(alloc: std.mem.Allocator, row: []const Cell) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    for (row) |cell| {
        if (cell.width == 0) continue;
        var buf: [4]u8 = undefined;
        const len = std.unicode.utf8Encode(cell.cp, &buf) catch 1;
        try out.appendSlice(alloc, buf[0..len]);
    }
    const trimmed = std.mem.trimEnd(u8, out.items, " ");
    out.shrinkRetainingCapacity(trimmed.len);
    return out.toOwnedSlice(alloc);
}

/// Columnas de un code point (subconjunto de wcwidth suficiente para la TUI).
pub fn cpWidth(cp: u21) u2 {
    if (cp < 0x20 or (cp >= 0x7f and cp < 0xa0)) return 0;
    if ((cp >= 0x0300 and cp <= 0x036f) or (cp >= 0x1ab0 and cp <= 0x1aff) or
        (cp >= 0x1dc0 and cp <= 0x1dff) or (cp >= 0x20d0 and cp <= 0x20ff) or
        (cp >= 0xfe20 and cp <= 0xfe2f) or (cp >= 0x200b and cp <= 0x200f) or
        (cp >= 0x2028 and cp <= 0x202e) or (cp >= 0x2060 and cp <= 0x2064) or
        (cp >= 0xfe00 and cp <= 0xfe0f) or (cp >= 0xe0100 and cp <= 0xe01ef)) return 0;
    if ((cp >= 0x1100 and cp <= 0x115f) or cp == 0x231a or cp == 0x231b or
        cp == 0x2329 or cp == 0x232a or (cp >= 0x23e9 and cp <= 0x23ec) or
        cp == 0x23f0 or cp == 0x23f3 or cp == 0x25fd or cp == 0x25fe or
        cp == 0x2614 or cp == 0x2615 or (cp >= 0x2648 and cp <= 0x2653) or
        cp == 0x267f or cp == 0x2693 or cp == 0x26a1 or cp == 0x26aa or cp == 0x26ab or
        cp == 0x26bd or cp == 0x26be or cp == 0x26c4 or cp == 0x26c5 or cp == 0x26ce or
        cp == 0x26d4 or cp == 0x26ea or cp == 0x26f2 or cp == 0x26f3 or cp == 0x26f5 or
        cp == 0x26fa or cp == 0x26fd or cp == 0x2705 or cp == 0x270a or cp == 0x270b or
        cp == 0x2728 or cp == 0x274c or cp == 0x274e or (cp >= 0x2753 and cp <= 0x2755) or
        cp == 0x2757 or (cp >= 0x2795 and cp <= 0x2797) or cp == 0x27b0 or cp == 0x27bf or
        cp == 0x2b1b or cp == 0x2b1c or cp == 0x2b50 or cp == 0x2b55 or
        (cp >= 0x2e80 and cp <= 0x303e) or (cp >= 0x3041 and cp <= 0x33ff) or
        (cp >= 0x3400 and cp <= 0x4dbf) or (cp >= 0x4e00 and cp <= 0x9fff) or
        (cp >= 0xa000 and cp <= 0xa4cf) or (cp >= 0xac00 and cp <= 0xd7a3) or
        (cp >= 0xf900 and cp <= 0xfaff) or (cp >= 0xfe30 and cp <= 0xfe4f) or
        (cp >= 0xff00 and cp <= 0xff60) or (cp >= 0xffe0 and cp <= 0xffe6) or
        (cp >= 0x1f300 and cp <= 0x1f64f) or (cp >= 0x1f680 and cp <= 0x1f6ff) or
        (cp >= 0x1f900 and cp <= 0x1f9ff) or (cp >= 0x20000 and cp <= 0x3fffd)) return 2;
    return 1;
}

/// Texto sin escapes: CSI (ESC [ … final), OSC (ESC ] … BEL|ST) y los
/// escapes de dos bytes. Lo que queda son los caracteres que el terminal
/// pinta y los '\n'.
pub fn stripAnsi(alloc: std.mem.Allocator, text: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < text.len) {
        const b = text[i];
        if (b == 0x1b and i + 1 < text.len) {
            const kind = text[i + 1];
            i += 2;
            if (kind == '[') {
                while (i < text.len and !(text[i] >= 0x40 and text[i] <= 0x7e)) : (i += 1) {}
                i += 1;
            } else if (kind == ']' or kind == 'P' or kind == '_') {
                while (i < text.len) : (i += 1) {
                    if (text[i] == 0x07) {
                        i += 1;
                        break;
                    }
                    if (text[i] == 0x1b and i + 1 < text.len and text[i + 1] == '\\') {
                        i += 2;
                        break;
                    }
                }
            }
            continue;
        }
        if (b == '\r') {
            i += 1;
            continue;
        }
        try out.append(alloc, b);
        i += 1;
    }
    return out.toOwnedSlice(alloc);
}

/// Filas que el documento ocupa en un terminal de `cols` columnas con
/// autowrap: cada línea (sin escapes) se corta en filas de `cols` celdas,
/// sin blancos al final. Una cola sin '\n' final no es una línea liberada.
pub fn documentRows(alloc: std.mem.Allocator, doc: []const u8, cols: u16) ![][]const u8 {
    const plain = try stripAnsi(alloc, doc);
    const end = if (std.mem.lastIndexOfScalar(u8, plain, '\n')) |i| i + 1 else 0;
    var out: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, plain[0..end], '\n');
    while (it.next()) |line| {
        if (it.index == null) break;
        var row: std.ArrayList(u8) = .empty;
        var used: u16 = 0;
        var view = std.unicode.Utf8View.init(line) catch {
            try out.append(alloc, std.mem.trimEnd(u8, line, " "));
            continue;
        };
        var cps = view.iterator();
        while (cps.nextCodepointSlice()) |slice| {
            const cp = std.unicode.utf8Decode(slice) catch 0xfffd;
            const w = cpWidth(cp);
            if (w == 0) continue;
            if (used + w > cols) {
                try out.append(alloc, std.mem.trimEnd(u8, row.items, " "));
                row = .empty;
                used = 0;
            }
            try row.appendSlice(alloc, slice);
            used += w;
        }
        try out.append(alloc, std.mem.trimEnd(u8, row.items, " "));
    }
    return out.toOwnedSlice(alloc);
}

/// Primera corrida de `min_len` o más filas en blanco seguidas (índice de su
/// primera fila), o null.
pub fn blankRun(lines: []const []const u8, min_len: usize) ?usize {
    var run: usize = 0;
    for (lines, 0..) |line, i| {
        if (line.len == 0) {
            run += 1;
            if (run >= min_len) return i + 1 - run;
        } else run = 0;
    }
    return null;
}

/// Volcado legible de un tramo de filas (para el diagnóstico de un fallo).
pub fn dump(lines: []const []const u8, from: usize, to: usize) void {
    var i = from;
    while (i < @min(to, lines.len)) : (i += 1) std.debug.print("{d:>4}|{s}\n", .{ i, lines[i] });
}
