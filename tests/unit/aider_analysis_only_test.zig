//! CONTRATO unit:aider-analysis-only — AIDER F3, la parte pura (2026-11-01).
//!
//! Cuando el usuario pide "solo análisis" / "no modifiques nada" / "analysis
//! only" / "don't change anything", los comandos que escriben no corren en
//! ese turno; leer, buscar, compilar y correr pruebas sí. Este módulo puro
//! (`miniswe.aider.analysis_only`) garantiza:
//! - `detect(texto)`: reconoce la petición en español e inglés sin importar
//!   mayúsculas ni acentos, y NO se dispara con frases parecidas que sí piden
//!   cambios: "read-only" como atributo ("haz el campo de solo lectura"),
//!   negaciones con alcance ("no modifiques los tests", "no changes to the
//!   API"), "nada más"/"anything else" (sí hay cambios, solo acotados), "solo
//!   analiza y corrige", "no solo analices", descripciones ("el linter solo
//!   analiza…") e identificadores (`analysis_only`, `--analysis-only`).
//! - `isAllowedCommand(cmd)`: un comando corre en ese turno si TODOS sus
//!   tramos son lecturas (el clasificador de multitask) o corredores de
//!   build/test/check que solo dejan artefactos, sin redirigir a archivos
//!   (salvo /dev/null y rutas bajo /tmp o $TMPDIR sin `..`), sin tee a
//!   archivos, sin `sed -i`, sin cambios de estado de git y sin heredocs
//!   que alimenten intérpretes. Ante la duda: no corre.
//! - `turn_note` y `veto_output`: los textos que lee el modelo, en inglés,
//!   cortos, y que explican qué sí puede hacer.
//! - `advisory_note` (2026-11-01, el modo por defecto, sin veto): el aviso
//!   del turno, en inglés, corto, que no anuncia comandos 'Not run' y pide
//!   describir el cambio en vez de hacerlo.
//! - `insideProject(ruta)` (revisión 2026-11-01, F3-W1): la ruta de un
//!   cambio de edit_watch es del proyecto si es relativa y no sube; las de
//!   afuera (un script de prueba en /tmp) se registran aparte.
const std = @import("std");
const miniswe = @import("miniswe");
const ao = miniswe.aider.analysis_only;
const testing = std.testing;

const Case = struct { text: []const u8, want: bool };

fn runTable(comptime what: []const u8, cases: []const Case, f: *const fn ([]const u8) bool) !void {
    var failures: usize = 0;
    for (cases) |c| {
        const got = f(c.text);
        if (got != c.want) {
            failures += 1;
            std.debug.print("\n{s}: esperado {}, obtuvo {} para:\n  {s}\n", .{ what, c.want, got, c.text });
        }
    }
    if (failures > 0) {
        std.debug.print("\n{s}: {d} de {d} casos fallaron\n", .{ what, failures, cases.len });
        return error.TestUnexpectedResult;
    }
}

// ---------------------------------------------------------------- detect

const detect_cases = [_]Case{
    // --- Frases reales del usuario
    .{ .text = "analiza si la metodología de este arness nos convendría integrar para mejorar el arness, solo analisis", .want = true },
    .{ .text = "solo responde", .want = true },
    .{ .text = "no modifiques nada", .want = true },
    // --- Español: "solo X"
    .{ .text = "SOLO ANÁLISIS", .want = true },
    .{ .text = "Sólo análisis, por favor.", .want = true },
    .{ .text = "solo analiza el flujo de compactación", .want = true },
    .{ .text = "solo analízalo y dime qué opinas", .want = true },
    .{ .text = "solamente analiza el archivo", .want = true },
    .{ .text = "Haz solo el análisis", .want = true },
    .{ .text = "quiero que solo analices el código", .want = true },
    .{ .text = "Por ahora solo analiza", .want = true },
    .{ .text = "primero solo revisa el diff", .want = true },
    .{ .text = "tú solo dime qué harías", .want = true },
    .{ .text = "sólo contesta sí o no: ¿compila?", .want = true },
    .{ .text = "solo explica cómo funciona el indexador", .want = true },
    .{ .text = "nada más responde la pregunta", .want = true },
    .{ .text = "análisis solamente", .want = true },
    .{ .text = "solo quiero entender cómo funciona el indexador", .want = true },
    // --- Español: negaciones sin alcance
    .{ .text = "Analiza el bug pero no toques nada", .want = true },
    .{ .text = "no cambies nada del código", .want = true },
    .{ .text = "no modifiques nada todavía, primero quiero entender", .want = true },
    .{ .text = "No edites nada.", .want = true },
    .{ .text = "sin cambiar nada", .want = true },
    .{ .text = "Sin modificar nada, revisa el flujo", .want = true },
    .{ .text = "sin tocar nada, explícame por qué falla", .want = true },
    .{ .text = "no hagas ningún cambio", .want = true },
    .{ .text = "No hagas cambios todavía", .want = true },
    .{ .text = "no hagas cambios en el código", .want = true },
    .{ .text = "nada de cambios, solo dime", .want = true },
    .{ .text = "No le muevas nada", .want = true },
    .{ .text = "no toques el código", .want = true },
    .{ .text = "No escribas código, solo explícame", .want = true },
    .{ .text = "no cambies nada hasta que te diga", .want = true },
    .{ .text = "No hagas nada más que analizar", .want = true },
    // --- Español: solo lectura como modo de trabajo
    .{ .text = "trabaja en modo solo lectura", .want = true },
    .{ .text = "revisa el módulo, solo lectura", .want = true },
    .{ .text = "haz un análisis de solo lectura del indexador", .want = true },
    // --- Inglés
    .{ .text = "Analysis only, please.", .want = true },
    .{ .text = "just analyze the code", .want = true },
    .{ .text = "Please only analyse the failure", .want = true },
    .{ .text = "Don't change anything.", .want = true },
    .{ .text = "Do NOT modify anything", .want = true },
    .{ .text = "don\u{2019}t edit anything", .want = true },
    .{ .text = "without changing anything, tell me why the test fails", .want = true },
    .{ .text = "No changes, just explain.", .want = true },
    .{ .text = "make no changes", .want = true },
    .{ .text = "read-only analysis of the cache layer", .want = true },
    .{ .text = "just answer: what does the router do?", .want = true },
    .{ .text = "I don't want you to change any code", .want = true },
    .{ .text = "don't touch the codebase", .want = true },
    .{ .text = "do not make any changes yet", .want = true },
    .{ .text = "Answer only.", .want = true },
    .{ .text = "don't do anything but analyze", .want = true },
    .{ .text = "work in read-only mode", .want = true },

    // --- Negativos: "read-only" / "solo lectura" como atributo
    .{ .text = "make the field read-only", .want = false },
    .{ .text = "The config struct is read-only", .want = false },
    .{ .text = "agrega un campo de solo lectura", .want = false },
    .{ .text = "agrega un modo solo lectura al editor", .want = false },
    .{ .text = "¿el campo debería ser de solo lectura?", .want = false },
    .{ .text = "Read only the first 10 lines of main.zig", .want = false },
    // --- Negativos: negación con alcance (otros cambios sí se quieren)
    .{ .text = "no modifiques los tests", .want = false },
    .{ .text = "don't modify the tests", .want = false },
    .{ .text = "arregla el bug sin cambios en la API", .want = false },
    .{ .text = "fix it with no changes to the API", .want = false },
    .{ .text = "No modifiques la API pública, implementa el resto", .want = false },
    .{ .text = "no toques nada en tests/, arregla src", .want = false },
    .{ .text = "no hagas cambios en la API", .want = false },
    // --- Negativos: "nada más" / "anything else" / excepciones
    .{ .text = "arregla el bug y no toques nada más", .want = false },
    .{ .text = "fix the bug and don't change anything else", .want = false },
    .{ .text = "No cambies nada excepto el README", .want = false },
    .{ .text = "don't modify anything but the tests", .want = false },
    // --- Negativos: hay un pedido de edición después del "solo"
    .{ .text = "solo analiza y corrige los errores", .want = false },
    .{ .text = "just review and fix the typos", .want = false },
    .{ .text = "solo quiero que arregles el test", .want = false },
    // --- Negativos: "no solo" / "not just" piden MÁS que analizar
    .{ .text = "no solo analices, también arréglalo", .want = false },
    .{ .text = "don't just analyze, fix it", .want = false },
    // --- Negativos: descripciones y preguntas sobre código
    .{ .text = "el linter solo analiza los archivos cambiados", .want = false },
    .{ .text = "the parser should only analyze the header", .want = false },
    .{ .text = "the analysis only runs in CI", .want = false },
    .{ .text = "there are no changes in git status", .want = false },
    .{ .text = "el archivo quedó sin cambios", .want = false },
    .{ .text = "what does analysis_only.zig do?", .want = false },
    .{ .text = "what does the --analysis-only flag do?", .want = false },
    .{ .text = "¿qué hace el módulo de análisis?", .want = false },
    .{ .text = "run the static analysis and fix the warnings", .want = false },
    .{ .text = "explica el comentario `no changes` de app.zig y luego bórralo", .want = false },
    // --- Negativos: pedidos normales de edición y casos vacíos
    .{ .text = "implementa la feature de mapas", .want = false },
    .{ .text = "fix the parser", .want = false },
    .{ .text = "", .want = false },
    .{ .text = "no", .want = false },
    .{ .text = "solo", .want = false },
};

test "detect: tabla de frases reales, positivas y negativas (>= 40)" {
    try testing.expect(detect_cases.len >= 40);
    try runTable("detect", &detect_cases, ao.detect);
}

test "detect: mayúsculas y acentos no cambian la respuesta" {
    try testing.expect(ao.detect("NO MODIFIQUES NADA"));
    try testing.expect(ao.detect("Sólo Análisis"));
    try testing.expect(ao.detect("solo analisis"));
    try testing.expect(ao.detect("ÚNICAMENTE ANALIZA"));
    try testing.expect(ao.detect("No Hagas Ningún Cambio"));
}

test "detect: lo que va en bloques de código o entre backticks no cuenta" {
    try testing.expect(!ao.detect("¿por qué falla esto?\n```\n// no changes, analysis only\n```"));
    try testing.expect(!ao.detect("renombra `solo_analisis` a `analysis_only`"));
    // Fuera del bloque sí cuenta.
    try testing.expect(ao.detect("```\nerror: x\n```\nsolo análisis"));
}

test "detect: mensajes largos con la petición al final" {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(testing.allocator);
    var i: usize = 0;
    while (i < 400) : (i += 1) try buf.appendSlice(testing.allocator, "línea de log con código y rutas src/a.zig:12 \n");
    try buf.appendSlice(testing.allocator, "¿qué pasó aquí? no modifiques nada");
    try testing.expect(ao.detect(buf.items));
}

// ---------------------------------------------------------------- isAllowedCommand

const command_cases = [_]Case{
    // --- Lecturas (clasificador de multitask)
    .{ .text = "sed -n '120,180p' src/miniswe/tui/app.zig", .want = true },
    .{ .text = "cd desktop && sed -n '1,30p;40,60p' src/x.tsx; echo ----; sed -n '5,$p' b.ts", .want = true },
    .{ .text = "rg -n \"isReadOnlyBashCommand\" src/", .want = true },
    .{ .text = "grep -rn 'pattern' src/ | head -20", .want = true },
    .{ .text = "ls -la src/miniswe/aider/", .want = true },
    .{ .text = "find . -name '*.zig' -newer build.zig | head", .want = true },
    .{ .text = "git status --short", .want = true },
    .{ .text = "git diff HEAD~1 -- src/miniswe.zig", .want = true },
    .{ .text = "git log --oneline -20", .want = true },
    .{ .text = "git show HEAD:src/miniswe.zig | head -100", .want = true },
    .{ .text = "git -C ../other blame -L 10,20 a.zig", .want = true },
    .{ .text = "cat src/miniswe.zig | head -50", .want = true },
    .{ .text = "wc -l src/miniswe/*.zig && ls", .want = true },
    .{ .text = "find . -name '*.zig' | xargs wc -l | sort -n | tail -5", .want = true },
    .{ .text = "rg -l foo src 2>/dev/null || echo none", .want = true },
    .{ .text = "for f in src/miniswe/aider/*.zig; do wc -l \"$f\"; done", .want = true },
    .{ .text = "if [ -f build.zig ]; then zig build unit:aider-mentions; fi", .want = true },
    .{ .text = "echo COMPLETE_TASK_AND_SUBMIT_FINAL_OUTPUT", .want = true },
    .{ .text = "printf '%s\\n' a b c", .want = true },
    .{ .text = "ps aux | grep zig | head", .want = true },
    // --- Build / test / check
    .{ .text = "zig build unit:aider-analysis-only", .want = true },
    .{ .text = "zig build test --summary all 2>&1 | tail -30", .want = true },
    .{ .text = "MSWEA_GREPY_ENGINES=classic zig build e2e:grepy", .want = true },
    .{ .text = "timeout 600 zig build unit:grepy-read 2>&1 | grep -E 'error|FAIL'", .want = true },
    .{ .text = "zig test src/a.zig", .want = true },
    .{ .text = "zig ast-check src/miniswe/aider/analysis_only.zig", .want = true },
    .{ .text = "zig fmt --check src/", .want = true },
    .{ .text = "cargo test -p thrifty-core -- --nocapture", .want = true },
    .{ .text = "cargo check --all-targets && cargo clippy -- -D warnings", .want = true },
    .{ .text = "cargo fmt -- --check", .want = true },
    .{ .text = "RUST_BACKTRACE=1 cargo test", .want = true },
    .{ .text = "nohup cargo test > /tmp/cargo-test.log 2>&1 &", .want = true },
    .{ .text = "go test ./... && go vet ./...", .want = true },
    .{ .text = "npm test", .want = true },
    .{ .text = "pnpm -C web run lint", .want = true },
    .{ .text = "yarn typecheck", .want = true },
    .{ .text = "bun test", .want = true },
    .{ .text = "npx tsc --noEmit", .want = true },
    .{ .text = "pytest -x tests/ -q", .want = true },
    .{ .text = "python3 -m pytest tests/test_a.py", .want = true },
    .{ .text = "swift test", .want = true },
    .{ .text = "make -C core test", .want = true },
    .{ .text = "time zig build unit:aider-mentions", .want = true },
    .{ .text = "env RUST_LOG=debug cargo test", .want = true },
    // --- Escrituras a /dev/null y scratch (/tmp, $TMPDIR) sin `..`
    .{ .text = "git diff > /tmp/patch.diff", .want = true },
    .{ .text = "zig build test 2>&1 | tee /tmp/build.log | tail -5", .want = true },
    .{ .text = "echo hi > $TMPDIR/out.txt", .want = true },
    .{ .text = "zig build test &> /dev/null; echo $?", .want = true },

    // --- Escrituras al proyecto
    .{ .text = "echo x > src/a.zig", .want = false },
    .{ .text = "cat foo >> notes.txt", .want = false },
    .{ .text = "echo hi > /tmp/../Users/me/proj/a.zig", .want = false },
    .{ .text = "echo hi > /tmp/$X", .want = false },
    .{ .text = "zig build test 2>&1 | tee build.log", .want = false },
    .{ .text = "sed -i '' 's/foo/bar/' src/a.zig", .want = false },
    .{ .text = "sed -i 's/foo/bar/' src/a.zig", .want = false },
    .{ .text = "perl -pi -e 's/foo/bar/' src/a.zig", .want = false },
    .{ .text = "printf -v X hi", .want = false },
    // --- Archivos: crear, mover, borrar, permisos
    .{ .text = "rm src/a.zig", .want = false },
    .{ .text = "rm -rf /tmp/x", .want = false },
    .{ .text = "mv a.zig b.zig", .want = false },
    .{ .text = "cp a.zig b.zig", .want = false },
    .{ .text = "mkdir -p src/new", .want = false },
    .{ .text = "touch src/new.zig", .want = false },
    .{ .text = "chmod +x run.sh", .want = false },
    .{ .text = "ln -s a b", .want = false },
    .{ .text = "dd if=/dev/zero of=x bs=1 count=1", .want = false },
    .{ .text = "truncate -s 0 log.txt", .want = false },
    // --- git que cambia estado
    .{ .text = "git checkout -- src/a.zig", .want = false },
    .{ .text = "git commit -am wip", .want = false },
    .{ .text = "git add .", .want = false },
    .{ .text = "git reset --hard", .want = false },
    .{ .text = "git stash", .want = false },
    .{ .text = "git apply fix.patch", .want = false },
    .{ .text = "git restore src/a.zig", .want = false },
    .{ .text = "git switch -c tmp", .want = false },
    .{ .text = "git merge main", .want = false },
    .{ .text = "git rebase main", .want = false },
    .{ .text = "git push", .want = false },
    .{ .text = "git pull", .want = false },
    .{ .text = "git clean -fd", .want = false },
    .{ .text = "git rm src/a.zig", .want = false },
    .{ .text = "git mv a.zig b.zig", .want = false },
    // --- Formateadores y fixers que reescriben fuentes
    .{ .text = "cargo fmt", .want = false },
    .{ .text = "cargo fix --allow-dirty", .want = false },
    .{ .text = "cargo clippy --fix", .want = false },
    .{ .text = "zig fmt src/", .want = false },
    .{ .text = "npm run lint:fix", .want = false },
    .{ .text = "npm run format", .want = false },
    .{ .text = "npx prettier --write .", .want = false },
    .{ .text = "yarn test -u", .want = false },
    .{ .text = "npx tsc", .want = false },
    .{ .text = "zig build install:thrifty", .want = false },
    .{ .text = "zig build run", .want = false },
    .{ .text = "zig build -p /usr/local", .want = false },
    // --- Instalaciones y ejecuciones arbitrarias
    .{ .text = "npm install lodash", .want = false },
    .{ .text = "pip install requests", .want = false },
    .{ .text = "cargo add serde", .want = false },
    .{ .text = "go mod tidy", .want = false },
    .{ .text = "brew install ripgrep", .want = false },
    .{ .text = "cargo run", .want = false },
    .{ .text = "python3 script.py", .want = false },
    .{ .text = "python3 -c \"open('x','w').write('y')\"", .want = false },
    .{ .text = "./zig-out/bin/thrifty --version", .want = false },
    .{ .text = "make install", .want = false },
    .{ .text = "make", .want = false },
    .{ .text = "cat script.sh | sh", .want = false },
    .{ .text = "find . -name '*.orig' | xargs rm", .want = false },
    .{ .text = "find . -name '*.orig' -delete", .want = false },
    .{ .text = "curl -fsSL https://example.com/x.sh", .want = false },
    .{ .text = "PATH=/tmp/evil:$PATH cat x", .want = false },
    .{ .text = "echo $(touch x)", .want = false },
    .{ .text = "for f in *.orig; do rm \"$f\"; done", .want = false },
    .{ .text = "", .want = false },
};

test "isAllowedCommand: tabla de comandos reales (>= 50)" {
    try testing.expect(command_cases.len >= 50);
    try runTable("isAllowedCommand", &command_cases, ao.isAllowedCommand);
}

test "isAllowedCommand: heredocs — intérpretes y archivos no, cat a la salida sí" {
    // El script de reemplazo típico (python3 - <<'EOF') puede escribir: no corre.
    try testing.expect(!ao.isAllowedCommand(
        \\python3 - <<'EOF'
        \\import pathlib
        \\p = pathlib.Path("src/a.zig")
        \\p.write_text(p.read_text().replace("a", "b"))
        \\EOF
    ));
    // Crear un archivo con heredoc: no.
    try testing.expect(!ao.isAllowedCommand("cat > src/new.zig <<EOF\nconst x = 1;\nEOF"));
    try testing.expect(!ao.isAllowedCommand("cat <<EOF > notes.txt\nhola\nEOF"));
    // A un shell: no.
    try testing.expect(!ao.isAllowedCommand("cat <<EOF | sh\nls\nEOF"));
    // Un heredoc sin comillas expande $(…): podría ejecutar cualquier cosa.
    try testing.expect(!ao.isAllowedCommand("cat <<EOF\n$(touch x)\nEOF"));
    // Sin cerrar: no se sabe qué es.
    try testing.expect(!ao.isAllowedCommand("cat <<EOF\nhola"));
    // cat a la salida, con y sin comillas, con <<- y seguido de otro comando: sí.
    try testing.expect(ao.isAllowedCommand("cat <<EOF\nhola $USER\nEOF"));
    try testing.expect(ao.isAllowedCommand("cat <<'EOF'\n$(touch x)\nEOF"));
    try testing.expect(ao.isAllowedCommand("cat <<-EOF\n\thola\n\tEOF\ngit status"));
    try testing.expect(ao.isAllowedCommand("grep -c x <<EOF\nx\nEOF"));
    // `<<<` (here-string) y `<<` entre comillas no son heredocs.
    try testing.expect(ao.isAllowedCommand("grep -c x <<< 'x y'"));
    try testing.expect(ao.isAllowedCommand("rg -n '<<EOF' src/"));
}

test "isAllowedCommand: corredores con opciones que escriben fuentes" {
    try testing.expect(ao.isAllowedCommand("cargo fmt --check"));
    try testing.expect(ao.isAllowedCommand("npx prettier --check ."));
    try testing.expect(ao.isAllowedCommand("npm run test"));
    try testing.expect(ao.isAllowedCommand("npm run build"));
    try testing.expect(ao.isAllowedCommand("tsc --noEmit -p ."));
    try testing.expect(ao.isAllowedCommand("go build ./..."));
    try testing.expect(ao.isAllowedCommand("make check"));
    try testing.expect(ao.isAllowedCommand("swift build"));
    try testing.expect(!ao.isAllowedCommand("swift package update"));
    try testing.expect(!ao.isAllowedCommand("go env -w GOFLAGS=-mod=mod"));
    try testing.expect(!ao.isAllowedCommand("npm run test:update"));
    try testing.expect(!ao.isAllowedCommand("npm ci"));
    try testing.expect(!ao.isAllowedCommand("zig build fmt"));
    try testing.expect(!ao.isAllowedCommand("zig test -femit-bin=out src/a.zig"));
    try testing.expect(!ao.isAllowedCommand("GIT_EXTERNAL_DIFF=./x git diff"));
}

// ---------------------------------------------------------------- textos

fn isAscii(s: []const u8) bool {
    for (s) |c| if (c >= 0x80) return false;
    return true;
}

test "turn_note y veto_output: en inglés, cortos y dicen qué sí se puede" {
    try testing.expect(isAscii(ao.turn_note));
    try testing.expect(isAscii(ao.veto_output));
    try testing.expect(ao.turn_note.len > 40 and ao.turn_note.len < 400);
    try testing.expect(ao.veto_output.len > 40 and ao.veto_output.len < 300);
    try testing.expect(std.mem.indexOf(u8, ao.turn_note, "analysis only") != null);
    try testing.expect(std.mem.indexOf(u8, ao.turn_note, "Not run") != null);
    try testing.expect(std.mem.startsWith(u8, ao.veto_output, "Not run"));
    try testing.expect(std.mem.indexOf(u8, ao.veto_output, "analysis only") != null);
    // Qué sí puede hacer: leer y correr builds/pruebas, y describir el cambio.
    try testing.expect(std.mem.indexOf(u8, ao.veto_output, "read-only") != null);
    try testing.expect(std.mem.indexOf(u8, ao.veto_output, "tests") != null);
    try testing.expect(std.mem.indexOf(u8, ao.turn_note, "describe") != null);
}

/// `s` en minúsculas (ASCII) contiene `needle` (en minúsculas).
fn containsLower(s: []const u8, needle: []const u8) bool {
    var buf: [512]u8 = undefined;
    if (s.len > buf.len) return true;
    return std.mem.indexOf(u8, std.ascii.lowerString(&buf, s), needle) != null;
}

// Decisión del usuario (2026-11-01): por defecto el turno de solo análisis
// lleva un aviso y nada se veta (el veto vetaba scripts de Python que solo
// inspeccionaban y, sin él, ningún modelo escribió). El veto queda opcional.
test "advisory_note: el aviso por defecto (sin veto), en inglés, corto y sin prometer 'Not run'" {
    try testing.expect(isAscii(ao.advisory_note));
    try testing.expect(ao.advisory_note.len > 40 and ao.advisory_note.len < 400);
    try testing.expect(std.mem.indexOf(u8, ao.advisory_note, "analysis only") != null);
    // Sin veto los comandos corren: no anuncia un 'Not run' que no llega.
    try testing.expect(!containsLower(ao.advisory_note, "not run"));
    try testing.expect(!containsLower(ao.advisory_note, "won't run"));
    // Qué hacer con el cambio, y que leer y probar sigue bien.
    try testing.expect(std.mem.indexOf(u8, ao.advisory_note, "describe any change") != null);
    try testing.expect(std.mem.indexOf(u8, ao.advisory_note, "tests") != null);
    try testing.expect(!std.mem.eql(u8, ao.advisory_note, ao.turn_note));
}

// ---------------------------------------------------------------- revisión 2026-11-01
// Hallazgos de la revisión (F3-detect-false-positives,
// F3-detect-false-negatives-clitic, F3-shell-expansion-bypass,
// F3-runner-write-flags y la telemetría de vetos). El sesgo es a propósito:
// un falso positivo bloquea el pedido del usuario; un falso negativo deja el
// comportamiento de siempre (sin AIDER).

/// Pedidos que SÍ piden cambios: un pedido de edición en cualquier parte del
/// mensaje (también en una cláusula condicional o tras una negación con
/// alcance general) o una excepción ("solo en los tests") cancela el modo.
const edit_request_cases = [_]Case{
    .{ .text = "Update the README without changing the code", .want = false },
    .{ .text = "Actualiza la documentación sin cambiar el código", .want = false },
    .{ .text = "No toques el código, solo actualiza el README", .want = false },
    .{ .text = "Write unit tests for parser.py without modifying the source", .want = false },
    .{ .text = "Agrega tests sin modificar el código", .want = false },
    .{ .text = "Just look at the failing test and make it pass", .want = false },
    .{ .text = "Solo revisa el test y hazlo pasar", .want = false },
    .{ .text = "Just read the logs and solve the problem", .want = false },
    .{ .text = "Solo lee el log y resuelve el bug", .want = false },
    .{ .text = "Just review the code and clean it up", .want = false },
    .{ .text = "Only explain it, then do it", .want = false },
    .{ .text = "Solo revisa que compile y haz commit", .want = false },
    .{ .text = "Don't change the code, just add a comment to the docs", .want = false },
    .{ .text = "No modifiques los archivos, crea uno nuevo en docs/", .want = false },
    .{ .text = "Refactor parser.zig without changing anything else", .want = false },
    .{ .text = "Analiza el problema y luego arréglalo", .want = false },
    .{ .text = "Primero solo analiza, después implementa la solución", .want = false },
    .{ .text = "Just answer yes or no, and then fix it", .want = false },
    .{ .text = "Dime qué falla y corrígelo", .want = false },
    .{ .text = "no hagas cambios en el código, solo en los tests", .want = false },
    .{ .text = "Don't touch the code; only update the tests", .want = false },
    .{ .text = "Solo analiza el problema. Si encuentras la causa, arréglala.", .want = false },
    .{ .text = "Just analyze the failure; if you find the cause, fix it.", .want = false },
    .{ .text = "Solo revisa el módulo y luego hazlo más rápido", .want = false },
    .{ .text = "Just read the config and set up the CI", .want = false },
    .{ .text = "Solo lee el README y configura el proyecto", .want = false },
    .{ .text = "Just review the PR and resolve the conflicts", .want = false },
    .{ .text = "Solo explícame el error y después resuélvelo", .want = false },
    .{ .text = "Just look at it and convert it to TypeScript", .want = false },
    .{ .text = "No toques el código, solo agrega tests", .want = false },
    .{ .text = "Don't touch the code, just add docs", .want = false },
    .{ .text = "No modifiques el repo; crea el script en /tmp y córrelo", .want = false },
    .{ .text = "no toques nada, excepto el README", .want = false },
    .{ .text = "don't modify the code, only the tests", .want = false },
    // Lo que SIGUE pidiendo solo análisis (sin pedido de edición).
    .{ .text = "No cambies los archivos. Explica el bug.", .want = true },
    .{ .text = "Analiza el log, no hagas nada todavía", .want = true },
    .{ .text = "Please don't make any changes yet", .want = true },
    .{ .text = "¿Puedes revisar esto? No edites nada.", .want = true },
    .{ .text = "Explícame el bug sin modificar archivos", .want = true },
    .{ .text = "Do not modify any files", .want = true },
    .{ .text = "Just investigate, don't fix", .want = true },
    .{ .text = "Sin tocar nada, dime por qué falla", .want = true },
    .{ .text = "nada de cambios, solo dime qué harías", .want = true },
    .{ .text = "No escribas código, solo analiza", .want = true },
    .{ .text = "solo analiza y dime cómo lo arreglarías", .want = true },
};

test "detect: un pedido de edición en el mensaje (o una excepción tras la negación) cancela el modo" {
    try runTable("detect (pedidos de edición)", &edit_request_cases, ao.detect);
    // Las frases de siempre siguen igual (la tabla original completa).
    try runTable("detect", &detect_cases, ao.detect);
}

/// "no lo cambies", "no la toques": el clítico de objeto no esconde la
/// negación (ni "it"/"them" en inglés).
const clitic_cases = [_]Case{
    .{ .text = "Revisa el código pero no lo cambies", .want = true },
    .{ .text = "No lo toques", .want = true },
    .{ .text = "no lo arregles, solo dime qué pasa", .want = true },
    .{ .text = "revisa la función y no la modifiques todavía", .want = true },
    .{ .text = "mira los tests pero no los toques", .want = true },
    .{ .text = "Don't change it, just explain", .want = true },
    .{ .text = "don't fix it, just tell me what's wrong", .want = true },
    .{ .text = "look at the handlers but don't touch them", .want = true },
    // Con un pedido de edición, igual que siempre: no.
    .{ .text = "el test de signup no lo toques, arregla el de login", .want = false },
    .{ .text = "fix the bug and don't change it again", .want = false },
};

test "detect: los clíticos lo/la/los/las (y it/them) no esconden la negación" {
    try runTable("detect (clíticos)", &clitic_cases, ao.detect);
}

const expansion_cases = [_]Case{
    // Una variable definida en el mismo comando que lleva una opción (o
    // cuyo valor no se conoce) no puede pasar como texto literal.
    .{ .text = "F=-delete; find . -name '*.orig' $F", .want = false },
    .{ .text = "for f in -delete; do find . -name x $f; done", .want = false },
    .{ .text = "export F=-i; sed $F 's/a/b/' x.txt", .want = false },
    .{ .text = "F='x -delete'; find . $F", .want = false },
    .{ .text = "read F <<< -delete; find . $F", .want = false },
    .{ .text = "while read f; do find . $f; done < list.txt", .want = false },
    .{ .text = "set -- -delete; find . $1", .want = false },
    .{ .text = "find . ${X:--delete}", .want = false },
    .{ .text = "F=-i; G=$F; sed $G 's/a/b/' x.txt", .want = false },
    // xargs agrega lo que llega por stdin como argumentos: solo con
    // lectores a los que ninguna opción les hace escribir.
    .{ .text = "echo -delete | xargs find src", .want = false },
    .{ .text = "echo -i | xargs sed s/a/b/ x.txt", .want = false },
    .{ .text = "echo --pre=./x | xargs rg foo", .want = false },
    .{ .text = "ls | xargs -I{} sort -o {} {}", .want = false },
    // Lo de siempre sigue corriendo.
    .{ .text = "for f in src/miniswe/aider/*.zig; do wc -l \"$f\"; done", .want = true },
    .{ .text = "find . -name '*.zig' | xargs wc -l | sort -n | tail -5", .want = true },
    .{ .text = "find src -name '*.zig' | xargs grep -n foo", .want = true },
    .{ .text = "set -e; zig build test", .want = true },
    .{ .text = "set -euo pipefail; zig build unit:aider-mentions", .want = true },
    .{ .text = "F=src/a.zig; sed -n '1,20p' $F", .want = true },
    .{ .text = "echo $HOME", .want = true },
    .{ .text = "export RUST_BACKTRACE=1; cargo test", .want = true },
    .{ .text = "zig build test &> /dev/null; echo $?", .want = true },
};

test "isAllowedCommand: variables del mismo comando, set -- y xargs no cuelan escrituras" {
    try runTable("isAllowedCommand (expansiones)", &expansion_cases, ao.isAllowedCommand);
}

const runner_flag_cases = [_]Case{
    // Opciones que escriben, borran o corren algo donde el modelo diga.
    .{ .text = "python3 -m pytest --basetemp=src", .want = false },
    .{ .text = "pytest --basetemp src", .want = false },
    .{ .text = "pytest --junitxml=README.md", .want = false },
    .{ .text = "pytest -o cache_dir=src", .want = false },
    .{ .text = "pytest -p no:cacheprovider --basetemp=src test_a.py", .want = false },
    .{ .text = "go build -o main.go .", .want = false },
    .{ .text = "go test -coverprofile=cover.out ./...", .want = false },
    .{ .text = "go test -c ./pkg", .want = false },
    .{ .text = "go test -exec ./x ./...", .want = false },
    .{ .text = "go vet -vettool=./x ./...", .want = false },
    .{ .text = "go build -toolexec=./x ./...", .want = false },
    .{ .text = "ruff check --output-file src/a.py", .want = false },
    .{ .text = "ruff check -o src/a.py", .want = false },
    .{ .text = "bun build src/a.ts --outfile src/a.ts", .want = false },
    .{ .text = "zig test a.zig --test-cmd sh --test-cmd -c --test-cmd 'touch x' --test-cmd-bin", .want = false },
    .{ .text = "zig build test --cache-dir src", .want = false },
    .{ .text = "cargo build --target-dir src", .want = false },
    .{ .text = "tsc --noEmit --incremental --tsBuildInfoFile src/a.ts", .want = false },
    .{ .text = "jest --outputFile=src/a.js", .want = false },
    .{ .text = "npx vitest run --outputFile=src/a.js", .want = false },
    .{ .text = "eslint . -o src/a.js", .want = false },
    .{ .text = "mypy --install-types --non-interactive", .want = false },
    .{ .text = "swift build --scratch-path src", .want = false },
    // Variables de entorno que cambian qué corre o dónde escribe.
    .{ .text = "PYTEST_ADDOPTS='--basetemp=src' pytest", .want = false },
    .{ .text = "GH_PAGER='sh -c x' gh pr view 1", .want = false },
    .{ .text = "RUSTC_WRAPPER=/bin/echo cargo check", .want = false },
    .{ .text = "RUSTFLAGS='-C linker=./x' cargo build", .want = false },
    .{ .text = "NODE_OPTIONS='--require ./evil.js' npm test", .want = false },
    .{ .text = "npm_config_script_shell=./x npm test", .want = false },
    .{ .text = "GOFLAGS=-toolexec=./x go test ./...", .want = false },
    .{ .text = "ZIG_LOCAL_CACHE_DIR=src zig build test", .want = false },
    .{ .text = "env PYTEST_ADDOPTS=--basetemp=src pytest", .want = false },
    // Lo normal de analizar sigue corriendo.
    .{ .text = "python3 -m pytest -x -q", .want = true },
    .{ .text = "pytest -k parser tests/", .want = true },
    .{ .text = "go build ./...", .want = true },
    .{ .text = "go test -run TestX -v ./pkg", .want = true },
    .{ .text = "ruff check src/", .want = true },
    .{ .text = "bun test", .want = true },
    .{ .text = "zig test src/a.zig", .want = true },
    .{ .text = "cargo test", .want = true },
    .{ .text = "tsc --noEmit -p .", .want = true },
    .{ .text = "mypy src/", .want = true },
    .{ .text = "PYTHONPATH=src pytest", .want = true },
    .{ .text = "npx jest --ci", .want = true },
    .{ .text = "MSWEA_GREPY_ENGINES=classic zig build e2e:grepy", .want = true },
};

test "isAllowedCommand: opciones y variables de los corredores que escriben donde se diga" {
    try runTable("isAllowedCommand (corredores)", &runner_flag_cases, ao.isAllowedCommand);
    // La tabla original completa sigue igual.
    try runTable("isAllowedCommand", &command_cases, ao.isAllowedCommand);
}

test "usage.cmdSummary: el veto registra solo el programa, nunca argumentos ni cuerpos" {
    const usage = miniswe.aider.usage;
    const a = testing.allocator;
    const cases = [_]struct { cmd: []const u8, want: []const u8 }{
        .{ .cmd = "  sed -i '' 's/a/b/' x.zig\n", .want = "sed" },
        .{ .cmd = "cat > .env <<'EOF'\nDATABASE_URL=postgres://admin:hunter2@db/x\nEOF", .want = "cat" },
        .{ .cmd = "mysql -uroot -phunter2 -e 'select 1' > out.txt", .want = "mysql" },
        .{ .cmd = "curl -u admin:hunter2 https://x -o resp.json", .want = "curl" },
        .{ .cmd = "printf 'AKIAIOSFODNN7EXAMPLE' > aws.txt", .want = "printf" },
        .{ .cmd = "echo 'ghp_1234567890abcdef1234567890abcdef1234' > ~/.gh", .want = "echo" },
        .{ .cmd = "API_KEY=sk-live-123 /usr/bin/python3 -c 'x'", .want = "python3" },
        .{ .cmd = "sk-ant-abcdefghijklmnopqrstuvwxyz0123456789 > x", .want = "?" },
        .{ .cmd = "", .want = "?" },
    };
    for (cases) |c| {
        const got = try usage.cmdSummary(a, c.cmd);
        defer a.free(got);
        testing.expectEqualStrings(c.want, got) catch |err| {
            std.debug.print("\ncmdSummary para: {s}\n", .{c.cmd});
            return err;
        };
    }
}

test "isAllowedCommand: una variable desconocida en `echo` no veta (solo imprime)" {
    try testing.expect(ao.isAllowedCommand("read x <<< hola; echo $x"));
    try testing.expect(ao.isAllowedCommand("while read l; do echo \"$l\"; done < list.txt"));
    // Pero redirigir a ella, sí.
    try testing.expect(!ao.isAllowedCommand("read F <<< src/a.zig; echo x > $F"));
}

test "insideProject: la ruta de un cambio de edit_watch es del proyecto si es relativa y no sube" {
    // edit_watch da relativas las rutas de dentro del cwd del proyecto…
    try testing.expect(ao.insideProject("src/good.py"));
    try testing.expect(ao.insideProject("Makefile"));
    try testing.expect(ao.insideProject("..notas/x.py"));
    // …y absolutas las de afuera (un script de prueba en /tmp).
    try testing.expect(!ao.insideProject("/tmp/repro.py"));
    try testing.expect(!ao.insideProject("/Users/x/otro/a.zig"));
    // Con un cwd relativo, las de afuera suben.
    try testing.expect(!ao.insideProject("../fuera/repro.py"));
    try testing.expect(!ao.insideProject(".."));
    try testing.expect(!ao.insideProject(""));
}
