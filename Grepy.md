# Grepy — seguimiento

Bitácora, estado actual, pendientes y optimizaciones futuras del buscador
unificado de Thrifty. Todo lo de Grepy se registra aquí: qué se hizo, con qué
evidencia y qué falta.

---

## Qué es

Grepy es la única forma que tiene el modelo de buscar en el código. Es un tool
más, junto a `bash`, y el arnés traduce cada llamada a un comando de shell:

| modo      | qué trae el modelo                     | motor       | comando                                   |
|-----------|----------------------------------------|-------------|-------------------------------------------|
| `exact`   | texto o regex dentro de los archivos   | ripgrep     | `rg -n --hidden --max-columns=4096 -- '<query>' [path] | head -n limit` |
| `filename`| parte de un nombre o ruta             | ripgrep     | `rg --files --iglob '*<query>*' [path]`   |
| `concept` | una idea, sin el nombre                | zg (zvec)   | `zg query '<query>'`                      |
| `graph`   | un símbolo: su código o sus relaciones | codegraph   | `codegraph <op> '<query>'`                |
| `auto`    | no sabe                                | el arnés    | identificador → exact, frase → concept     |

Ops de `graph`:
- `impact` (default): todo lo que se rompe si el símbolo cambia.
- `callers` / `callees`: llamadas directas.
- `node`: código de la función más su traza de callers y callees.
- `affected`: tests que cubren un archivo cambiado.
- `explore`: volcado amplio de un área (grande).

Se enciende con `MSWEA_SEARCH_TOOL=grepy`, que es el default; con `=bash` se apaga.

---

## Estado actual (2026-10-29)

### Arranque (preflight, todo o nada)

`src/bin/mini_tui.zig` → `src/miniswe/grepy.zig`:

1. **Motor instalado.** `ensureBinaries` instala zg y codegraph con npm, pnpm o bun si faltan, y avisa en la terminal.
2. **Hechos reales del proyecto.** `collectFacts` reúne:
   - `codegraph status`: archivos y símbolos;
   - si existe `.zvec-grep/index.zvec`;
   - si `rg`, `zg` y `codegraph` están instalados.
3. **Índice.** `ensureIndex` construye lo que falte (`codegraph init -y`, `zg index`). Si el grafo sale sin símbolos, deshace el init y el repo queda como estaba.
4. **Veredicto.** O Grepy funciona o Thrifty no arranca, con el motivo real ("unsupported language: N files, 0 symbols", "needs ripgrep"…). No hay modo degradado.

Los avisos del preflight (instalación, "Building the Grepy index", "✓ Grepy index ready") ya no se borran al abrir la sesión: el arranque los empuja al scrollback en vez de limpiar pantalla y scrollback (auditoría, `arranque-borra-scrollback`).

Privacidad y ruido:

- Thrifty lanza codegraph con `DO_NOT_TRACK=1`; el buscador no reenvía
  telemetría aunque la configuración global del usuario la tenga activada.
- `exact` incluye dotfiles útiles, corta líneas minificadas en 4096 columnas y
  omite `node_modules/**` (salvo que ése sea el path solicitado) y `.git/**`.
- `filename` usa `rg --files`, no `find -name`: respeta `.gitignore` y los
  filtros `path`, `file_type`, `include`, `ignore_case` y `limit`.
- Con `limit`, exact/filename usan `set -o pipefail; ... | head -n N`: el tope
  es global y un "sin coincidencias" sigue llegando con exit 1.

### Veto en bash

`grepy.bashSearchViolation` rechaza `grep`, `rg`, `ag`, `ack`, `zg`, `codegraph`, `git grep` y similares cuando se usan como comando. El modelo recibe un FormatError que le indica usar Grepy. Filtrar la salida de otro comando (`cmd | grep x`) sigue permitido. El texto entre comillas y los heredocs cuentan como datos, no como búsquedas.

En la TUI ese FormatError llega dentro del template propio (`src/miniswe/tui/config/format_error.zig`): «Your tool call could not be run: <error>…call the Grepy tool instead…</error> Fix the call and try again.», sin la guía batch del `format_error_template` del YAML («Every response needs to use the 'bash' tool… COMPLETE_TASK»). `agent.tui_format_error_template` lo reemplaza; el flujo batch sigue con el del YAML.

### Qué ve el modelo de Grepy

**Solo la descripción del tool** (`src/miniswe/models/actions_toolcall.zig`, `grepyTool`) llega en todos los requests. El bloque `search_template` del `mini.yaml` builtin no llega si el usuario tiene su propio `mini.yaml`, que reemplaza al builtin completo; es el caso del config actual (ver Pendientes).

Descripción vigente:

```
Search and map the code. The ONLY way to search files or code: never run rg, grep, ag, find -name or codegraph in bash. Pick the mode by what you bring: exact (text or regex inside files), filename (part of a path/name), concept (an idea, no name), graph (a symbol: its code or its relations).
graph reads the code graph, not the text, so one short call answers what takes exact several:
- node: a function's source plus who calls it and what it calls. Use it to find and read a function you know by name.
- impact: everything that breaks if the symbol changes. Before changing a function, run graph impact on it to see what breaks.
- callers / callees: follow a call chain.
- affected: the test files that cover a changed file.
Use exact for strings, messages, config keys and non-code text; use filename to locate files by name/path. When codegraph is available and you change a function's signature, the harness also runs graph impact on it and appends the result to that command's output.
```

- `mode`: "What you bring: exact (text or regex inside files), filename (part of a path/name), concept (an idea, no name), graph (a symbol: its code or relations), auto (unsure)."
- `graph_op`: "For graph (default impact). impact: …; callers/callees: …; node: …; affected: …; explore: broad, large dump."

### Ruteo

- `graph_op` sin `mode` (o con `auto`) → `graph`. Es la forma en que el modelo lo pide cuando entiende las ops.
- `graph` sin `graph_op` → `impact`.
- Un `mode` explícito (`exact`, `concept`) manda sobre `graph_op`.
- `auto` sin `graph_op` → `exact` si es un identificador o regex, `concept` si es una frase.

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
5. Al final corre `codegraph sync -q` para que las consultas siguientes vean el código nuevo.

Cada comando del radio corre en una arena propia; su salida útil se copia al
historial y la arena se libera al terminar el comando (no espera a salir de
Thrifty).

El orden importa. Codegraph **no** reindexa al consultar, así que justo después de la edición el grafo describe el código de antes; eso es lo que se quiere. Después del `sync`, los callers de una función renombrada desaparecen del grafo (verificado).

Lenguajes en los que detecta definiciones:
- Rust y Zig: `fn`, con modificadores (`pub(crate)`, `async`, `extern "C"`…).
- Python: `def`.
- JS/TS: `function`, `function*`, `export default function`.
- Go: `func`, con receptor y genéricos.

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

---

## Pendientes

Ordenados por valor esperado.

1. **Frescura del grafo después de ediciones que `edit_watch` no ve.** El `sync` solo corre cuando el comando nombra los archivos que cambia. `cargo fmt`, generadores de código, `git checkout`/`pull` o scripts que tocan otros archivos dejan el grafo viejo, y las consultas `graph` siguientes devuelven relaciones viejas. Opción barata: `codegraph sync -q` justo antes de cada llamada `graph` (~0.2 s).
2. **Frescura del índice de zg.** No se ha verificado si `zg` reindexa solo; los resultados de `concept` podrían envejecer con las ediciones. Medir y, si hace falta, reindexar de forma incremental después de editar.
3. **Uso real del grafo.** La evaluación mide la primera decisión del modelo. Falta saber cuánto lo usa en sesiones reales de varios pasos. Idea: registrar localmente el modo y la op de cada Grepy por sesión y revisar después de unos días de uso.
4. **Huecos en la detección de definiciones.**
   - Arrow functions y métodos de clase sin la palabra `function` (JS/TS).
   - Kotlin `fun`.
   - Ruby `def` sin paréntesis.
   - Java, C#, C/C++: no hay palabra clave; requeriría otro enfoque, por ejemplo preguntarle a codegraph por los símbolos del archivo en lugar de parsear.
5. **Cambios de semántica en el cuerpo.** Por diseño no disparan radio. Si en la práctica aparecen callers rotos por cambios de comportamiento (no de firma), reconsiderar.
6. **El radio es solo de profundidad 1.** Los dependientes transitivos no se incluyen; el modelo puede pedir `impact` completo. Revisar si hace falta un resumen de profundidad 2.
7. **`affected` en Rust no es accionable.** Para `src/secrets.rs` lista 62 archivos de test, y en Rust los tests corren por crate, no por archivo. Evaluar filtrarlo o recomendarlo solo para JS/TS y Python.
8. **`explore` es ruido caro.** Ya no es el default, pero sigue en el enum. Opciones: quitarlo, limitar su salida o dejarlo solo para consultas en lenguaje natural.
9. **`search_template` del `mini.yaml` builtin.** Duplica la descripción del tool y no llega a quien tiene su propio yaml. Decidir si se elimina o se fusiona. Está fijado por el contrato `mini.yaml trae el bloque de Grepy` (unit `grepy`), así que cambiarlo requiere autorización firmada en `contratos_violados_autorizados.md`.
10. **Llevar al repo el harness de evaluación.** Las evaluaciones A/B se corrieron con scripts en el scratchpad de la sesión, que es efímero. Conviene llevarlos a `audit/` para repetir las mediciones cuando cambie la descripción o el modelo (ver Método).

## Optimizaciones futuras (ideas)

- **Radio también para métodos de interfaces y traits:** cambiar la firma de un `trait` o `interface` rompe a todos los implementadores, no solo a los callers.
- **`node` en lugar de `sed -n`:** si el modelo intenta leer una función conocida con `cat`/`sed` sobre su archivo, se le podría sugerir `graph node`, con menos tokens y la traza incluida. Requiere detectar la lectura y ver si conviene.
- **Resumen de radio aún más corto** para símbolos con muchos dependientes: agrupar por directorio en lugar de listar cada símbolo.
- **`affected` después del radio:** sugerir los tests a correr junto con los callers, en lenguajes donde sea accionable.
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
