# Grepy — seguimiento

Bitácora, estado actual, pendientes y optimizaciones futuras del buscador
unificado de Thrifty. Todo lo de Grepy se registra aquí: qué se hizo, con qué
evidencia y qué falta.

---

## Qué es

Grepy es la única forma que tiene el modelo de buscar en el código. Es un tool
más, junto a `bash`, y el arnés traduce cada llamada a un comando de shell:

| modo      | qué trae el modelo                     | motor | comando |
|-----------|----------------------------------------|-------|---------|
| `exact`   | texto o regex dentro de los archivos   | ripgrep | `rg -n --hidden --max-columns=4096 --sort=path … -- '<query>' [path]`; con `multiline`, `rg -U --json` proyectado a una línea por match |
| `filename`| parte de un nombre o ruta              | ripgrep | `rg --files -g '*<query>*' [path]`; con tipo, `rg --files -t T \| rg -- '<nombre>'` |
| `concept` | una idea, sin el nombre                | **semble 0.7.1** (zg como respaldo) | `semble search -k 30 --format json -- '<query>' '<raíz>'` + brg |
| `graph`   | un símbolo: su código o sus relaciones | **codegraph** (TS/JS/Vue y por defecto) · **codebase-memory-mcp** (Zig, Rust) | `codegraph <op> …` · `codebase-memory-mcp cli query_graph …` |
| `auto`    | no sabe                                | el arnés | flags de exact o señales de código → exact; frase → concept |

Ops de `graph`:
- `impact` (default): todo lo que se rompe si el símbolo cambia.
- `callers` / `callees`: llamadas directas.
- `node`: código de la función más su traza de callers y callees.
- `affected`: tests que cubren un archivo cambiado. Con cbm (Zig y Rust):
  los archivos cuyo código llega al archivo en hasta 3 llamadas, con los
  tests aparte y un aviso si el archivo trae sus propios tests.
- `explore`: volcado amplio. Fuera del schema desde v6d; el parser lo sigue
  aceptando.
- `node` con la **ruta de un archivo** como query (o sin op): el **mapa** del
  archivo, con sus símbolos y la línea de cada uno (~5 % del archivo). codegraph
  trae las firmas; cbm (Zig) da inicio y fin; sin índice para ese archivo, o
  con un índice viejo, sale el mapa nativo del contenido actual. Se pinta como
  `Grepy(graph map '<ruta>')`.

Motores: `MSWEA_GREPY_ENGINES=classic` deja solo zg + codegraph, como antes
del 2026-10-31.

Otras variables:
- `MSWEA_GREPY_SHADOW=0|1|auto` controla el rebuild en sombra de codegraph
  tras un pull grande. `auto`, el default, lo usa con al menos 1 500
  pendientes y 6 GB libres.
- `MSWEA_GREPY_READS=0` apaga Grepy en la lectura (ver «Grepy en la
  lectura» abajo).
- `MSWEA_GREPY_USAGE_LOG=0` apaga el registro local de uso
  (`~/.thrifty/cache/grepy/usage.jsonl`), que lee
  `tools/grepy-eval/usage/analyze.py`.

Se enciende con `MSWEA_SEARCH_TOOL=grepy`, que es el default; con `=bash` se apaga.

---

## Estado actual (2026-11-01)

### Arranque y ciclo de vida de los índices (PLAN_GREPY_INDEXACION fase 6)

`src/bin/mini_tui.zig` → `src/miniswe/grepy_setup.zig`:

1. **Binarios.**
   - rg y codegraph (npm), como siempre.
   - Para concept, semble (con `uv`, en `~/.thrifty/tools`) si hay con qué
     instalarlo; si no, zg (npm).
   - cbm (release 0.12.1 fijado, verificado con sha256), solo si el proyecto
     tiene `.zig` o `.rs`.
   - Cada instalación pregunta [Y/n]; `--yolo` instala sin preguntar. Un "no"
     se recuerda (`~/.thrifty/tools/.semble-declined`,
     `.cbm-declined`).
   - Si se rechaza codegraph o zg, la sesión sigue con bash y **no se indexa
     nada**.
2. **Detección (≤3 s, la única parte que bloquea).**
   - `codegraph status --json`: ready, stale (pendingChanges), partial
     (state ≠ complete o pendingRefs > 0), missing, corrupt, no_symbols o
     busy (otro escritor).
   - El índice de semble (`<cache>/<sha256(raíz)>/index/metadata.json`).
   - Las estampas de cbm y zg (huella HEAD + `git status` + mtimes).
3. **Construcción.**
   - Repo chico (≤3 000 archivos): bloquea unos segundos con «⏳ Building the
     Grepy index (N files)… ✓ · Xs».
   - Repo grande: la sesión arranca de inmediato con un aviso honesto
     («first run here (16380 files): … graph ~4-6 min»); exact y filename
     funcionan desde el primer turno.
   - Antes de construir se agregan `.codegraph/`, `.codegraph.corrupt-*` y
     `.zvec-grep/` a `.git/info/exclude`.
4. **Refresco (`grepy_indexer.zig`, único escritor).**
   - Corre en un hilo con `nice -n 10`, sin SIGKILL de 60 s, con `flock` por
     raíz entre sesiones.
   - Lo que la sesión escribe, y el sync post-radio, lo despiertan
     (coalescido).
   - Una huella git cada 30 s ve lo que hace el IDE o un `git pull` (como
     mucho un refresco cada 3 min).
   - Al salir aborta; la próxima sesión ve `partial` y repara con `sync`.
   - Un índice viejo se avisa («has 4384 changed files since its last
     index; refreshing in the background»).
   - Una base corrupta se mueve a `.codegraph.corrupt-<ts>` y se reconstruye.
5. **Zig ya no se rechaza.** codegraph sin símbolos deja el grafo a cbm o a
   «no code graph for this project».

Mientras corre un comando de la sesión (y su radio), el indexador no arranca
pasos nuevos (`Runtime.foreground`): el radio necesita el índice de ANTES de
la edición.

Otras reglas del indexador:
- Un `codegraph.lock` con pid muerto no es otro escritor, y se borra.
- Lo que otra sesión tenía con lock se reintenta cada 30 s; lo que falló, en
  el primer refresco.
- Lo sucio se limpia solo cuando todo salió bien.
- El HOME y `/` no se indexan.

Mientras un motor construye, la llamada lo dice:
- concept responde con los archivos que más mencionan las palabras del
  query;
- graph dice «still being built».

El runtime (`grepy_runtime.zig`) es lo que el parser lee en cada llamada:
qué está listo ahora, qué está sucio y qué se refresca.

Privacidad: con Grepy, **toda la sesión** lleva `DO_NOT_TRACK=1`:
- antes solo el preflight lo tenía, y codegraph encolaba telemetría en cada
  consulta y la mandaba en cada `sync`;
- semble corre con `HF_HUB_DISABLE_TELEMETRY=1` y, con el modelo en cache,
  `HF_HUB_OFFLINE=1`;
- cbm corre con su `CBM_CACHE_DIR` propio, el watcher apagado y el puerto de
  UI fijado.

### Post-proceso (`grepy_shape.zig` + `finishGrepyOutput` en `app.zig`)

Antes de que el modelo la vea, cada salida Grepy pasa por estos pasos:

- **exact:** bajo 9 500 code points y 14 500 bytes, con líneas enteras
  agrupadas por archivo. Con shaping, rg corre con `-H --null` y el NUL
  separa la ruta sin ambigüedad (una ruta con fechas o `n-1-i` ya no
  confunden); vuelve a ser `:` antes del modelo. El contexto se descarta primero, y al pie va «[Grepy: showing K
  of M matches. Not shown: …]». La plantilla del mini.yaml cortaba a ciegas a
  los 10 000 caracteres y `text_cap` nunca actuaba.
- **multiline:** `rg --json` → `path:line: texto` (≤200 caracteres).
- **concept/semble, "brg":** por archivo, el mejor chunk que no sea la
  cabecera, y la ventana de 15 líneas con más raíces del query en los 5
  mejores archivos (`path:WS-WE (chunk CS-CE)`). `path` y `file_type` se
  post-filtran sobre el índice de la raíz.
- **graph vacío:** si callers/impact no encuentra nada, se contrasta con
  `rg -c -w` y se nota cuántas veces aparece el nombre (auto-imports,
  macros, `dyn`).
- **cbm:** sus filas Cypher se muestran con la forma de codegraph; un `node`
  ambiguo usa el `path` o lista las candidatas.
- **LOCK.BUSY / "locked by another process":** dos reintentos con 3 s de
  espera.
- **Frescura:** graph (y zg) llevan la nota de los archivos sucios. semble se
  refresca solo al consultar.

### Comandos válidos y arreglos de argumentos

- **codegraph:** `--file` solo en node/callers/callees/impact; `--limit` solo
  en callers/callees; `affected` con rutas posicionales. Las rutas
  absolutas bajo la raíz van relativas.
- **exact:**
  - `file_type` normalizado (`rs` → `*.rs`, globs como `--glob`);
  - regex rota → se valida contra `/dev/null` y se busca como literal con
    aviso;
  - `\n` activa `-U`;
  - `-o` lleva `-n`;
  - `limit: 0` = sin límite.
- **zg:** respeta `limit` (hasta 30) y une la ruta y el glob de tipo en un
  solo `-g`. Una sesión en subcarpeta prefija la ruta relativa a la raíz.
- **Entidades HTML** del query (`&lt;Toaster`): se decodifican, con nota.

### Veto en bash

`grepy.bashSearchViolation` rechaza `grep`, `rg`, `ag`, `ack`, `zg`, `codegraph`, `git grep` y similares cuando se usan como comando.

Veto parcial (2026-10-31, solo en la TUI): si la respuesta trae otros calls
válidos, esos corren y solo el vetado recibe el veto como observación («This
call was not run; the other calls in your response ran»). Lo activa
`ParseOptions.partial_veto`, que la TUI enciende con su runtime. El agente
batch no sabe atender `rejected` y ejecutaría el comando vetado, así que ahí
la respuesta entera sigue siendo FormatError. Antes se tiraba la respuesta
entera: 34 respuestas y 99k tokens en las sesiones reales. Si todos los calls
están vetados, sigue siendo FormatError.

Con la raíz del proyecto, `bashSearchViolationIn` deja pasar lo que Grepy no
puede buscar:
- `git grep` con una revisión (`HEAD~3`, un hash, `origin/main`);
- greps cuyas rutas caen todas fuera del proyecto (`/tmp/x.log`).

`sed -n`, `awk` y `perl -n` con un **patrón** (`/re/p`, `/re/`, `print if
/re/`) sobre **varios archivos o un glob** también son buscar en el repo y se
vetan (2026-11-01, hallazgo 4). Pasan:
- un solo archivo, que es una lectura estructural (`sed -n '/^\[features\]/,/^\[/p' Cargo.toml`);
- las ediciones en el lugar (`sed -i`, `perl -pi`);
- los rangos por número (`1,40p`);
- filtrar la salida de otro comando;
- archivos que caen todos fuera de la raíz.

Fuera de esos casos, el modelo recibe un FormatError que le indica usar Grepy. Filtrar la salida de otro comando (`cmd | grep x`) sigue permitido. El texto entre comillas y los heredocs cuentan como datos, no como búsquedas.

En la TUI ese FormatError llega dentro del template propio (`src/miniswe/tui/config/format_error.zig`): «Your tool call could not be run: <error>…call the Grepy tool instead…</error> Fix the call and try again.», sin la guía batch del `format_error_template` del YAML («Every response needs to use the 'bash' tool… COMPLETE_TASK»). `agent.tui_format_error_template` lo reemplaza; el flujo batch sigue con el del YAML.

### Qué ve el modelo de Grepy

**Solo la descripción del tool** (`src/miniswe/models/actions_toolcall.zig`, `grepyTool`) llega en todos los requests. El bloque `search_template` del `mini.yaml` builtin no llega si el usuario tiene su propio `mini.yaml`, que reemplaza al builtin completo; es el caso del config actual (ver Pendientes).

Descripción vigente (v6d + frase completa de multiline, "V6R", 2026-11-01; un test de `unit:grepy-commands` exige que este bloque sea idéntico al de `grepy_description`):

<!-- grepy-description:begin -->
```
Search and map the code: the ONLY way to search files or code (never rg, grep, ag or find -name in bash). Always set mode. Decide in this order:
1. The user names a function, method, class or type by its identifier (as written in code): graph. One call returns its code and relations; don't look for a definition with exact or filename. graph_op:
   - node: read or explain it (source, callers, callees).
   - impact: what breaks; also before renaming, deleting or changing its signature or return type (add node if you need the code too).
   - callers: who calls it. callees: what it calls, to follow a flow.
   - affected: test files that cover a changed file (query = its path).
   Methods as Type::method or Type.method; if several symbols share the name, path = the file that defines yours. 0 callers for an exported or pub symbol: confirm with exact (macros, trait objects, interfaces and auto-imports are invisible to graph).
2. Literal text (an error or UI message as the whole phrase, a config/env key, a regex, every occurrence): exact; fixed: true for text with ( ) . [ ] ?. Code a formatter may wrap over several lines: multiline: true and \s* between tokens. Put the whole condition in the regex (e.g. foo\(\s*[^,()]+,\s*" for calls whose 2nd argument is a string) so the matches are the answer: exact output is cut to about 9,000 characters of whole lines plus a per-file count of the rest. With multiline: true each match prints as one line (path:line: the matched text) and context is ignored.
3. Part of a file or directory name: filename.
4. A behaviour described in words, even with technical terms: concept (top matches only). Write the query in English, in the code's words, whatever the user's language.
History (when or why something changed): git log -S / -L in bash.
Before reading a file over ~200 lines with sed or cat, get its map: mode graph, query = the file path, no graph_op (its symbols with their line numbers, about 5% of the file); then read only the lines you need.
After a signature edit the harness appends graph impact to that command's output.
```
<!-- grepy-description:end -->

- `required`: `["query", "mode"]` (el parser sigue aceptando que falte `mode`: entonces decide `auto`).
- `mode`: "exact | filename | concept | graph (see the tool description). auto only if unsure: one word or a regex goes to exact, any phrase to concept."
- `graph_op`: enum `callers, callees, impact, node, affected` (sin `explore`, que el parser sigue aceptando); "For graph (default impact): node, impact, callers, callees, affected (see the tool description)."
- `path`: "Optional scope from the project root: a file or directory (exact, filename), a directory (concept), or the file that defines the symbol (graph, when several share its name; not for affected)."
- `multiline`: "exact only: the regex may span lines."

### Ruteo

- `graph_op` sin `mode` (o con `auto`) → `graph`. Es la forma en que el modelo lo pide cuando entiende las ops.
- `graph` sin `graph_op` → `impact`.
- Un `mode` explícito (`exact`, `concept`) manda sobre `graph_op`.
- `auto` sin `graph_op` → `exact` si trae un flag de exact (`fixed`, `word`, `multiline`, `context`, `count`, `files`, `only_match`) o una señal fuerte de código o regex (`|`, escapes, `ident(`, `::`, `=>`, `fn foo`, `new Foo`, `<Tag`…); si no, la regla de siempre: identificador → exact, frase → concept. Con v6d el modelo pone `mode` el 95 % de las veces.

### Radio obligatorio después de editar una definición

`src/miniswe/tui/execution/edit_radius.zig`. Se activa con `Options.edit_radius`, que el binario enciende cuando Grepy está activo.

1. `edit_watch` toma una foto de los archivos que el comando nombra antes de correrlo y los compara al terminar.
2. Si cambió la **firma** de una función, el arnés corre `codegraph impact '<nombre>' --file '<ruta>' --depth 1 --json` sobre el símbolo viejo. Cuenta como cambio de firma:
   - que cambie la línea del nombre o cualquier línea de una firma multilínea;
   - un renombre;
   - un borrado, incluido borrar el archivo.

   Un cambio solo en el cuerpo o en los comentarios no dispara el radio. Se corren como máximo 3 símbolos por comando.
3. Los dependientes directos se agregan a la salida del comando que recibe el modelo, dentro de `<edit_radius>…</edit_radius>`:
   ```
   This edit changed the definition of load_config (src/config.rs:2). 2 direct dependents in 1 file still use the old definition; update the ones the change breaks:
   src/lib.rs: start:3, reload:7
   ```
   Si nadie la llama, una línea lo dice. Si codegraph no conoce el símbolo, no se agrega nada.
4. El usuario lo ve como `⏺ Grepy(graph impact 'load_config')` debajo del diff, y lo puede abrir con ctrl+o.
5. Al final, el índice se pone al día para que las consultas siguientes vean el código nuevo. Con el indexador de fondo (la sesión real) eso lo hace él, sin el tope de 30 s ni bloquear el paso. Sin indexador (los contratos de integración) corre `codegraph sync -q` como siempre.
6. Zig y Rust: con cbm listo, el radio de un `.zig`/`.rs` sale de cbm (callers depth 1, F1 0.97–1.00) y usa el mismo resumen. Verificado en vivo sobre una copia de Thrifty: cambiar la firma de `displayLabel` trajo sus 5 dependientes en 3 archivos.

Cada comando del radio corre en una arena propia; su salida útil se copia al
historial y la arena se libera al terminar el comando (no espera a salir de
Thrifty).

El orden importa. Codegraph **no** reindexa al consultar, así que justo después de la edición el grafo describe el código de antes; eso es lo que se quiere. Después del `sync`, los callers de una función renombrada desaparecen del grafo (verificado).

Lenguajes en los que detecta definiciones:
- Rust y Zig: `fn`, con modificadores (`pub(crate)`, `async`, `extern "C"`…).
- Python: `def`.
- JS/TS: `function`, `function*`, `export default function`, métodos de clase (`async chargeLot(…): T {`, `static from<T>(…) {`, `get total() {`, firmas de varias líneas con modificador) y arrows con nombre (`const f = (…) =>`, `private handle = async (e) =>`, `const f: Fn = (x) =>`). Las llamadas con callback (`describe('x', () => {`) y el control de flujo no cuentan.
- Go: `func`, con receptor y genéricos.

`edit_watch` busca primero un archivo que ya exista en el cwd **o en la carpeta de un `cd`** del comando, y solo después da un archivo por nuevo (relativo a la base efectiva). Antes, con `cd src-tauri && … src/x.rs` y un `src/` del frontend, se vigilaba un `src/x.rs` "nuevo" que no existía.

### Grepy en la lectura (`grepy_read.zig` + `finishReadOutput` en `app.zig`)

En la sesión real de TonnyShop las lecturas con bash fueron el 58 % de la
salida de herramientas (150 k caracteres contra 96 k de Grepy). El 11 % de las
líneas de código entró dos veces al contexto, y la forma de cada archivo se
descubría leyéndolo por pedazos de 100–230 líneas. Grepy ahora ayuda a leer:

- **Lectura pura.** El arnés reconoce `sed -n 'A,Bp' f` (varios rangos,
  `$`), `head`, `tail` (`-n N`, `-n +K`), `cat`, `nl -ba`, `cat -n f | sed
  -n`, `awk 'NR>=A && NR<=B'`, con `cd dir &&` y separadores `echo`. Lee los
  archivos y reconstruye la salida esperada; solo la toca si coincide byte a
  byte con la real. Cualquier otra cosa queda tal cual.
- **Sin repetir.** Un bloque de 12 o más líneas que ya está en el contexto
  con el mismo texto se cambia por `[lines A-B of f unchanged since you read
  them above; not repeated]`. El registro («ledger») guarda línea y hash por
  llamada. Cada llamada se valida contra el historial antes de omitir nada:
  una compactación, un rewind o la plantilla que cortó a ciegas la sacan.
  Las del mismo paso cuentan, porque llegan en el mismo lote. Lo editado se
  vuelve a mostrar. Lo que muestran exact y `graph node` también entra al
  registro, y el código de `graph node` ya leído no se repite (la traza sí).
- **Corte en líneas enteras.** Una lectura que no cabe se corta antes del
  límite de 10 000 caracteres de la plantilla, que cortaba a ciegas a media
  línea. Lleva una nota con el rango que no se mostró y el mapa de esa parte.
- **Mapa de lo que falta.** La primera lectura de un archivo de 250 líneas o
  más, con menos del 70 % visto, lleva el mapa de los símbolos que todavía no
  leyó: hasta 40 entradas, una sola vez por archivo. Sale de codegraph si lo
  conoce y describe el contenido actual (~0,3 s); si no, el nativo
  (instantáneo).
- **Pistas de exact**, una de cada tipo por sesión:
  - una búsqueda de definición conocida (`fn foo`, `(fn|def) foo`,
    `class Foo`) sugiere `graph node`;
  - adivinar palabras (`retry|backoff|reintento`) o 0 resultados con una
    frase en prosa sugieren concept.
- **Registro de uso.** Una fila `mode: read` por lectura pura, con op,
  tamaños y lo que hizo el arnés (`dedupe`, `cut`, `map`), sin rutas ni
  contenido. Los mapas pedidos llevan `op: map`.
- **Con AIDER** (`MSWEA_AIDER`, encendida por defecto; ver `AIDER.md`): el
  mapa de los archivos largos que nombra el usuario va en la nota de su turno,
  y un `graph node <archivo>` cuyo mapa completo ya está en el contexto, sin
  cambios, recibe una nota corta en lugar de otra copia.

Por qué no «`node` en lugar de `sed -n`» (la idea vieja): en TonnyShop las
funciones que rodean a los hits suman ~2,6 veces lo que el modelo leyó de
ellas (1 524 líneas leídas; 2 743 más de esas funciones sin leer). Mandarlo a
`graph node` subía los tokens. Lo que se repetía era la **estructura**: el 27 %
de las líneas leídas estaba en rangos de 3 o más símbolos, y otro 20 % en
inicios de archivo.

### Contratos

| contrato | qué fija |
|----------|----------|
| unit `grepy` | construcción de comandos, citado, preflight, veto, display |
| unit `grepy-graph` | `graph_op` implica graph, default impact, modo explícito manda, schema |
| unit `edit-radius` | detección de definiciones, firma vs cuerpo, comando, resumen (JSON real de codegraph) |
| unit `actions-toolcall` | schema de Grepy (veto y 5 modos), parser con y sin veto |
| e2e `tui-grepy-default` | binario real sin `MSWEA_SEARCH_TOOL`, CPR respondido, tool Grepy y `DO_NOT_TRACK=1` con binarios falsos |
| integration `tui-system-prompt` | `graph_op` sin `mode` ejecuta codegraph de verdad (binario falso en el PATH) |
| integration `edit-radius` | orden radio → sync, solo cuerpo = sin radio, opción apagada = no se toca codegraph |
| e2e `edit-radius` | binario real + codegraph real indexando un proyecto Rust temporal (se salta si faltan las herramientas) |
| unit/integration/e2e `fix-utf8-plantillas` | el FormatError del veto (y de la respuesta vacía o la call malformada) usa el template de la TUI: Grepy sí, bash/COMPLETE_TASK no |
| unit/integration/e2e `tui-yolo` | con full access la instalación no pregunta `[Y/n]` (npm falso en PATH, stdin en /dev/null); sin él sigue preguntando |
| unit `grepy-commands` | DO_NOT_TRACK; flags de codegraph por op; exact (tipo, regex rota en un shell real, `\n`, `-o`, `limit 0`, multiline); concept zg y semble; motor de grafo por ruta; entidades; ruteo de `auto`; exenciones del veto; veto parcial; schema v6d; descripción de `Grepy.md` = código; `--` ante una ruta que empieza con `-` (filename y affected, también en un shell real) |
| unit `grepy-shape` | presupuesto de exact, `rg --json`, brg con JSON real de semble, "nada" de codegraph con salidas reales, contraste con exact, frescura, Cypher y tablas reales de cbm, ambigüedad de cbm, radio de Zig con filas de cbm, `affected` de cbm (archivo pedido, tests aparte, tests propios, recorrido cortado por cbm) |
| unit `grepy-radius` | métodos TS/JS y arrows (líneas reales de las sesiones), miembros de interface y abstractos con `;`, arrows de clase sin modificador, `#privados`, arrows con parámetros en varias líneas, negativos, base efectiva del `cd` |
| unit `grepy-lifecycle` | `codegraph status --json` (fresco, 4 384 pendientes, init matado, sync matado, corrupto), planificador y su partición (lo que falta bloquea en un repo chico, lo viejo va al fondo), huella, estampas, clave de semble, lenguajes, aviso, runtime, instaladores, exclusiones git, tabla de limpieza de procrun con 20 comandos vivos |
| integration `grepy-v2` | veto parcial, exact enorme bajo 9 500, contraste del grafo, brg, nota de frescura, ruta fuera del proyecto, cbm (callers, node ambiguo, respaldo, lock, kick, radio de Rust, `affected` con tests propios y archivo desconocido) (ThriftyApp + HTTP + shell reales, fakes) |
| unit `grepy-read` | lectura pura y su salida reconstruida (sed con varios rangos, head, tail, cat, nl, awk NR, separadores; sin `\n` final), ledger, bloques repetidos, corte en líneas enteras con mapa de lo omitido, mapa del resto una vez, mapas reales de codegraph 1.6.x y cbm 0.12.1, nativo (Zig, Rust, TS, Python, Markdown, YAML, TOML), mapa viejo → nativo, `graph node` con ruta (motor, label, postPlan), código de `node` ya leído, pistas de exact, veto de sed/awk/perl |
| integration `grepy-read` | ThriftyApp + HTTP + shell reales: releer no repite y el mapa llega una vez, archivo que no cabe cortado en líneas enteras, dos lecturas en paralelo, editado entre lecturas, apagado = sin cambios |
| e2e `grepy-read` | binario real + codegraph real: mapa del resto con firmas, la 2ª lectura no repite, `graph map` del archivo entero, filas `read` en el registro de uso sin rutas |
| e2e `grepy-lifecycle` | binario real: primer build de un repo grande sin bloquear la TUI, índice viejo que se sincroniza en segundo plano con DO_NOT_TRACK en sesión y con la nota de frescura en lo que recibe el modelo, repo Zig que arranca, base de codegraph corrupta que se mueve a un lado y se reconstruye, repo Zig con codebase-memory-mcp real (callers y `affected`; se salta si cbm no está en `~/.thrifty/tools` ni en `THRIFTY_E2E_CBM`) |

Suite completa al cerrar el 2026-10-28, con caché nueva: unit 4987/4987, integración 68/68, e2e 41/41.

---

## Bitácora

### 2026-10-27 — nace Grepy

| commit | qué |
|--------|-----|
| `6888084` | módulo puro del buscador unificado |
| `dafe19f` | preflight todo o nada, sin modo degradado |
| `75254b7` | gate real en el binario (`MSWEA_SEARCH_TOOL`) |
| `ebe58eb` | el tool existe y se traduce a comandos |
| `05e9a84` | el prompt explica el único buscador (`search_template`) |
| `88be0ba` | probado de punta a punta en la TUI real |
| `75b6f10` | se instala y se indexa solo, avisando en la terminal |
| `11a0420` | activado por default |
| `c0db980` | el rechazo dice el motivo real |
| `c0acd2d` | un repo sin indexar se indexa, no se rechaza |
| `d4712a0` | soportado = tiene símbolos, no archivos; el rechazo deja el repo limpio |
| `b7d0d49` | veto real de búsquedas en bash; filas "Grepy" en el transcript |

### 2026-10-28 — el grafo casi no se usaba

**Diagnóstico.** El usuario notó que Grepy casi nunca usaba codegraph. Hubo tres causas:

1. `auto` nunca enruta a `graph`.
2. `graph_op` no tenía descripción y nada le decía al modelo *cuándo* mirar el radio.
3. `graph` sin op corría `explore`: para `load_unified` en oxi-gui son 20,924 bytes y 453 líneas de símbolos mezclados (todas las funciones `load` del repo, con su código).

Además, el `mini.yaml` propio del usuario no trae `search_template`, así que el bloque guía del yaml nunca llegaba al modelo. Lo confirmó la captura del request real del binario (ver Método).

Medición de codegraph en oxi-gui (461 archivos, 9,613 nodos):

| op | símbolo | tamaño | tiempo |
|----|---------|--------|--------|
| `impact` | `load_unified` | 865 B (14 símbolos) | 0.11 s |
| `impact` | `load_workspace_sessions` | 659 B (8 símbolos) | 0.25 s |
| `callers` | `load_workspace_sessions` | 409 B | — |
| `node` | `load_unified` | 693 B | — |
| `explore` | `load_unified` | 20,924 B | — |
| `affected` | `src/secrets.rs` | 2,418 B (62 archivos de test) | — |

**Cambios 1** (schema y ruteo):
- `graph_op` sin `mode` → `graph`.
- Default `impact`.
- Descripción con cuándo usar el grafo y qué hace cada op.

**Evaluación A/B 1** contra `glm-5.3-flash`, con el request idéntico al de la TUI (2 muestras por escenario). La métrica "radio → graph" son 3 escenarios donde lo correcto es mirar el radio:

| variante | radio → graph | tokens del request |
|----------|---------------|--------------------|
| schema anterior | 2/6 | 572 |
| schema nuevo | 4/6 (con el ruteo `graph_op` → graph) | 842 |

Con el schema nuevo el modelo pide `{"graph_op":"impact","query":…}` sin `mode`; de ahí el arreglo de ruteo. Los tokens de la variante nueva incluyen también el system prompt nuevo de la TUI, medido en la misma corrida.

**Decisión: no forzar el radio después de cada búsqueda.** Razones:
- La mayoría de las búsquedas son de textos, errores o claves, no de algo que se vaya a cambiar.
- Cada radio (~250 tokens) entra al historial y se reenvía en cada request del turno.
- El radio sirve al editar, no al buscar.

En su lugar se acordó con el usuario: **radio obligatorio después de editar una definición, y el grafo a criterio del modelo en los demás pasos**, explicándole con claridad qué gana.

**Cambios 2** (radio obligatorio y descripción final):
- `edit_radius.zig` más la conexión en `app.zig`: foto, radio, `<edit_radius>` y fila Grepy.
- `codegraph sync` después de cada edición.
- Descripción reescrita alrededor de lo que ahorra cada op. La causa raíz era que "exact (you know the name)" mandaba a `exact` cada función conocida.

**Evaluación A/B 2** (5 escenarios de grafo y 4 de control, 2 muestras cada uno):

| descripción | grafo | control | tokens del request |
|-------------|-------|---------|--------------------|
| schema de los cambios 1 | 4/10 | 8/8 | 848 |
| + "cuándo usarlo" | 5/10 | 8/8 | 972 |
| **orientada a lo que ahorra cada op (adoptada)** | **7/10** | **8/8** | 992 |

Las tres variantes usan el system prompt nuevo de la TUI; solo cambia la descripción de Grepy (+144 tokens la adoptada). "Explícame qué hace X" pasó a `graph node` (2/2). El refactor ("haz que X devuelva Result") sigue empezando con `exact`; ese caso lo cubre el radio obligatorio.

**Verificación con el modelo real** (`thrifty` del usuario, GLM real):
- En oxi-gui, "¿qué se rompe si le cambio la firma a `load_workspace_sessions`?" → primer paso `Grepy(graph impact …)`. Respondió con 10 llamadas en 7 archivos, separando producción y tests.
- En un proyecto Rust desechable, "agrega un parámetro strict: bool a load_config" → el modelo cambió la firma y el arnés mostró `Grepy(graph impact 'load_config')` con `src/lib.rs: start:3, reload:7`. El modelo arregló ambos callers y `cargo build` pasó.

**Mismo día, fuera de Grepy pero relacionado.** Nuevo system prompt de la TUI (`src/miniswe/tui/config/system_prompt.zig`): charla vs trabajo, entorno y cierre del turno. Se midió con el mismo método: la charla sin tools pasó de 5/8 a 8/8, sin que las tareas dejaran de usar herramientas.

### 2026-10-28 — auditoría terminal-salida (lote fix/terminal-salida)

- `arranque-borra-scrollback`: el binario dejaba de borrar con `\x1b[2J\x1b[3J` al arrancar; los avisos del preflight de Grepy (instalación e índice) quedan en el scrollback, visibles al hacer scroll.
### 2026-10-28 — el veto ya no dice «usa Grepy» y «usa bash» a la vez

**Diagnóstico** (auditoría, `formaterror-contradice-prompt`). El FormatError del veto se renderizaba con el `format_error_template` del YAML, que es el de mini-swe-agent: «<error>…call the Grepy tool instead…</error> Every response needs to use the 'bash' tool at least once… echo COMPLETE_TASK_AND_SUBMIT_FINAL_OUTPUT». Un mismo mensaje pedía Grepy y bash, y contradecía el system prompt de la TUI («A reply without tool calls ends your turn»). Como entra al historial como mensaje `user`, viajaba en todos los requests siguientes hasta compactar. Lo mismo pasaba con una respuesta vacía o una tool call malformada.

**Cambio.** La TUI instala su propio template (`tui/config/format_error.zig`, en inglés como el resto del arnés) en el modelo al arrancar y en cada `/model`, `/effort` o resume que reconstruye el modelo. Tres ramas: cortada por tokens, tool call que no se pudo correr (con el `<error>` real y «Fix the call and try again») y respuesta vacía («a reply without tool calls ends your turn», sin el texto fijo del parser). Ninguna menciona bash ni COMPLETE_TASK.

**Evidencia.** Bodies capturados por el e2e `fix-utf8-plantillas` con un `mini.yaml` de la forma del usuario (format_error_template batch): ningún request lleva «COMPLETE_TASK» ni «Every response needs», y el reintento tras la respuesta vacía dice «Your previous reply was empty…». Con el arreglo revertido, el body 2 lleva COMPLETE_TASK. El veto con el template nuevo lo fija el unit del mismo contrato (`grep -rn x .` → menciona Grepy, no «bash tool call»). Falta medir el texto contra glm-5.3-flash con el request real (gasta cuota; ver Método).

### 2026-10-29 — diagnósticos de JSON roto en Grepy y bash

**Cambio** (auditoría, `error-json-toolcall-generico`). Los `arguments` del tool call se parsean con `std.json.Scanner` + `Diagnostics`. Si el modelo corta el JSON (`{"query": "exact`), el FormatError ahora dice la causa (`unexpected end of input`), la línea, la columna y el offset, en los caminos chat-completions y Responses API. Un escape inválido explica que sólo son válidos `"` `\` `/` `b f n r t` y `uXXXX`; antes ambos casos se reportaban como «Expecting value». El veto de búsqueda y los modos de Grepy no cambian.

**Evidencia.** Contrato `error-json-toolcall`: unit (chat, Responses y Grepy), integration con `ThriftyApp` real (el diagnóstico queda en el mensaje realimentado) y e2e con binario + PTY + servidor falso (el turno se recupera y llega a la respuesta final sin panic).

### 2026-10-30 — `--yolo` instala Grepy sin preguntar

**Cambio.** El usuario pidió un modo `thrifty --yolo` sin ninguna confirmación. El único prompt fuera de la TUI era el `[Y/n]` de instalar zg/codegraph. `grepy.InstallPolicy` (`ask` | `assume_yes`), `preapprovedInstall` y `ensureBinariesWith` lo resuelven: con `--yolo` (o `--full-access`) se instala avisando («Full access: installing a Grepy dependency without asking») y sin leer stdin. `ensureBinaries` sigue siendo `.ask`. El resto del preflight (hechos, índice, veredicto) no cambia.

**Evidencia.** Contrato `tui-yolo`: unit (la política), integration (`ensureBinariesWith` con npm falso: `.assume_yes` → `ready` con las dos instalaciones, `.ask` con stdin vacío → `declined` sin instalar) y e2e (binario `--yolo` en PTY sin zg/codegraph en PATH: llega a la TUI sin `[Y/n]` y el npm falso registra los dos paquetes).

### 2026-10-30 — Grepy en los grupos de multitask

**Cambio.** Varias llamadas Grepy de una misma respuesta corren juntas en un grupo de multitask, hasta 8 a la vez, con cada resultado en su llamada. La admisión mira la etiqueta `grepy` que pone el parser (metadato del arnés), no el texto del comando traducido; un comando bash que el guard destructivo marca nunca entra a un grupo. Con el clasificador viejo los grupos eran casi solo de Grepy (la auditoría contó 75 de 88 respuestas agrupadas), porque casi ninguna lectura de bash calificaba; con el nuevo, 63 de 356 son solo de Grepy y el resto mezcla Grepy con lecturas de bash o son solo de bash. La nota del primer turno, con Grepy encendido, le pide al modelo agrupar las búsquedas de Grepy junto con las lecturas y no nombra `grep` (que el veto rechaza en bash).

**Evidencia.** Contrato `tui-multitask`: el unit fija que dos llamadas Grepy forman grupo y se pintan «● Grepy exact 'uno'» / «● Grepy concept 'dos'» con su salida en cada tool_call; integration y e2e corren el grupo con bash real. La auditoría midió codegraph y zg concurrentes sin errores de candado: 24 de 24 `codegraph callers` simultáneos con rc 0, y zg en modo directo no reindexa al consultar.

---

### 2026-10-31 / 11-01 — indexación real, motores nuevos y v6d (PLAN_GREPY_INDEXACION)

Origen: la pregunta del usuario. En el monorepo el primer índice tardó 6 min y
al reiniciar la sesión no tardó nada, aunque varias personas cambian ese repo.
El análisis completo está en `PLAN_GREPY_INDEXACION.md` (15 investigaciones,
benches propios, A/B con el request real).

Hallazgos:

- **Nunca se reindexaba.** `mini_tui` solo llamaba a `ensureIndex` si faltaba
  un índice, y la rama de `sync`/`zg index` era código muerto, con un SIGKILL
  a los 60 s. El reinicio rápido fue suerte: ese clon no tenía cambios. El
  otro clon tenía 4 384 archivos pendientes y zg al 71 %, y Thrifty decía
  "ok".
- **Se aceptaban índices rotos.** Un init matado a los 30 s quedó con 967k
  referencias sin resolver y pasó como listo; un `zg index` matado, también.
- **Telemetría:** solo el preflight llevaba `DO_NOT_TRACK`. codegraph
  encolaba uso en cada consulta y lo mandaba en cada `sync`.
- **El veto tiraba la respuesta entera:** 34 respuestas, 99k tokens de
  completion.
- **Comandos rechazados:** `impact --limit`, `affected --file` y `explore
  --file` daban rc 1.
- **exact se cortaba a ciegas** a los 10 000 caracteres por la plantilla del
  mini.yaml; `text_cap` (16 KB) nunca actuaba.
- **El radio se perdió 11 de 16 cambios de firma:** métodos TS, arrows y
  `cd src-tauri`.

Versus (con pruebas pareadas):

- **concept → semble 0.7.1 + "brg".**
  - Gana o empata en los tres corpus. Mono: MRR 0.53 contra 0.35. Thrifty:
    R@10 0.55 contra 0.14.
  - 2.3 veces más rápido y con salida 2.6–4 veces más chica.
  - Se refresca solo en cada llamada y guarda el índice fuera del repo.
  - zg queda como respaldo cuando no hay `uv`, o con
    `MSWEA_GREPY_ENGINES=classic`.
- **graph:**
  - codegraph se queda para TS/JS/Vue (83/90 llamadores reales).
  - Entra **codebase-memory-mcp 0.12.1** para Zig (callers F1 0.97, impact
    1.00; codegraph no tiene parser) y para Rust (F1 1.00 contra 0.88).
- **Sin cuarto motor.** Sí se adopta **exact `multiline` + shaping**: recall
  visible 0.155 → 0.389 con el request real, precisión 0.60 → 0.84.

Implementado (todo aditivo salvo los contratos #43–#46):

- `grepy_state.zig`: salud real del grafo vía `codegraph status --json`
  (ready/stale/partial/missing/corrupt/no_symbols/busy), huella git, estampas
  y conteo de lenguajes.
- `grepy_indexer.zig`: único escritor en segundo plano.
  - Corre bajo `nice`, con lock por raíz entre sesiones y sin SIGKILL de 60 s.
  - Refresco coalescido tras escrituras de la sesión, y huella git cada 30 s
    para lo que hace el IDE.
  - Al salir aborta; la próxima sesión repara lo que quedó a medias.
- `grepy_setup.zig`: arranque.
  - Detección en ≤3 s.
  - Instala semble (con `uv`) y cbm (release fijado + sha256) en
    `~/.thrifty/tools` con [Y/n] o `--yolo`.
  - Agrega `.git/info/exclude` antes de construir.
  - Un repo chico (≤3 000 archivos) se construye bloqueando unos segundos,
    como antes; uno grande, en segundo plano, con un aviso honesto del
    tamaño.
  - Zig ya no se rechaza.
- `grepy_runtime.zig`: lo que está listo AHORA (lo lee el parser en cada
  llamada), lo sucio y lo que se refresca.
- `grepy_shape.zig` + `finishGrepyOutput` en `app.zig`, el post-proceso:
  - exact bajo 9 500 code points con pie;
  - `rg --json` → una línea por match;
  - brg sobre semble;
  - grafo vacío → contraste con `rg -c -w`;
  - reintento ante LOCK.BUSY;
  - nota de frescura.
- `grepy_cbm.zig`: consultas Cypher de cbm y salida con la forma de
  codegraph.
- `grepy.zig`:
  - `buildCommandWith` con opciones (sin opciones, los comandos de siempre);
  - flags por op;
  - `normalizeFileType`;
  - regex rota → literal con aviso;
  - `-U` automático con `\n`;
  - `-n` con `-o`;
  - `limit: 0`;
  - `--limit` en zg;
  - semble;
  - respaldo de concept;
  - ruteo de `auto` (flags y señales de código);
  - entidades HTML;
  - `bashSearchViolationIn` (exime `git grep <rev>` y logs fuera del
    proyecto).
- `actions_toolcall.zig`:
  - descripción y schema **v6d** (`mode` obligatorio, sin `explore`,
    `multiline`);
  - `grepy_meta`;
  - veto parcial (corren los calls válidos; el vetado recibe el veto).
- `edit_radius.zig`: métodos TS/JS y arrows. `edit_watch.zig`: base efectiva
  del `cd`. El `sync` post-radio pasa al indexador.
- `mini_tui.zig`:
  - `DO_NOT_TRACK=1` en el entorno de toda la sesión Grepy;
  - gate nuevo;
  - si se rechaza la instalación, no se indexa nada.

Tests nuevos:

- unit:
  - `grepy-commands`
  - `grepy-shape`
  - `grepy-radius`
  - `grepy-lifecycle`
- integration: `grepy-v2`
- e2e: `grepy-lifecycle` (con PTY y fakes que tardan como los reales)

### 2026-11-01 — auditoría adversarial de las 10 fases

Hubo 5 revisores independientes (comandos y veto; post-proceso; ciclo de
vida; radio; afirmaciones contra realidad), con los motores reales y el
binario construido. El detalle de cada hallazgo y su arreglo está en
`PLAN_GREPY_INDEXACION.md` §9.6.

Los más serios:
- el agente batch ejecutaba el call vetado (ahora el veto parcial es solo de
  la TUI);
- `budgetLines` perdía salida con rutas con fechas (ahora `rg -H --null`);
- la nota de frescura nunca salía tras un pull (`markDirtyUnnamed(0)` sumaba
  0);
- cbm sin filas afirmaba «nadie la llama»;
- el indexador podía refrescar entre la edición y su radio (ahora hay guarda
  `foreground`);
- un `codegraph.lock` huérfano se tomaba por otro escritor;
- el veto eximía `git grep '^import'` y no veía `sudo -E grep`.

También se agregaron tests de integración con un cbm falso para cbm, el
respaldo, el lock, el kick y el radio de Rust.

### 2026-11-01 — verificación en vivo con el binario final

Se repitieron los escenarios PTY sobre clones scratch y un HOME nuevos,
con los motores reales (PLAN §9.3, segunda tabla):
- oxi y Thrifty desde cero en 6.5 s y 6.9 s;
- reinicio en 0.86 s;
- checkout de 30 commits: TUI en 0.90 s, con la nota de frescura y el
  refresco completo de fondo;
- `node` ambiguo de cbm, que ahora es texto y no JSON;
- el radio de Zig, ahora con la línea.

Lo único que salió mal: la nota decía «208 files» cuando codegraph tenía
207 pendientes. El +1 de cbm viejo se sumaba encima. Ahora
`grepy_setup.startupStaleCount` solo suma ese 1 si nada más contó (unit
`grepy-lifecycle`).

Con el binario corregido, al volver al commit original, aviso y nota
dicen 207.

Dos e2e nuevas en `grepy-lifecycle`:
- la nota de frescura llega al modelo tras un arranque con índice viejo;
- una base corrupta se mueve a `.codegraph.corrupt-*` y se reconstruye.

Suite completa: 381 de 381 pasos y exit 0 (PLAN §9.5).

### 2026-11-01 — pendientes de la auditoría cerrados

Orden: «termina pues los pendientes». El detalle y las mediciones están en
PLAN §9.7.

- **cbm `affected`:**
  - antes corría `detect_changes --since HEAD` e ignoraba el archivo;
  - ahora recorre `CALLS*1..3` hacia el archivo, separa los tests, avisa
    los tests internos y dice cuándo cbm cortó el recorrido;
  - en vivo, oxi `src/secrets.rs` da 5 archivos de test (codegraph daba 62);
  - contrato #47.
- **`--` antes de rutas que empiezan con `-`** en `filename` y en
  codegraph `affected`.
- **Radio:** miembros de interface y abstractos con `;`, arrows de clase
  sin modificador, `#privados` y arrows multilínea. En vivo con codegraph
  real, `charge` → `useAll:27` y `#fee` → `total:18, handle:12`.
- **procrun:** la tabla de limpieza pasa de 16 a 64 lugares, con un
  contador de los que no caben.
- **e2e de Zig con cbm real.** Encontró que un repo chico con índice de zg y
  sin cbm construía cbm en segundo plano y sin aviso. Ahora
  `grepy_indexer.splitPlan` construye lo que falta antes de abrir la TUI y
  refresca lo viejo en segundo plano.
- **Held-out con V6R:** 0.800 contra 0.783 de v6d en la misma cola
  (+0.017 [−0.05, +0.075]), sin regresión; contra la descripción original,
  +0.13.

Suite completa: 381 de 381 pasos, 3 965 de 3 967 tests (2 omitidos: el de
siempre y la e2e de cbm real sin cbm en el HOME) y exit 0. Con
`THRIFTY_E2E_CBM`, `e2e:grepy-lifecycle` da 5 de 5.

### 2026-11-01 — todos los pendientes cerrados

Orden: «HAZ LOS PENDIENTES no quiero nada pendiente». El detalle está en
PLAN §9.8.

- **Medido:**
  - el versus Rust en un segundo repo: cbm confirmado, y ahora contesta
    también las respuestas de codegraph que son solo de Rust;
  - el bloque `search_template` con GLM;
  - la latencia del daemon de cbm (descartado);
  - 10 sesiones reales con GLM.
- **Construido:**
  - el registro local de uso;
  - el rebuild en sombra;
  - el radio para Kotlin, Ruby, Java, C# y C++, con profundidad 2 y con
    cambios de retorno;
  - `postPlan` puro;
  - la espera de concept;
  - la huella por turno;
  - el lock de ~20 s;
  - los harness en `tools/grepy-eval/`.
- **Arreglado en el camino:**
  - una espera de concept podía bloquearse con el indexador: las búsquedas
    ya no toman su guarda `foreground`;
  - un turno que llegaba antes de que arrancara el indexador se perdía;
  - el radio daba por rotos a callers que el mismo comando ya había
    corregido (lo encontraron las sesiones reales);
  - choques de puertos entre tests.
- **Contratos:** #48 (entorno y puertos de la e2e) y #49 (la consulta de
  profundidad 2 del radio).

Suite completa: 383 de 383 pasos, 3 973 de 3 975 tests (2 omitidos: el de
siempre y la e2e de cbm real sin cbm en el HOME) y exit 0. Con
`THRIFTY_E2E_CBM`, `e2e:grepy-lifecycle` da 7 de 7.

### 2026-11-01 — Grepy en la lectura

Orden: «Haz todas las optimizaciones de todos los hallazgos que encontraste,
tiene que solucionar de raíz: lo que más cuesta en una sesión real es leer
código, y ahí Grepy todavía no ayuda».

- **Los datos.** En la sesión real de TonnyShop (Opus):
  - lecturas con bash: el 58 % de la salida de herramientas;
  - el 11 % de las líneas de código entró dos veces al contexto;
  - el 27 % de lo leído estaba en rangos de 3 o más símbolos y el 20 % en
    inicios de archivo;
  - las funciones que rodean a los hits suman 2,6 veces lo leído de ellas.

  Por eso no se mandó al modelo a `graph node` para leer: se le dio el mapa.
- **Construido** (ver «Grepy en la lectura» arriba):
  - el mapa de archivo (`graph node` con una ruta, sin op), con codegraph,
    cbm o nativo y verificado contra el contenido actual;
  - lecturas sin repetir, cortadas en líneas enteras con el mapa de lo
    omitido, y el mapa de lo que falta en archivos largos;
  - el código de `graph node` ya leído no se repite;
  - el registro de lo visto se valida contra lo que el próximo request manda
    (lo compactado sigue en `messages`, pero el modelo ya no lo ve);
  - pistas de exact (definición → `graph node`; palabras adivinadas → concept);
  - veto de sed/awk/perl con un patrón sobre varios archivos;
  - filas `read` en el registro de uso, que `usage/analyze.py` reporta.
- **La línea de la descripción, medida con el request real** (first_call,
  6 muestras, 48 escenarios; 7 nuevos de lectura en
  `scenarios/scen_read_new.json`):
  - la primera redacción («graph, graph_op node, query = the file path»)
    llevó el mapa a la primera llamada en 21/36 con GLM. Pero GLM empezó a
    pedir `impact` donde iba `node` (escenarios con `node` ideal: 14/18 →
    7/18): mencionar `node` junto a los archivos interfería;
  - la elegida, **v7c** («mode graph, query = the file path, no
    graph_op»):
    - GLM: el mapa como primera llamada pasa de 0/36 a 33/36; graph queda
      igual (74/96 contra 73/96) y `node` sube a 16/18; el resto de las
      familias sin cambio significativo (|z| ≤ 1,02);
    - DeepSeek: el mapa como primera llamada en 12/36 (z = +3,8) y en la
      primera respuesta en 33/36 (abre con `ls`); las familias viejas,
      173/246 contra 166/246.
  - Arms en `variants.json`: `v6r_pre_read`, `v6r_read_v1`, `v7a`, `v7c`;
    `v6r` es la del código (contrato `grepy-eval-sync`).
- **En vivo, con GLM** (8 + 8 sesiones reales con el `mini.yaml` del usuario,
  4 tareas de lectura × 2 en clones de oxi-gui y Thrifty; `eeb850c` contra
  este cambio):

  | | eeb850c | Grepy en la lectura |
  |---|---|---|
  | tokens de entrada (suma) | 844 856 | **564 225 (−33 %)** |
  | requests | 82 | 62 (−24 %) |
  | caracteres de lecturas con bash | 348 479 | 238 073 (−32 %) |
  | salida de herramientas | 406 150 | 333 648 (−18 %) |
  | tiempo | 644 s | 549 s (−15 %) |
  | cortes a ciegas de la plantilla | 3 | 1 |

  - Los tokens bajan en 7 de 8 pares (mediana 0,68).
  - Respuestas de la misma calidad y largo (−5 %).
  - Hubo 12 mapas pedidos, 9 adjuntados, 8 cortes con mapa, 2 bloques no
    repetidos y 4 pistas.
- **El radio, en uso real** (hallazgo 3; dos sesiones de GLM que cambian
  una firma):
  - Zig por cbm: `summarizeWithChanges` → el caller pendiente en `app.zig`,
    los 3 que el comando ya había corregido y un nivel más;
  - Rust: `redact_json` → los 2 tests rotos, que el modelo arregló en el
    paso siguiente.
- **Contratos nuevos:** unit, integration y e2e `grepy-read` (con codegraph
  real). Ningún contrato existente se tocó.

Suite completa con caché limpia: 389 de 389 pasos, 8 269 de 8 270 tests (1
omitido: la e2e de cbm real, sin cbm en el HOME) y exit 0.

### 2026-11-01 — AIDER toca el mapa de archivo (bandera `MSWEA_AIDER`)

Detalle en `AIDER.md`. Lo que cambia para Grepy, solo con AIDER encendido
(default del binario) y Grepy en la lectura:

- **Mapas de los archivos que nombra el usuario.** Un archivo de 200 líneas o
  más nombrado en el mensaje lleva su mapa completo en la nota del arnés de
  ese turno (hasta 2, dentro del presupuesto de `graph`). Entra al registro
  de lecturas con una llamada seudo, así que el «mapa de lo que falta» de ese
  archivo no se repite.
- **Nota corta en vez del mapa repetido.** `graph node <archivo>` con el mapa
  completo ya en el contexto (de otro `graph`, de un adjunto) y el archivo sin
  cambios responde «The map of '<query>' is already in your context above
  (the file has not changed since). Read only the lines you need.». Lo
  decide un hash del contenido por archivo y la validez de la llamada que
  mostró el mapa; editado, compactado o con rewind, sale el mapa de siempre.
  El «mapa de lo que falta» (40 entradas) y un mapa cortado cuentan como
  parciales: no disparan la nota. Si una compactación saca el mapa antes del
  request, la nota se cambia por el mapa. Con un `.zig` o `.rs` y cbm listo,
  el adjunto nativo no bloquea el mapa de cbm.
- **Con la bandera apagada**, Grepy da byte a byte lo de antes (request bodies
  idénticos contra HEAD, en modo Grepy y en modo bash).
- **En vivo con GLM** (las 8 tareas de lectura del A/B de arriba, AIDER
  encendido contra apagado): el mapa se adjuntó en las 8 y el modelo no volvió
  a pedirlo en ninguna; la nota corta no hizo falta. Tokens de entrada −30 %,
  requests −29 % (ruido grande: contra el brazo nuevo del A/B de arriba, −9 %).
  Con DeepSeek (4 tareas × 3): tokens +1 %, sin caché −5 %, requests −17 %;
  gana en archivos medianos (`grepy.zig` −71 %) y pierde en `app.zig` (+16 %),
  donde el mapa pesa ~3 k tokens y el modelo lee lo mismo.
- **Contratos:** integration `aider` d, i, j, k, l (nota corta, compactación,
  lectura cortada, presupuesto, resumen fundido) y unit `aider-mentions`.

## Pendientes

Ninguno abierto (2026-11-01). Así se cerró cada uno; el detalle y las
mediciones están en PLAN §9.7 y §9.8:

1. **Uso real en sesiones de varios pasos.**
   - Registro local, una línea por llamada:
     `~/.thrifty/cache/grepy/usage.jsonl` (`MSWEA_GREPY_USAGE_LOG=0` lo
     apaga).
   - Analizador: `tools/grepy-eval/usage/`.
   - 10 sesiones reales con GLM sobre clones de Thrifty y oxi: 154 acciones,
     100 de ellas Grepy y ninguna búsqueda por bash.
   - Tras el pie de exact, el modelo lee (6) o afina (4). Tras concept, abre
     uno de los archivos que vio en 4 de 7.
   - Encontraron un falso aviso del radio, ya corregido: callers corregidos
     en el mismo comando salían como «still use the old definition».
2. **Rust en otro repo.**
   - Versus en un segundo repo Rust (70 archivos):
     - global: cbm 0.92 contra codegraph 0.83 (signo p = 0.0015);
     - callers: 0.95 contra 0.82;
     - juntando los dos repos, callers p = 0.0001.
   - Una respuesta de codegraph con definiciones solo de Rust ahora la
     contesta cbm, también en repos mixtos.
3. **Daemon de cbm por sesión.** Medido y descartado.
   - En frío 0.645 s; con daemon 0.387 s.
   - En las sesiones reales hubo 2 consultas a cbm por sesión: ~0.5 s de
     ahorro por sesión, que no pagan un proceso residente con un puerto
     abierto y el riesgo de quedar huérfano.
   - Se reabre solo si el registro de uso muestra decenas de consultas a cbm
     por sesión.
4. **Rebuild en sombra de codegraph.** Con al menos 1 500 pendientes y 6 GB
   libres: `init` en `.codegraph-shadow` y rename. El grafo viejo responde
   mientras tanto. `MSWEA_GREPY_SHADOW=0|1|auto`.
5. **Kotlin, Ruby, Java, C# y C++ en el radio**, verificado con codegraph
   real.
6. **Cambios de semántica en el cuerpo.**
   - Si cambian los `return`/`throw`/`raise`/`Err(` con la misma firma, el
     radio agrega una línea con los callers directos.
   - La última expresión de Rust o Ruby no cuenta: sería ruido en cada
     edición.
7. **Profundidad del radio.** Una línea con los indirectos de nivel 2,
   solo cuando hay directos.
8. **`affected` en Rust:** 5 archivos de test en lugar de 62 (PLAN §9.7).
9. **`search_template` del `mini.yaml` builtin.**
   - Alineado con V6R: el viejo decía «exact - you know the identifier».
   - Medido con GLM (70 escenarios × 4): sin bloque 0.832, viejo 0.850,
     nuevo 0.850, n.s. Quien tiene su propio yaml no pierde nada.
10. **Restos de la auditoría del 2026-11-01:**
    - la e2e de «concept construyéndose»;
    - la espera de concept de hasta 20 s;
    - la huella por turno;
    - el reintento de lock de ~20 s;
    - `postPlan` como función pura.
11. **Harness de evaluación** en `tools/grepy-eval/`, sin datos de repos de
    trabajo. El contrato `integration:grepy-eval-sync` los mantiene iguales
    al código.

## Optimizaciones futuras (ideas)

- **Radio también para métodos de interfaces y traits:** cambiar la firma de un `trait` o `interface` rompe a todos los implementadores, no solo a los callers.
- **Resumen de radio aún más corto** para símbolos con muchos dependientes: agrupar por directorio en lugar de listar cada símbolo.
- **`affected` después del radio:** sugerir los tests a correr junto con los callers, en lenguajes donde sea accionable.
- **concept con el score de semble:** semble devuelve un `score` por resultado y Grepy lo descarta. Un umbral calibrado con `tools/grepy-eval/concept` podría decir «nada coincide de verdad» en vez de mostrar el mejor de los malos (el `exists` de las recetas de TypeSafe, sin red).
- **Contexto de exact ya visto:** exact no repite bloques de lecturas, pero sus líneas de contexto (`-C`) sí pueden repetir lo ya leído; los hits se quedan porque son la respuesta.
- **Forzar el radio después de cada búsqueda:** descartado por ahora (ver bitácora del 2026-10-28). Reabrir solo si la métrica de uso real (pendiente 3) muestra que el modelo edita funciones con callers sin mirarlos, y el radio post-edición no alcanza.

---

## Método

Así se toman las decisiones sobre Grepy.

1. **Capturar el request real antes de afirmar qué recibe el modelo.** Correr el binario real en un PTY con la config real del usuario y `ZAI_API_BASE=http://127.0.0.1:<puerto>` apuntando a un servidor local que guarde el body del POST. El config del usuario (`~/Library/Application Support/mini-swe-agent/mini.yaml`, vía `MSWEA_CONFIG_DIR`) reemplaza al builtin completo.
2. **Evaluación A/B contra el modelo real.**
   - Request idéntico al de la TUI: system prompt, tools `bash` (con `description`) y `Grepy`, y un mensaje de usuario.
   - Se mira solo la primera respuesta: texto o tool call, y qué tool, modo y op eligió el modelo. No se ejecuta nada.
   - Dos muestras por escenario; los tokens del request salen del `usage` de la respuesta.
   - Escenarios de grafo usados (oxi-gui):
     - "¿qué se rompe si le cambio la firma a load_workspace_sessions?"
     - "haz que load_unified devuelva Result<UnifiedSecrets, String> en vez de UnifiedSecrets"
     - "¿quién llama a run_provider_loop?"
     - "explícame qué hace run_provider_loop"
     - "renombra load_workspace_sessions a load_sessions_for_workspace"
   - Escenarios de control: "kiovole", "¿qué diferencia hay entre un mutex y un semáforo?", "¿qué hace este proyecto?", "agrega un flag --version al CLI…".
   - Cuenta como uso del grafo un `Grepy` con `mode: graph`, o con `graph_op` sin `mode` o con `auto`.
3. **Verificación de punta a punta** con el `thrifty` real y GLM real. Las ediciones van en un proyecto desechable; en los repos del usuario solo se hacen preguntas de lectura.
4. **Pruebas en los tres niveles** (unit, integration, e2e) y la suite completa con caché nueva (`--cache-dir` vacío). Los binarios del repo ya entran al hash de cada e2e (`build.addFileInput`); sólo las herramientas externas reales (codegraph, zg, rg) pueden quedar detrás de una caché del sistema.

Nota: pyte (el emulador de terminal que se usa en las capturas) dibuja la secuencia de salida `\x1b[<u` de la TUI como una `u` suelta. No es un bug de la TUI.
