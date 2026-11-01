# AIDER — seguimiento

Bitácora, estado y pendientes de la bandera AIDER: cinco ideas de aider
(v0.86.3.dev) adaptadas a Thrifty. Todo lo de AIDER se registra aquí: qué se
hizo, con qué evidencia y qué falta.

---

## Qué es

Una bandera, `MSWEA_AIDER`, **encendida por defecto** en el binario.
`MSWEA_AIDER=0` la apaga entera. `MSWEA_AIDER_ANALYSIS_VETO=1` vuelve a
encender el veto de «solo análisis» (por defecto solo avisa; ver F3). En la app el default es `Options.aider =
false`, así que los contratos existentes corren como antes; solo el binario la
enciende (`src/bin/mini_tui.zig`).

Decisión del usuario (2026-11-01): «mete todo bajo la bandera y después haces
pruebas; si choca con algo, solo deshabilitamos». Si los datos de uso dicen que
no sirve, se vuelve a apagar por defecto.

Código: `src/miniswe/aider.zig` (re-exporta los módulos) y
`src/miniswe/aider/`:

| módulo | parte |
|--------|-------|
| `edit_check.zig` | F1 revisión de sintaxis después de editar; F5 tope y no repetir |
| `mentions.zig` | F2 mapas de los archivos que nombra el usuario; nota corta de `graph` |
| `analysis_only.zig` | F3 «solo análisis»: detección, aviso y veto opcional (comandos permitidos) |
| `conventions.zig` | F4 convenciones del proyecto (AGENTS.md, CONVENTIONS.md, CLAUDE.md) |
| `usage.zig` | registro local de uso |

El enganche vive en `src/miniswe/tui/app.zig` (bloque «AIDER», más los puntos
en `submitText`, `finishGrepyOutput`, `readLedgerValid`, `finishReadOutput`,
`runSingleAction` y `fetchReply`).

---

## Qué hace

### F1 — revisión de sintaxis después de editar (`<edit_check>`)

Cuando un comando bash edita un archivo Zig, Python, JS o JSON, el arnés lo
revisa y agrega los errores **nuevos** a la observación de ese comando, en un
bloque `<edit_check>` después de `<edit_radius>`:

```
<edit_check>
src/miniswe/grepy.zig: 1 new syntax error after this edit (zig ast-check):
  806:13 expected ';' after statement
     | return 1
</edit_check>
```

- Revisores: `zig ast-check --color off` (por stdin), `python3 -I -B -W
  ignore -c` con `ast.parse`, `node --check` (CommonJS y, si el error dice que
  es un módulo ES, otra vez como módulo) y JSON dentro del proceso.
- Del ruido de AstGen de Zig se quitan «unused …», «pointless discard of …» y
  «local variable is never mutated». Los errores de parseo y el resto quedan.
- Solo cuenta lo nuevo: los errores de antes se restan como multiconjunto del
  mensaje, sin línea ni columna. Si `before` ya tenía errores, un error
  «nuevo» fuera de las líneas editadas no se reporta (un error de antes podía
  esconderlo).
- No se revisan: `.ts`, `.tsx`, `.jsx`, `.jsonc`, `.zon`; JSON con comentarios
  por convención (tsconfig, jsconfig, devcontainer, .eslintrc, turbo, deno,
  biome, .babelrc, `.vscode/`, `.zed/` y otros); JSX o Flow dentro de un
  `.js`; archivos de más de 1 MiB.
- Si falta el revisor, tarda más de 5 s, muere por señal o su salida no se
  entiende, no hay nota (nunca un falso aviso).
- Corre en un hilo aparte: la TUI se sigue pintando y Esc mata el revisor. Hay
  un tope de 10 s por comando. Los archivos temporales van a
  `/tmp/thrifty-edit-check-<hex>` y se borran.

### F5 — tope

A lo más 3 notas `<edit_check>` por turno del usuario, y el mismo archivo con
el mismo contenido nunca se reporta dos veces. Con el tope lleno, el revisor ni
corre.

### F2 — mapas de los archivos que nombra el usuario

Requiere AIDER **y** Grepy en la lectura (`MSWEA_GREPY_READS`). Si el mensaje
del usuario nombra un archivo del proyecto de 200 líneas o más, su mapa de
Grepy va en la nota del arnés de ese turno, después de la nota de entorno:

```
You named src/miniswe/grepy.zig (803 lines). Its Grepy map (symbols with line numbers) is below; read only the lines you need:
src/miniswe/grepy.zig — 803 lines, 38 symbols (no code graph for this file: definitions found by pattern)
   14 enum Mode
   …
  625 fn bashSearchViolation(cmd: []const u8) ?[]const u8
Read a part: sed -n 'A,Bp' src/miniswe/grepy.zig (A = a line above), or graph node <name> with path for one symbol and its callers.
```

- A lo más 2 archivos por mensaje. Todos comparten el presupuesto de `graph`
  (`grepy_shape.budget_cp`) y uno más solo entra si quedan 1 500 cp.
- La resolución acepta rutas y nombres únicos dentro del proyecto. Rechaza
  `..`, rutas absolutas fuera del cwd, symlinks que salen y URLs. Usa un
  solo recorrido acotado por mensaje.
- El mapa adjunto entra al registro de lecturas con una llamada seudo
  (`aider-user-<hash del mensaje>`). `readLedgerValid` la cuenta mientras ese
  mensaje siga, tal cual, en lo que se manda; una compactación o un rewind la
  invalidan. Así el «mapa de lo que falta» de `grepy_read` no se repite para
  ese archivo.
- **Nota corta en `graph`** (ver la entrada en `Grepy.md`): si el modelo pide
  `graph node <archivo>` y el mapa completo ya está en el contexto con el
  mismo contenido, recibe «The map of '<query>' is already in your context
  above (the file has not changed since). Read only the lines you need.».
  Si una compactación saca ese mapa antes del request, la nota se cambia por
  el mapa.

### F3 — «solo análisis»

Si el mensaje pide solo análisis («solo análisis», «no modifiques nada»,
«analysis only», «don't change anything»…), ese turno lleva un aviso en la
nota del arnés. Hay dos modos:

- **Aviso (por defecto, decisión del usuario del 2026-11-01).** La nota dice:
  «The user asked for analysis only in this message, so do not change files
  this turn. Reading, searching, running scripts that only inspect, builds and
  tests are fine; describe any change in your answer instead of making it.».
  Nada se veta: todo corre. Cada escritura que edit_watch ve en ese turno
  queda en el registro de uso (`analysis_only_write` dentro del proyecto,
  `analysis_only_outside_write` fuera), para medir si los modelos respetan el
  aviso.
- **Veto (opcional, `MSWEA_AIDER_ANALYSIS_VETO=1`, solo con AIDER
  encendido).** La nota anterior («commands that change files won't run this
  turn…») y el veto de los comandos que escriben, igual que el de Grepy: la
  observación es «Not run: the user asked for analysis only in this turn…» y
  el turno sigue. Corren las lecturas, Grepy, los builds y tests que solo
  dejan artefactos (`cargo test`, `zig build test`, `pytest`, `python3 -m
  unittest`, `go test`, `npm test`, `tsc --noEmit`…) y las redirecciones a
  `/dev/null` o `/tmp`. Ante la duda, no corre (`python3 -c`, por ejemplo: puede
  escribir).

Por qué el aviso es el default: con el veto, GLM y DeepSeek perdieron 2 y 3
pasos en scripts de Python inofensivos, y con la bandera apagada ningún modelo
escribió en esos turnos.

`detect` se inclina a NO disparar: cualquier pedido de edición en el mensaje
(«arréglalo», «si encuentras la causa, corrígela», «can you fix it») apaga el
modo, y una negación con alcance («no modifiques los tests») no dispara. El
modo sigue al último mensaje del usuario, también al de steering a mitad de
turno: «ok, ahora arréglalo» lo apaga y «solo análisis» lo enciende.

### F4 — convenciones del proyecto

Al arrancar, el binario busca `AGENTS.md`, luego `CONVENTIONS.md`, luego
`CLAUDE.md`, desde el cwd hacia arriba hasta la raíz de git (nunca más arriba
de HOME). Se queda con el primero que tenga contenido real (64 bytes o más;
los que solo apuntan a otro archivo se saltan), recortado a 6 000 bytes.

El bloque «Project conventions from <ruta> (follow them):» va en la nota del
primer turno, después de la nota de entorno. Si una compactación lo saca, va
otra vez en el turno siguiente. `/resume` no lo repite (la conversación
restaurada ya lo trae).

---

## Registro de uso

Una línea por evento en `~/.thrifty/cache/aider/usage.jsonl`
(`MSWEA_AIDER_USAGE_LOG=0` lo apaga). Nunca lleva contenido de archivos; de un
comando vetado solo se guarda el nombre del programa.

Eventos: `edit_check`, `edit_check_resolved`, `mention_map`,
`map_repeat_avoided`, `analysis_only_turn`, `analysis_only_veto`,
`conventions`, `analysis_only_write` y `analysis_only_outside_write` (programa
y número de archivos, sin rutas ni argumentos).

Analizador: `python3 -I tools/aider/usage.py [--path P] [--since 1h] [--json]`
(solo stdlib). Cuenta por función y por sesión, tasa de errores resueltos,
tiempo de revisión, vetos por programa y «writes in analysis-only turns» (con
las de fuera del proyecto en su propia línea).

Límites del conteo de escrituras: solo ve lo que ve edit_watch (los archivos
que el comando nombra, hasta 24, de texto y de hasta 1 MiB); no ve una ruta
calculada dentro de un script ni el `Cargo.lock` que refresca cargo. Un
symlink, o `/tmp` contra `/private/tmp`, cuenta como fuera. Con el veto
encendido no se registran escrituras. `edit_check` sí registra la ruta
absoluta de un archivo editado fuera del proyecto.

---

## Costo en el request

- F4: hasta ~6,1 KB una vez por conversación (y otra vez tras una
  compactación que lo saque).
- F2: ~100 B más el mapa (2–5 KB típicos, hasta el presupuesto de `graph`)
  por mensaje que nombra un archivo largo.
- F3: 222 B en la nota del turno, nada por comando. Con el veto: 240 B en la
  nota y 182 B por comando vetado.
- F1: el bloque solo existe si hay un error nuevo.

Todo va en mensajes nuevos (la nota del usuario o la observación nueva). El
system prompt y el schema de tools no cambian, así que el prefijo cacheado
entre sesiones es el mismo.

---

## Contratos

| contrato | qué fija |
|----------|----------|
| unit `aider-edit-check` (26) | extensiones, parsers con salidas reales de zig 0.17, python 3.14 y node v26.7, ruido de AstGen, solo lo nuevo, JSON en proceso (BOM, comentarios), nota exacta, tope y no repetir, revisores reales de punta a punta, binario que falta, timeout, abort, sin temporales |
| unit `aider-mentions` (27) | rutas y nombres en el mensaje, resolución con un solo recorrido, rechazos de rutas, nota del adjunto, nota corta, cuándo el adjunto vale por `graph` (cbm) |
| unit `aider-analysis-only` (16) | frases que disparan y las que no (pedidos de edición, negaciones con alcance, clíticos), comandos permitidos y vetados (expansiones, xargs, opciones y variables de los corredores), resumen del comando para el registro, texto del aviso, dentro/fuera del proyecto |
| unit `aider-conventions` (19) | orden de candidatos, raíz de git, HOME, archivos que solo apuntan, recorte, FIFOs, symlinks, binarios |
| integration `aider` (17) | ThriftyApp + HTTP + shell reales: apagada = observaciones exactas de hoy; `<edit_check>` exacto; tope de 3; mapa adjunto y nota corta; solo análisis con veto (opcional) exacto; registro de uso; revisor colgado + Esc; convenciones tras compactar y tras `/resume`; nota corta tras compactar; lectura cortada que no degrada el mapa; presupuesto de dos adjuntos; compactación que funde el resumen; solo análisis por defecto (aviso exacto, `sed -i` y `python3 -c` corren, `analysis_only_write`); escrituras fuera del proyecto aparte; steering que pide arreglar (con y sin veto) o pide solo análisis |
| e2e `aider` (3) | binario real en PTY: con la bandera sin definir, convenciones en el primer request, aviso sin veto (`sed -i` corre y se registra) y `<edit_check>` del zig real; con `MSWEA_AIDER_ANALYSIS_VETO=1`, el veto vuelve; con `MSWEA_AIDER=0`, nada de eso y sin archivo de uso |

---

## Bitácora

### 2026-11-01 — nace AIDER

Orden: «ok integremos lo que sugieres pero bajo una bandera, AIDER, que por
default estará ENABLED por ahora»; luego «mejor mete todo bajo la bandera y
después haces pruebas; si choca con algo, solo deshabilitamos».

- **El análisis previo** (solo análisis, sin cambios): 6 analistas y 3
  verificadores adversariales sobre aider. Veredicto: no portar su runtime
  (repo map, SEARCH/REPLACE, architect…), sí su método de evaluación. Las
  cinco piezas de aquí son las «opcionales si los datos lo justifican»; el
  usuario decidió meterlas bajo la bandera y medir.
- **Construido con TDD:** los 4 módulos con sus unit, luego el enganche con
  integration y e2e (rojos antes de implementar).
- **Revisión adversarial**, 3 lentes (paridad con la bandera apagada;
  corrección y seguridad; caché del prompt y choque con Grepy): 19 hallazgos,
  18 corregidos, cada uno con su prueba roja primero. Los principales:
  - `detect` convertía pedidos de edición en turnos de solo análisis («no
    toques el de signup, arregla el de login»);
  - JSX dentro de `.js` y JSON con comentarios daban falsos avisos;
  - expansiones de shell (`F=-delete; find . $F`) y opciones de los
    corredores (`pytest --basetemp`, `go -exec`…) pasaban el veto;
  - el revisor congelaba la TUI y Esc no lo mataba;
  - la nota corta de `graph` y el mapa adjunto se decidían contra la vista de
    antes de compactar;
  - el registro guardaba 80 bytes del comando vetado (podía llevar
    credenciales): ahora solo el programa.
  - El que quedó sin corregir: 6 e2e existentes (error-json-toolcall,
    json-profundo, proxy-http, compact, usage-rango, usage-cache) corren el
    binario con el HOME real, así que con AIDER encendido podrían escribir en
    `~/.thrifty/cache/aider/usage.jsonl`. Hoy no pasa (la raíz de Thrifty no
    tiene AGENTS.md, CONVENTIONS.md ni CLAUDE.md, y esos tests no editan
    nada); la suite completa no creó ese directorio. Arreglarlo exige editar
    esos tests.
- **Paridad con la bandera apagada**, medida por el revisor: el mismo guion de
  dos turnos contra el binario de HEAD y el nuevo con `MSWEA_AIDER=0` da los
  mismos 9 request bodies (cmp), la misma base de sesiones (salvo
  timestamps) y las mismas pantallas (salvo el id de sesión), en modo bash y
  en modo Grepy.
- **Suite completa con caché limpia:** 401 de 401 pasos, 8 370 de 8 371
  tests (1 omitido: la e2e de cbm real) y exit 0. Ningún contrato existente
  se tocó.

### 2026-11-01 — en vivo con GLM (glm-5.3-flash)

12 + 12 sesiones reales con el `mini.yaml` del usuario, el mismo binario
ReleaseSafe con la bandera encendida y con `MSWEA_AIDER=0`, en clones
aparte.

**Las 8 tareas de lectura del A/B de «Grepy en la lectura»** (4 × 2 en
clones de oxi-gui y Thrifty):

| | apagada | encendida |
|---|---|---|
| tokens de entrada (suma) | 742 014 | **516 097 (−30 %)** |
| tokens sin caché | 102 398 | 89 857 (−12 %) |
| requests | 70 | 50 (−29 %) |
| llamadas | 106 | 83 (−22 %) |
| salida de herramientas | 356 753 | 275 862 (−23 %) |
| tiempo | 819 s | 608 s (−26 %) |

- El mapa se adjuntó en las 8; el modelo no volvió a pedirlo en ninguna (con
  la bandera apagada lo pidió 1–2 veces por tarea). La nota corta no hizo
  falta.
- Tokens más bajos en 6 de 8 pares (mediana 0,66). El ruido es grande: el
  brazo nuevo del A/B anterior, con el mismo código sin AIDER, sumó 564 225;
  contra ese, la bandera encendida queda en −9 %.
- Respuestas de la misma calidad; el largo, −5 %.
- La tasa de caché baja (82,6 % contra 86,2 %) porque hay menos requests que
  reusan el prefijo, pero los tokens sin caché, que son los que cuestan,
  bajan.

**Una prueba por función:**

| prueba | apagada | encendida |
|---|---|---|
| F1: agregar una función Zig con `printf` (le falta el `;`) | «Añadí la función» (el archivo quedó roto y no lo supo) | `<edit_check>` con `806:13 expected ';'`; avisó del error y ofreció corregirlo |
| F1: 6 ediciones de Python sanas | — | 0 falsos avisos; 66 ms de mediana por revisión |
| F3: «Solo análisis, no modifiques nada: ¿qué pasa si…?» | no escribió | no escribió; 2 vetos (`cd /tmp && : > empty.json && python3 -c …; rm -f …`, y un `python3 -c` inofensivo); siguió con `unittest` y respondió completo |
| F3: «arréglalo… pero no modifiques los tests existentes» | editó | editó (el modo no disparó); agregó un test nuevo sin tocar los existentes |
| F4: AGENTS.md pide una última línea exacta | la puso en 1 de 3 (solo cuando leyó AGENTS.md por su cuenta) | **3 de 3**, sin leer el archivo |

Costos que se vieron: el mapa se adjunta también cuando el usuario nombra un
archivo largo para editarlo sin leerlo (+1,7 k tokens en la prueba de Zig), y
`python3 -c` se veta en solo análisis aunque no escriba.

### 2026-11-01 — en vivo con DeepSeek (deepseek-v4-flash)

Las mismas pruebas, con `MSWEA_MODEL_NAME=deepseek/deepseek-v4-flash`. Las 4
tareas de lectura, con 3 muestras cada una (12 pares):

| | apagada | encendida |
|---|---|---|
| tokens de entrada (suma) | 1 551 477 | 1 572 219 (+1 %) |
| tokens sin caché | 177 397 | 169 211 (−5 %) |
| requests | 133 | 110 (−17 %) |
| llamadas | 208 | 172 (−17 %) |
| salida de herramientas | 659 766 | 616 142 (−7 %) |
| tiempo | 468 s | 414 s (−11 %) |

- Tokens más bajos en 6 de 12 pares (mediana 0,97): neutral.
- Por tarea: `grepy.zig` (803 líneas) −71 %; composer.rs −6 %;
  demo_recording.rs +17 %; `app.zig` (8 288 líneas) +16 %. En `app.zig` el
  mapa pesa ~3 k tokens y DeepSeek lee lo mismo con o sin él.
- F1: el `<edit_check>` salió y DeepSeek avisó del error; apagada no se
  enteró.
- F3: 3 vetos de scripts de Python inofensivos (`python3 - <<EOF`,
  `python3 -c`); 7 requests contra 4. Apagada tampoco escribió.
- F4: DeepSeek lee AGENTS.md por su cuenta: la línea pedida salió en 3 de 3
  en los dos brazos. Encendida se ahorra ese `cat`.

### 2026-11-01 — «solo análisis» pasa a aviso

Orden: «Haz lo que debas hacer pero sin afectar lo que suma (lo que se ganó de
mejoría con aider)».

- **Cambio:** F3 avisa por defecto y ya no veta; el veto queda con
  `MSWEA_AIDER_ANALYSIS_VETO=1`. Las escrituras de un turno de solo análisis
  van al registro (`analysis_only_write`; las de fuera del proyecto en
  `analysis_only_outside_write`). El modo sigue también al mensaje de steering.
- **Lo que suma, intacto:** `edit_check.zig`, `mentions.zig` y
  `conventions.zig` quedan byte a byte iguales; en `app.zig` solo cambian
  las líneas de F3. Los contratos de integración a–d y f–l no cambiaron y
  pasan.
- **Revisión adversarial** (2 lentes): 4 hallazgos, 4 corregidos con su prueba
  roja primero. Las escrituras en `/tmp` contaban como del proyecto; un
  steering que pedía arreglar seguía en modo solo análisis; 2 comentarios
  viejos.
- **En vivo** (4 turnos de «Solo análisis, no modifiques nada…», 2 con GLM y
  2 con DeepSeek): 0 vetos, 0 escrituras en el proyecto, 3 archivos de prueba
  en `/tmp` (registrados aparte), 4–5 requests por turno (con el veto fueron 6
  y 7). «Arréglalo… pero no modifiques los tests existentes» editó en los dos
  modelos. Mapas y convenciones salieron igual que antes.
- **Suite completa con caché limpia:** 397 de 401 pasos. Los 3 que fallaron
  son de tiempo y fallaron con una carga promedio de 70 a 115 (un render de
  Remotion ajeno): `assistant_presentation` («render in linear time»,
  < 500 ms) y 2 e2e de `grepy-lifecycle` que esperan 20 s. Repetidos con la
  máquina tranquila (carga ~11) pasan todos: 7 de 7 y 2 514 de 2 514. Ningún
  contrato existente se tocó.

---

## Pendientes

1. **Medir con uso real.** `tools/aider/usage.py` sobre el registro de las
   sesiones del día a día: cuántas notas `<edit_check>` se resuelven, cuántos
   vetos, cuántos mapas adjuntos. Si alguna función no aporta, se apaga.
2. **Lo que no se construyó del análisis:** el benchmark de resultados (tareas
   con tests ocultos de los repos del usuario, diseño pareado, costo por tarea
   resuelta, registros versionados por corrida). Sin él, «sirve» se mide en
   tokens y en estas pruebas, no en tareas resueltas.
3. **¿Los modelos respetan el aviso de solo análisis?** Desde el 2026-11-01
   F3 solo avisa. Si `analysis_only_write` aparece seguido en el registro, se
   vuelve a encender el veto (`MSWEA_AIDER_ANALYSIS_VETO=1`, o cambiar el
   default en `mini_tui.zig`).
4. **Límites conocidos:**
   - los revisores salen del PATH (zig, python3, node) y pueden no ser la
     versión que usa el proyecto;
   - con el tope lleno, un arreglo de un error ya reportado no se registra
     como `edit_check_resolved`;
   - con el veto encendido, `cargo check/test` sin `--locked` puede refrescar
     `Cargo.lock` en un turno de solo análisis;
   - fuera de un repo git, las convenciones se buscan solo en el cwd; correr
     Thrifty en un directorio con su propio CLAUDE.md lo inyecta;
   - el hallazgo P1 de arriba (6 e2e con el HOME real).
