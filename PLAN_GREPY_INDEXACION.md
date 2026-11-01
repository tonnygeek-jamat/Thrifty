# Grepy: indexación, motores y uso de modos (análisis + plan)

Fecha: 2026-10-31. Las secciones 0–6 son el análisis, hecho en modo de solo
lectura. La sección 7 es el plan por fases. La sección 9 registrará la
ejecución.

Fuentes:

- 15 investigaciones en dos rondas: 10 de auditoría, medición e
  investigación, y 5 de "versus" cara a cara.
- Mediciones sobre:
  - un clon scratch de un monorepo TS/Vue privado (14.3k–17.6k archivos
    versionados);
  - oxi-gui (Rust + TS, 253 archivos);
  - una copia de Thrifty (Zig);
  - repos sintéticos de 600 y 1 500 archivos.
  Todo corrió bajo un lock de trabajos pesados, en la MacBook Air sin
  ventilador.
- Las 52 sesiones reales de Thrifty: 3 183 tool calls, 407 de ellas llamadas
  Grepy ejecutadas.
- El request real del binario `thrifty`, capturado byte a byte, con A/B en
  vivo:
  - ~8 000 llamadas a `zai/glm-5.3-flash`;
  - 295 a DeepSeek `deepseek-v4-flash`.
- Lectura del código de Thrifty y del JS instalado de zg 0.2.2 y codegraph
  1.6.2.

Durante el análisis no se escribió nada en los repos del usuario ni en este
worktree: todo índice se construyó en clones scratch. A ninguna API se le
mandó código del monorepo privado. Los scripts y datos crudos quedaron en el
scratchpad de la sesión (temporal):
`/private/tmp/claude-501/-Users-tonnydev-Documents-TonnyDev-Thrifty/f63621e9-278b-48b3-ad60-abc440d866e7/scratchpad/grepy/`.
Las cifras clave están copiadas abajo para que este documento se sostenga
solo.

---

## 0. Conclusión

1. **Primera apertura: indexa, pero acepta índices rotos y bloquea.**
   - Si el build se interrumpe (Ctrl-C, timeout de 900 s, cerrar la
     terminal), la siguiente sesión lo da por bueno.
     - A codegraph solo se le pide que su status contenga `Files:` y que
       haya nodos > 0. A zg, que exista la carpeta `.zvec-grep/index.zvec`.
     - Un init del monorepo matado a los 30 s quedó con 205k nodos y 967k
       referencias sin resolver, y Thrifty lo aceptó.
   - El aviso dice "this takes a few seconds" para 6 minutos de terminal
     bloqueada, y no muestra progreso.
   - En proyectos Zig (Thrifty incluido) Thrifty se niega a arrancar.
2. **Sesión nueva: nunca se reindexa.**
   - Al arrancar solo se comprueba que el índice exista. La rama
     "incremental" de `ensureIndex` es código muerto.
   - Lo del monorepo fue suerte: ese clon no tenía cambios.
   - El otro clon del mismo monorepo tiene 4 384 archivos pendientes en
     codegraph y una cobertura de zg del 71 %, y Thrifty dice "ok".
   - Dentro de la sesión, zg tampoco se refresca jamás.
   - En las sesiones reales, el 35 % de los hits de concept venían marcados
     `possibly_stale`.
3. **Motores (versus).** Hay reemplazo en concept y un tercer motor para Zig
   y Rust:
   - **concept: semble 0.7.1 + un post-proceso en Zig reemplaza a zg.**
     - Gana o empata en los tres corpus. En el monorepo: MRR 0.53 contra
       0.35, top-1 0.42 contra 0.24. En Thrifty, R@10 0.55 contra 0.14.
     - Es 2.3 veces más rápido (2.4 s contra 5.5 s) y su salida es entre
       2.6 y 4 veces más chica.
     - **Se refresca solo en cada llamada**, sin lock que bloquee, y guarda
       el índice fuera del repo.
   - **graph: codegraph se queda para TS/JS/Vue** (83/90 llamadores
     reales). Se agrega **codebase-memory-mcp (cbm) 0.12.1** como motor de
     **Zig** (callers F1 0.97, impact 1.00, donde codegraph da 0) y de
     **Rust** (callers F1 1.00 contra 0.88, p = 0.004).
   - codanna, ColGREP, ast-grep, LSP y similares quedan descartados con
     datos (sección 3).
4. **Uso: el modelo casi solo usa exact.**
   - 86 % de las llamadas son exact. `callees`, `affected` y `explore`
     nunca se usaron. `auto` mandó a concept 15 de 17 queries que eran
     código.
   - La descripción **v6d**, medida con el request real, sube el acierto de
     la primera llamada **+18 pp en GLM** (p = 4·10⁻⁶) y **+22 pp en
     DeepSeek** (p = 1.2·10⁻⁴). El modo explícito pasa de 44 % a 95 %.
5. **Bugs que cuestan hoy:**
   - Grepy manda flags que codegraph rechaza (rc 1).
   - Los comandos de la sesión no llevan `DO_NOT_TRACK`, y codegraph manda
     telemetría.
   - El veto tira la respuesta entera: 34 respuestas y 99k tokens.
   - El radio post-edición se pierde 11 de 16 cambios de firma.
   - La salida de exact se corta a ciegas a los 10 000 caracteres por la
     plantilla, no a los 16 KB que se creía. Medido: multilínea + shaping
     suben el recall visible de 0.16 a 0.39.

---

## 1. Pregunta 1 — ¿la indexación corre bien la primera vez?

Flujo actual (`src/bin/mini_tui.zig:700-760`):

1. `ensureBinariesWith` instala lo que falte, con [Y/n] o sin preguntar en
   `--yolo`.
2. `collectFacts` (`grepy.zig:353`) lee `codegraph status` en texto, con
   tope de 20 s, y revisa si existe `.zvec-grep/index.zvec`.
3. Si falta un índice, `ensureIndex` (`grepy.zig:511`) corre `codegraph init
   -y` y después `zg index`, con 900 s cada uno, bloqueando la terminal.
4. O arranca o sale con exit 1. Si codegraph quedó con 0 nodos, hace
   `uninit` y rechaza con "unsupported language".

El camino feliz (repo TS/JS/Rust recién clonado, sin interrupciones)
funciona. Estos son los defectos medidos:

| # | Defecto | Evidencia | Efecto |
|---|---|---|---|
| P1 | Un build interrumpido se acepta como listo | `grepy.zig:245-306` y `:369-371`. Init matado a 1.2/2.4/3.6 s → `state: indexing`, 5 archivos o 9–12k de 19.5k aristas → aceptado. zg matado a 3.6/7.3/10.3 s → aceptado con 0 % de cobertura | Consultas que responden mal con rc 0: "Symbol not found", o 1 caller de 4 |
| P2 | Aviso falso y sin progreso | `grepy.zig:536` dice "a few seconds". Monorepo: zg 178 s + codegraph 224 s (5.4 GB de pico) | Parece colgado |
| P3 | SIGKILL a los 900 s en el primer build | `grepy.zig:540,561` → `procrun.zig:289-293` | En un repo grande puede no terminar nunca, y lo que deja se acepta (P1) |
| P4 | `.zvec-grep/.gitignore` se escribe al final | `grepy.zig:573-577` | Tras interrumpir, `?? .zvec-grep/` en `git status` |
| P5 | Base corrupta = no arranca nunca | status dice "Not initialized" → `init -y` rc 1 "not a SQLite database" → exit 1 | Hay que borrar el archivo a mano |
| P6 | Una falla de status se reporta como "unsupported language" | `grepy.zig:348` → `unknown` → `codegraph_inactive` | Motivo falso |
| P7 | Rechazar la instalación igual indexa | `mini_tui.zig:702-736`: tras `.declined` nada protege `collectFacts`/`ensureIndex` | zg rechazado + codegraph presente + repo nuevo → `init` de hasta 900 s y luego exit 1 |
| P8 | `findGrepyRoot` sube hasta `/` | `grepy.zig:492-509` | Latente: un `codegraph init` en `$HOME` capturaría todo |
| P9 | Una sesión en subcarpeta filtra mal concept | `grepy.zig:197-204`: el `-g` es relativo al cwd y zg lo quiere relativo a la raíz | 0 hits sin aviso |
| P10 | Repo movido o copiado | `manifest.json` fija la ruta absoluta; hace falta `zg index <root> --reset-paths` | Índice "listo" que no ve el código |
| P11 | Zig rechazado | codegraph no tiene parser de Zig: 8 YAML, 0 nodos. Lo fija `tests/unit/grepy_test.zig:152-155` | Sin Grepy en Zig |

---

## 2. Pregunta 2 — ¿se reindexa en cada sesión nueva?

**No.** `mini_tui.zig:717` solo llama a `ensureIndex` cuando falta un índice.
La rama `if (!need_graph and !need_engine)` de `grepy.zig:530-535`, que corre
`codegraph sync` y `zg index`, es inalcanzable. Además, si se alcanzara,
mataría a los 60 s operaciones que en el monorepo tardan hasta 400 s.

Los dos clones del monorepo del usuario (comprobado en solo lectura):

| Clon | Estado real | Thrifty |
|---|---|---|
| monorepo A | HEAD 8ad3fe742 sin moverse desde el 29-oct 22:00; índice de las 23:22. Al día, por casualidad | ok (por suerte) |
| monorepo B (otro clon) | Índice del 16-oct; codegraph `pendingChanges` {added 2 222, modified 2 124, removed 38}; zg `--check-ready` rc 1, cobertura 71 % | ok (falso) |

Dentro de una sesión:

- zg no se refresca nunca.
- codegraph solo hace `sync` después de una edición que `edit_watch` ve, es
  decir, de un archivo que el comando nombra (`app.zig:3218`, `:3636`).
  Ese resultado se ignora y puede pasarse del timeout de 30 s de la TUI.
- Formatters, generadores, `git pull` y `git checkout` dejan los índices
  viejos.

Lo que cuesta mantenerlos frescos (clon scratch del monorepo):

| Caso | zg `index` | codegraph `sync` | semble (se refresca en la llamada) | cbm `index_repository` |
|---|---|---|---|---|
| Build completo | 87–178 s, 587 MB dentro del repo | 224 s, 5.4 GB de pico | 28–59 s, 2.1 GB, fuera del repo | 65 s, 2.0 GB, fuera del repo |
| Sin cambios | 20.7 s | 1.5–2.6 s | incluido en la llamada (2.4 s) | 0.6–1.7 s |
| 1 archivo | ~30 s | 20–31 s (75 % es "callback synthesis", sin interruptor) | 6.2 s, la primera llamada | 5 s (Zig/Rust); 54 s (mono) |
| ~330 archivos | 43 s | 39–77 s | 10.4 s, la primera llamada | — |
| ~1 000 archivos | 65 s | 142–222 s | — | — |
| ~3 000 archivos | 93–138 s | 368–401 s | — | 53 s |
| Detectar si está viejo | `status --check-ready`: 3.3–10.8 s de CPU | `status --json`: 0.6–3.1 s | no hace falta | huella git: 0.05–0.4 s |

Restricciones medidas:

- **Refrescar bloqueando no es viable** en el monorepo. Solo la detección
  (≤3 s) puede bloquear el arranque; el refresco va en segundo plano.
- **El lock de zg no espera.** Durante `zg index`, todo query falla en
  0.25 s con `LOCK.BUSY`. Un query que se cruza con los primeros ~3 s del
  escritor aborta el refresco. El modo servidor de zg pierde refrescos en
  silencio tras un `LOCK.BUSY`. Este es un motivo más para semble, que se
  refresca solo, aguanta refrescos concurrentes sin bloquearse ni
  corromperse y queda idéntico a un rebuild.
- **codegraph deja leer durante un sync** (WAL), pero un segundo sync, o un
  sync mientras su daemon sincroniza, falla con "locked by another
  process". Su daemon con watcher no es más rápido (~38 s por edición),
  ocupa 0.5–1.3 GB y su status dice "limpio" hasta 41 s antes de terminar.
  Thrifty debe ser el único escritor y confiar en el estado de su propio
  worker, no en `status`.
- **Matar a medias deja basura.**
  - Un `zg index` matado borra filas sin reinsertarlas: 87 % de cobertura.
  - Un `codegraph sync` matado dejó 165 925 referencias sin resolver con
    `state: complete`. Se repara con otro `sync`; `init -y` no hace nada
    sobre un índice parcial.
  - Un build de semble matado no guarda nada: vuelve a empezar.
- **Sync contra rebuild:** el rebuild gana a partir de ~1 000–1 800 archivos
  cambiados (3 897 archivos: sync 377 s contra rebuild 232 s).

---

## 3. Pregunta 3 — ¿zg y codegraph son los mejores? (versus)

### 3.1 concept: semble reemplaza a zg

Banco propio: 125 preguntas con respuesta verificada a nivel de línea, en
tres corpus. La prueba es pareada, con sign test y bootstrap al 95 %.

| Corpus | Métrica | zg (actual) | semble solo | **semble + brg** |
|---|---|---|---|---|
| mono (38) | MRR | 0.345 | 0.520 | **0.527** (+0.18 [+0.06, +0.31]) |
| | R@1 | 0.237 | 0.421 | **0.421** |
| | R@10 tight | 0.632 | 0.684 | **0.711** |
| | file R@5 | 0.447 | 0.763 (p = 0.001) | — |
| oxi-gui (45) | R@1 | 0.222 | 0.244 | **0.422** (p = 0.049) |
| | top-1 archivo | 0.333 | 0.600 | **0.600** (p = 0.007) |
| | R@10 loose | **0.711** | 0.400 | 0.622 (−0.09, n.s.) |
| thrifty (42) | R@10 | 0.143 | 0.381 | **0.548** (p < 0.001) |
| | bytes por llamada | 1 532–1 876 | 346–691 | **374–713** |

- **brg** es un post-proceso determinista de ~20 ms:
  1. Se agrupan los hits por archivo y, en cada uno, se toma el mejor chunk
     que no sea la cabecera del archivo.
  2. `rg` busca las raíces de las palabras del query en los 5 mejores
     archivos.
  3. Se elige la ventana de 15 líneas que cubre más raíces distintas.
- Operación en el monorepo:
  - llamada en caliente: p50 2.37 s y ~1 GB, contra 5.46 s y 0.88 GB de zg;
  - fresco tras editar una función (6.2 s) y tras un checkout de 329
    archivos (10.4 s); zg siguió viejo en ambos;
  - 3 refrescos concurrentes no se bloquean ni corrompen, y el resultado es
    idéntico a un rebuild (0/8 listas distintas).
- Descartados:
  - el modo MCP de semble: queda viejo hasta 3 veces su último build,
    serializa y crece hasta 1.97 GB;
  - combinar con zg: +0.03 R@10 solo en mono, a cambio de un segundo índice
    y ~5 s por llamada;
  - zg 0.3.0-rc.2 (es una RC);
  - ColGREP (2–3 GB por proceso);
  - ck, LEANN y grepai, por calidad o madurez;
  - mgrep y claude-context, porque usan embeddings en la nube.
- En español colapsan los dos motores (semble: R@10 0.38 → 0.07). Los
  queries de concept van en inglés, y la descripción v6d lo pide.
- Instalación: `uv tool install --python 3.12 semble==0.7.1` en un
  directorio propio de Thrifty, en 2.7 s; el modelo pesa 33 MB.
  - Funciona offline una vez que el modelo está en cache.
  - Para saber si el índice está listo basta un archivo (`<cache>/<sha256
    de la raíz>/index/metadata.json`).

### 3.2 graph: codegraph se queda para TS/JS/Vue; cbm entra para Zig y Rust

| Corpus (filas verificadas) | Métrica | codegraph | **cbm 0.12.1** | rg exact | codanna |
|---|---|---|---|---|---|
| mono TS/Vue (90 llamadores verificados a mano) | archivos llamadores | **83/90** | 66/90 | — | 61/90 |
| | casos difíciles (DI NestJS, re-exports, templates Vue, auto-imports Nuxt) | **30/37** | 13/37 | — | 8/37 |
| | impact R / F1 | **0.79 / 0.76** | 0.36 / 0.53 | — | 0.14 |
| thrifty Zig (26) | callers F1 | 0 (sin parser) | **0.97** | 0.81 | 0 |
| | impact depth 1 F1 | 0 | **1.00** | 0.88 | 0 |
| oxi-gui Rust (29) | callers F1 | 0.88 | **1.00** (p = 0.004) | — | 0.90 |
| | impact F1 | 0.78 | **1.00** | — | — |
| | callees F1 | 0.77 | 0.74 | — | — |

- cbm ve lo que codegraph pierde en Rust: llamadas dentro de macros, rutas
  `crate::`/`super::`, `dyn` y receptores tipados.
- Costo de cbm:
  - build: 2.7 s en Zig, 5.6 s en Rust y 65 s en el monorepo;
  - refresco de un archivo: 5 s en Zig/Rust;
  - consulta: 0.65–0.98 s en una sola invocación, 0.4 s con daemon (contra
    0.13–0.35 s de codegraph);
  - el índice vive fuera del repo.
- Quirk de cbm: su daemon siempre abre un puerto de UI, así que se fija un
  puerto propio en su config.
- codegraph sigue siendo el único con mapeo a tests en TS (`affected`) y con
  detección de cambios barata (`status --json`).
- codanna se rechaza: 0 símbolos en Zig, recall bajo en TS y salidas de
  hasta 72 KB.

### 3.3 ¿Un cuarto motor? No. Sí: exact multilínea con shaping

| Opción | Veredicto | Dato |
|---|---|---|
| **exact `multiline` + shaping** | **ADOPTAR** | Los formatters parten firmas y llamadas: rg de una línea pierde 55–61 % en Rust, ~38 % en Zig y 2–13 % en TS/Vue. Gate con el request real (n = 10 por celda): recall visible 0.155 → 0.389 en 10 tareas (+0.234 [+0.16, +0.31]), precisión 0.60 → 0.84, controles sin cambio |
| ast-grep | no por ahora | 0.42 contra 0.49 en 7 tareas; 37 % de llamadas vacías sin error; no ve `.vue` ni macros |
| LSP (rust-analyzer, zls) | no | 3.4–3.7 GB; zls casi no encuentra referencias |
| probe, trigramas, ctags, repo maps | no | Sin Zig, 5.7 s por búsqueda, o sin beneficio medido |
| Historial | no hace falta motor | GLM ya usa `git log -S` (7/8, y 8/8 con una línea de pista) |

---

## 4. Pregunta 4 — ¿el modelo usa todos los modos cuando conviene?

### 4.1 Uso real (52 sesiones, 407 llamadas Grepy)

| Medida | Valor |
|---|---|
| Modo resuelto | exact 350 (86 %), concept 32, graph 19, filename 6 |
| Ops nunca usadas | `callees`, `affected`, `explore` |
| Llamadas sin `mode` | 139: claude-opus 64 %, glm-5.3-flash 35 % |
| `auto` → concept con un query de código | 15/17 (`fn validate_smartcut_proxy_model`, `new ValidationPipe`) |
| exact + leer el hit con bash, cuando `graph node` lo daba en una llamada | 35 pares |
| Respuestas enteras tiradas por el veto | 34: 52 tool calls, 99 058 tokens de completion, 2.4M de prompt reenviados. 11–12 eran búsquedas que Grepy no puede atender (`git grep <rev>`, logs en /tmp) |
| concept/graph con `path` fuera de la raíz | 11 llamadas fallidas en silencio |
| Cambio de firma sin consultar el grafo antes | 13/13 |
| Errores de escape | 5 de regex (`isEnabled(`), 3 entidades HTML (`&lt;Toaster`), `file_type` como glob o como `rs` (rg lo llama `rust`) |
| Salidas cortadas por la plantilla | 29/416 (7 %), al pasar de 10 000 caracteres: cabeza 5 000 + cola 5 000, cortando a media línea. `text_cap` (16 KB) nunca actuó |

### 4.2 Qué ve el modelo

- La descripción del tool es la única guía. El system prompt de la TUI no
  menciona Grepy, y el `search_template` del YAML builtin no le llega al
  usuario (su `mini.yaml` lo reemplaza).
- El tool cuesta 603 tokens.
- La descripción no menciona `filename`, y la "Descripción vigente" de
  `Grepy.md` documenta algo que nunca se envió.
- El veto dice "exact for names"; la descripción dice "node … a function you
  know by name".

### 4.3 A/B con el request real (primera llamada, 70 escenarios × 6 muestras)

| Variante | Acierto estricto | Modo explícito | Tokens del prompt |
|---|---|---|---|
| Actual | 57–61 % | 44 % | 1 114 |
| v5 (`mode` obligatorio, graph primero, sin `explore`, concept en inglés) | 74 % | 95 % | 1 228 |
| **v6d** (v5 + métodos `Type::method` + multiline + "0 callers → confirmar con exact" + pista de historial) | **77 %** (+18 pp contra la actual, p = 4·10⁻⁶; DeepSeek +22 pp) | **95 %** | 1 324 |

- v6d contra v5: +3 a +5 pp, no significativo. Sus ganancias propias sí lo
  son:
  - métodos consultados calificados: 48/48 contra 55/96 (p = 2·10⁻⁹);
  - primera llamada correcta en colisiones de nombre y métodos de trait o
    interfaz: 94 % contra 73 %;
  - multiline se usa en preguntas de forma (10/58 contra 0/125).
- Toda la regresión de "literal" vino de un fallo de código, no del texto:
  el modelo manda `{"fixed":true,"query":"<mensaje>"}` sin `mode`, y `auto`
  manda la frase a concept. Con el arreglo de ruteo, literal queda en 95 %
  en v5 y en v6d.
- Ojo: exact-shaping midió que v5 **sin multiline** empuja las tareas de
  forma a `count`/`files` y baja su recall (0.215 → 0.083). v6d trae la
  frase de multiline, pero su combinación con el shaping implementado debe
  pasar el gate de exact-shaping antes de cerrar la fase 4.

---

## 5. Defectos de comando, salida y radio post-edición

| # | Defecto | Arreglo (verificado contra rg 15.0.0, zg 0.2.2 y codegraph 1.6.2) |
|---|---|---|
| C1 | Grepy añade `--file`/`--limit` a toda op de codegraph, y varias los rechazan con rc 1 | Por op: node `--file`; callers/callees `--file` y `--limit` (N ≥ 1); impact `--file`; affected query y `path` como posicionales, sin duplicar; explore sin flags. Una ruta absoluta bajo la raíz se pasa relativa (codegraph ignora las absolutas) |
| C2 | concept ignora `limit` (siempre 10) | semble: `-k` interno fijo (30, o 100 con filtros), y `limit` recorta los archivos mostrados. zg (respaldo): `--limit N`, con tope de 30 |
| C3 | Sin multilínea | `multiline: true` → `rg -U --json`, proyectado en Zig a una línea `path:line: texto comprimido` (≤200 caracteres) por match; sin `-C`; `limit` cuenta matches. `-U` automático si el regex trae `\n` |
| C4 | Salida cortada a ciegas a los 10 000 caracteres | Presupuesto puro de 9 500 code points: líneas enteras agrupadas por archivo, contexto descartado primero, pie con los matches no mostrados por archivo y `--sort=path` (salida determinista, sin costo) |
| C5 | `file_type` como glob o `rs` | `normalizeFileType`: se quita un `.` inicial. Con `* ? [ { /` es glob; `rs`, `yml`, `tsx`, `jsx`, `mjs`, `cjs`, `mts`, `cts`, `kt`, `rb`, `hpp`, `cc` pasan a `*.ext`; lo demás queda como tipo de rg. En exact, un glob va como `--glob` sin `-t`; en concept, como post-filtro |
| C6 | Regex inválida | Solo con metacaracteres y `fixed: false`: se valida contra `/dev/null`; si da rc 2 por "regex parse error", se busca con `-F` y una nota. Nunca se dispara por errores de ruta. Los queries sin metacaracteres conservan su comando exacto de hoy |
| C7 | Entidades HTML (GLM) | Decodificar `&lt; &gt; &amp; &quot; &#39; &apos; &#NN; &#xHH;` solo si hay alguna y no hay `<`, `>` ni `"` crudos. Nota en la salida; la etiqueta muestra el query ya decodificado |
| C8 | `only_match` pierde los números de línea; `limit: 0` falla en el `head` de macOS; `filename` ignora `file_type` | `-n` con `-o`; `limit: 0` = sin límite; `filename` con tipo o include → `rg --files [-t T\|--glob G] [path] \| rg -i -- '<nombre escapado sin />'` |
| C9 | "0 callers" falsos (auto-imports de Nuxt, `dyn` en Rust) | Post-proceso: ante 0 dependientes o "not found" en callers/impact, `rg -c -w` del nombre y una nota con el conteo |
| C10 | `path` fuera de la raíz falla en silencio | Nota «outside the indexed project; exact can search it» |
| C11 | Sesión en subcarpeta | Prefijar el `path` de concept/graph con la ruta del cwd relativa a la raíz, y avisar que las salidas son relativas a la raíz |
| R1 | El radio no ve métodos TS ni arrows (6 de 11 perdidos) | `definitionName` reconoce métodos de clase (modificadores, `async`, `static`, `get`/`set`, genéricos, con `{` al final), `const\|let\|var x = (async)? (...) =>` y propiedades de clase con arrow. Lista negra: `if/for/while/switch/catch/return` |
| R2 | El radio no ve ediciones tras `cd src-tauri` (4 perdidos) | `edit_watch.capture`: si `cwd/src/` existe, hoy el archivo se da por "nuevo" en el cwd antes de probar la base del `cd`. Arreglo: buscar el archivo existente en todas las bases y crear solo relativo a la base efectiva (el último `cd`) |
| R3 | El sync post-radio es síncrono, ignorado y choca con los 30 s | Pasa al indexador de fondo (fase 6) |
| R4 | El radio en Zig/Rust | Con cbm, el radio de un `.zig`/`.rs` usa su consulta de callers (depth 1, F1 0.97–1.00) |

---

## 6. Contratos que el plan toca

Todo lo demás es aditivo. Cada uno de estos lleva su entrada firmada en
`contratos_violados_autorizados.md` (desde la #43), citando la orden directa
del 2026-10-31:

- «haz todos los cambios necesarios» (punto 5);
- «si las hay reemplazalos, pero para dictaminar que realmente lo hacen
  mejor has versus» (punto 3);
- «necesito que le uso de las herramientas quede super optimizado» (punto
  4).

| Contrato | Qué fija hoy | Por qué cambia |
|---|---|---|
| `tests/unit/grepy_test.zig` "concept y graph con filtros…" | `--limit 10` en `codegraph impact` | Fija el bug C1 (rc 1) |
| `tests/unit/grepy_test.zig` "filename busca por nombre…" | `rg --files -t 'zig' --iglob=…` | Fija C8: rg ignora `-t` junto a un glob y devuelve archivos de cualquier tipo |
| `tests/unit/grepy_graph_test.zig` "schema…" | 6 ops en el enum; las frases "Before changing a function, run graph impact on it", "impact:", "node:", "explore:" | v6d (sección 4.3) saca `explore` del enum (el parser lo sigue aceptando) y reescribe esos textos. "ONLY way to search" y "default impact" se conservan |
| Cualquier test que fije `required == ["query"]` | — | `mode` pasa a ser obligatorio en el schema; el parser sigue aceptando que falte |

No cambian, y quedan fijados con tests nuevos:

- `buildCommand` sin opciones sigue produciendo `zg query …` y `codegraph
  …`, porque el motor se elige con opciones aditivas (`buildCommandWith`).
- `verdict()` sigue diciendo `codegraph_inactive` con 0 nodos. Lo que cambia
  es cómo lo trata `mini_tui`: degrada a cbm o a "sin graph" en vez de
  salir.
- Una respuesta cuyo único call está vetado sigue siendo FormatError.
- Un JSON roto sigue tirando la respuesta entera.
- `{query, graph_op}` sin `mode` se sigue aceptando.
- Los casos de `auto` que fijan los tests ("where is the cache (split)?" →
  concept) no cambian.
- Las e2e/integration de `--yolo` siguen instalando zg/codegraph con el
  `npm` falso: semble solo se ofrece si `uv` está en PATH, y en esos tests
  no lo está.

---

## 7. Plan por fases

Reglas para todas las fases:

- Los cambios son aditivos.
- TDD: el test va primero, y cada fase lleva unit, integration y e2e
  registrados en `build.zig`.
- Ningún contrato se edita sin su entrada firmada.
- Cada cambio de Grepy queda en la bitácora de `Grepy.md`.
- Toda descripción se mide contra el modelo real con el request capturado.

El orden va de lo pequeño e independiente a lo estructural, para que cada
fase deje valor aunque las siguientes se retrasen.

### Fase 1 · `DO_NOT_TRACK` en toda la sesión Grepy

- `mini_tui.zig`: con `search_tool == .grepy`, `default_env` lleva
  `DO_NOT_TRACK=1`. El `environment.env` del usuario sigue teniendo
  precedencia.
  - Lo heredan las acciones sueltas, los grupos paralelos, el radio, el
    indexador y cualquier `codegraph status` que el modelo corra.
  - Lo exige también la propia doc de codegraph, y además apaga su
    `update-check`.
- Función pura `grepy.sessionEnvDefaults()`.
- Tests:
  - unit: la función.
  - integration: el env de la TUI → `printenv DO_NOT_TRACK` da `1`.
  - e2e nuevo: un graph dentro de la sesión llega con `DNT=1` al codegraph
    fake.

### Fase 2 · Comandos de codegraph válidos (C1)

- Matriz de flags por op y `--file` relativo a la raíz, en la rama graph de
  `buildCommand`.
- Contrato #43 (el `--limit` en impact). Test nuevo que fija `--limit` en
  callers.
- Tests:
  - unit: tabla op × flag.
  - integration: codegraph fake que rechaza flags desconocidos igual que el
    real; las 6 ops dan rc 0.

### Fase 3 · exact: multilínea, shaping y arreglos de argumentos (C3–C8)

- Nuevos:
  - `Args.multiline`;
  - `normalizeFileType` (C5);
  - la forma con validación previa del regex (C6);
  - el decoder de entidades en `grepyArgsFrom` (C7);
  - `-n` con `-o`, `limit: 0`, `-U` automático con `\n`, y `filename` con
    tipo (C8, contrato #44).
- Post-proceso puro en `src/miniswe/grepy_shape.zig` (nuevo):
  - `shapeRgJson` proyecta la salida de `rg -U --json` a una línea por
    match;
  - `budgetLines` aplica el presupuesto de 9 500 code points: líneas
    enteras, agrupadas por archivo, contexto descartado primero y el pie
    «[Grepy: showing K of M matches. Not shown: R in F files: a (n), …
    Narrow with path/include, or count:true for per-file counts.]»;
  - `--sort=path` en exact.
- El post-proceso se aplica en el arnés (fase 5) antes de la plantilla,
  sobre `output.output`.
- Tests:
  - unit: tablas con las fallas reales minadas (`isEnabled(`,
    `&lt;Toaster`, `*.zig`, `rs`, `\n`);
  - unit: `shapeRgJson` y `budgetLines` con salidas de rg reales
    guardadas;
  - integration: rg real sobre un fixture con código partido en varias
    líneas;
  - e2e: un exact enorme llega al modelo con menos de 9 500 caracteres,
    con el pie y sin la `<warning>` de la plantilla.

### Fase 4 · Guía del modelo y ruteo (sección 4)

- `actions_toolcall.grepyTool` pasa a la **v6d literal** (texto abajo),
  con:
  - `required: ["query","mode"]`;
  - el enum de `graph_op` sin `explore`;
  - las descripciones de `path` y `multiline`.
  - Contrato #45 (`grepy_graph_test` "schema").
  - La frase de truncado cambia de "output over 16 KB is cut" a lo real
    tras la fase 3: «exact output is cut to about 9,000 characters of whole
    lines plus a per-file count of the rest».
- **Arreglo de ruteo** (`resolveMode`/`looksLikeExact`). Si `mode` falta o
  es `auto`, gana exact cuando:
  - viene algún flag exclusivo de exact (`fixed`, `word`, `multiline`,
    `context`, `count`, `files`, `only_match`);
  - o hay una señal fuerte:
    - un escape;
    - `|`;
    - `.*`, `.+`, `.?`;
    - una `[clase]` sin espacios;
    - `{n,m}`;
    - `^` al inicio o `$` al final;
    - `ident(`;
    - `::`, `->`, `=>`, `==`, `!=`, `&&`;
    - `<Tag`;
    - forma de código que empieza con palabra clave (`fn/def/impl/struct/
      pub/const/let/async/function/class/new/export/import/…` + un
      identificador);
    - `@Ident`;
    - `clave: valor` de hasta 4 palabras.
  - Después vale la regla actual de 3+ palabras. Los casos fijados no
    cambian.
- **Veto parcial:**
  - Si una respuesta trae al menos un call válido, los válidos corren y el
    vetado recibe una acción `rejected`: su observación es el texto del veto
    y no se ejecuta nada.
  - `isReadOnlyAction(rejected) = true`.
  - `runSingleAction` y `runParallelActionBatch` lo atienden sin pasar por
    `Group`.
  - Si el único call está vetado, sigue siendo FormatError.
- **Exenciones del veto:**
  - `git grep` con una revisión (hash, `~`, `^`, `..`, `HEAD`, `origin/`,
    `$(git rev-list …)`);
  - greps cuyos operandos de ruta caen todos fuera del proyecto (`/tmp`,
    `/var/log`, `~/…`).
  - Función aditiva `bashSearchViolationIn(cmd, root)`.
- El texto del veto se alinea con v6d: «graph node for a symbol you know by
  name, exact for text».
- Se sincronizan el `search_template` del YAML builtin (conserva "ONLY way
  to search" y "forbidden in bash") y la "Descripción vigente" de
  `Grepy.md`, con un unit test que compara el bloque del documento con
  `grepyTool`.
- **Gate antes de cerrar la fase:**
  - `grepy_eval.py` (v6d final contra la descripción actual), escenarios
    principales y held-out;
  - `ab_real.py` + `gate.py` de exact-shaping con la frase de truncado
    final y el shaping ya implementado;
  - se integra solo si v6d no queda debajo de la actual en ningún grupo y
    las tareas de forma no bajan del brazo `C+R3`.

Texto v6d (descripción; el schema queda como arriba):

```
Search and map the code: the ONLY way to search files or code (never rg, grep, ag or find -name in bash). Always set mode. Decide in this order:
1. The user names a function, method, class or type by its identifier (as written in code): graph. One call returns its code and relations; don't look for a definition with exact or filename. graph_op:
   - node: read or explain it (source, callers, callees).
   - impact: what breaks; also before renaming, deleting or changing its signature or return type (add node if you need the code too).
   - callers: who calls it. callees: what it calls, to follow a flow.
   - affected: test files that cover a changed file (query = its path).
   Methods as Type::method or Type.method; if several symbols share the name, path = the file that defines yours. 0 callers for an exported or pub symbol: confirm with exact (macros, trait objects, interfaces and auto-imports are invisible to graph).
2. Literal text (an error or UI message as the whole phrase, a config/env key, a regex, every occurrence): exact; fixed: true for text with ( ) . [ ] ?. Code a formatter may wrap: multiline: true, \s* between tokens, and the whole condition in the regex (e.g. foo\(\s*[^,()]+,\s*" = calls whose 2nd argument is a string); output over 16 KB is cut.
3. Part of a file or directory name: filename.
4. A behaviour described in words, even with technical terms: concept (top matches only). Write the query in English, in the code's words, whatever the user's language.
History (when or why something changed): git log -S / -L in bash.
After a signature edit the harness appends graph impact to that command's output.
```

La frase "output over 16 KB is cut" se reemplaza por la frase real antes del
gate (ver arriba).

### Fase 5 · Post-proceso Grepy en el arnés

Un solo punto, `finishGrepyOutput`, en `app.zig`, después de ejecutar cada
acción Grepy, sola o en grupo:

- La lógica es pura, en `grepy.zig`: `postPlan(meta, rc, text, freshness) →
  {retry, followup, note, shape}`.
- La acción lleva `grepy_meta` (modo, op, motor, query, path, flags), un
  campo aditivo que llena el parser.
- Los follow-ups corren después del grupo, en serie; cuestan unos 20 ms
  cada uno.

| Caso | Disparador | Qué hace |
|---|---|---|
| exact | siempre | `budgetLines`, y `shapeRgJson` con multiline (fase 3) |
| concept semble | siempre | brg: parsea el JSON de semble, aplica post-filtros de `path`/`file_type`, corre la ventana `rg` en los 5 mejores archivos e imprime `path:WS-WE CS-CE` |
| Grafo vacío | callers/impact con 0 dependientes o "not found" | `rg -c -w` del nombre + nota. Con codegraph "not found" y cbm indexado, se le pregunta a cbm |
| Lock ajeno | `locked by another process` / `LOCK.BUSY` | Reintento con backoff hasta 20 s; si no, nota clara |
| Fuera de la raíz | C10 | Nota |
| Índice refrescándose | el worker de la fase 6 tiene trabajo pendiente para ese motor | Nota con los archivos sucios (hasta 5 + conteo): «index refreshing; results for these files may be outdated; exact reads current files» |

- Tests:
  - unit: `postPlan` como tabla y brg con JSON de semble guardado;
  - integration: la TUI con fakes para cada caso;
  - e2e: graph con 0 callers trae en la observación el conteo de exact.

### Fase 6 · Ciclo de vida de los índices (preguntas 1 y 2)

**6a · Estado real (puro, `src/miniswe/grepy_state.zig`, nuevo).**

- `parseStatusJson` lee `codegraph status --json` (`initialized`,
  `fileCount`, `nodeCount`, `pendingChanges`, `index.state`,
  `index.pendingRefs`, `index.reindexRecommended`). Si no es JSON, cae al
  parser de texto actual (contrato intacto).
- `Health = { ready, stale, partial, missing, corrupt, no_symbols,
  unreadable, busy }` por motor:
  - **codegraph:**
    - `partial` = `state != complete` o `pendingRefs > 0`;
    - `stale` = `pendingChanges > 0`;
    - `busy` = existe `.codegraph/codegraph.lock` o vive el pid de
      `.codegraph/daemon.pid` (otro escritor: no se toca, solo se consulta);
    - `corrupt` = "not a SQLite database" o "malformed";
    - `unreadable` = timeout o salida vacía;
    - `no_symbols` = 0 nodos con `state: complete`.
  - **semble:** `missing` si no existe `<cache>/<sha256(realpath)>/index/
    metadata.json`. Si no, `ready`: se refresca solo en cada llamada. Una
    huella git (HEAD + `git status --porcelain -uall` + mtimes, 0.15 s en el
    monorepo) decide si conviene precalentarlo en segundo plano.
  - **cbm:** huella git guardada al indexar; distinta = `stale`.
  - **zg (respaldo):** se lee tal cual, sin refrescarlo.
- Lo único que bloquea al arrancar: `status --json` (0.6–3.1 s) más la
  huella (0.15 s).

**6b · Indexador de fondo, único escritor (`src/miniswe/grepy_indexer.zig`,
nuevo).**

- Planificador puro `planSteps(health…) → []Step`:
  - semble `missing` → build (`semble search 'warm up' ROOT -k 1`); huella
    cambiada → precalentar;
  - codegraph `missing` → `init -y`; `partial`/`stale` → `sync -q`;
    `corrupt` → mover la db a un lado e `init`; `busy` → nada (esperar al
    otro);
  - cbm `missing`/`stale` → `index_repository`.
- Orden: semble primero (28–59 s; concept listo en menos de un minuto),
  después cbm (segundos en Zig/Rust) y al final codegraph (que deja leer
  mientras sincroniza). Todo en serie, por la Air sin ventilador.
- Hilo propio, como el patrón de `usage.zig`/`PersistJob`.
  - Cada paso usa `procrun.runSessionAbortable` bajo `nice -n 10`, con
    `DO_NOT_TRACK=1` y tope de 1 h. Se acaba el SIGKILL de 60 s y de 900 s.
  - Al salir de Thrifty: abort → TERM → gracia → KILL. Lo que quede a medias
    lo detecta 6a en la próxima sesión y se repara.
- Un solo escritor entre sesiones: `flock` no bloqueante en
  `<cache de Thrifty>/locks/<sha256(root)>.lock`. Si otra sesión lo tiene,
  esta no escribe, y las notas dicen «refreshing in another session».
- Sync contra rebuild: siempre `sync -q`. El rebuild en sombra (`.codegraph-
  shadow` + rename) gana arriba de ~1 500 archivos, pero exige ~5 GB de RAM
  libre. Queda documentado como optimización futura.
- semble: máximo 2 procesos concurrentes (~1 GB cada uno). Un concept que
  llega con el build inicial en curso espera hasta 20 s; si no alcanza,
  responde con el respaldo:
  - el índice zg viejo, si existe, con nota;
  - si no, la ventana `rg` de brg sobre todo el repo, con la nota «semantic
    index building (~N s); showing text matches».

**6c · Arranque (`mini_tui.zig`).**

1. **Binarios.**
   - rg, obligatorio.
   - concept: semble si `uv` está en PATH, con [Y/n] o `--yolo`, instalado
     en `~/.thrifty/tools/`; si no, zg por npm, como hoy.
   - graph: codegraph por npm, como hoy.
   - cbm, solo si `git ls-files` cuenta `.zig`/`.rs`. Se instala desde el
     release fijado 0.12.1 con su sha256 en `~/.thrifty/tools/cbm`, sin
     instalador que toque configs de otros clientes, y con [Y/n] o
     `--yolo`.
   - Si el usuario rechaza, no se indexa nada (P7).
2. **Detección 6a** (≤3 s).
3. **Decisión:**
   - **Sin índices (primera vez).**
     - Aviso honesto con el conteo de `git ls-files`: «~16k files: Grepy
       builds its indexes in the background (concept ~1 min, graph ~4
       min); exact and filename work now».
     - El `.gitignore` y `.git/info/exclude` se escriben **antes** (P4).
     - Se arranca de inmediato, con 6b en marcha.
   - **Viejos o parciales.** Una línea («Grepy: refreshing 4,384 changed
     files in the background») y 6b.
   - **Al día.** Nada más.
   - **Corrupto.** Reconstrucción de fondo con aviso (P5).
   - **Sin símbolos para codegraph** (Zig, YAML puro). Grepy arranca. graph
     va a cbm si indexó nodos; si no, contesta «no code graph for this
     language; use exact».
4. **Fatal** solo si falta rg o si un binario no quedó instalado.

- `findGrepyRoot` se acota al toplevel de git y nunca pasa de `$HOME` (P8).
- Los errores de status se reportan como lo que son (P6).
- `ensureIndex` y su rama muerta se reemplazan por 6b.

**6d · Frescura dentro de la sesión.**

- Bandera sucia que encola en 6b un refresco coalescido al terminar el paso
  (como mucho, uno corriendo y uno en cola):
  - cualquier `edit_watch.Change`;
  - cualquier acción no-lectura (`isReadOnlyAction == false`);
  - en cada turno del usuario, si cambió la huella git (0.15 s).
- El sync síncrono del radio (`app.zig:3636`) pasa a ser este kick (R3).
- El radio sigue consultando el índice de antes de la edición, que es lo que
  se quiere.
- semble no necesita kick para estar correcto (se refresca al consultar).
  Se precalienta en segundo plano solo para que la siguiente llamada sea
  rápida.

- Tests:
  - unit:
    - `parseStatusJson` con salidas reales: fresco, 4 384 pendientes, init
      matado con 967k refs, "Not initialized", base corrupta;
    - `planSteps` como tabla completa;
    - huella y cache key de semble;
    - backoff del lock;
    - coalescencia de la bandera sucia.
  - integration: el indexador con fakes de codegraph, semble y cbm que
    tardan, se matan y dejan estados parciales.
    - Matar a media corrida → la siguiente detección da `partial` → se
      repara.
    - Dos indexadores sobre la misma raíz → uno solo escribe.
    - Un concept durante el build → espera, y luego respaldo con nota.
  - e2e (PTY, binario construido):
    - primera vez sin índices: arranca al instante, concept contesta
      "building" y después resultados;
    - reinicio sin cambios: ninguna escritura;
    - reinicio tras un "pull" simulado: refresco de fondo y nota en graph;
    - repo Zig: arranca con Grepy y graph por cbm;
    - base corrupta: arranca y reconstruye.

### Fase 7 · Radio post-edición (R1–R4)

- `definitionName` extendido, con tests de tabla:
  - las líneas reales de las 16 ediciones minadas (las 11 perdidas deben
    detectarse);
  - negativos: llamadas, `if (`, JSX.
- `edit_watch.capture`, con la regla de base efectiva (R2). Test de
  integración con `cd src-tauri && sed -i … src/x.rs` y un `src/` frontal
  existente.
- El sync va a la bandera sucia (R3).
- `.zig`/`.rs` usan la consulta de callers de cbm (R4).
- Un «No other code calls it» en Rust o en un símbolo exportado pasa por el
  cross-check exact de la fase 5 antes de afirmarse.

### Fase 8 · Motores nuevos

**8a · semble como motor de concept.**

- `buildCommandWith(alloc, args, .{ .concept = .semble, … })` arma:

  ```
  SEMBLE_CACHE_LOCATION=<cache>/semble HF_HOME=<cache>/hf HF_HUB_OFFLINE=1 HF_HUB_DISABLE_TELEMETRY=1 TOKENIZERS_PARALLELISM=false <tools>/bin/semble search '<q>' '<root>' -k 30 --format json --max-snippet-lines 0
  ```

  - Con `path` o `file_type` usa `-k 100` y post-filtra. Nunca se pasa una
    sub-ruta, porque eso crea otro índice.
  - `HF_HUB_OFFLINE=1` solo con el modelo ya presente.
- `buildCommand` sin opciones sigue siendo zg (contrato intacto). El parser
  recibe el motor por `ParseOptions`.
- brg va en el post-proceso (fase 5). Etiqueta: `concept '<q>'`, igual que
  hoy.
- Tests:
  - unit: comando, cache key y brg;
  - integration: semble fake con JSON real;
  - e2e: una sesión con semble fake da la salida brg.
  - Verificación en vivo con el semble real sobre clones scratch: oxi-gui,
    el monorepo y Thrifty, repitiendo el banco de concept con la ruta del
    arnés.

**8b · cbm como motor de graph para Zig y Rust.**

- Ruteo determinista:
  - primario = cbm si `N(.zig + .rs) ≥ N(ts/js/vue)` o si codegraph tiene 0
    nodos;
  - por llamada: un `path` `.zig`/`.rs` → cbm; uno TS/JS/Vue → codegraph;
  - codegraph "not found" con cbm indexado → se le pregunta a cbm.
- Comandos, con `CBM_CACHE_DIR` propio, `DO_NOT_TRACK=1` y un puerto de UI
  fijado una vez en su config, con watcher y auto_watch apagados:
  - callers y callees: `query_graph` con Cypher;
  - node: `get_code_snippet --include-neighbors`;
  - affected: `detect_changes --scope impact --since HEAD --depth 3`;
  - impact depth 1 = callers.
  - En los literales Cypher se escapan `\` y `'`, y después se cita para
    shell.
- La salida JSON de cbm se formatea en Zig con la misma forma de texto que
  codegraph (`name file:line`), así que el modelo ve un solo formato.
- Sin daemon por defecto (0.65–0.98 s por llamada). Medir el daemon por
  sesión, que daría 0.4 s pero exige `daemon stop` al salir.
- Tests:
  - unit: Cypher, escapes, ruteo y formateo con filas reales;
  - integration: cbm fake;
  - e2e: un repo Zig de juguete con graph callers y el radio tras editar
    una firma.
  - En vivo: el banco de graph (`run_graph.py`) con la ruta del arnés sobre
    thrifty y oxi-gui.

### Fase 9 · Verificación final

- `zig build test` completo (unit + integration + e2e). Se reportan los
  números tal cual, con las fallas que haya.
- En vivo, siempre con el binario construido en `zig-out`, nunca con
  `~/.local/bin/thrifty`:
  - A/B GLM con el request recapturado (fase 4);
  - PTY sobre clones scratch:
    - primera vez;
    - reinicio sin cambios;
    - reinicio tras un pull de ~3k archivos en el clon del monorepo
      (arranque ≤3 s y refresco de fondo medidos);
    - Zig;
    - Ctrl-C durante el build y reinicio.

### Fase 10 · Documentación

- Bitácora y "Estado actual" en `Grepy.md`, con la "Descripción vigente"
  sincronizada.
- Entradas #43+ en `contratos_violados_autorizados.md`.
- `INSTALLATION.md`, para semble y cbm.
- La memoria del proyecto.
- La sección 9 de este plan.

---

## 8. Cómo medir el éxito

| Pregunta | Criterio |
|---|---|
| 1 | Un build interrumpido nunca se acepta: la detección lo da `partial` y se repara solo. El primer arranque no bloquea en repos grandes y el aviso dice la verdad. Zig tiene Grepy con graph |
| 2 | Tras un pull, la primera sesión lo detecta en ≤3 s y refresca en segundo plano. concept está fresco por diseño. Ningún resultado de graph sobre archivos cambiados sale sin nota. Editar o hacer checkout dentro de la sesión marca sucio y refresca |
| 3 | Cada motor integrado reproduce en la ruta del arnés lo que ganó en el banco (concept: MRR/R@1 ≥ zg; graph Zig/Rust: F1 ≥ el de la sección 3.2). Si no, se queda el anterior |
| 4 | v6d ≥ la actual en todos los grupos del held-out; modo explícito ≥ 95 %; tareas de forma ≥ `C+R3`; cero comandos rechazados por codegraph; vetos parciales: cero respuestas enteras tiradas |

---

## 9. Ejecución (2026-11-01)

La implementación arrancó cuando lo pidió el usuario («ADELANTE CON LA
IMPLEMENTACION»), sin esperar el resto del sleep de 2 h. El otro agente del
worktree seguía en el render de respuestas, en otros archivos.

### 9.1 Qué se implementó

Las 10 fases del §7. Los módulos nuevos están en `src/miniswe/`:

| Módulo | Qué hace |
|---|---|
| `grepy_state.zig` | Salud real (`codegraph status --json` → ready/stale/partial/missing/corrupt/no_symbols/busy), huella git, estampas, clave del índice de semble, conteo de lenguajes y aviso honesto |
| `grepy_indexer.zig` | Único escritor en segundo plano: planificador puro, hilo con `nice`, `flock` por raíz, refresco coalescido, huella cada 30 s y abort al salir |
| `grepy_setup.zig` | Arranque: instala semble (uv) y cbm (release + sha256) con [Y/n], detecta en ≤3 s, construye bloqueando solo en repos de ≤3 000 archivos y agrega exclusiones git |
| `grepy_runtime.zig` | Lo listo ahora, lo sucio y lo que se refresca; lo leen el parser y la TUI |
| `grepy_shape.zig` | Post-proceso puro: presupuesto de exact, `rg --json`, brg, "nada" del grafo, contraste con exact, frescura |
| `grepy_cbm.zig` | Comandos Cypher de cbm, tablas y ambigüedades con la forma de codegraph, y el radio de Zig/Rust |

Cambios aditivos en los módulos existentes:

- `grepy.zig`: `buildCommandWith`, flags por op, arreglos de exact y zg,
  semble, respaldo de concept, ruteo, entidades y exenciones del veto.
- `actions_toolcall.zig`: v6d, `grepy_meta` y veto parcial.
- `app.zig`: `finishGrepyOutput`, acciones `rejected`, marca de sucio y
  kick, radio por cbm.
- `edit_radius.zig` y `edit_watch.zig`: arreglos R1–R4.
- `mini_tui.zig`: gate nuevo, `DO_NOT_TRACK` y `MSWEA_GREPY_ENGINES=classic`.

Dos decisiones salieron de los tests de la propia implementación:

- **Repos chicos (≤3 000 archivos):** el primer build sigue siendo
  bloqueante, de segundos. Así la primera pregunta ya encuentra el índice,
  como exige el e2e del radio.
- **`git ls-files --cached --others --exclude-standard`, con `rg --files`
  de respaldo:** `git ls-files` a secas no ve archivos sin trackear, y
  dentro de una carpeta que el git de fuera ignora lista vacío.

### 9.2 Contratos

Cinco entradas firmadas en `contratos_violados_autorizados.md`:

| # | Qué cambió |
|---|---|
| #43 | `impact` sin `--limit` |
| #44 | `filename` con tipo |
| #45 | Schema y descripción v6d, en el unit `grepy-graph` y en el integration `tui-system-prompt` |
| #46 | `MSWEA_GREPY_ENGINES=classic` en el e2e del radio |
| #47 | cbm `affected` con el archivo pedido, en el unit `grepy-shape` (§9.7) |

Tests nuevos, con sus conteos finales (después de la auditoría y de los
pendientes de §9.7; entre paréntesis, los de antes de §9.7):

| Nivel | Contrato | Tests |
|---|---|---|
| unit | `grepy-commands` | 25 (23) |
| unit | `grepy-shape` | 25 (22) |
| unit | `grepy-radius` | 13 (9) |
| unit | `grepy-lifecycle` | 23 (21) |
| integration | `grepy-v2` (rg, codegraph, semble y cbm falsos) | 13 (12) |
| e2e | `grepy-lifecycle` (PTY; la de cbm real se salta sin cbm) | 5 (4) |

El resultado de la suite completa está en §9.5.

### 9.3 Verificación en vivo, con los motores reales

Binario construido (`zig-out/bin/mini-tui`), PTY y un servidor de modelo
falso (sin llamadas a LLM), sobre clones scratch frescos con un HOME aislado.

| Escenario | Resultado |
|---|---|
| oxi-gui (278 archivos), primera vez | Build bloqueante de los tres motores en 17.8 s, con «✓ Grepy index ready · 17.8s» |
| concept (semble + brg) | 1.º `src/secrets.rs:157-171`, justo donde se cargan los secretos del keychain; 542 caracteres |
| graph callers `load_unified` con `path` `.rs` (cbm) | Los 9 callers reales con archivo y línea |
| exact multiline `load_unified\(\s*\)` | Una línea por match, definición incluida |
| exact `isEnabled(` | «not a valid regex (error: unclosed group); searched it as literal text» |
| `grep -rn` en bash en la misma respuesta | Solo ese call vetado; los otros 5 corrieron (2 requests en total) |
| Reinicio sin cambios | TUI lista en 1.2 s, sin reconstruir nada |
| "Pull" de 207 archivos (checkout 30 commits atrás) | TUI lista en 0.93 s con «the code graph has 207 changed files since its last index; refreshing in the background». Con la sesión viva 60 s: codegraph quedó con 0 pendientes, state complete y 0 refs, y las estampas de semble y cbm se actualizaron |
| Thrifty (Zig, 478 archivos), primera vez | Antes Thrifty no arrancaba aquí. Ahora: build en 14.3 s; callers de `summarizeWithChanges` por cbm, correctos; concept sobre Zig; "nada" contrastado con exact |
| Zig: `node parseMode` con `path` | Elige la definición de ese archivo (había 2) |
| Zig: cambiar la firma de `displayLabel` | `<edit_radius>` con los 5 dependientes reales en 3 archivos, vía cbm |

**Repetición con el binario final** (después de los arreglos de la
auditoría, como pidió el revisor E). Se usó un HOME aislado nuevo y clones
scratch nuevos, así que todo se construyó desde cero.

| Escenario | Resultado final | Contra la corrida de arriba |
|---|---|---|
| oxi-gui, primera vez | «✓ Grepy index ready · 6.5s» (TUI a los 7.5 s) | Las 6 observaciones son idénticas byte a byte. El tiempo bajó porque la caché de HF ya estaba y la máquina iba sin el gate en paralelo |
| oxi-gui, reinicio sin cambios | TUI lista en 0.86 s, sin reconstruir | = |
| oxi-gui, checkout 30 commits atrás (222 archivos en `git diff`, 207 pendientes de codegraph) | TUI lista en 0.90 s con el aviso de 207. La observación de graph trae la nota de frescura. Con la sesión viva 60 s: 0 pendientes, state complete, estampas al día | La nota decía «208 files»: sumaba el +1 de cbm viejo encima de los 207 de codegraph. Se corrigió con `grepy_setup.startupStaleCount` y su test. Vuelta al commit original con el binario corregido: aviso y nota dicen 207, y el refresco de fondo termina en 0 pendientes |
| Thrifty, primera vez | «✓ Grepy index ready · 6.9s». callers de `summarizeWithChanges` por cbm: 4, correctos. "Nada" contrastado con exact | = |
| Thrifty: `node parseMode` **sin** `path` (2 definiciones) | «2 definitions are named parseMode: src/miniswe/grepy.zig, src/miniswe/models/cache_control.zig. Call graph node again with path = …» | Antes llegaba al modelo el JSON crudo de cbm (`{"status":"ambiguous",…}`) |
| Thrifty: `node parseMode` con `path` | La definición de ese archivo | = (cambia solo el hash del proyecto) |
| Thrifty: cambiar la firma de `displayLabel` | `<edit_radius>` con los 5 dependientes en 3 archivos, ahora con la línea de la definición (`grepy.zig:567`) | Solo se agrega `:567` |

### 9.4 Gate final de la descripción (GLM con el request real)

Lo exigía §7 fase 4: repetir el gate de exact-shaping con la frase de
truncado real. Mismas 12 tareas, 5 muestras por celda, ejecutadas sobre los
mirrors y puntuadas dentro de lo que el modelo ve.

Aclaración de la auditoría: la puntuación usó la simulación en Python del
harness de exact-shaping, no la ruta en Zig:
- presupuesto de 9 000 caracteres;
- líneas sin agrupar;
- un port del `buildCommand` viejo.

El presupuesto real (`budgetLines`) es de 9 500 code points agrupados por
archivo. V6R se midió en esas 12 tareas; el held-out de `grepy_eval.py` no se
repitió con el texto final. El +18 pp de la primera llamada es de v6d sobre
70 × 6 escenarios.

| Brazo | Recall en tareas de forma (7) | Precisión | Recall en el monorepo TS/Vue | Controles (primera llamada ideal) | multiline usado |
|---|---|---|---|---|---|
| C (descripción anterior, salida de hoy) | 0.084 | 0.60 | 0.020 | 20/25 | 0 |
| V6F (v6d con la frase de truncado corregida) | 0.103 (+0.02, n.s.) | 0.57 | 0.057 | 24/25 | 22/35 |
| **V6R** (v6d + la frase completa de multiline de R3, con el corte real) | **0.253** (+0.17 [+0.06, +0.27]) | **0.995** (+0.44 [+0.27, +0.60]) | **0.259** (+0.24 [+0.11, +0.37]) | **25/25** | 27/35 |

- v6d había comprimido la frase de multiline y perdió dos piezas: «so the
  matches are the answer» y «each match prints as one line». Sin ellas, la
  ganancia de exact-shaping no se reproducía.
- Se integró **V6R**, que cuesta +40 tokens sobre v6d. Se comprobó que la
  descripción y el schema que manda el binario construido son idénticos,
  byte a byte, al texto medido.

### 9.5 Suite completa

Final, después de la auditoría y de la repetición en vivo:
- `zig build test`: 381 de 381 pasos y exit 0.
  - Primera corrida tras la auditoría: 3 935 de 3 936 tests (1 skip),
    4:24 min.
  - Tras las dos e2e nuevas y `startupStaleCount`, se re-ejecutaron
    1 459 de 1 460 (1 skip), en 4:25 min. El resto salió de la caché de
    Zig: los binarios a los que el cambio no llega quedan idénticos, y Zig
    solo cachea corridas que pasaron.
- Ninguna falla, tampoco las dos de tiempo de la corrida de abajo. Esta vez
  no había un gate en paralelo.

Corrida anterior (antes de la auditoría):

- `zig build test`: 3 911 de 3 914; 1 skip y 2 fallas, las dos tests de
  tiempo bajo carga (con el gate de GLM corriendo en paralelo):
  - «espera por evento… sin el sueño fijo de 20 ms», de multitask;
  - «long lines … render in linear time», del render de respuestas del otro
    agente.
- Repetidos aislados pasan: 2 547 de 2 547.
- Ninguna falla es de Grepy.
- El binario diario (`~/.local/bin/thrifty` → `zig-out/thrifty/bin/thrifty`)
  no se reconstruyó. Para usar Grepy v2: `zig build install:thrifty`.

### 9.6 Auditoría adversarial (2026-11-01)

Hubo 5 revisores independientes, cada uno con el código y sin las
conclusiones del autor, y con la instrucción de refutar con reproducciones.
Usaron rg 15, codegraph 1.6.2, semble 0.7.1 y cbm 0.12.1 reales, el binario
construido y escaneos de los corpus.

| Revisor | Fases | Hallazgos |
|---|---|---|
| A | 2–4: comandos, schema, veto | 2 altos, 8 medios, 8 bajos |
| B | 5: post-proceso | 1 crítico, 2 altos, 7 medios, 6 bajos |
| C | 1 y 6: ciclo de vida | 2 altos, 7 medios, 8 bajos |
| D | 7: radio | 2 altos, 4 medios, 4 bajos |
| E | 9–10: afirmaciones, tests, contratos | 3 altos, 6 medios, la lista de lo prometido que faltaba |

Corregido, cada cosa con su test:

- **Crítico, regresión.** Los agentes batch e interactivo ejecutaban el call
  vetado, porque no conocen `rejected`. Ahora el veto parcial solo se activa
  con `ParseOptions.partial_veto`, que la TUI enciende cuando tiene runtime.
  Fuera de la TUI, la respuesta entera es FormatError, como antes.
- **Crítico.** `budgetLines` partía las líneas de rg por el primer `:N:`.
  Una ruta con fechas o una línea con `n-1-i` perdían salida y el pie
  mentía.
  - Con shaping, rg corre con `-H --null` y el arnés separa la ruta por NUL
    (que vuelve a ser `:` antes del modelo).
  - Los grupos se indexan con hashmap; antes era cuadrático: 15k archivos
    tardaban 4.8 s en el hilo de la TUI.
  - El tope es también en bytes (14 500).
  - Las listas van a su camino propio.
- **Frescura (H1).** La nota nunca salía tras un pull o un checkout:
  `markDirtyUnnamed(0)` sumaba 0, y el arranque no marcaba sucio un índice
  viejo. Ahora cuenta como mínimo 1. El arranque marca los pendientes de
  codegraph, y un kick sin rutas compara la huella antes de refrescar.
- **Radio.**
  - cbm sin filas inventaba «No other code calls it». Ahora consulta si la
    definición existe y, si no, calla.
  - Filtra por la línea de la definición (los homónimos del mismo archivo ya
    no se mezclan) y excluye la recursión.
  - El indexador ya no arranca un paso mientras corre un comando de la
    sesión (`foreground`), así el radio lee el índice de antes.
  - El cuerpo de una arrow ya no cuenta como firma: la ventana se corta en
    `=>`.
  - `arrowName` exige `(...) =>`.
  - `methodName` ignora JSDoc y `export default f(`.
  - `edit_watch` resuelve cada ruta con la carpeta vigente en su posición
    (`cd -`, `cd a && cd b`, heredocs, la ruta presente en las dos bases).
  - «No other code calls it» se contrasta con exact.
- **Ciclo de vida.**
  - Un `codegraph.lock` con pid muerto ya no se toma por otro escritor, y se
    borra.
  - Los pasos devuelven ok, falló o se saltó. Lo saltado por un lock ajeno
    se reintenta cada 30 s; lo fallado, en el primer refresco. Lo sucio solo
    se limpia si todo salió bien.
  - Un motor que no quedó listo se vuelve a planear desde su status.
  - La corrupción se detecta también en la salida de init y sync, y escala a
    reconstrucción.
  - Un "malformed" dentro de una ruta del JSON ya no es corrupción.
  - `reindexRecommended` ya no deja el grafo viejo para siempre.
  - La huella usa `git status -z` relativo al toplevel, sigue en repos sin
    commits y tiene un respaldo fuera de git. Las estampas se toman antes del
    paso.
  - Lo escrito durante el primer build dispara un refresco al terminar.
  - El lock del indexador lleva `CLOEXEC`.
  - La instalación de cbm es atómica (carpeta temporal + `mv`).
  - Un timeout al listar cuenta como repo grande.
  - El refresco de semble va con `HF_HUB_OFFLINE`.
  - `.git/info/exclude` se resuelve con `git rev-parse --git-path`
    (worktrees).
  - El HOME y `/` no se indexan.
  - El pid de `daemon.pid` se lee como JSON.
  - Con el status ilegible, el grafo se usa tal cual.
- **Veto.**
  - El patrón de `git grep` nunca cuenta como revisión.
  - Hay opciones por herramienta (`-E` y `-r` de grep sin argumento) y
    formas pegadas.
  - Un ancestro de la raíz cuenta como dentro, con mayúsculas plegadas en
    macOS.
  - Cada comando simple pasa por el escáner viejo, y `sudo -E grep` o
    `nice -n 5 grep` también se ven.
- **Comandos.**
  - `./` se normaliza (en zg, codegraph y cbm).
  - `include` y `path` van en un solo `-g` de zg.
  - Look-around y backreferences se reintentan con `-P`.
  - Un salto de línea crudo activa `-U`, también con `-F`.
  - Los tipos que rg no conoce pasan a `*.ext`, con alias.
  - Un `filename` con metacaracteres de glob o `/` usa el filtro regex.
  - `./node_modules` se respeta.
  - Un NUL en el query es error.
  - `"true"`, `5.0` y `"5"` se aceptan.
- **Auto.** Las señales débiles se acotaron: palabra clave + palabra
  inglesa, `[WIP]`, `etc.?`, `Note: …`, `@deprecated`, comas, y `context: 0`
  como default repetido.
- **Post-proceso.**
  - Arena por llamada; antes cada llamada dejaba memoria colgada.
  - El reintento por lock solo aplica a grafo y concept, con rc distinto de
    0 y el aviso al inicio.
  - El filtro de semble resuelve rutas absolutas y `..`.
  - El contraste con exact corre desde la raíz, resta la definición, calla
    ante Esc o error y dice «40+».
  - El respaldo a cbm se ancla en la primera línea de codegraph.
  - El impact con varias definiciones ya no da "nada".
  - cbm dice «showing N of M» cuando corta.
  - Toda salida de graph pasa por el presupuesto.
  - `pickByPath` respeta la carpeta.
  - Los globs de concept admiten `{a,b}`, `[..]` y `**/`, y los tipos de rg
    traen sus extensiones.
  - El JSON con rutas no UTF-8 ya no rompe.
- **semble.** Como mucho 2 procesos por grupo paralelo, porque cada uno pesa
  ~1 GB.
- **Tests nuevos para lo que no tenía ninguno (H2).** El integration
  `grepy-v2` ahora cubre, con un cbm falso que imprime las tablas reales:
  - callers de cbm;
  - node ambiguo con y sin `path`;
  - el respaldo codegraph→cbm;
  - el reintento por lock;
  - la marca de sucio con su kick;
  - el radio de Rust por cbm, con y sin filas.

Corrección a lo que decía §7. Con un veto parcial, el call vetado no entra a
un grupo paralelo: `isReadOnlyAction(rejected) = false`, así que se responde
solo, sin ejecutar nada, y parte el grupo de lecturas. Es correcto, pero
cuesta algo de paralelismo.

Queda pendiente, con dueño en `Grepy.md` (lo que se cerró después está en
§9.7):

- cbm `affected` ignora el archivo que pide el modelo (corre `detect_changes
  --since HEAD`).
- `--` antes de las rutas en `filename` y en codegraph `affected`. Se
  verificó que no ejecuta código.
- Definiciones que el radio aún no ve:
  - interfaces y métodos abstractos (`;`);
  - arrows de clase sin modificador;
  - parámetros multilínea de arrows;
  - `#private`.
- El pool de 16 grupos vivos de procrun, que puede llenarse con un grupo
  paralelo de 8 más el indexador.
- Las e2e de "concept building → resultados" y de Zig con cbm real. Están
  cubiertas en unit e integration, y Zig con cbm real se verificó en vivo
  (§9.3). La e2e de base corrupta ya existe: se mueve a un lado y se
  reconstruye. La e2e del índice viejo ya exige la nota de frescura en lo
  que recibe el modelo.
- La espera de hasta 20 s de concept durante el primer build. Hoy responde
  de inmediato con los archivos que más mencionan las palabras.
- La huella por turno: hoy es un poll de 30 s y un refresco como mucho cada
  3 min, más el kick de cada escritura.
- El reintento de lock es de 2 × 3 s, no de 20 s.
- `postPlan` no existe como función pura: la lógica vive en
  `finishGrepyOutput`.
- El `search_template` del YAML builtin (ver Pendientes de `Grepy.md`).

### 9.7 Pendientes cerrados (2026-11-01, segunda tanda)

Orden del usuario: «termina pues los pendientes», sobre la lista de §9.6.
Todo con tests en los tres niveles donde aplica y verificado en vivo con
los motores reales (binario `zig-out/bin/mini-tui`, PTY, modelo falso,
clones scratch y HOME aislado).

**1. cbm `affected` ya usa el archivo pedido.** Antes corría
`detect_changes --since HEAD`, que ignoraba el archivo.
- Ahora es `query_graph` con `MATCH (c)-[:CALLS*1..3]->(f)` sobre el
  archivo (y sobre `path`, si es otro), sin contar los propios archivos.
- El arnés separa los archivos de tests por ruta (`tests/`, `__tests__/`,
  `tests.rs`, `*_test.*`, `*.spec.*`…) y avisa si el archivo trae tests
  adentro (`test "…" {` en Zig; `#[test]` o `#[cfg(test)]` en Rust).
- Un archivo que cbm no tiene lo dice, en vez de responder "nada".
- cbm corta los recorridos largos (`truncation_reason: engine_limit`,
  `total_relation: gte`). Antes eso salía como «returned 83 of 83»; ahora
  dice que el recorrido se cortó y puede haber más. Lo mismo en callers.
- En vivo:
  - oxi, `src/secrets.rs`: 5 archivos de test, el aviso de los tests
    internos y 78 dependientes nombrados de a 15. Con codegraph eran 62
    archivos de test: Pendientes #8 de `Grepy.md` queda cerrado.
  - Thrifty, `src/miniswe/grepy.zig`: 10 archivos de test y 4
    dependientes. Un archivo inexistente: «is not in the code graph».
- Contrato #47 (la aserción vieja fijaba `detect_changes`).

**2. `--` antes de las rutas.** En `filename` (las dos ramas) y en
codegraph `affected`, cuando cualquiera de las rutas empieza con `-`. Los
comandos de siempre no cambian. Se probó en un shell real con una carpeta
`-dir` (antes rg la leía como flag).

**3. El radio ve las definiciones que faltaban.**
- Miembros de interface, métodos abstractos y sobrecargas: `charge(a:
  number): Promise<void>;`, `refund?(id): void;`, `abstract settle(): void;`.
  `foo(bar);` sigue siendo una llamada.
- Arrows de clase sin modificador: `handle = (e) => {`. Una línea que
  termina en `,` (default de parámetro, propiedad) no cuenta, ni
  `x = y => …` sin paréntesis.
- `#privados`: codegraph los nombra con el `#` (`#fee`), y así se pasan.
- Arrows con parámetros en varias líneas. Se une la ventana hasta el
  primer `=>` y se valida como una arrow de una línea, así que
  `const view = (\n  <div/>\n);` no cuenta.
- En vivo con codegraph 1.6.2 real, sobre un proyecto TS: cambiar la firma
  de `charge` (miembro de interface) lista `useAll:27`, y la de `#fee`
  lista `total:18, handle:12`.

**4. Tabla de limpieza de procrun: 16 → 64 lugares** (~100 B cada uno).
- Hay un contador `unregisteredSessionCount` de comandos que no cupieron,
  que debe quedar en 0.
- Un assert de comptime exige lugar para dos grupos llenos más el indexador.
- El test corre 20 comandos vivos a la vez y verifica que todos queden
  anotados.

**5. e2e de Zig con codebase-memory-mcp real** (`e2e:grepy-lifecycle`, test 5).
- Repo Zig con `src/store.zig` (con un test interno), `src/app.zig` y
  `tests/store_test.zig`. callers y affected llegan al modelo con la forma
  de codegraph.
- Usa el cbm de `~/.thrifty/tools/cbm-0.12.1` o el de `THRIFTY_E2E_CBM`, y
  se salta si no hay ninguno.
- Se corrió con el cbm real del HOME scratch: 5 de 5.

La e2e encontró un error real. Un repo Zig chico que ya tenía índice de zg
(el caso de quien actualiza Thrifty) construía cbm en segundo plano y sin
aviso, y la primera pregunta de graph recibía «still being built». El build
bloqueante solo corría cuando faltaba todo o faltaba codegraph.
- Ahora `grepy_indexer.splitPlan` parte el plan. Lo que falta (un motor
  sin índice) se construye antes de abrir la TUI en un repo chico; lo viejo
  se refresca después, en segundo plano, con su nota de frescura intacta.
- En un repo grande, un motor nuevo se anuncia: «building the code graph
  for Zig/Rust in the background».

**6. Held-out de `grepy_eval.py` con el texto V6R.**
- Montaje:
  - 20 escenarios held-out (13 viejos y 7 nuevos), 6 muestras, glm-5.3-flash
    y el request capturado de siempre;
  - V6R y v6d en la misma cola barajada;
  - el brazo `v6r` reproduce, byte a byte, el tool del binario final.
- 240 llamadas, 0 errores.

| Brazo | Estricto | Leniente | Tokens del request (mediana) |
|---|---|---|---|
| **V6R** (hoy) | **0.800** | **0.892** | 1 373 |
| v6d (hoy, misma cola) | 0.783 | 0.875 | 1 324 |
| v6d (pC, 2026-10-31) | 0.783 | 0.875 | 1 324 |
| v6d_r2 (pE, 2026-10-31) | 0.708 | 0.833 | 1 324 |
| Descripción original | 0.667 | 0.800 | 1 114 |

- V6R contra v6d: +0.017 [−0.05, +0.075]; 4 escenarios mejor y 1 peor
  (signo p = 0.38). No hay regresión.
- V6R contra la original: +0.133 [+0.033, +0.25] (7/1, p = 0.07).
- El escenario que bajó en estricto es HN1 («explícame cómo funciona
  backoff_delay», ideal `node`). V6R eligió `exact` 4 de 6 veces, y
  `exact` es aceptable para ese escenario: en leniente V6R va 5/6 y v6d
  4/6.
- Siguen en 0 para todos los brazos NH7 («¿qué pruebas cubren
  useIsMobileViewport?», va a exact o filename en vez de
  callers/affected) y NH5 (historia con `git log`).

**Suite completa tras esta tanda:**
- `zig build test`: 381 de 381 pasos, 3 965 de 3 967 tests y exit 0, en
  4:43 min.
- Hay 2 omitidos: el de siempre, y la e2e de cbm real, que se salta porque
  el HOME del usuario aún no tiene cbm.
- Con `THRIFTY_E2E_CBM` apuntando al cbm real del HOME scratch y el binario
  final, `e2e:grepy-lifecycle` da 5 de 5.
- El proceso auxiliar de cbm que deja la e2e se cierra solo en ~1 s.

**Sigue abierto** (no estaba en esta tanda):
- la e2e de "concept building → resultados" (cubierta en unit e
  integration; la de Zig con cbm real sí quedó);
- la espera de concept durante el primer build: ahora solo en repos
  grandes, porque en los chicos lo que falta se construye antes de abrir;
- llevar los harness de evaluación al repo;
- el `search_template` del YAML builtin;
- la huella por turno (poll de 30 s);
- el reintento de lock de 2 × 3 s;
- `postPlan` como función pura.

### 9.8 Todos los pendientes cerrados (2026-11-01, tercera tanda)

Orden del usuario: «HAZ LOS PENDIENTES no quiero nada pendiente». Esta tanda
cierra lo que quedaba en §9.6 y §9.7 y la lista de Pendientes de
`Grepy.md`. Las mediciones con modelo usaron solo glm-5.3-flash y el
request real; las sesiones corrieron en clones scratch con un HOME aislado.

**Mediciones**

| Qué | Resultado | Decisión |
|---|---|---|
| Versus Rust en un 2.º repo (70 archivos, 34 consultas, 87 filas) | Global: cbm 0.92, codegraph 0.83 (signo p = 0.0015). Callers con ruta: 0.95 contra 0.82. Callees: empate. Juntando oxi-gui, callers con ruta p = 0.0001, IC [+0.04, +0.19] | Una respuesta de codegraph con definiciones solo `(rust)` pasa a cbm (`postPlan.rust_via_cbm`) |
| `search_template` builtin (70 escenarios × 4 × 3 brazos, 840 llamadas, 0 errores) | Sin bloque 0.832; viejo 0.850; nuevo 0.850. Nuevo contra viejo: +0.000 [−0.036, +0.036] | El bloque nuevo, alineado con V6R (el viejo contradecía a la descripción) |
| Daemon de cbm | En frío 0.645 s, con daemon 0.387 s: −0.26 s por consulta. Sesiones reales: 2 consultas a cbm por sesión | No: ~0.5 s por sesión no pagan un proceso residente con un puerto abierto |
| 10 sesiones reales con GLM (5 en Thrifty, 5 en oxi) | 154 acciones, 100 Grepy (72 exact, 20 graph, 7 concept, 1 filename) y 0 búsquedas por bash | Ver abajo |

Lo que hace el modelo con cada salida, según las sesiones reales:
- **exact recortado (pie):** lee un archivo en 6 casos y afina con otra
  búsqueda en 4. El pie se usa.
- **concept:** en 4 de 7 la acción siguiente abre uno de los archivos que vio.
- **nodo ambiguo:** repite con `path` o pasa a exact.
- **affected:** lee el test que le dio.
- **radio:** apareció 2 veces.
  - En el rename, los 5 callers salieron como «updated in the same command».
  - En el cambio de firma, el modelo había corregido los 4 callers en el
    mismo comando, pero el radio decía «still use the old definition».
    Solo reconocía como corregido un rename (el nombre desaparece del
    archivo).
  - Ahora también cuenta como corregido un caller cuyas líneas de llamada
    ya no existen tal cual, y esos callers se listan aparte, bajo «Updated
    in the same command» (antes salían mezclados).

**Construido** (cada cosa con unit e integration, y e2e donde hay binario):

| Pendiente | Qué |
|---|---|
| Uso real (#1) | `~/.thrifty/cache/grepy/usage.jsonl`: una línea por llamada (modo, op, motor, tamaños, tipos de nota; sin consultas ni rutas), con rotación a 8 MB. `MSWEA_GREPY_USAGE_LOG=0` lo apaga. Analizador y driver en `tools/grepy-eval/usage/`. |
| Rebuild en sombra (#4) | Con al menos 1 500 pendientes, 6 GB libres (`vm_stat` o `/proc/meminfo`) y sin daemon de codegraph: `CODEGRAPH_DIR=.codegraph-shadow codegraph init -y`, verificación y `mv`. Si algo falla, el `sync` de siempre. Verificado con codegraph real. `MSWEA_GREPY_SHADOW=0\|1\|auto`. |
| Más lenguajes en el radio (#5) | Detectores de Kotlin (`fun`, extensiones), Ruby (`def` sin paréntesis, `self.`, `?`/`!`/`=`) y Java/C#/C++ (tipo de retorno, anotaciones, `Clase::`, prototipos con parámetros declarados). La firma termina donde cierran los paréntesis. En vivo con codegraph: Java `charge` → `useAll:10`, Kotlin `fee` → `charge:2`. |
| Semántica del cuerpo (#6) | Con la misma firma y otros `return`/`throw`/`raise`/`Err(`, una línea con los callers directos. En vivo: `#fee` → `total`, `handle`. La última expresión de Rust/Ruby no cuenta (el contrato «solo el cuerpo: sin radio» lo fija). |
| Profundidad (#7) | Con directos, `impact --depth 2` (o `CALLS*1..2` en cbm) y una línea con los indirectos. En vivo: `price` → `useAll` → «checkout (src/checkout.ts)». |
| e2e de concept construyéndose | Repo grande en su primera vez; `zg index` tarda 3 s. El concept espera y contesta con zg. |
| Espera de concept | Hasta 20 s, cortable con Esc. Al terminar el índice se repite la búsqueda con el motor real y se agrega la nota «waited N s». |
| Huella por turno | Cada turno del usuario hace que el indexador compare la huella en ≤ 250 ms. |
| Lock | Reintento de 1+2+3+4+5+5 s (~20 s), cortable. |
| `postPlan` | `grepy_shape.postPlan`, pura: la forma, el respaldo a cbm, Rust a cbm, el contraste, la ruta fuera, el presupuesto, la frescura, el reintento y la espera. `finishGrepyOutput` solo la ejecuta. |
| Harness (#11) | `tools/grepy-eval/`: first_call, exact_shaping, graph, concept y usage, sin datos de repos de trabajo. `integration:grepy-eval-sync` exige que el brazo `v6r` sea el tool del código y que el bloque sea el del `mini.yaml`. |

**Errores encontrados en el camino**
- **Espera de concept bloqueada:** la espera ocurría dentro de la guarda
  `foreground` del comando. Un índice que todavía no arrancaba esperaba al
  comando, y el comando al índice. Las búsquedas Grepy ya no toman la guarda,
  que existe por el radio de las ediciones. El índice de concept planeado
  cuenta como «construyéndose» desde el arranque.
- **Turno perdido:** un turno que llegaba antes de que arrancara el hilo del
  indexador se daba por visto. Ahora los turnos se cuentan desde 0.
- **Choques de puertos:** las e2e de `grepy-lifecycle` usaban 20981–20987,
  los mismos números que `tui-latency` y `answer-render`. Pasan a
  21091–21097.

**Contratos firmados:**
- #48: `MSWEA_GREPY_SHADOW` y los puertos de la e2e;
- #49: la consulta de profundidad 2 en la secuencia que fija
  `integration:edit-radius`.

**Suite completa tras esta tanda:**
- `zig build test`: 383 de 383 pasos, 3 973 de 3 975 tests y exit 0, en
  5:48 min.
- Hay 2 omitidos: el de siempre, y la e2e de cbm real, que se salta porque
  el HOME del usuario no tiene cbm.
- Con `THRIFTY_E2E_CBM` apuntando al cbm real, `e2e:grepy-lifecycle` da 7 de
  7, con las e2e nuevas de rebuild en sombra y de concept construyéndose.

**Ideas que siguen como ideas.** La lista de «Optimizaciones futuras» de
`Grepy.md` no son compromisos:
- radio para implementadores de interfaces;
- sugerir `node` en vez de `sed -n`;
- resumir el radio por carpeta;
- `affected` tras el radio.
