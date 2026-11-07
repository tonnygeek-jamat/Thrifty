//! CONTRATO unit:grepy-query — forma, idioma e higiene del query de Grepy
//! (PLAN_CONCEPT_SEMBLE 0.2, 1.3 y 2.2).
//!
//! Con los queries REALES de las 64 sesiones locales (2026-11-06): 600
//! exact, de los que 166 eran alternancias de identificadores
//! (`payTotalDebt|payDebtTotal|debtPayment`), 193 regex, 120 identificadores,
//! 27 definiciones y 10 adivinanzas de palabras en minúscula.
//! - `shapeOf` clasifica cada forma (el registro de uso guarda la forma, no
//!   el texto); `langOf` ve el español (semble colapsa con él).
//! - `conceptQueryText` deja a semble palabras, no `|` ni `\(`, y repite los
//!   identificadores compuestos partidos; una frase limpia no cambia.
//! - `guessingIdentifiers` ve la forma dominante que `guessingWords` no veía
//!   y `suggestConceptQuery` propone el query de concept con sus palabras.
const std = @import("std");
const miniswe = @import("miniswe");
const gq = miniswe.grepy_query;
const testing = std.testing;

test "shapeOf: las seis formas del exact real y la frase" {
    try testing.expectEqual(gq.Shape.identifier, gq.shapeOf("linkPagoId"));
    try testing.expectEqual(gq.Shape.identifier, gq.shapeOf("Type::method"));
    try testing.expectEqual(gq.Shape.identifier, gq.shapeOf("this.cart.items"));
    try testing.expectEqual(gq.Shape.ident_alternation, gq.shapeOf("payTotalDebt|payDebtTotal|debtPayment"));
    try testing.expectEqual(gq.Shape.ident_alternation, gq.shapeOf("portalContext|createOrder|payDebt"));
    // Con adornos de regex alrededor de cada nombre sigue siendo una alternancia de nombres.
    try testing.expectEqual(gq.Shape.ident_alternation, gq.shapeOf("chargeDebt\\(|chargeConsolidated|payTotalDebt|singleCharge"));
    try testing.expectEqual(gq.Shape.ident_alternation, gq.shapeOf("(useCart|useCartStore)"));
    try testing.expectEqual(gq.Shape.regex, gq.shapeOf("foo\\(\\s*[^,()]+,\\s*\""));
    try testing.expectEqual(gq.Shape.regex, gq.shapeOf("export (async )?function"));
    try testing.expectEqual(gq.Shape.regex, gq.shapeOf("status.*=.*pending|paid"));
    try testing.expectEqual(gq.Shape.literal, gq.shapeOf("manual-debt-charge"));
    try testing.expectEqual(gq.Shape.literal, gq.shapeOf("sticky bottom-0"));
    try testing.expectEqual(gq.Shape.literal, gq.shapeOf("Payment failed"));
    try testing.expectEqual(gq.Shape.definition, gq.shapeOf("export function isOffline"));
    try testing.expectEqual(gq.Shape.definition, gq.shapeOf("fn load_config"));
    try testing.expectEqual(gq.Shape.word_guess, gq.shapeOf("dirty|hasChanges|unsaved"));
    try testing.expectEqual(gq.Shape.word_guess, gq.shapeOf("secret|gitleaks|detect"));
    try testing.expectEqual(gq.Shape.phrase, gq.shapeOf("retry with exponential backoff"));
    try testing.expectEqual(gq.Shape.phrase, gq.shapeOf("las notificaciones actualmente como se pintan"));
    try testing.expectEqualStrings("ident_alternation", gq.shapeName(.ident_alternation));
}

test "langOf: español por acentos o palabras funcionales; inglés; '?' para nombres y regex" {
    try testing.expectEqual(gq.Lang.es, gq.langOf("donde se muestra reference o metadata de pago"));
    try testing.expectEqual(gq.Lang.es, gq.langOf("pendientes productos stock inventario"));
    try testing.expectEqual(gq.Lang.es, gq.langOf("cómo se pinta el aviso"));
    try testing.expectEqual(gq.Lang.en, gq.langOf("retry with exponential backoff"));
    try testing.expectEqual(gq.Lang.en, gq.langOf("where does the client retry requests"));
    try testing.expectEqual(gq.Lang.en, gq.langOf("debt charge order creation journey"));
    try testing.expectEqual(gq.Lang.unknown, gq.langOf("payTotalDebt|payDebtTotal"));
    try testing.expectEqual(gq.Lang.unknown, gq.langOf("linkPagoId"));
    try testing.expectEqual(gq.Lang.unknown, gq.langOf("foo\\(\\s*bar"));
    try testing.expectEqualStrings("?", gq.langName(.unknown));
    try testing.expectEqualStrings("es", gq.langName(.es));
}

test "identWords: camelCase, snake_case, siglas y dígitos" {
    var buf: [32][]const u8 = undefined;
    const w1 = gq.identWords("payDebtTotal", &buf);
    try testing.expectEqual(@as(usize, 3), w1.len);
    try testing.expectEqualStrings("pay", w1[0]);
    try testing.expectEqualStrings("Debt", w1[1]);
    try testing.expectEqualStrings("Total", w1[2]);
    const w2 = gq.identWords("build_manual_debt_order_body", &buf);
    try testing.expectEqual(@as(usize, 5), w2.len);
    try testing.expectEqualStrings("manual", w2[1]);
    const w3 = gq.identWords("HTTPServer2", &buf);
    try testing.expectEqual(@as(usize, 3), w3.len);
    try testing.expectEqualStrings("HTTP", w3[0]);
    try testing.expectEqualStrings("Server", w3[1]);
    try testing.expectEqualStrings("2", w3[2]);
    const w4 = gq.identWords("Cart::addItem", &buf);
    try testing.expectEqual(@as(usize, 3), w4.len);
    try testing.expectEqualStrings("Item", w4[2]);
}

test "conceptQueryText: regex y alternancias → palabras; identificadores compuestos repetidos partidos; una frase no cambia" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("retry with exponential backoff", try gq.conceptQueryText(a, "retry with exponential backoff"));
    try testing.expectEqualStrings("payDebtTotal payTotalDebt pay debt total", try gq.conceptQueryText(a, "payDebtTotal|payTotalDebt"));
    try testing.expectEqualStrings("chargeDebt chargeConsolidated charge debt consolidated", try gq.conceptQueryText(a, "chargeDebt\\(|chargeConsolidated"));
    // Los metacaracteres se van; las palabras sueltas del query no se repiten.
    try testing.expectEqualStrings("payDebtTotal debt charge order creation pay total", try gq.conceptQueryText(a, "payDebtTotal\\|debt charge order creation"));
    try testing.expectEqualStrings("foo bar", try gq.conceptQueryText(a, "foo\\(\\s*bar"));
    // Un identificador de una palabra no se repite en minúscula.
    try testing.expectEqualStrings("load", try gq.conceptQueryText(a, "load"));
    // Solo metacaracteres: se devuelve el original (semble decide).
    try testing.expectEqualStrings("\\s*", try gq.conceptQueryText(a, "\\s*"));
    // Comillas del modelo fuera; `Type::method` también partido.
    try testing.expectEqualStrings("Cart::addItem cart add item", try gq.conceptQueryText(a, "'Cart::addItem'"));
}

test "guessingIdentifiers: la forma dominante del exact real; no una frase ni un solo nombre" {
    try testing.expect(gq.guessingIdentifiers("payTotalDebt|payDebtTotal|debtPayment"));
    try testing.expect(gq.guessingIdentifiers("payTotalDebt|payDebtTotal"));
    try testing.expect(gq.guessingIdentifiers("chargeDebt\\(|chargeConsolidated|payTotalDebt|singleCharge"));
    try testing.expect(gq.guessingIdentifiers("(buildManualDebtOrderBody|build_manual_debt_order_body)"));
    try testing.expect(gq.guessingIdentifiers("portalContext|createOrder|payDebt"));
    // Dos nombres sin palabra en común: puede ser una búsqueda de dos cosas conocidas.
    try testing.expect(!gq.guessingIdentifiers("useCart|loadConfig"));
    // Palabras en minúscula (eso lo ve guessingWords), una frase, un nombre, un regex.
    try testing.expect(!gq.guessingIdentifiers("dirty|unsaved|changed"));
    try testing.expect(!gq.guessingIdentifiers("retry with backoff"));
    try testing.expect(!gq.guessingIdentifiers("linkPagoId"));
    try testing.expect(!gq.guessingIdentifiers("status.*=.*(pending|paid)"));
    try testing.expect(!gq.guessingIdentifiers("fn (load|save)"));
}

test "suggestConceptQuery: las palabras de las grafías, en minúscula, sin repetir, hasta 8" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("pay total debt payment", try gq.suggestConceptQuery(a, "payTotalDebt|payDebtTotal|debtPayment"));
    try testing.expectEqualStrings("charge debt consolidated pay total single", try gq.suggestConceptQuery(a, "chargeDebt\\(|chargeConsolidated|payTotalDebt|singleCharge"));
    try testing.expectEqualStrings("build manual debt order body", try gq.suggestConceptQuery(a, "buildManualDebtOrderBody|build_manual_debt_order_body"));
    const long = try gq.suggestConceptQuery(a, "aaaOne|bbbTwo|cccThree|dddFour|eeeFive|fffSix|gggSeven|hhhEight|iiiNine");
    var n: usize = 1;
    for (long) |c| if (c == ' ') {
        n += 1;
    };
    try testing.expectEqual(@as(usize, 8), n);
    const hint = try gq.hintNames(a, "pay total debt");
    try testing.expectEqualStrings("[Grepy: guessing names? concept 'pay total debt' finds it by meaning in one call; then graph node on what it returns.]", hint);
}

test "sharesTokens: la cadena de re-adivinanzas comparte palabras de ≥4 letras" {
    try testing.expect(gq.sharesTokens("buildManualDebtOrderBody|debtOrderBody", "ManualDebtChargeInput|chargeDebt\\("));
    try testing.expect(gq.sharesTokens("payTotalDebt", "debt_payment_total"));
    try testing.expect(!gq.sharesTokens("useCart", "loadConfig"));
    // `pay` (3 letras) no basta.
    try testing.expect(!gq.sharesTokens("payNow", "payLater"));
}

test "orientationWorth (2.4): una descripción de comportamiento sí; seguimientos cortos, comandos y logs pegados no" {
    try testing.expect(gq.orientationWorth("Fix the bug where the footer clock stops updating while a command runs"));
    try testing.expect(gq.orientationWorth("¿Dónde se decide cuántos archivos muestra la búsqueda por significado?"));
    try testing.expect(!gq.orientationWorth("ok, do it"));
    try testing.expect(!gq.orientationWorth("now the tests too please"));
    try testing.expect(!gq.orientationWorth("/grepy status"));
    try testing.expect(!gq.orientationWorth("Why does this fail?\n```\nerror: expected type 'u32'\n```"));
    // Seis palabras de relleno sin contenido no califican.
    try testing.expect(!gq.orientationWorth("do it and do it now ok"));
}

test "orientationQuery (2.4): las primeras 40 palabras, sin rutas ni menciones" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const out = try gq.orientationQuery(a, "In @src/tui/app.zig the `footer` clock stops (see docs/x.md), fix it");
    try testing.expectEqualStrings("In the footer clock stops see fix it", out);
    // Las frases que hablan con el modelo y las palabras de encargo no van a semble.
    const clean = try gq.orientationQuery(a, "Please explain where the retry delay is computed. Walk me through the flow with file and line references. Analysis only, do not edit anything.");
    try testing.expectEqualStrings("where the retry delay is computed the flow", clean);
    const es = try gq.orientationQuery(a, "¿Dónde se decide el presupuesto de los mapas? Solo análisis, no edites nada.");
    try testing.expectEqualStrings("¿Dónde se decide el presupuesto de los mapas", es);
    // Auditoría H4: el giro se quita, la frase se queda; "edit", "point",
    // "trace", "help", "look" son vocabulario de código y no se tocan.
    const point = try gq.orientationQuery(a, "Point me to where the footer clock is painted. Do not edit anything.");
    try testing.expectEqualStrings("where the footer clock is painted", point);
    const edit = try gq.orientationQuery(a, "Where is the edit radius computed after a signature change, and how does it trace the callers?");
    try testing.expectEqualStrings("Where is the edit radius computed after a signature change and how does it trace the callers", edit);
    const help = try gq.orientationQuery(a, "Show me the code that prints the --help text and looks up the ThriftyApp options");
    try testing.expectEqualStrings("the code that prints the --help text and looks up the ThriftyApp options", help);
    var long: std.ArrayList(u8) = .empty;
    for (0..60) |_| try long.appendSlice(a, "word ");
    const cut = try gq.orientationQuery(a, long.items);
    var n: usize = 0;
    var it = std.mem.tokenizeScalar(u8, cut, ' ');
    while (it.next()) |_| n += 1;
    try testing.expectEqual(@as(usize, 40), n);
}
