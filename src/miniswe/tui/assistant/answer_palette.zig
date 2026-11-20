//! Colores de la respuesta del asistente que no viven en el tema de fx:
//! encabezados por nivel, marcadores de lista por profundidad, barra de
//! cita, reglas, marco de los bloques de código y la caja de las tablas.
//!
//! Hay una variante para fondo oscuro y otra para fondo claro; la respuesta
//! toma la del tema activo (`shared_theme.current().light`) al renderizarse,
//! así `/theme` la cambia para las respuestas siguientes. Solo color de
//! texto (256 colores, un escape por atributo): el envoltorio de la
//! respuesta reabre negrita y UN color de texto en cada renglón, pero no
//! fondos.
const table_layout = @import("table_layout.zig");

pub const Palette = struct {
    /// Apertura de H1..H6 (negrita + color). H1 además va subrayado.
    heading: [6][]const u8,
    /// Viñeta y número de lista según la profundidad (0, 1, 2+).
    marker: [3][]const u8,
    /// Barra `│` de las citas.
    quote_bar: []const u8,
    /// Regla horizontal (`---`).
    rule: []const u8,
    /// Marco de los bloques de código y su etiqueta de lenguaje.
    code_frame: []const u8,
    code_label: []const u8,
    /// Caja y encabezado de las tablas.
    table: table_layout.Style,
};

pub const dark: Palette = .{
    .heading = .{
        "\x1b[1m\x1b[38;5;81m",
        "\x1b[1m\x1b[38;5;141m",
        "\x1b[1m\x1b[38;5;179m",
        "\x1b[1m\x1b[38;5;114m",
        "\x1b[1m\x1b[38;5;252m",
        "\x1b[38;5;245m",
    },
    .marker = .{ "\x1b[38;5;81m", "\x1b[38;5;141m", "\x1b[38;5;179m" },
    .quote_bar = "\x1b[38;5;141m",
    .rule = "\x1b[38;5;240m",
    .code_frame = "\x1b[38;5;240m",
    .code_label = "\x1b[38;5;179m",
    .table = .{ .border = "\x1b[38;5;240m", .header = "\x1b[1;38;5;81m" },
};

pub const light: Palette = .{
    .heading = .{
        "\x1b[1m\x1b[38;5;31m",
        "\x1b[1m\x1b[38;5;97m",
        "\x1b[1m\x1b[38;5;136m",
        "\x1b[1m\x1b[38;5;28m",
        "\x1b[1m\x1b[38;5;238m",
        "\x1b[38;5;243m",
    },
    .marker = .{ "\x1b[38;5;31m", "\x1b[38;5;97m", "\x1b[38;5;136m" },
    .quote_bar = "\x1b[38;5;97m",
    .rule = "\x1b[38;5;250m",
    .code_frame = "\x1b[38;5;250m",
    .code_label = "\x1b[38;5;136m",
    .table = .{ .border = "\x1b[38;5;250m", .header = "\x1b[1;38;5;31m" },
};

pub const plain: Palette = .{
    .heading = .{ "", "", "", "", "", "" },
    .marker = .{ "", "", "" },
    .quote_bar = "",
    .rule = "",
    .code_frame = "",
    .code_label = "",
    .table = .{},
};

pub fn forTheme(is_light: bool) *const Palette {
    return if (is_light) &light else &dark;
}
