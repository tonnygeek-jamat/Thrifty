//! CONTRATO unit:grepy-radius — el radio post-edición ve las firmas que se
//! perdía (PLAN_GREPY_INDEXACION fase 7, R1–R2).
//!
//! En las sesiones reales `<edit_radius>` saltó en 5 de 16 cambios de firma:
//! - 6 eran métodos de clase TS o arrows (`async chargeLot(…)`,
//!   `const getFrozenTick = () =>`), que `definitionName` no reconocía;
//! - 4 eran ediciones tras `cd src-tauri`, que edit_watch resolvía contra
//!   el `src/` del frontend y daba por archivo nuevo.
const std = @import("std");
const miniswe = @import("miniswe");
const helpers = @import("test_helpers");
const er = miniswe.tui.edit_radius;
const edit_watch = miniswe.tui.edit_watch;
const testing = std.testing;

fn expectName(expected: []const u8, line: []const u8) !void {
    const got = er.definitionName(line) orelse {
        std.debug.print("\n--- sin nombre para: «{s}»\n", .{line});
        return error.TestExpectedName;
    };
    try testing.expectEqualStrings(expected, got);
}

test "R1: métodos de clase TS/JS (formas reales de las sesiones)" {
    try expectName("collectWithNativeExecutor", "  async collectWithNativeExecutor(customerKey: string, subscriptionId: number): Promise<void> {");
    try expectName("chargeLot", "  async chargeLot(");
    try expectName("chargeAttributed", "  public async chargeAttributed(customerKey: string,");
    try expectName("from", "  static from<T>(x: T): Box<T> {");
    try expectName("total", "  get total(): number {");
    try expectName("render", "  render() {");
    try expectName("save", "  private save(cart: Cart, opts?: { force: boolean }): void {");
}

test "R1: arrows ligadas a un nombre" {
    try expectName("getFrozenTick", "const getFrozenTick = () => tickNow;");
    try expectName("add", "export const add = (a, b) => a + b;");
    try expectName("handle", "  private handle = async (e: Event) => {");
    try expectName("tick", "const tick = x => x + 1;");
    try expectName("useCart", "export const useCart: CartHook = (id) => {");
    try expectName("parse", "let parse = <T,>(raw: string): T => JSON.parse(raw);");
}

test "R1: llamadas, control de flujo y expresiones no son definiciones" {
    for ([_][]const u8{
        "describe('cart', () => {",
        "  it('works', async () => {",
        "  useEffect(() => {",
        "  if (ready) {",
        "  } else if (x) {",
        "const cb = useCallback(() => {",
        "const total = (a + b) * 2;",
        "  doSomething(",
        "  constructor(private svc: Svc) {",
        "  foo(bar);",
        "  return run(a);",
        "for (const x of xs) {",
        "  switch (kind) {",
        "  catch (e) {",
        "<Button onClick={() => go()} />",
        // Los negativos que ya fijaba unit:edit-radius.
        "const f = function () {",
        "let f = fn(x) { x };",
    }) |line| {
        if (er.definitionName(line)) |name| {
            std.debug.print("\n--- «{s}» dio «{s}»\n", .{ line, name });
            return error.TestUnexpectedName;
        }
    }
}

fn change(path: []const u8, before: ?[]const u8, after: ?[]const u8) edit_watch.Change {
    return .{ .path = @constCast(path), .before = if (before) |b| @constCast(b) else null, .after = if (after) |a| @constCast(a) else null };
}

test "R1: borrar una arrow o cambiar la firma de un método dispara el radio" {
    const before =
        \\import { useEffect } from 'react';
        \\const getTick = () => tickNow;
        \\const getFrozenTick = () => frozen;
        \\export class Payments {
        \\  async chargeLot(customerKey: string, groups: Group[]): Promise<void> {
        \\    await this.run(groups);
        \\  }
        \\}
        \\
    ;
    const after =
        \\import { useEffect } from 'react';
        \\const getTick = () => tickNow;
        \\export class Payments {
        \\  async chargeLot(customerKey: string, groups: Group[], dryRun: boolean): Promise<void> {
        \\    await this.run(groups);
        \\  }
        \\}
        \\
    ;
    const defs = try er.changedDefinitions(testing.allocator, &.{change("src/lib/pay.ts", before, after)});
    defer testing.allocator.free(defs);
    try testing.expectEqual(@as(usize, 2), defs.len);
    try testing.expectEqualStrings("getFrozenTick", defs[0].name);
    try testing.expectEqualStrings("chargeLot", defs[1].name);
}

test "R2: tras `cd src-tauri` se vigila el archivo real, no uno 'nuevo' del frontend" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    // App Tauri: `src/` del frontend y `src-tauri/src/` de Rust.
    try helpers.makeDir(a, try std.fmt.allocPrint(a, "{s}/src", .{root}));
    try helpers.makeDir(a, try std.fmt.allocPrint(a, "{s}/src-tauri/src", .{root}));
    try helpers.writeFile(a, try std.fmt.allocPrint(a, "{s}/src/main.ts", .{root}), "console.log(1)\n");
    try helpers.writeFile(a, try std.fmt.allocPrint(a, "{s}/src-tauri/src/tunnel.rs", .{root}), "pub fn resolve_reauth(self: &Arc<Self>) {}\n");
    var snap = try edit_watch.capture(a, root, "cd src-tauri && python3 - <<'PY'\np='src/tunnel.rs'\ns=open(p).read()\nPY");
    defer snap.deinit(a);
    var found = false;
    for (snap.entries.items) |e| {
        if (std.mem.endsWith(u8, e.abs, "src-tauri/src/tunnel.rs")) {
            found = true;
            try testing.expect(e.before != null);
        }
        // Nunca un fantasma "nuevo" en el src/ del frontend.
        try testing.expect(!std.mem.endsWith(u8, e.abs, "/src/tunnel.rs") or std.mem.endsWith(u8, e.abs, "src-tauri/src/tunnel.rs"));
    }
    try testing.expect(found);
}

test "R2: un archivo nuevo tras un `cd` se vigila en la carpeta del `cd`" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    try helpers.makeDir(a, try std.fmt.allocPrint(a, "{s}/app/src", .{root}));
    var snap = try edit_watch.capture(a, root, "cd app && cat > src/nuevo.ts <<'EOF'\nexport const x = 1;\nEOF");
    defer snap.deinit(a);
    try testing.expectEqual(@as(usize, 1), snap.entries.items.len);
    try testing.expect(std.mem.endsWith(u8, snap.entries.items[0].abs, "app/src/nuevo.ts"));
    try testing.expect(snap.entries.items[0].before == null);
}

test "auditoría D: editar el cuerpo de una arrow no dispara el radio" {
    const before = "export const price = (amount: number) =>\n  amount * 1.16;\nconst getTick = () => tickNow;\n";
    const after = "export const price = (amount: number) =>\n  amount * 1.17;\nconst getTick = () => tickNow + 1;\n";
    const defs = try er.changedDefinitions(testing.allocator, &.{change("src/pay.ts", before, after)});
    defer testing.allocator.free(defs);
    try testing.expectEqual(@as(usize, 0), defs.len);
    // La firma sí: un parámetro nuevo.
    const sig = "export const price = (amount: number, vat: number) =>\n  amount * 1.16;\nconst getTick = () => tickNow;\n";
    const defs2 = try er.changedDefinitions(testing.allocator, &.{change("src/pay.ts", before, sig)});
    defer testing.allocator.free(defs2);
    try testing.expectEqual(@as(usize, 1), defs2.len);
    try testing.expectEqualStrings("price", defs2[0].name);
    try testing.expectEqual(@as(u32, 1), defs2[0].line);
}

test "auditoría D: expresiones con paréntesis, JSX, JSDoc y llamadas no son definiciones" {
    for ([_][]const u8{
        "const active = (await this.lockedMethods(m, k)).filter((method) => method.Activo);",
        "const icon = <Icon onClick={() => open()} />;",
        " * render() {",
        "export default defineConfig(",
    }) |line| {
        if (er.definitionName(line)) |name| {
            std.debug.print("\n--- «{s}» dio «{s}»\n", .{ line, name });
            return error.TestUnexpectedName;
        }
    }
}

test "auditoría D: cada ruta se resuelve con la carpeta vigente en su punto del comando" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    try helpers.makeDir(a, try std.fmt.allocPrint(a, "{s}/build", .{root}));
    try helpers.makeDir(a, try std.fmt.allocPrint(a, "{s}/a/b", .{root}));
    try helpers.makeDir(a, try std.fmt.allocPrint(a, "{s}/src", .{root}));
    try helpers.makeDir(a, try std.fmt.allocPrint(a, "{s}/crates/core/src", .{root}));
    try helpers.writeFile(a, try std.fmt.allocPrint(a, "{s}/src/lib.rs", .{root}), "pub fn top() {}\n");
    try helpers.writeFile(a, try std.fmt.allocPrint(a, "{s}/crates/core/src/lib.rs", .{root}), "pub fn f() {}\n");
    const Case = struct { cmd: []const u8, suffix: []const u8 };
    const cases = [_]Case{
        // Un archivo nuevo ANTES del cd queda en el cwd.
        .{ .cmd = "cat > notes.md <<'EOF'\nhola\nEOF\ncd build && make", .suffix = "/notes.md" },
        // cd - vuelve a la carpeta previa.
        .{ .cmd = "cd build && ls && cd - && cat > nuevo.ts <<'EOF'\nx\nEOF", .suffix = "/nuevo.ts" },
        // cd encadenados relativos.
        .{ .cmd = "cd a && cd b && cat > c.ts <<'EOF'\nx\nEOF", .suffix = "/a/b/c.ts" },
        // Un `cd` dentro de un heredoc es texto.
        .{ .cmd = "cat > INSTALL.md <<'EOF'\nRun: cd build && make\nEOF", .suffix = "/INSTALL.md" },
        // El mismo archivo en las dos bases: gana el de la carpeta del cd.
        .{ .cmd = "cd crates/core && sed -i '' 's/fn f()/fn f(x: u8)/' src/lib.rs", .suffix = "/crates/core/src/lib.rs" },
    };
    for (cases) |c| {
        var snap = try edit_watch.capture(a, root, c.cmd);
        defer snap.deinit(a);
        var ok = false;
        for (snap.entries.items) |e| {
            if (std.mem.endsWith(u8, e.abs, c.suffix) and (std.mem.endsWith(u8, c.suffix, "/build/notes.md") or !std.mem.endsWith(u8, e.abs, "/build" ++ "/notes.md"))) ok = true;
        }
        if (!ok) {
            std.debug.print("\n--- {s}\n", .{c.cmd});
            for (snap.entries.items) |e| std.debug.print("    vigilado: {s}\n", .{e.abs});
            return error.TestUnexpectedResult;
        }
    }
}

test "pendientes 2026-11-01: interfaces, abstractos y sobrecargas (firmas con `;`)" {
    try expectName("charge", "  charge(amount: number): Promise<void>;");
    try expectName("refund", "  refund?(id: string): void;");
    try expectName("settle", "  abstract settle(id: string): void;");
    try expectName("total", "  get total(): number;");
    try expectName("from", "  static from(x: string);");
    // Una llamada suelta sigue sin ser definición.
    for ([_][]const u8{ "  foo(bar);", "  emit(x): void = 1;", "  await save(cart);", "  try run(alloc);" }) |line| {
        if (er.definitionName(line)) |name| {
            std.debug.print("\n--- «{s}» dio «{s}»\n", .{ line, name });
            return error.TestUnexpectedName;
        }
    }
}

test "pendientes 2026-11-01: arrows de clase sin modificador y #privados" {
    try expectName("handle", "  handle = (e: Event) => {");
    try expectName("onSave", "  onSave = async (cart: Cart) => {");
    try expectName("handler", "  handler: Handler = (e) => this.go(e);");
    try expectName("#fee", "  #fee(amount: number): number {");
    try expectName("#fee", "  async #fee(amount: number) {");
    try expectName("#log", "  #log = (msg: string) => {");
    try expectName("#log", "  private #log = (msg: string) => {");
    for ([_][]const u8{
        // Parámetro con default en una lista multilínea.
        "  onDone = () => {},",
        // Reasignación con una llamada, no una arrow.
        "  promise = new Promise((resolve) => {",
        "  cb = useCallback(() => {",
        // Sin paréntesis ni `const`: demasiado parecido a una reasignación.
        "  next = x => x + 1;",
        "  if (a) x = (b) => c;",
        "  return (x) => x;",
        "  describe('cart', () => {",
    }) |line| {
        if (er.definitionName(line)) |name| {
            std.debug.print("\n--- «{s}» dio «{s}»\n", .{ line, name });
            return error.TestUnexpectedName;
        }
    }
}

test "pendientes 2026-11-01: arrow con parámetros en varias líneas" {
    const before =
        \\export const price = (
        \\  amount: number,
        \\) => amount * 1.16;
        \\const view = (
        \\  <div onClick={() => go()} />
        \\);
        \\const sorted = (
        \\  items
        \\).map((x) => x);
        \\
    ;
    const after =
        \\export const price = (
        \\  amount: number,
        \\  vat: number,
        \\) => amount * 1.16;
        \\const view = (
        \\  <div onClick={() => stop()} />
        \\);
        \\const sorted = (
        \\  items2
        \\).map((x) => x);
        \\
    ;
    const defs = try er.changedDefinitions(testing.allocator, &.{change("src/pay.ts", before, after)});
    defer testing.allocator.free(defs);
    try testing.expectEqual(@as(usize, 1), defs.len);
    try testing.expectEqualStrings("price", defs[0].name);
    try testing.expectEqual(@as(u32, 1), defs[0].line);
    // Editar solo el cuerpo (tras `=>`) no dispara.
    const body = "export const price = (\n  amount: number,\n) => amount * 1.17;\n";
    const defs2 = try er.changedDefinitions(testing.allocator, &.{change("src/pay.ts", "export const price = (\n  amount: number,\n) => amount * 1.16;\n", body)});
    defer testing.allocator.free(defs2);
    try testing.expectEqual(@as(usize, 0), defs2.len);
}

test "pendientes 2026-11-01: cambiar un miembro de interface o un #privado dispara el radio" {
    const before =
        \\export interface Gateway {
        \\  charge(amount: number): Promise<void>;
        \\}
        \\export class Payments {
        \\  #fee(amount: number): number {
        \\    return amount * 0.03;
        \\  }
        \\}
        \\
    ;
    const after =
        \\export interface Gateway {
        \\  charge(amount: number, currency: string): Promise<void>;
        \\}
        \\export class Payments {
        \\  #fee(amount: number, rate: number): number {
        \\    return amount * rate;
        \\  }
        \\}
        \\
    ;
    const defs = try er.changedDefinitions(testing.allocator, &.{change("src/pay.ts", before, after)});
    defer testing.allocator.free(defs);
    try testing.expectEqual(@as(usize, 2), defs.len);
    try testing.expectEqualStrings("charge", defs[0].name);
    try testing.expectEqualStrings("#fee", defs[1].name);
    try testing.expectEqual(@as(u32, 5), defs[1].line);
}

fn expectNameFor(expected: []const u8, line: []const u8, lang: er.Lang) !void {
    const got = er.definitionNameFor(line, lang) orelse {
        std.debug.print("\n--- sin nombre ({s}) para: «{s}»\n", .{ @tagName(lang), line });
        return error.TestExpectedName;
    };
    try testing.expectEqualStrings(expected, got);
}

fn expectNoneFor(lines: []const []const u8, lang: er.Lang) !void {
    for (lines) |line| {
        if (er.definitionNameFor(line, lang)) |name| {
            std.debug.print("\n--- ({s}) «{s}» dio «{s}»\n", .{ @tagName(lang), line, name });
            return error.TestUnexpectedName;
        }
    }
}

test "pendiente #5: el lenguaje sale de la extensión" {
    try testing.expectEqual(er.Lang.kotlin, er.langOf("app/src/Pay.kt"));
    try testing.expectEqual(er.Lang.ruby, er.langOf("lib/pay.rb"));
    for ([_][]const u8{ "Pay.java", "Pay.cs", "pay.cpp", "pay.h", "pay.hpp", "pay.c" }) |p| try testing.expectEqual(er.Lang.cfamily, er.langOf(p));
    for ([_][]const u8{ "a.ts", "a.rs", "a.zig", "a.py", "a.go" }) |p| try testing.expectEqual(er.Lang.generic, er.langOf(p));
}

test "pendiente #5: Kotlin `fun` con modificadores, genéricos y receptor" {
    try expectNameFor("charge", "    fun charge(amount: Int): Int {", .kotlin);
    try expectNameFor("fee", "    private fun fee(x: Int): Int = x * 2", .kotlin);
    try expectNameFor("settle", "    override suspend fun settle(id: String) {", .kotlin);
    try expectNameFor("toSlug", "fun String.toSlug(): String {", .kotlin);
    try expectNameFor("second", "fun <T> List<T>.second(): T = this[1]", .kotlin);
    try expectNameFor("create", "    @JvmStatic fun create(): Pay {", .kotlin);
    try expectNoneFor(&.{ "val f = fun(x: Int) = x", "fun interface Handler {", "    charge(1)", "    return fee(x)" }, .kotlin);
}

test "pendiente #5: Ruby `def` con y sin paréntesis, self. y sufijos" {
    try expectNameFor("charge", "  def charge amount", .ruby);
    try expectNameFor("fee", "  def fee(x)", .ruby);
    try expectNameFor("build", "  def self.build", .ruby);
    try expectNameFor("valid?", "  def valid?", .ruby);
    try expectNameFor("name=", "  def name=(value)", .ruby);
    try expectNoneFor(&.{ "  charge 1", "  # def old_name", "  defined?(x)", "  def ==(other)" }, .ruby);
}

test "pendiente #5: Java, C# y C++ con tipo de retorno" {
    try expectNameFor("charge", "    public int charge(int amount) {", .cfamily);
    try expectNameFor("fee", "    private static int fee(int x) { return x * 2; }", .cfamily);
    try expectNameFor("wrap", "    public <T> List<T> wrap(T x) throws IOException {", .cfamily);
    try expectNameFor("run", "    @Override public void run() {", .cfamily);
    try expectNameFor("Charge", "    public async Task<int> Charge(int amount) {", .cfamily);
    try expectNameFor("Fee", "    private static int Fee(int x) => x * 2;", .cfamily);
    try expectNameFor("Get", "    [HttpGet] public IActionResult Get(int id) {", .cfamily);
    try expectNameFor("charge", "int Pay::charge(int amount) {", .cfamily);
    try expectNameFor("name_of", "static inline const std::string& name_of(const Pay* p) {", .cfamily);
    try expectNameFor("area", "    virtual double area() const = 0;", .cfamily);
    try expectNameFor("parse", "Map<String, List<Integer>> parse(String raw) {", .cfamily);
    try expectNameFor("handler", "static void handler(int sig);", .cfamily);
    try expectNameFor("main", "auto main() -> int {", .cfamily);
    try expectNameFor("settle", "    public abstract void settle(String id);", .cfamily);
    try expectNameFor("transfer", "    public void transfer(", .cfamily);
    try expectNoneFor(&.{
        "    return fee(amount);",
        "    int x = compute(y);",
        "    foo(x);",
        "    obj.charge(1);",
        "    p->charge(1);",
        "    std::sort(v.begin(), v.end());",
        "    Foo v(10);",
        "    std::vector<int> v(n);",
        "    if (x) {",
        "    } else if (y) {",
        "    for (int i = 0; i < n; i++) {",
        "    catch (Exception e) {",
        "    synchronized (lock) {",
        "    new Thread(() -> run()).start();",
        "    throw new IllegalStateException(\"x\");",
        "    public Pay(int amount) {",
        "Pay::Pay(int x) : a(x) {",
        "    System.out.println(x);",
        "TEST_F(PaySuite, Charges) {",
        "    Runnable r = () -> {",
        "    await Charge(1);",
        "    // public int old(int x) {",
        "#define MAX(a, b) ((a) > (b) ? (a) : (b))",
    }, .cfamily);
}

test "pendiente #5: editar el cuerpo no dispara; cambiar la firma sí (Kotlin, Ruby, Java)" {
    // Kotlin con cuerpo de expresión: la ventana se corta en `=`.
    const kt_before = "class Pay {\n    private fun fee(x: Int): Int = x * 2\n    fun total(x: Int): Int = fee(x)\n}\n";
    const kt_body = "class Pay {\n    private fun fee(x: Int): Int = x * 3\n    fun total(x: Int): Int = fee(x)\n}\n";
    const kt_sig = "class Pay {\n    private fun fee(x: Int, rate: Int): Int = x * rate\n    fun total(x: Int): Int = fee(x, 2)\n}\n";
    const k0 = try er.changedDefinitions(testing.allocator, &.{change("src/Pay.kt", kt_before, kt_body)});
    defer testing.allocator.free(k0);
    try testing.expectEqual(@as(usize, 0), k0.len);
    const k1 = try er.changedDefinitions(testing.allocator, &.{change("src/Pay.kt", kt_before, kt_sig)});
    defer testing.allocator.free(k1);
    try testing.expectEqual(@as(usize, 1), k1.len);
    try testing.expectEqualStrings("fee", k1[0].name);
    try testing.expectEqual(@as(u32, 2), k1[0].line);
    // Ruby sin paréntesis: la firma es la línea del def.
    const rb_before = "class Pay\n  def charge amount\n    fee(amount)\n  end\nend\n";
    const rb_body = "class Pay\n  def charge amount\n    fee(amount) + 1\n  end\nend\n";
    const rb_sig = "class Pay\n  def charge amount, currency\n    fee(amount)\n  end\nend\n";
    const r0 = try er.changedDefinitions(testing.allocator, &.{change("lib/pay.rb", rb_before, rb_body)});
    defer testing.allocator.free(r0);
    try testing.expectEqual(@as(usize, 0), r0.len);
    const r1 = try er.changedDefinitions(testing.allocator, &.{change("lib/pay.rb", rb_before, rb_sig)});
    defer testing.allocator.free(r1);
    try testing.expectEqual(@as(usize, 1), r1.len);
    try testing.expectEqualStrings("charge", r1[0].name);
    // Java con parámetros en varias líneas.
    const j_before = "class Pay {\n    public void transfer(\n        int amount,\n        String to) {\n        log(amount);\n    }\n}\n";
    const j_body = "class Pay {\n    public void transfer(\n        int amount,\n        String to) {\n        log(amount + 1);\n    }\n}\n";
    const j_sig = "class Pay {\n    public void transfer(\n        int amount,\n        String to,\n        boolean dry) {\n        log(amount);\n    }\n}\n";
    const j0 = try er.changedDefinitions(testing.allocator, &.{change("src/Pay.java", j_before, j_body)});
    defer testing.allocator.free(j0);
    try testing.expectEqual(@as(usize, 0), j0.len);
    const j1 = try er.changedDefinitions(testing.allocator, &.{change("src/Pay.java", j_before, j_sig)});
    defer testing.allocator.free(j1);
    try testing.expectEqual(@as(usize, 1), j1.len);
    try testing.expectEqualStrings("transfer", j1[0].name);
}

test "pendiente #7: un nivel más arriba, en una línea, solo si hay dependientes directos" {
    const def: er.Definition = .{ .name = "price", .path = "src/pay.ts", .line = 23 };
    // JSON real de codegraph 1.6.2 (impact --json) a profundidad 1 y 2.
    const d1 =
        \\{"symbol":"price","depth":1,"definitions":[{"definition":{"name":"price","filePath":"src/pay.ts","startLine":23,"id":"a"},"affected":[{"id":"a","name":"price","kind":"function","filePath":"src/pay.ts","startLine":23},{"id":"b","name":"useAll","kind":"function","filePath":"src/pay.ts","startLine":27}]}]}
    ;
    const d2 =
        \\{"symbol":"price","depth":2,"definitions":[{"definition":{"name":"price","filePath":"src/pay.ts","startLine":23,"id":"a"},"affected":[{"id":"a","name":"price","kind":"function","filePath":"src/pay.ts","startLine":23},{"id":"b","name":"useAll","kind":"function","filePath":"src/pay.ts","startLine":27},{"id":"c","name":"checkout","kind":"function","filePath":"src/checkout.ts","startLine":2},{"id":"d","name":"checkout.ts","kind":"file","filePath":"src/checkout.ts","startLine":1}]}]}
    ;
    const note = (try er.indirectNote(testing.allocator, def, d1, d2)).?;
    defer testing.allocator.free(note);
    try testing.expectEqualStrings("One level further, 1 more symbol in 1 file call those dependents: checkout (src/checkout.ts). They break too only if the change leaks through the dependents' own signatures.", note);
    // Sin indirectos, o sin directos: nada.
    try testing.expect((try er.indirectNote(testing.allocator, def, d1, d1)) == null);
    const none = "{\"definitions\":[{\"definition\":{\"name\":\"price\",\"filePath\":\"src/pay.ts\"},\"affected\":[{\"name\":\"price\",\"kind\":\"function\",\"filePath\":\"src/pay.ts\"}]}]}";
    try testing.expect((try er.indirectNote(testing.allocator, def, none, d2)) == null);
    try testing.expect((try er.indirectNote(testing.allocator, def, "Symbol not found", d2)) == null);
    // El comando.
    const cmd = try er.impactCommandDepth(testing.allocator, def, 2);
    defer testing.allocator.free(cmd);
    try testing.expectEqualStrings("codegraph impact 'price' --file 'src/pay.ts' --depth 2 --json", cmd);
}

test "pendiente #6: cambiar lo que devuelve o lanza (misma firma) se detecta; el resto del cuerpo no" {
    // TS: el return cambia de valor.
    const ts0 = "export function price(a: number): number {\n  const x = a * 2;\n  return x;\n}\nexport function other() {\n  return 1;\n}\n";
    const ts_ret = "export function price(a: number): number {\n  const x = a * 2;\n  return x ?? null;\n}\nexport function other() {\n  return 1;\n}\n";
    const ts_body = "export function price(a: number): number {\n  const x = a * 3;\n  return x;\n}\nexport function other() {\n  return 1;\n}\n";
    const d1 = try er.changedExits(testing.allocator, &.{change("src/pay.ts", ts0, ts_ret)});
    defer testing.allocator.free(d1);
    try testing.expectEqual(@as(usize, 1), d1.len);
    try testing.expectEqualStrings("price", d1[0].name);
    try testing.expectEqual(@as(u32, 1), d1[0].line);
    const d2 = try er.changedExits(testing.allocator, &.{change("src/pay.ts", ts0, ts_body)});
    defer testing.allocator.free(d2);
    try testing.expectEqual(@as(usize, 0), d2.len);
    // Un throw nuevo.
    const ts_throw = "export function price(a: number): number {\n  const x = a * 2;\n  if (x < 0) throw new Error('neg');\n  return x;\n}\nexport function other() {\n  return 1;\n}\n";
    const d3 = try er.changedExits(testing.allocator, &.{change("src/pay.ts", ts0, ts_throw)});
    defer testing.allocator.free(d3);
    try testing.expectEqual(@as(usize, 1), d3.len);
    // Python por sangría: un raise nuevo.
    const py0 = "def load(path):\n    data = read(path)\n    return data\n\ndef other():\n    return 1\n";
    const py1 = "def load(path):\n    data = read(path)\n    if not data:\n        raise ValueError('empty')\n    return data\n\ndef other():\n    return 1\n";
    const d4 = try er.changedExits(testing.allocator, &.{change("app/io.py", py0, py1)});
    defer testing.allocator.free(d4);
    try testing.expectEqual(@as(usize, 1), d4.len);
    try testing.expectEqualStrings("load", d4[0].name);
    // Rust: un Err nuevo.
    const rs0 = "pub fn parse(s: &str) -> Result<u8, String> {\n    let n = s.len();\n    Ok(n as u8)\n}\n";
    const rs1 = "pub fn parse(s: &str) -> Result<u8, String> {\n    let n = s.len();\n    if n > 255 { return Err(\"long\".into()); }\n    Ok(n as u8)\n}\n";
    const d5 = try er.changedExits(testing.allocator, &.{change("src/p.rs", rs0, rs1)});
    defer testing.allocator.free(d5);
    try testing.expectEqual(@as(usize, 1), d5.len);
    // Si la firma cambió, eso es del radio de firma, no de esta línea.
    const sig = "export function price(a: number, b: number): number {\n  const x = a * 2;\n  return x ?? null;\n}\nexport function other() {\n  return 1;\n}\n";
    const d6 = try er.changedExits(testing.allocator, &.{change("src/pay.ts", ts0, sig)});
    defer testing.allocator.free(d6);
    try testing.expectEqual(@as(usize, 0), d6.len);
}

test "pendiente #6: la línea nombra a los callers directos; sin callers, nada" {
    const def: er.Definition = .{ .name = "price", .path = "src/pay.ts", .line = 1 };
    const json =
        \\{"definitions":[{"definition":{"name":"price","filePath":"src/pay.ts","startLine":1},"affected":[{"name":"price","kind":"function","filePath":"src/pay.ts","startLine":1},{"name":"useAll","kind":"function","filePath":"src/pay.ts","startLine":27},{"name":"checkout","kind":"function","filePath":"src/checkout.ts","startLine":2}]}]}
    ;
    const text = (try er.summarizeExitChange(testing.allocator, def, json)).?;
    defer testing.allocator.free(text);
    try testing.expectEqualStrings("This edit changed what price returns or throws (src/pay.ts:1) without changing its signature. 2 direct callers handle its result: useAll (src/pay.ts), checkout (src/checkout.ts); check that they still handle the new result.", text);
    const none = "{\"definitions\":[{\"definition\":{\"name\":\"price\",\"filePath\":\"src/pay.ts\"},\"affected\":[{\"name\":\"price\",\"kind\":\"function\",\"filePath\":\"src/pay.ts\"}]}]}";
    try testing.expect((try er.summarizeExitChange(testing.allocator, def, none)) == null);
}

test "pendiente #6: la última expresión de Rust no cuenta como salida (sería ruido en cada edición)" {
    const rs0 = "pub fn label(n: u8) -> String {\n    let s = n.to_string();\n    s\n}\n";
    const rs1 = "pub fn label(n: u8) -> String {\n    let s = n.to_string();\n    format!(\"#{}\", s)\n}\n";
    const d1 = try er.changedExits(testing.allocator, &.{change("src/l.rs", rs0, rs1)});
    defer testing.allocator.free(d1);
    try testing.expectEqual(@as(usize, 0), d1.len);
    // Un `return` explícito sí.
    const rs2 = "pub fn label(n: u8) -> String {\n    if n == 0 { return String::new(); }\n    let s = n.to_string();\n    s\n}\n";
    const d2 = try er.changedExits(testing.allocator, &.{change("src/l.rs", rs0, rs2)});
    defer testing.allocator.free(d2);
    try testing.expectEqual(@as(usize, 1), d2.len);
}

test "sesión real: cambio de firma con los callers corregidos en el mismo comando no dice que siguen rotos" {
    const def: er.Definition = .{ .name = "summarize", .path = "src/radius.zig", .line = 1 };
    const json =
        \\{"definitions":[{"definition":{"name":"summarize","filePath":"src/radius.zig","startLine":1,"id":"d"},"affected":[{"id":"d","name":"summarize","kind":"function","filePath":"src/radius.zig","startLine":1},{"id":"a","name":"runRadius","kind":"function","filePath":"src/app.zig","startLine":2},{"id":"b","name":"other","kind":"function","filePath":"src/other.zig","startLine":1}]}]}
    ;
    const app_before = "const r = @import(\"radius.zig\");\nfn runRadius(x: u8) void {\n    _ = r.summarize(x, changes);\n}\n";
    const app_after = "const r = @import(\"radius.zig\");\nfn runRadius(x: u8) void {\n    _ = r.summarize(x, changes, r.default_max);\n}\n";
    const changes = [_]edit_watch.Change{ change("src/app.zig", app_before, app_after) };
    const text = (try er.summarizeWithChanges(testing.allocator, def, json, &changes)).?;
    defer testing.allocator.free(text);
    // runRadius se corrigió en el mismo comando; `other` (otro archivo) sigue pendiente.
    try testing.expectEqualStrings(
        "This edit changed the definition of summarize (src/radius.zig:1). 1 direct dependent in 1 file still uses the old definition; update the ones the change breaks:\nsrc/other.zig: other:1\nUpdated in the same command: 1 dependent:\nsrc/app.zig: runRadius:2",
        text,
    );
    // Si la línea de la llamada quedó igual (no se corrigió), sigue rota.
    const same_after = "const r = @import(\"radius.zig\");\nfn runRadius(x: u8) void {\n    // tocado\n    _ = r.summarize(x, changes);\n}\n";
    const changes2 = [_]edit_watch.Change{ change("src/app.zig", app_before, same_after) };
    const text2 = (try er.summarizeWithChanges(testing.allocator, def, json, &changes2)).?;
    defer testing.allocator.free(text2);
    try testing.expect(std.mem.indexOf(u8, text2, "Updated in the same command") == null);
    try testing.expect(std.mem.indexOf(u8, text2, "src/app.zig: runRadius:2") != null);
}
