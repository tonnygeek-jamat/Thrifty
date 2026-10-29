# Plan de arreglos — auditoría del 28-oct-2026

> Cómo se está arreglando todo lo encontrado en la auditoría del binario `thrifty`
> (194 problemas verificados). Documento de trabajo: el estado de cada cluster
> cambia a medida que avanzan las oleadas; los planes de implementación
> pormenorizados viven en `fixplan/plans.json` (ver §7).

Generado el 28-oct-2026. Estado: oleada 1 en curso.

---

## 1. Qué es esto

La auditoría del 28-oct dio **291 hallazgos**; cada uno fue verificado por un segundo
agente que intentó refutarlo (4 cayeron). Tras quitar repetidos quedaron **194
problemas distintos** — 0 críticos, 18 altos, 90 medios, 86 bajos — que este plan
arregla completos. La lista navegable con la descripción de cada uno está en
https://claude.ai/artifact/FXZ4pa93Gu9jarBg9Bhud8

## 2. Cómo se ejecuta

- **Todo en una rama aparte:** `fix/auditoria`. `main` queda intacto y nada se
  sube a GitHub hasta que el dueño apruebe el resultado final.
- **21 lotes** (uno por tema), agrupados en **7 oleadas** de 3 lotes. Dentro de cada
  oleada los 3 lotes se implementan en paralelo, cada uno en su worktree y su rama
  `fix/<tema>`.
- **Por lote:** implementación por partes (secuenciales) → **revisión adversarial**
  (un agente distinto intenta romper cada arreglo, lo reproduce en PTY cuando
  puede, y termina lo incompleto) → **merge secuencial** a `fix/auditoria`, uno a la
  vez, con la **suite completa** en verde tras cada merge. Si un merge no llega a
  verde, se revierte y se reporta: `fix/auditoria` nunca queda en rojo.
- Entre oleadas, el orquestador revisa resultados, disco y RAM antes de lanzar
  la siguiente.
- Cada lote tiene **un contrato nuevo por nivel** (`fix-<tema>` en unit, integration
  y e2e, registrado en `build.zig`) más la regresión de todos los contratos
  existentes que toquen el código cambiado.
- Cada lote tiene su **rango de puertos** propio (20000–20839) para que los
  servidores falsos de tests en paralelo no choquen.

## 3. Reglas fijas

- Cambios **aditivos**: no se rompe lo que funciona.
- Todo cambio de código lleva tests **unit + integration + e2e**; cada test debe
  fallar contra el comportamiento viejo.
- Los contratos existentes bajo `tests/` solo cambian cuando un arreglo lo exige
  (autorizado por el dueño). Cada cambio queda numerado en
  `contratos_violados_autorizados.md` bajo la firma del 2026-10-28 10:58 CST.
- Cambios de Grepy actualizan `Grepy.md`.
- Nunca se toca `~/.local/bin`, la config real ni las sesiones reales; nunca se
  imprime ninguna API key; los tests usan servidores falsos locales.

## 4. Decisiones de producto

### 4.1 Decididas directamente por el dueño

| # | Tema | Decisión |
|---|---|---|
| 1 | Aprobación de comandos | Solo los **destructivos** piden confirmación (Enter corre, Esc rechaza): rm -r, git push --force, git reset --hard, sudo, curl\|sh… El resto corre directo aunque el yaml diga `mode: confirm`. Se apaga con `agent.guard_destructive: false` |
| 2 | `./mini.yaml` del proyecto | **thrifty lo ignora**; solo se carga con `--config`. El binario `mini` conserva el orden upstream |
| 3 | Contratos | **Autorizada** su modificación cuando un arreglo lo exija, con entrada firmada en el registro |
| 4 | Linux | Portar, compilar para gnu y musl, y correr la suite en Docker (colima) |
| 5 | Ctrl+C | En reposo limpia el borrador/cierra el picker y sale solo si no hay nada abierto; en turno avisa «again to cancel» en el footer y el segundo corta |
| 6 | Binario diario | `zig build install:thrifty` en ReleaseSafe a `zig-out/thrifty/bin`; los tests ya no reinstalan el binario de uso |
| 7 | Límites | `cost_limit`/`step_limit` cuentan **por sesión** (no por proceso); `/limits` los muestra o sube |
| 8 | Grepy npm | Antes de instalar zg/codegraph pregunta **[Y/n]** y muestra el comando; versiones fijadas siempre |
| 9 | Reintentos HTTP | Aprobado completo, incluido leer `Retry-After` (reescritura delicada del POST en httpclient) con las garantías extra del §5 |

### 4.2 Resto de decisiones

En otros 47 clusters existía una elección de producto; se aplica **la opción
recomendada por el planificador** (texto completo en `fixrun/DECISIONES.md`). Los
principales:

- `menu-enter-prefijo-ambiguo` (comandos-slash)
- `slash-durante-turno` (comandos-slash)
- `model-arg-literal` (comandos-slash)
- `handles-no-pedidos` (compactacion-contexto)
- `ventana-no-sigue-modelo` (compactacion-contexto)
- `cwd-en-system-prompt` (config-arranque)
- `environment-ignorado` (ejecucion-comandos)
- `historial-composer` (entrada-teclado)
- `indice-desactualizado` (grepy-radio)
- `sin-busqueda-por-nombre` (grepy-radio)
- `exact-opciones-rg` (grepy-radio)
- `mode-null-graph-op` (grepy-radio)
- `carpeta-vacia-no-arranca` (grepy-radio)
- `picker-gitignore-tope` (imagenes-picker)
- `limite-imagenes-sesion` (imagenes-picker)
- `image-rutas` (imagenes-picker)
- `imagenes-tope-heic` (imagenes-picker)
- `tablas-anchas` (markdown-respuesta)
- `regla-horizontal-60` (markdown-respuesta)
- `links-osc8` (markdown-respuesta)
- `arenas-por-query` (memoria-rendimiento)
- `clon-transcript-por-escritura` (memoria-rendimiento)
- `ruteo-proveedor-y-clave` (modelos-http)
- `effort-sin-validar` (modelos-http)
- `sin-proxy-ni-keepalive` (modelos-http)
- `entorno-con-secretos` (seguridad)
- `resume-sin-separador` (sesiones)
- `sesiones-sin-poda` (sesiones)
- `resume-n-alcance` (sesiones)
- `cwd-exacto` (sesiones)
- `arranque-borra-scrollback` (terminal-salida)
- `sin-suspender-ni-tmux` (terminal-salida)
- `smoke-hf-pasa-vacio` (tests-contratos)
- `marca-tx-en-cancelacion` (turno-cancelacion)
- `plantillas-bytes-vs-chars` (utf8-plantillas)
- `jinja-subconjunto` (utf8-plantillas)
- `textos-espanol-al-modelo` (utf8-plantillas)
- `tema-persistencia` (ux-mejoras)
- `notificacion-fin-turno` (ux-mejoras)
- `exportar-sesion` (ux-mejoras)

Casos especiales:

- `cwd-en-system-prompt`: **no se aplica sin visto bueno posterior**. Mover la
  línea de entorno al final del prompt mejora el cache entre proyectos, pero el
  prompt está medido contra glm-5.3-flash; hay que repetir la evaluación (con
  llamadas reales) antes de cambiarlo.
- `contratos-sin-firma`: las entradas retroactivas (#25, #28, #33…) se agregan
  marcadas «pendiente de ratificación del usuario»; la firma de hoy no cubre
  cambios anteriores.
- `undo`: se llama `/revert` para no romper el contrato que prohíbe `/undo`.

## 4-bis. Garantías extra para la política de reintentos

Aprobación condicionada a «que todo quede bien cableado y funcionando»:

1. El POST reescrito debe comportarse igual que `client.fetch` en todo lo demás
   (cuerpo, compresión, códigos, TLS, errores).
2. Deben pasar TODOS los contratos que hacen requests: litellm-model,
   litellm-response-model, textbased-models, providers, hello-world,
   usage-cache, compaction-app, session-resume, tui-compact, tui-usage-cache,
   agent-*-run, entre otros.
3. El e2e con binario real cubre: 503 que se recupera mostrando «reintentando
   n/max»; 429 con Retry-After corto respetado; 429 de cuota z.ai (1113) que para
   de inmediato con el mensaje real; 422 que para de inmediato; Esc durante la espera.

## 5. Las 7 oleadas — índice de los 194 arreglos

Leyenda: `[estado]` = hecho (commiteado en su rama) · en curso · pendiente.
Severidad y esfuerzo (S/M/L) según la auditoría y el plan.

### Oleada 1

#### Lote `terminal-salida` — contrato `fix-terminal-salida` · puertos 20000–20039 · rama `fix/terminal-salida`

*Parte 1*

- [hecho] `autowrap-apagado-al-salir` — Al salir con /quit, /exit o Ctrl+C el terminal queda sin autowrap: el ?7l del arranque nunca se revierte · alto, bug, esfuerzo S
- [hecho] `arranque-error-sin-restaurar` — Un error de arranque tras armar la TUI (YAML, modelo, plantilla) sale sin restaurar el terminal · medio, bug, esfuerzo S
- [en curso] `senales-sin-limpieza` — SIGTERM/SIGHUP/SIGINT no restauran termios ni matan el grupo del hijo, y el handler se instala tarde · medio, bug, esfuerzo M
- [en curso] `sin-panic-handler` — Sin panic handler: un panic deja el terminal en modo kitty, sin autowrap ni termios y el comando huérfano · medio, issue, esfuerzo S
- [hecho] `arranque-borra-scrollback` — Cada arranque borra pantalla y todo el scrollback (ED 2 + 3J), incluidos los avisos de Grepy recién impresos · medio, bug, esfuerzo S
- [hecho] `sonda-cpr-fallback` — Si la sonda CPR no responde, se asume la última fila y el header de bienvenida sube al scrollback · medio, bug, esfuerzo S
- [en curso] `error-event-loop-silencioso` — Si el event loop falla, el error se borra de la pantalla y el proceso sale con código 0 · bajo, bug, esfuerzo S

*Parte 2*

- [en curso] `sin-suspender-ni-tmux` — Se perdió Ctrl-Z (suspender) y la rama tmux de fx: dentro de tmux se negocia el protocolo kitty · bajo, gap, esfuerzo M

#### Lote `utf8-plantillas` — contrato `fix-utf8-plantillas` · puertos 20040–20079 · rama `fix/utf8-plantillas`

*Parte 1*

- [hecho] `tojson-utf8-invalido` — tojson deja pasar UTF-8 inválido al body del request o aborta con panic ante secuencias truncadas · alto, bug, esfuerzo M
- [hecho] `plantillas-bytes-vs-chars` — Plantillas: `| length` y los slices cuentan bytes y no caracteres como Jinja2 · alto, bug, esfuerzo M
- [hecho] `repair-mojibake-panic` — repairMojibake entra en pánico si el texto termina en una secuencia UTF-8 truncada de 3 o 4 bytes · bajo, bug, esfuerzo S

*Parte 2*

- [en curso] `jinja-subconjunto` — Jinja fuera del subconjunto (trim, ~, for) solo falla en runtime y {# #} llega literal al modelo · medio, issue, esfuerzo L
- [en curso] `formaterror-contradice-prompt` — El FormatError (template del yaml + texto fijo) contradice el system prompt de la TUI y queda en el historial · medio, bug, esfuerzo M
- [en curso] `textos-espanol-al-modelo` — Llegan al modelo marcadores de la UI en español aunque los templates del arnés están en inglés · bajo, bug, esfuerzo S

#### Lote `modelos-http` — contrato `fix-modelos-http` · puertos 20080–20119 · rama `fix/modelos-http`

*Parte 1*

- [hecho] `body-no-objeto-panic` — Una respuesta 200 con JSON válido que no es objeto (null, [], string) tumba el proceso con panic · medio, bug, esfuerzo S
- [hecho] `sin-timeout-http` — No hay timeout HTTP (timeout_seconds=120 es código muerto): un proveedor colgado deja «Thinking» sin fin · medio, issue, esfuerzo M
- [hecho] `errores-proveedor-mal-atribuidos` — Un 401/503 de cualquier proveedor se atribuye al «gateway local» y se pierde el mensaje del proveedor · medio, bug, esfuerzo M

*Parte 2*

- [en curso] `politica-reintentos` — Reintentos ciegos: 4xx definitivos y cuotas agotadas se reintentan ~4 min sin aviso ni motivo · medio, bug, esfuerzo L
- [en curso] `provider-error-text-viejo` — provider_error_text nunca se limpia y tras una compactación fallida apunta a memoria liberada · medio, bug, esfuerzo S
- [en curso] `ruteo-proveedor-y-clave` — Prefijos sin ruta propia (openrouter/, gemini/…) usan OPENAI_API_KEY y pueden enviarla a otro proveedor · medio, issue, esfuerzo M

*Parte 3*

- [en curso] `effort-sin-validar` — El reasoning effort no se valida contra el catálogo y se arrastra al cambiar de modelo · medio, bug, esfuerzo M
- [en curso] `model-kwargs-descartados` — api_base, base_url, api_key, timeout y num_retries de model_kwargs se descartan sin aviso · medio, gap, esfuerzo S
- [en curso] `reasoning-content-descartado` — Se descarta reasoning_content del historial (riesgo con los modelos thinking de Kimi y GLM) · medio, gap, esfuerzo M
- [en curso] `base-url-barra-final` — Una base URL con '/' final genera '//chat/completions' · bajo, bug, esfuerzo S
- [en curso] `sin-proxy-ni-keepalive` — Se ignora HTTPS_PROXY y cada request abre una conexión TLS nueva · bajo, gap, esfuerzo S
- [en curso] `usage-fuera-de-rango-panic` — Números de usage fuera de rango (float enorme o entero > i64) tumban el proceso, incluso al repintar el footer · bajo, bug, esfuerzo S

*Parte 4*

- [en curso] `json-profundo-panic` — Un JSON con más de 256 niveles en la respuesta o en `command` tumba la TUI al guardar el paso · bajo, bug, esfuerzo S
- [en curso] `error-json-toolcall-generico` — Con JSON inválido en el tool call, el error dice siempre «Expecting value» y un «Missing 'command'» falso · bajo, bug, esfuerzo S

---

### Oleada 2

#### Lote `tests-contratos` — contrato `fix-tests-contratos` · puertos 20120–20159 · rama `fix/tests-contratos`

*Parte 1*

- [pendiente] `e2e-cache-sin-binario` — Los e2e no incluyen en su caché el binario que prueban: tocar solo src/bin/*.zig da un verde falso · medio, bug, esfuerzo S
- [pendiente] `puerto-fijo` — unit:dataset y unit:turn-abort comparten el puerto fijo 18772 y chocan de forma intermitente · bajo, bug, esfuerzo S
- [pendiente] `sigterm-wait4-cuelgue` — Siete e2e terminan con SIGTERM + wait4 sin vaciar la PTY: cuelgue latente de `zig build test` · bajo, issue, esfuerzo M
- [pendiente] `e2e-reinstala-binario` — Cualquier corrida e2e reinstala los binarios en zig-out/bin y reemplaza el `thrifty` vivo · medio, issue, esfuerzo M
- [pendiente] `tests-inline-sin-correr` — 54 tests in-file nunca se ejecutan (compaction, block_spacing, file_search, catálogo de modelos…) · medio, gap, esfuerzo S
- [pendiente] `contratos-sin-firma` — Hay contratos modificados sin entrada firmada en contratos_violados_autorizados.md · medio, gap, esfuerzo S

*Parte 2*

- [pendiente] `grepy-sin-e2e` — El camino por defecto (Grepy encendido) casi no tiene e2e, y el único se salta en silencio · bajo, gap, esfuerzo M
- [pendiente] `funciones-sin-contrato` — Funciones visibles sin contrato: gating de visión, errores de /image, /theme, /paste y errores de CLI · bajo, gap, esfuerzo M
- [pendiente] `e2e-sin-cpr` — Ningún e2e responde la sonda CPR: solo se prueba el fallback de fila que el usuario real nunca ve · bajo, gap, esfuerzo S
- [pendiente] `runchild-entorno-vacio` — helpers.runChild dice heredar el entorno, pero con null el hijo arranca con entorno vacío · bajo, issue, esfuerzo S
- [pendiente] `smoke-hf-pasa-vacio` — El smoke de HuggingFace en unit:dataset pasa en vacío ante cualquier error y sale a la red · bajo, gap, esfuerzo S

*Parte 3*

- [pendiente] `helpers-duplicados` — Helpers de PTY, kill, health check y servidor falso duplicados en ~20 tests y ya desincronizados · bajo, improvement, esfuerzo M
- [pendiente] `rutas-tmp-fijas` — Tests con rutas fijas en /tmp compartido y e2e que corren el binario con cwd en la raíz del repo · bajo, issue, esfuerzo S
- [pendiente] `integracion-modo-grepy` — Los contratos de integración corren en modo Grepy sin declararlo (search_tool null → grepy) · bajo, issue, esfuerzo S
- [pendiente] `e2e-413-reintento` — El e2e del 413 no distingue un reintento real de un repintado: todas las respuestas son iguales · bajo, gap, esfuerzo S

#### Lote `ejecucion-comandos` — contrato `fix-ejecucion-comandos` · puertos 20160–20199 · rama `fix/ejecucion-comandos`

*Parte 1*

- [pendiente] `recorte-16kb-corrompe-paso` — Recortar una salida de más de 16 KB corrompe el paso mostrado: sin salida, sin «Exited N» y ctrl+o abre otro · alto, bug, esfuerzo S
- [pendiente] `recorte-16kb-antes-del-template` — El tope de 16 KB se aplica antes del head/tail del template: <output_head> no es el inicio real · medio, bug, esfuerzo M
- [pendiente] `salida-64mib-readfailed` — Una salida de 64 MiB o más aborta el turno con ReadFailed, deja el temporal en /tmp y un tool_call huérfano · medio, bug, esfuerzo M
- [pendiente] `environment-ignorado` — La sección `environment` del mini.yaml se ignora: timeout fijo de 30 s y sin PAGER/TQDM_DISABLE · medio, gap, esfuerzo S
- [pendiente] `timeout-por-iteraciones` — El timeout de comandos se cuenta por iteraciones: 30 s nominales duran unos 41 s · bajo, bug, esfuerzo S

*Parte 2*

- [pendiente] `repair-mojibake-en-comando` — El comando a ejecutar pasa dos veces por repairMojibake: un 'Ã©' literal se ejecuta como 'é' · medio, bug, esfuerzo M
- [pendiente] `complete-task-oculta-comandos` — Cualquier comando que mencione COMPLETE_TASK desaparece del transcript y de ctrl+o · bajo, bug, esfuerzo S
- [pendiente] `diff-crlf` — El diff de una conversión CRLF→LF dice «Only whitespace at the end of the file changed» · bajo, bug, esfuerzo S

#### Lote `config-arranque` — contrato `fix-config-arranque` · puertos 20200–20239 · rama `fix/config-arranque`

*Parte 1*

- [pendiente] `mini-yaml-cwd` — Un mini.yaml en el cwd reemplaza en silencio tu config; si es de otra herramienta, Thrifty no arranca · medio, bug, esfuerzo M
- [pendiente] `installation-carpeta-global` — INSTALLATION.md manda poner mini.yaml en la carpeta global, pero ahí se ignora salvo con MSWEA_CONFIG_DIR · medio, bug, esfuerzo S
- [pendiente] `env-comentarios` — El .env no quita comentarios en línea: el comentario acaba dentro de la API key · medio, bug, esfuerzo S
- [pendiente] `cache-session-env` — THRIFTY_CACHE_SESSION puesto en el .env se ignora · bajo, bug, esfuerzo S
- [pendiente] `yaml-parser` — El parser YAML rechaza YAML común (---, >, multilínea) y malinterpreta otros casos sin avisar · medio, gap, esfuerzo M

*Parte 2*

- [pendiente] `errores-sin-contexto` — Los errores de arranque salen como nombre de error sin contexto ni pista · bajo, gap, esfuerzo M
- [pendiente] `cli-flags` — CLI: -m o sessions -n sin valor salen con 2 en silencio; no hay --version, --opt=valor ni prompt inicial · bajo, gap, esfuerzo M
- [pendiente] `model-name-template` — La variable {{model_name}} del prompt vale siempre 'zai/glm-5.3-flash' si no se usa -m · bajo, bug, esfuerzo S
- [pendiente] `cwd-en-system-prompt` — El cwd va en el system prompt y rompe el cache de prompt entre proyectos (ya conocido) · bajo, issue, esfuerzo S
- [pendiente] `format-errors-config` — max_consecutive_format_errors del config no llega a la TUI · bajo, gap, esfuerzo S

---

### Oleada 3

#### Lote `entrada-teclado` — contrato `fix-entrada-teclado` · puertos 20240–20279 · rama `fix/entrada-teclado`

*Parte 1*

- [pendiente] `remapped-byte-kitty-en-reposo` — Con kitty o modifyOtherKeys, los atajos Ctrl+letra que llegan como remapped_byte se pierden (salvo Ctrl+C) · medio, bug, esfuerzo S
- [pendiente] `paste-con-cr-crudo` — Un paste multilínea en reposo conserva los '\r': el composer se sobrescribe y el modelo recibe CR · alto, bug, esfuerzo S
- [pendiente] `backspace-no-refresca-picker` — Backspace/Ctrl+H nunca llega a la rama 0x7f: los resultados del picker @ quedan viejos · medio, bug, esfuerzo S
- [pendiente] `flechas-composer-multilinea` — ↑/↓ en un composer multilínea reemplazan el borrador por el historial en vez de mover el cursor · medio, bug, esfuerzo S
- [pendiente] `ctrl-c-semantica` — Ctrl+C: en reposo sale al primer toque y pierde el borrador; en turno deja un «again to exit» falso y fijo · medio, bug, esfuerzo M
- [pendiente] `paste-cruza-fin-de-turno` — Un paste que cruza el fin del turno se trocea: envía un prompt parcial y el resto se vuelve steering · medio, bug, esfuerzo M

*Parte 2*

- [pendiente] `paste-esc-borde-512` — Un paste durante el turno con el ESC de cierre en el byte 512 de la lectura cancela el turno · bajo, bug, esfuerzo S
- [pendiente] `composer-byte-a-byte` — El composer inserta byte a byte: Ctrl+_ tras «á» deja un byte UTF-8 suelto que viaja al request · bajo, bug, esfuerzo S
- [pendiente] `composer-durante-turno` — Durante el turno el composer solo admite texto, Backspace y Enter; Alt+Enter envía el steering · bajo, gap, esfuerzo L
- [pendiente] `sin-salto-linea-terminal-app` — En Terminal.app no hay forma de escribir un salto de línea: la continuación con «\» + Enter no está cableada · bajo, gap, esfuerzo S
- [pendiente] `prompt-solo-espacios` — Un prompt de solo espacios o saltos de línea se envía al modelo · bajo, issue, esfuerzo S

*Parte 3*

- [pendiente] `historial-composer` — Historial del composer: no persiste, no se siembra en /resume ni guarda slash; Ctrl+P y Ctrl+L no hacen nada · bajo, gap, esfuerzo M
- [pendiente] `quit-durante-arranque` — Un /quit o Ctrl-C tecleado durante el arranque se pierde (puntero a una variable fuera de alcance) · bajo, bug, esfuerzo S

#### Lote `turno-cancelacion` — contrato `fix-turno-cancelacion` · puertos 20280–20319 · rama `fix/turno-cancelacion`

*Parte 1*

- [pendiente] `kitty-esc-ctrlc-turno` — Con el protocolo kitty que la TUI activa, Esc y Ctrl+C no cancelan el turno en vuelo · alto, bug, esfuerzo M
- [pendiente] `respuesta-final-sin-finish-reason` — Se aceptan como respuesta final textos cortados (length), preámbulos (tool_calls sin llamadas) o en blanco · medio, bug, esfuerzo M
- [pendiente] `formaterror-pintado-como-respuesta` — Tras 3 respuestas vacías se pinta el template interno de FormatError como si fuera la respuesta del modelo · medio, bug, esfuerzo M

*Parte 2*

- [pendiente] `complete-task-tool-call-huerfano` — Tras COMPLETE_TASK (Submitted) o un error de ejecución, el historial queda con un tool_call sin respuesta · medio, bug, esfuerzo M
- [pendiente] `esc-durante-http-sin-registro` — Esc durante el request HTTP no queda en el historial: la orden cancelada sigue pendiente para el modelo · medio, bug, esfuerzo S
- [pendiente] `pacer-no-lee-teclado` — El pacer de la respuesta final no lee el teclado: Esc no la corta y un Ctrl+C pendiente cierra Thrifty · medio, issue, esfuerzo M
- [pendiente] `marca-tx-en-cancelacion` — El aviso de cancelación dice «What can tx do differently?» (marca del fork de fx) · bajo, bug, esfuerzo S
- [pendiente] `observacion-esc-output-above` — La observación de Esc dice «the output above», pero con el template del usuario la salida va debajo · bajo, bug, esfuerzo S

#### Lote `comandos-slash` — contrato `fix-comandos-slash` · puertos 20320–20359 · rama `fix/comandos-slash`

*Parte 1*

- [pendiente] `ruta-absoluta-como-comando` — Un prompt que empieza con una ruta absoluta (/Users/…, /tmp/…) se rechaza como comando «no cableado» · alto, bug, esfuerzo S
- [pendiente] `deteccion-comandos-fragil` — Detección de comandos frágil: «/new » con espacio final, tabs, mayúsculas o espacio inicial no se reconocen · bajo, bug, esfuerzo M
- [pendiente] `menu-enter-prefijo-ambiguo` — Enter en el menú slash ejecuta /clear con prefijos ambiguos o coincidencias por subcadena («/a», «/c», «/le») · bajo, issue, esfuerzo S
- [pendiente] `slash-durante-turno` — Un slash tecleado durante el turno se encola crudo: «/mo»+Enter no usa el menú y /quit espera al final · medio, bug, esfuerzo M
- [pendiente] `menu-sin-espacio-args` — Tab/Enter del menú no agregan espacio tras comandos con argumento: «/ren»+Enter ejecuta /rename vacío · bajo, improvement, esfuerzo S
- [pendiente] `model-arg-literal` — «/model <texto>» aplica el texto literal como id de modelo aunque /help promete <id-or-query> · medio, bug, esfuerzo S

*Parte 2*

- [pendiente] `clear-no-limpia-ctrl-o` — /clear y /new no vacían los bloques de ctrl+o, y Esc no cierra ese visor · bajo, bug, esfuerzo S
- [pendiente] `error-slash-cierra-tui` — Un error no-OOM de un comando slash (p. ej. SQLite en /resume) cierra la TUI entera · bajo, issue, esfuerzo S

---

### Oleada 4

#### Lote `costos-limites` — contrato `fix-costos-limites` · puertos 20360–20399 · rama `fix/costos-limites`

*Parte 1*

- [pendiente] `cost-tracking-sin-registro` — Sin cost_tracking: ignore_errors, toda respuesta 200 falla con CostCalculationError (no hay tabla de costos) · alto, bug, esfuerzo S
- [pendiente] `limites-por-proceso` — cost_limit y step_limit cuentan para todo el proceso: al agotarse bloquean cada turno, incluso tras /new · medio, bug, esfuerzo M
- [pendiente] `usage-descuadrado` — /usage cuenta solo llamadas con costo > 0, muestra $0.00 si el costo es desconocido y mezcla proceso y sesión · medio, bug, esfuerzo M
- [pendiente] `costo-ignora-cache` — El costo ignora los tokens servidos por cache · bajo, improvement, esfuerzo S

*Parte 2*

- [pendiente] `compactacion-sin-costo` — La llamada de resumen de la compactación no se suma a /usage, al badge ni a cost_limit · medio, gap, esfuerzo M

#### Lote `compactacion-contexto` — contrato `fix-compactacion-contexto` · puertos 20400–20439 · rama `fix/compactacion-contexto`

*Parte 1*

- [pendiente] `compactacion-hilo-ui` — La compactación (/compact, automática y por overflow) consulta al modelo en el hilo de UI y congela la TUI · alto, issue, esfuerzo M
- [pendiente] `turno-largo-no-compacta` — Un turno largo (muchos pasos tras un solo user) nunca se compacta y el overflow reenvía el mismo request · alto, bug, esfuerzo L
- [pendiente] `resumen-con-tool-call` — Si el modelo responde al pedido de resumen con texto + tool call, ese texto se guarda como resumen · medio, bug, esfuerzo S

*Parte 2*

- [pendiente] `correccion-tras-compactar` — Tras compactar, la corrección medido/estimado se infla y dispara compactaciones espurias · medio, bug, esfuerzo S
- [pendiente] `estimador-cuenta-extra` — El estimador de compactación cuenta `extra` (raw_output, response), que no viaja, y el base64 de imágenes · medio, issue, esfuerzo M
- [pendiente] `usage-ausente-ceros` — Si el proveedor no manda `usage`, se guardan ceros como medición y la compactación automática nunca salta · medio, bug, esfuerzo S
- [pendiente] `compact-temprano-system` — Un /compact temprano «compacta» solo el system prompt y pega un resumen basura al primer mensaje · medio, bug, esfuerzo S
- [pendiente] `sin-ventana-no-compacta` — Sin ventana de contexto conocida, /compact se niega y el overflow no tiene recuperación · medio, gap, esfuerzo M

*Parte 3*

- [pendiente] `handles-no-pedidos` — Los handles M#/T# nunca se piden al modelo: el lint y «N handles» no aportan nada · bajo, gap, esfuerzo M
- [pendiente] `records-conteo` — /records dice «hay más líneas» en falso y cuenta entradas multilínea como turnos o tool calls · bajo, bug, esfuerzo S
- [pendiente] `footer-tras-compactar` — Tras compactar, el ctx del footer y las cifras del aviso no reflejan lo que se va a enviar · bajo, improvement, esfuerzo M
- [pendiente] `detector-overflow` — El detector de overflow por subcadenas falla en ambos sentidos y no reconoce el 1261 «Prompt too long» de Z.AI · medio, bug, esfuerzo S

*Parte 4*

- [pendiente] `ventana-no-sigue-modelo` — La ventana de contexto no sigue al modelo: /model, /effort y /resume heredan o pisan la anterior · medio, bug, esfuerzo M
- [pendiente] `resumen-determinista-format-errors` — El resumen determinista lista los format errors como «Peticiones del usuario» y pierde el texto del steering · bajo, bug, esfuerzo S

#### Lote `sesiones` — contrato `fix-sesiones` · puertos 20440–20479 · rama `fix/sesiones`

*Parte 1*

- [pendiente] `effort-restaurado-no-viaja` — Al restaurar con el mismo modelo (o con -m), el effort solo cambia el footer: el request lleva el anterior · alto, bug, esfuerzo S
- [pendiente] `titulo-corte-bytes` — El título de sesión se corta por bytes (80/120) y puede partir un carácter UTF-8 · bajo, bug, esfuerzo S
- [pendiente] `guardado-falso-al-salir` — Al salir dice «sesión X guardada» aunque los últimos turnos no llegaron a la base · medio, bug, esfuerzo M
- [pendiente] `resume-sin-separador` — /resume a mitad de conversación pega la sesión restaurada debajo de la vieja sin separador · medio, bug, esfuerzo S

*Parte 2*

- [pendiente] `sesiones-sin-poda` — No se pueden borrar ni podar sesiones y sessions.db crece sin límite con datos duplicados · bajo, gap, esfuerzo L
- [pendiente] `guardado-bloquea-ui` — Guardar en el hilo de la UI con busy_timeout de 5 s congela la TUI si otra terminal tiene la base · bajo, issue, esfuerzo M
- [pendiente] `resume-n-alcance` — /resume <n> busca siempre en «este directorio» aunque el picker haya caído a «todos», y el picker no numera · bajo, bug, esfuerzo S

*Parte 3*

- [pendiente] `carrera-candado` — Carrera entre cargar y tomar el candado: el primer guardado tras restaurar puede borrar pasos de otra terminal · bajo, bug, esfuerzo S
- [pendiente] `model-effort-no-guardados` — /model y /effort sin otro turno no se guardan: al restaurar vuelve el modelo o effort anterior · bajo, bug, esfuerzo S
- [pendiente] `narracion-cierre-no-guardada` — La narración de cierre al agotar format_error_limit no se guarda y no aparece al restaurar · bajo, bug, esfuerzo S
- [pendiente] `fullfsync` — La promesa de «sobrevive a un apagón» no se cumple en macOS sin PRAGMA fullfsync · bajo, issue, esfuerzo S
- [pendiente] `restaurar-imagenes` — Restaurar no repinta las imágenes ni reanuda el contador [Image #N] · bajo, gap, esfuerzo M
- [pendiente] `cwd-exacto` — -c y el filtro por directorio exigen el cwd exacto y el cwd de la sesión no se actualiza · bajo, improvement, esfuerzo M

*Parte 4*

- [pendiente] `no-utf8-como-arreglo` — Textos no UTF-8 se guardan en sessions.db como arreglo de números y la sesión restaurada queda inservible · alto, bug, esfuerzo M

---

### Oleada 5

#### Lote `render-pantalla` — contrato `fix-render-pantalla` · puertos 20480–20519 · rama `fix/render-pantalla`

*Parte 1*

- [pendiente] `rama-git-padre` — La rama git del statusline se lee del directorio padre del cwd · medio, bug, esfuerzo S
- [pendiente] `banda-filas-blanco` — Con la banda asentada al fondo, cada vez que encoge deja filas en blanco permanentes en la conversación · medio, bug, esfuerzo M
- [pendiente] `resize-durante-turno` — Un resize durante el turno no se aplica hasta que termina: banda con geometría vieja y respuesta mal envuelta · medio, bug, esfuerzo S
- [pendiente] `resize-visor-ctrl-o` — Un resize con el visor ctrl+o abierto no se reconcilia al cerrarlo · bajo, bug, esfuerzo S
- [pendiente] `terminal-pequena` — Con terminales de 4 filas o menos se pinta con un layout 24x80 inventado y el resize a ≤4 filas se ignora · bajo, issue, esfuerzo S
- [pendiente] `reconcile-duplica-filas` — El reconcile tras un resize re-emite filas que ya estaban en el scrollback (líneas duplicadas) · medio, issue, esfuerzo M

*Parte 2*

- [pendiente] `fila-actividad-corte-bytes` — La fila de actividad corta el comando a 60 bytes (parte UTF-8 y pierde el reloj) y no sanea controles · bajo, bug, esfuerzo S
- [pendiente] `cabecera-ctrl-o-multilinea` — La cabecera de ctrl+o pinta el comando crudo: un heredoc o comando multilínea desplaza el panel · medio, bug, esfuerzo S

#### Lote `markdown-respuesta` — contrato `fix-markdown-respuesta` · puertos 20520–20559 · rama `fix/markdown-respuesta`

*Parte 1*

- [pendiente] `tablas-anchas` — Las tablas más anchas que la terminal se rompen: se pintan a su ancho natural y el wrap genérico las parte · medio, bug, esfuerzo M
- [pendiente] `reconcile-respuesta-ancho-viejo` — Al redimensionar, la respuesta se repinta ya envuelta al ancho anterior (cortes a media palabra y sin sangría) · medio, bug, esfuerzo L

*Parte 2*

- [pendiente] `fences-commonmark` — La detección de fences no sigue CommonMark: bloques de código que se abren o cierran donde no deben · medio, bug, esfuerzo M
- [pendiente] `lista-contenido-sangrado` — block_spacing mete una línea en blanco entre un ítem de lista y su contenido sangrado · medio, bug, esfuerzo S
- [pendiente] `bloques-codigo-sin-resaltado` — Bloques de código sin resaltado ni etiqueta de lenguaje, indistinguibles de una cita · medio, gap, esfuerzo S
- [pendiente] `regla-horizontal-60` — La regla horizontal (---) mide 60 columnas fijas y se parte en dos filas con menos de 62 · bajo, bug, esfuerzo S
- [pendiente] `tablas-block-spacing` — block_spacing no reconoce tablas: el párrafo queda pegado y un '|' previo deja la tabla cruda · bajo, improvement, esfuerzo S
- [pendiente] `links-osc8` — Los links markdown esconden la URL tras OSC 8: sin soporte del terminal no se ve ni se puede copiar · bajo, gap, esfuerzo M

#### Lote `imagenes-picker` — contrato `fix-imagenes-picker` · puertos 20560–20599 · rama `fix/imagenes-picker`

*Parte 1*

- [pendiente] `picker-doble-arroba` — El picker @ inserta la ruta con doble arroba («@@build.zig»), y con comillas queda «@"@"ruta"» · alto, bug, esfuerzo S
- [pendiente] `picker-dir-ilegible` — El índice del picker @ se corta en el primer directorio ilegible, aunque esté excluido · medio, bug, esfuerzo S
- [pendiente] `picker-gitignore-tope` — El índice @ ignora .gitignore, el tope de 4000 archivos depende del orden del walk y se reconstruye cada 2 s · bajo, improvement, esfuerzo L
- [pendiente] `limite-imagenes-sesion` — El tope de 8 imágenes «por turno» se aplica a toda la sesión: los adjuntos nunca se liberan al enviar · medio, bug, esfuerzo S

*Parte 2*

- [pendiente] `slash-tras-imagen` — Tras adjuntar una imagen, el siguiente /image, /paste o cualquier comando slash se envía al modelo · medio, bug, esfuerzo M
- [pendiente] `image-rutas` — /image no acepta rutas con espacios escapados, comillas o ~, y pegar o arrastrar una ruta no adjunta nada · medio, gap, esfuerzo M
- [pendiente] `imagenes-tope-heic` — Imágenes: sin tope codificado ni agregado, sin reducción fuera de macOS y sin HEIC · bajo, issue, esfuerzo M
- [pendiente] `aviso-sin-vision` — Con un modelo sin visión, el aviso llega tarde, una vez por sesión, en inglés y con un motivo engañoso · bajo, improvement, esfuerzo S

*Parte 3*

- [pendiente] `imagen-perdida-format-error` — Un format error o un steering a mitad de turno quita la imagen del prompt en curso · medio, bug, esfuerzo S

---

### Oleada 6

#### Lote `memoria-rendimiento` — contrato `fix-memoria-rendimiento` · puertos 20600–20639 · rama `fix/memoria-rendimiento`

*Parte 1*

- [pendiente] `arena-global-nunca-libera` — El arena global de mini_tui retiene todo lo que el app libera: memoria cuadrática (~470 MB en 40 turnos) · alto, issue, esfuerzo M
- [pendiente] `arenas-por-query` — Las arenas por query y por comando no se liberan hasta salir (independiente del arena global) · medio, issue, esfuerzo L

*Parte 2*

- [pendiente] `clon-transcript-por-escritura` — Cada escritura al transcript clona todas las entradas: O(sesión) por trozo y ~10 s en blanco al restaurar · alto, issue, esfuerzo M
- [pendiente] `log-frame-sin-tope` — emitFrameRow agrega cada fila a un log de emisión sin tope y duplica sin liberar las filas que no cambiaron · medio, bug, esfuerzo S
- [pendiente] `visor-ctrl-o-rerender` — El visor ctrl+o re-renderiza el bloque completo cada 100 ms aunque nada cambie · medio, issue, esfuerzo S

#### Lote `seguridad` — contrato `fix-seguridad` · puertos 20640–20679 · rama `fix/seguridad`

*Parte 1*

- [pendiente] `modo-confirm-ignorado` — La TUI ignora `agent.mode: confirm` y corre cualquier comando (rm -rf, git push --force) sin aprobación · alto, gap, esfuerzo L
- [pendiente] `secuencias-escape-sin-sanear` — Las secuencias de escape del modelo y de las salidas llegan crudas al terminal (OSC 52, título, CSI 2J) · medio, issue, esfuerzo M
- [pendiente] `permisos-sessions-db` — sessions.db, -wal y -shm quedan 0644 y ~/.thrifty 0755: otros usuarios locales pueden leer las conversaciones · medio, issue, esfuerzo S

*Parte 2*

- [pendiente] `entorno-con-secretos` — Los comandos del modelo heredan todo el entorno (GITHUB_TOKEN, AWS_*) sin filtro ni redacción · bajo, issue, esfuerzo M
- [pendiente] `telemetria-codegraph` — Grepy deja la telemetría de codegraph activada por defecto y se traga su único aviso · bajo, issue, esfuerzo S

#### Lote `grepy-radio` — contrato `fix-grepy-radio` · puertos 20680–20719 · rama `fix/grepy-radio`

*Parte 1*

- [pendiente] `subdirectorio-reindexa` — Thrifty no arranca desde un subdirectorio de un proyecto ya indexado: reindexa la raíz y sale con exit 1 · alto, bug, esfuerzo M
- [pendiente] `zvec-sin-gitignore` — El índice .zvec-grep/ (varios MB) queda sin ignorar en git y aparece en el picker @ · medio, issue, esfuerzo S
- [pendiente] `grepy-default-otros-binarios` — mini, swebench y programbench activan Grepy y el veto de grep por defecto, sin preflight ni prompt de Grepy · alto, bug, esfuerzo S
- [pendiente] `radio-homonimos` — El radio de edición reporta callers de otra función homónima (ignora filteredOut de codegraph) · medio, bug, esfuerzo S
- [pendiente] `radio-rename-callers` — Renombrar y actualizar los callers en el mismo comando produce un radio falso · medio, bug, esfuerzo M
- [pendiente] `exact-sin-coincidencias-rojo` — Grepy exact sin coincidencias se pinta en rojo como «Exited 1» en vez de «No matches» · medio, bug, esfuerzo S

*Parte 2*

- [pendiente] `concept-graph-ignoran-filtros` — concept y graph ignoran path, file_type y limit, aunque la etiqueta muestra «in <path>» · medio, bug, esfuerzo S
- [pendiente] `auto-frases-a-exact` — auto manda a exact (regex de ripgrep) frases en lenguaje natural con '?', '.' o paréntesis · medio, bug, esfuerzo S
- [pendiente] `npm-global-sin-version` — El arranque instala paquetes npm globales sin confirmación y codegraph va sin versión fija ni verificación · medio, issue, esfuerzo M
- [pendiente] `indice-desactualizado` — El índice de Grepy no se refresca: concept y graph responden sobre código viejo tras editar o al reabrir · medio, gap, esfuerzo M
- [pendiente] `sin-busqueda-por-nombre` — No hay forma de buscar archivos por nombre: la descripción prohíbe find -name y Grepy no lo cubre · bajo, gap, esfuerzo S

*Parte 3*

- [pendiente] `veto-inconsistente` — El veto de bash es inconsistente: bloquea codegraph sync y zg index, se salta con if/timeout y bloquea `|&` · bajo, bug, esfuerzo M
- [pendiente] `limit-por-archivo` — `limit` de Grepy es un tope por archivo y el recorte de 16 KB descarta los primeros resultados · bajo, bug, esfuerzo M
- [pendiente] `exact-opciones-rg` — exact busca en node_modules sin git, omite dotfiles y no limita líneas minificadas · bajo, improvement, esfuerzo S
- [pendiente] `query-con-guion` — Un query con guion inicial se toma como opción en concept y graph · bajo, bug, esfuerzo S
- [pendiente] `mode-null-graph-op` — `mode: null` es FormatError y un graph_op desconocido cae en silencio a exact · bajo, bug, esfuerzo S
- [pendiente] `preflight-fallos-sin-salida` — Si el preflight de Grepy falla (npm EACCES, codegraph roto), el mensaje engaña y no ofrece salida · medio, bug, esfuerzo S

*Parte 4*

- [pendiente] `carpeta-vacia-no-arranca` — Con Grepy por defecto, Thrifty no arranca en una carpeta vacía, sin código o de solo lectura · medio, gap, esfuerzo M
- [pendiente] `radios-juntos-al-restaurar` — Al restaurar sesión, varios radios se juntan en una sola fila y el resumen dice «1 dependent … still use» · bajo, bug, esfuerzo S
- [pendiente] `descripcion-radio-promete` — La descripción del tool promete el radio en todo cambio de firma y su ausencia es ambigua · bajo, improvement, esfuerzo S
- [pendiente] `preflight-antes-tty` — El preflight de Grepy (npm install -g e índice) corre antes de comprobar el TTY · medio, issue, esfuerzo S
- [pendiente] `veto-texto-exact` — El texto del veto de Grepy manda los nombres a exact, justo la guía que la descripción del tool corrigió · bajo, issue, esfuerzo S
- [pendiente] `numfield-intcast-panic` — Un tool call Grepy con limit o context mayor que 4294967295 aborta el proceso (@intCast en numField) · medio, bug, esfuerzo S

---

### Oleada 7

#### Lote `linux` — contrato `fix-linux` · puertos 20720–20759 · rama `fix/linux`

*Parte 1*

- [pendiente] `linux-no-compila` — Thrifty no compila en Linux (posix_spawn de Darwin, flags O_*, arc4random) y nada lo verifica · medio, bug, esfuerzo L
- [pendiente] `bin-sh-dash` — El tool se anuncia como «bash» pero LocalEnvironment ejecuta con /bin/sh, que en Debian/Ubuntu es dash · medio, bug, esfuerzo S
- [pendiente] `paste-solo-macos` — /paste solo funciona en macOS (falta wl-paste/xclip en Linux) · bajo, gap, esfuerzo M

*Parte 2*

- [pendiente] `xdg-config-home` — En Linux se ignora XDG_CONFIG_HOME: Thrifty y mini-swe-agent leen .env y mini.yaml de carpetas distintas · bajo, bug, esfuerzo S

#### Lote `ux-mejoras` — contrato `fix-ux-mejoras` · puertos 20760–20799 · rama `fix/ux-mejoras`

*Parte 1*

- [pendiente] `ayuda-teclas` — No hay ayuda de teclas: /help solo lista slash commands y el footer nunca dice «esc to interrupt» · medio, gap, esfuerzo S
- [pendiente] `tema-persistencia` — El tema no se detecta al arrancar ni persiste; /verbose y /tools tampoco · bajo, gap, esfuerzo M
- [pendiente] `ctrl-o-solo-ultimo` — ctrl+o solo abre el último bloque: no se puede ver la salida de comandos anteriores · medio, gap, esfuerzo M

*Parte 2*

- [pendiente] `undo` — /undo de la última edición del agente reutilizando las fotos de edit_watch · bajo, improvement, esfuerzo L
- [pendiente] `notificacion-fin-turno` — Notificación al terminar un turno largo (BEL, OSC 9 o el estado 7501 de fx) · bajo, improvement, esfuerzo S
- [pendiente] `exportar-sesion` — Exportar una sesión (markdown o JSON) desde sessions.db · bajo, improvement, esfuerzo M

#### Lote `docs` — contrato `fix-docs` · puertos 20800–20839 · rama `fix/docs`

*Parte 1*

- [pendiente] `binario-modo-produccion` — La guía compila el binario diario en Debug y build.zig recomienda ReleaseFast, que vuelve UB los panics · medio, gap, esfuerzo S
- [pendiente] `docs-desactualizados` — Documentación desactualizada: PLAN.md, build.zig, documentos de cache y planes viejos sin marcar · bajo, issue, esfuerzo M
- [pendiente] `scripts-depuracion-raiz` — Scripts de depuración contra la API real versionados en la raíz (glmgen.zig, glmreq.zig) · bajo, issue, esfuerzo S

---

## 6. Estado al escribir este documento

- **Hechos (10):** en las ramas `fix/terminal-salida` (4), `fix/utf8-plantillas` (3) y `fix/modelos-http` (3), ya revisados por contrato propio y por los contratos existentes que tocaban.
- **En curso (16):** oleada 1 relanzada tras el corte de facturación del
  28-oct; incluye un commit WIP rescatado por lote que los agentes terminan o
  corrigen antes de que la revisión adversarial audite la rama completa.
- **Pendientes (168):** oleadas 2 a 7.
- `fix/auditoria` solo tiene el commit de la firma del registro de contratos.

## 7. Dónde viven los datos completos

Todo en `/private/tmp/thrifty-fixrun` (efímero entre reinicios):

- `fixplan/plans.json` — los 194 planes de implementación: enfoque, archivos,
  funciones, conflictos con contratos, diseño de tests, dependencias.
- `fixplan/in-<tema>.json` — evidencia original de cada cluster con el
  razonamiento del verificador.
- `fixrun/DECISIONES.md` — decisiones de producto completas.
- `fixrun/batches.json` — estructura de lotes/puertos.
- `review_result.json` / `review_clusters.json` — la auditoría cruda.

## 8. Al terminar las 7 oleadas

1. Suite completa + Docker Linux en verde desde `fix/auditoria`.
2. `zig build install:thrifty` (ReleaseSafe) y re-apuntar `~/.local/bin/thrifty`.
3. Reporte final: qué entró, qué quedó fuera y por qué, contratos modificados,
   y decisiones que quedó debiendo el dueño.
4. Merge a `main` y push **solo con aprobación explícita**.

