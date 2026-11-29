//! Textos de interfaz de la TUI sensibles al locale de la sesión (`es` vs `en`).
//! Cuando `ui_locale` está vacío (contratos unitarios/integración sin entorno
//! de usuario), preserva los literales históricos exactos.
const std = @import("std");

pub const UiLang = enum { default, es, en };

pub fn classifyLocale(locale: []const u8) UiLang {
    if (locale.len < 2) return .default;
    if (std.ascii.startsWithIgnoreCase(locale, "es")) return .es;
    if (std.ascii.startsWithIgnoreCase(locale, "en")) return .en;
    return .default;
}

pub fn jobsNone(lang: UiLang) []const u8 {
    return switch (lang) {
        .es => "jobs: no hay procesos en segundo plano activos",
        .default, .en => "jobs: no active background processes",
    };
}

pub fn jobsUsage(lang: UiLang) []const u8 {
    return switch (lang) {
        .en => "usage: /jobs [kill | <pgid>]",
        .default, .es => "usa /jobs [kill | <pgid>]",
    };
}

pub fn verboseUsage(lang: UiLang) []const u8 {
    return switch (lang) {
        .en => "usage: /verbose [on|off]",
        .default, .es => "usa /verbose [on|off]",
    };
}

pub fn pasteInvalidUtf8(lang: UiLang) []const u8 {
    return switch (lang) {
        .es => "pegado descartado: UTF-8 inválido",
        .default, .en => "paste dropped: invalid UTF-8",
    };
}

test "ui_messages: clasifica es_MX, en_US y preserva default vacío" {
    try std.testing.expectEqual(UiLang.default, classifyLocale(""));
    try std.testing.expectEqual(UiLang.es, classifyLocale("es_MX"));
    try std.testing.expectEqual(UiLang.en, classifyLocale("en_US"));
    try std.testing.expectEqualStrings("jobs: no hay procesos en segundo plano activos", jobsNone(.es));
    try std.testing.expectEqualStrings("usage: /verbose [on|off]", verboseUsage(.en));
    try std.testing.expectEqualStrings("usa /verbose [on|off]", verboseUsage(.default));
}
