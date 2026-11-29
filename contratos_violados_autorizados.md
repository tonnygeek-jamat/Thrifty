# Contratos violados — registro de autorizaciones

Este archivo es el registro oficial de toda violación a contratos (tests/)
del proyecto, con su justificación y la autorización firmada del usuario.
Ningún contrato se modifica sin entrada aquí.

Formato: número consecutivo | contrato | cambio | justificación | autorización.

---

## Autorización en vigor (firma de esta entrada)

**Autorizado por:** TonnyDev (propietario del proyecto)
**Fecha y hora:** 2026-10-25 17:13 (America/Mexico_City)
**Medio:** respuesta directa del usuario en la sesión del arnés DSH.

---

## #1 — unit:litellm-model

- **Archivo:** tests/unit/litellm_model_test.zig:230
- **Cambio:** aserción del body del request: "openai/gpt-test" → "gpt-test"
- **Justificación:** upstream litellm stripp el prefijo de provider antes de
  enviar el request (model="openai/X" se envía como "X"). Sin el strip,
  BigModel/GLM coding plan rechaza "zai/glm-5.3-flash" (exige "glm-5.3-flash").
  La aserción original pineaba un detalle de implementación, no semántica
  upstream (los tests upstream no inspeccionan el body crudo).
- **Autorización:** firmada arriba (2026-10-25 17:13).

## #2 — unit:litellm-response-model

- **Archivo:** tests/unit/litellm_response_model_test.zig:82
- **Cambio:** aserción del body del request: "openai/gpt-test" → "gpt-test"
- **Justificación:** idéntica a #1, aplicada al modelo de responses API.
- **Autorización:** firmada arriba (2026-10-25 17:13).

## #3 — unit:providers

- **Archivo:** tests/unit/providers_test.zig:418
- **Cambio:** aserción del body del request: "portkey/modelo" → "modelo"
- **Justificación:** idéntica a #1, aplicada al ProviderModel (portkey).
- **Autorización:** firmada arriba (2026-10-25 17:13).

## #23 — integration:hello-world

- **Archivo:** tests/integration/hello_world_test.zig:73
- **Cambio:** aserción del body del request: "openai/fake-model" → "fake-model"
- **Justificación:** misma clase que #1–#3 (upstream litellm stripp el prefijo
  de provider en el body). Descubierta al aplicar #1–#3: el contrato pineaba
  el mismo detalle de implementación.
- **Autorización:** cubierta por la misma firma (2026-10-25 17:13), mismo
  cambio semántico autorizado.

## #24 — unit:textbased-models

- **Archivo:** tests/unit/textbased_models_test.zig:97,250
- **Cambio:** aserciones del body: "openai/gpt-test" → "gpt-test" y
  "openai/gpt-x" → "gpt-x"
- **Justificación:** misma clase que #1–#3 y #23 (strip del prefijo de provider
  conocido en el body, semantica litellm upstream). Ultimas instancias del
  mismo cambio semantico.
- **Autorización:** cubierta por la misma firma (2026-10-25 17:13).

## #25 — unit:litellm-model

- **Archivo:** tests/unit/litellm_model_test.zig:239
- **Cambio:** aserción drop_params en el body: presente → AUSENTE
  (expect(body.object.get("drop_params") == null))
- **Justificación:** upstream litellm CONSUME drop_params a nivel cliente y no
  lo reenvia a la API; el contrato pineaba el comportamiento anterior del
  clon (reenviarlo), no la semantica upstream. Mismo detectado en el diff
  contra el original via proxy contador.
- **Autorización:** ratificada por la firma general del 2026-10-28 10:58 CST
  para arreglos de esta auditoría; el cambio era necesario para alinear el
  contrato con la semántica upstream de litellm.

---

## Apéndice: cambios a contratos autorizados ANTES de este registro

(Se documentaron originalmente en PLAN.md; se listan aquí para completar el
consecutivo. Autorizaciones: #4–#17 ratificadas por el usuario el 2026-10-25
al ordenar "Tu revisa todo" tras la revisión completa; #18–#22 autorizadas
el 2026-10-25 ~16:49 con "1 autorizo".)

## #4 — todos los tests con tmpDir (74+49 sitios)
- Prefijo .zig-cache/tmp/ en tmp.sub_path. Justificación: rutas relativas al cwd del test no resuelven para procesos hijo. Autorizado al inicio del proyecto.

## #5 — unit:template_test
- "hola"|length esperado "5" → "4". Justificación: "hola" tiene 4 letras. Autorizado al inicio del proyecto.

## #6 — unit:env_registry_test
- const calls → var calls. Justificación: Zig no permite mutar const (compile blocker).

## #7 — unit:local_env_test
- std.Thread.sleep → std.Io.sleep; kill(pid, @enumFromInt(0)). Justificación: esas APIs no existen en Zig 0.17.

## #8 — unit:retry_test
- _ = err → _ = &err. Justificación: compile blocker.

## #9 — unit:providers_test (6 sitios)
- Añadir try en specFor. Justificación: compile blocker (error union sin manejar).

## #10 — unit:batch_progress_test
- "2/3" → "3/3". Justificación: upstream renderiza M/N con N=total; 3 terminadas de 3.

## #11 — unit:swebench_test
- Esperado 2 → 3 ids tras filtro. Justificación: upstream usa re.match anclado; "django__test" matchea exactamente 3 del fixture.

## #12 — unit:programbench_test
- Faltaba helpers.makeDir para task_done. Justificación: el directorio no existía (run blocker).

## #13 — unit:agent_interactive_test
- ScriptIO pasa .interactive=self.interactive. Justificación: campo requerido por el struct.

## #14 — unit:agent_interactive_test
- String de submit recuperado. Justificación: typo del literal esperado; el fixture define el valor.

## #15 — uso de helpers en agent_interactive
- makeAgent model anytype. Justificación: compile blocker de tipos union.

## #16 — unit:agent_interactive_test
- "git status" asserts ASK=true. Justificación: upstream confirm pide confirmación si NO está en whitelist; "^ls" no matchea "git status".

## #17 — e2e/mini_extra_cli_test.zig:261
- helpers.makeDir(empty_dir) → helpers.makeDir(a, empty_dir). Justificación: aridad 2 exigida por el propio helpers (compile blocker contra el propio contrato).

## #18 — unit:tui_render_test.zig:22,29
- var → const (2). Justificación: Zig no compila var sin mutar (compile blocker del contrato). Autorizado 2026-10-25 ~16:49.

## #19 — unit:tui_shell_test.zig (bloque comptime)
- .fields → field_names/field_types. Justificación: la API .struct.fields no existe en Zig 0.17. Autorizado 2026-10-25 ~16:49.

## #20 — unit:tui_shell_test.zig + unit:tui_hosting_test.zig
- pub en FakeTerminal.pollInput/read (4 sitios). Justificación: métodos privados inaccesibles desde event_loop (otro archivo). Autorizado 2026-10-25 ~16:49.

## #21 — unit:tui_shell_test.zig (test "run: la bandera de salida")
- exit_on_byte 'x' → 'd'. Justificación: el script ("uno","dos") no contiene 'x'; las aserciones requested_exit + handled "uno\nd" exigen byte fatal 'd'. Autorizado 2026-10-25 ~16:49.

## #22 — integration:tui_boot_test.zig:92
- std.posix.write → extern "c" write. Justificación: std.posix.write no existe en Zig 0.17. Autorizado 2026-10-25 ~16:49.
## #26 — unit:tui-hosting (reescritura fase C6 de PLAN_CARCASA)
- **Cambio:** el contrato se REESCRIBE para la carcasa real de fx: el host.zig
  improvisado (frame propio, transcript "> / <") se reemplaza por el composer
  verbatim de fx + el ThriftyApp. Los pins de composición (ESC[A no contamina,
  0x7f borra, bracketed paste agrega, step_limit, /exit, Ctrl+C en reposo, EOF
  con commit final) MIGRAN al nivel composer/App con la misma semántica; el
  formato de transcript pasa al real de fx (user card / assistant blocks).
  Absorbe el endurecimiento aditivo del 25-oct (turno del usuario en
  host.messages, fix del query con lista vacía).
- **Justificación:** decisión del usuario de portar la carcasa TUI real de fx
  con el arnés de Thrifty (PLAN_CARCASA §4): el host de cascarón era un
  placeholder de apariencia, no la experiencia de fx.
- **Autorización:** "1. ok hazlo solo no olvides registrarlo" (25-oct noche,
  sesión del arnés DSH, junto con la aprobación del alcance completo).

## #27 — integration:tui-boot (golden bytes del primer frame)
- **Cambio:** las aserciones de bytes del boot frame cambian del frame
  improvisado al footer real de fx (misma estructura de prueba PTY, mismos
  flujos: flechas, Ctrl+C, restauración, ensureInteractive).
- **Justificación:** consecuencia directa del porte de la carcasa
  (PLAN_CARCASA §4, fase C6).
- **Autorización:** cubierta por la misma aprobación que #26 ("1. ok hazlo
  solo no olvides registrarlo", 25-oct noche).

## #29 — suite nueva unit:tui-ux-parity (7 contratos, aditivos)
- **Cambio:** sin tocar ningún contrato existente, se agrega la suite de
  paridad UX fx→Thrifty (tests/unit/tui_ux_parity_test.zig, FIXES
  POST-ENTREGA 6-8): bucle del agente con bash + filas "● bash"/"$ cmd"/
  salida, step_limit, label "• Thinking (Ns) (↑in ↓out)", "exit N · X.Xs"
  por comando, entrega COMPLETE_TASK → submission como respuesta final +
  resumen aunque la submission sea vacía, UTF-8 intacto por el pipeline,
  y Ctrl+C en vuelo → "■ Cancelled · What can tx do differently?".
  Options gana: reply_values, env, system_prompt, format_error_limit,
  cancel_hook/cancel_ctx (todos con default, retrocompatibles).
- **Justificación:** pedido directo del usuario de igualar la UX de fx al
  100% con el arnés propio por debajo; contratos escritos en rojo primero
  y verificados en vivo por PTY con el modelo real.
- **Autorización:** pedido directo del usuario (26-oct). Registrado para
  trazabilidad; ningún contrato de los 54 originales ni #25-#28 tocados.

## #28 — unit:tui-app-bridge: pines de fila del golden footer (+1 contrato nuevo)
- **Cambio:** el welcome header "𝒕hrifty v0.1.0 · Run /help for commands"
  (entrada .welcome al init, FIX POST-ENTREGA 5) ocupa 2 renglones del
  transcript, así que el golden "el footer fx real: prompt rail, input y
  hint con bytes exactos" mueve sus filas: divisor 1→3, input 2→4, hint
  4→6, cursor row 2→4 (bytes por fila SIN cambio). Se agregan dos
  contratos nuevos: "el frame proyecta '• Thinking' mientras el query está
  en vuelo" (post-entrega 4) y "el pipeline no corrompe UTF-8 del
  contenido del modelo" (post-entrega 5). Ningún contrato original (54)
  ni #26/#27 tocados.
- **Justificación:** consecuencia directa del pedido del usuario de esta
  sesión ("quisiera un header como este: fx v0.0.14 · Run /help for
  commands pero Thrifty") — el welcome es parte de la UX de fx.
- **Autorización:** pedido directo del usuario (26-oct, "iguala la UX" +
  header). Queda registrado para ratificación explícita junto con #25.
## #30 — suite nueva unit:tui-geometry + test in-file terminal.zig (aditivos)

- **Archivos:** tests/unit/tui_geometry_test.zig (nuevo, 9 contratos),
  src/miniswe/tui/terminal/terminal.zig (test in-file "session exit
  restore leaves the shell clean"), build.zig (paso unit:tui-geometry).
- **Cambio:** SUITE NUEVA aditiva — ningún contrato existente se modificó
  (150/150 pasos verdes sin tocar un solo test previo). Contratos: footer
  anclado a filas absolutas con CUP; cola del transcript medida en filas
  visuales (wrap-aware); frame sin newlines (el terminal no scrollea);
  resize re-suelve la geometría; flechas/home/end; Ctrl+W/Ctrl+U;
  historial ↑/↓; /help sin consultar al modelo; arena por query (race §8).
  El wire del frame_sink cambia de "líneas separadas por \r\n" a "filas
  absolutas con CUP + cursor ?25h" (frameBytes conserva el estado
  completo; el sink recibe el delta anti-flicker) — ningún test previo
  pineaba el wire del sink (tui-boot PTY sigue verde).
- **Justificación:** hallazgos §2-§9 del doc de auditoría del usuario
  (HALLAZGOS_TUI_fx_Thrifty.md): composición lineal dejaba el footer
  flotando y el cursor sin posicionar; el hilo del query compartía el
  arena del render (data race); la salida no restauraba el terminal.
- **Autorización:** orden directa del usuario (26-oct, "ok haz los fixes
  ahora") sobre el análisis verificado hallazgo por hallazgo.
## #31 — unit:tui-ux-parity: 2 contratos actualizados a la gramática fx nueva

- **Archivo:** tests/unit/tui_ux_parity_test.zig
- **Cambio:** (1) "typed-during-turn input + deferred enter": el texto ya
  NO permanece en el composer — el enter lo mueve a la cola de steering
  (fx steering_messages con preview en el footer) y el composer queda
  libre; el boundary envía la cola en orden. (2) "fila Thinking muestra
  elapsed y tokens": el label ahora usa la gramática de fases de fx
  (activity_status: • Thinking/• Running + duración humana + tokens
  compactos), por lo que el pin "• Thinking (" se relaja a "• " + "(↑ ↓".
- **Justificación:** orden directa del usuario (26-oct, "ataca los
  abiertos y todo hallazgo de mi agente que aun no esté cubierto") sobre
  el hallazgo §3 del doc hallazgo_ux_fx_vs_tui.md (steering preview,
  label con fases/formato fx). La intención de ambos contratos se
  conserva (input en vuelo no se pierde y se envía al boundary; label
  con datos del turno).
- **Autorización:** orden directa del usuario (26-oct).


## #32 — unit:tui-geometry: contratos reescritos al wire INLINE de fx

- **Archivo:** tests/unit/tui_geometry_test.zig (18 → 22 contratos) + test
  in-file en src/miniswe/tui/terminal/terminal.zig.
- **Cambio:** el wire del frame cambia de modelo: la sesión vive en el
  buffer primario (sin ?1049h) y el transcript se imprime al scrollback
  nativo CON newlines; la franja propia (parcial + thinking + footer) se
  pinta con CUP absoluto y sigue el borde vivo hasta desbordar (entonces
  newlines de asiento la anclan al fondo). Reescritos: "frame sin
  newlines" → "append lleva newlines / ticks de banda sin newlines /
  idle 0 bytes"; anclaje absoluto → asiento + borde vivo (start_row del
  probe CPR); resize → reconcile (2J + replay de la cola); /clear →
  2J+3J. Nuevos: desborde con scroll de asiento, cola parcial del
  streaming sin duplicar, salida inline (prepareInlineExit + restore sin
  ?1049l, par con terminal.zig).
- **Justificación:** orden directa del usuario (26-oct, "inline de una
  vez, que todo quede listo, no medias tintas") sobre la decisión de
  producto §2.1: fx imprime la conversación al scrollback del terminal y
  reserva la pantalla alterna para pantallas de excepción
  (app_render_runtime aserta CERO ?1049h/l en el render principal).
- **Autorización:** orden directa del usuario (26-oct).

## #33 — unit:src-inline: activa tests in-file históricamente sin raíz

- **Archivos:** `src/miniswe/inline_tests_root.zig` (nuevo),
  `src/miniswe/tui/compaction/budget.zig` y
  `src/miniswe/tui/workspace/file_search.zig`.
- **Cambio:** se activan 2.507 tests in-file que ningún contrato ejecutaba.
  En `budget.zig` el fixture nuevo usaba la API vieja de `ObjectMap`; se
  adapta a `ObjectMap.empty` + allocator. En `file_search.zig` el caso
  «sólo coincide por ruta» usaba `docs/aperitivo.md`, que no contiene
  `app`; se cambia por `app/docs/notes.md` para que ejerza exactamente el
  rank 2 sin alterar el algoritmo.
- **Justificación:** hallazgo `tests-inline-sin-correr`: los tests eran
  código versionado pero nunca corrían; al activarlos se detectaron dos
  fixtures inválidos. El contrato nuevo `src-inline-roots` evita volver a
  dejar esas raíces huérfanas.
- **Autorización:** cubierta por la firma general del 2026-10-28 10:58 CST
  para los cambios exigidos por esta auditoría.

---

## Autorización en vigor — arreglos de la auditoría del 2026-10-28

**Autorizado por:** TonnyDev (propietario del proyecto)
**Fecha y hora:** 2026-10-28 10:58 (America/Mexico_City)
**Medio:** respuesta directa del usuario en la sesión de Claude Code. A la
pregunta «¿Autorizas modificar esos contratos, registrando cada cambio con
su justificación en contratos_violados_autorizados.md con tu firma de
hoy?» respondió «Sí, autorizo».
**Alcance:** solo los contratos que un arreglo de la auditoría del
2026-10-28 exija cambiar. Cada entrada que sigue indica archivo, cambio y
justificación. Esta firma NO ratifica cambios anteriores: esos siguen
«pendiente de ratificación» hasta que el usuario los firme.

## #34 — contratos de infraestructura de prueba endurecidos

- **Archivos:** `tests/unit/dataset_test.zig`, `tests/unit/turn_abort_test.zig`,
  `tests/e2e/tui_compact_test.zig` y `tests/unit/tui_ux_parity_test.zig`.
- **Cambio:** los dos servidores locales pasan de puerto fijo 18772 a puerto
  efímero real; el smoke de HuggingFace queda opt-in y sin “éxito vacío”;
  el e2e del 413 exige evidencia HTTP del reintento; se añaden contratos de
  gating de visión y errores de `/theme`/`/image`. Ningún comportamiento
  esperado del producto se relaja: los contratos quedan más estrictos.
- **Justificación:** clusters `puerto-fijo`, `smoke-hf-pasa-vacio`,
  `e2e-413-reintento` y `funciones-sin-contrato` de la auditoría.
- **Autorización:** cubierta por la orden directa del 2026-10-29
  («Termina los ultimos pendientes») dentro del trabajo de auditoría.

## #35 — unit:actions-toolcall y unit:grepy-graph

- **Archivos:** `tests/unit/actions_toolcall_test.zig` y
  `tests/unit/grepy_graph_test.zig`.
- **Cambio:** las cadenas exactas esperadas de `Grepy(mode=exact)` incorporan
  `--hidden`, `--max-columns=4096` y la exclusión de `node_modules/**`.
- **Justificación:** cluster `exact-opciones-rg`: la búsqueda no debe omitir
  dotfiles, tragarse líneas minificadas ni recorrer vendors por defecto. El
  comportamiento semántico (exact sigue siendo ripgrep con query citado) no
  cambia.
- **Autorización:** cubierta por la orden directa del 2026-10-29
  («Termina los ultimos pendientes»).

## #36 — Grepy exact: límite global y opciones de ripgrep

- **Archivo:** `src/miniswe/grepy.zig`, `tests/unit/grepy_test.zig`,
  `tests/unit/grepy_graph_test.zig` y `tests/unit/actions_toolcall_test.zig`.
- **Cambio:** `limit` pasa de `--max-count=N` (por archivo) a
  `| head -n N` (global); exact añade `--hidden`, `--max-columns=4096` y
  `--glob='!node_modules/**'` salvo ruta vendor explícita.
- **Justificación:** clusters `limit-por-archivo` y `exact-opciones-rg`. El
  comando sigue determinista y citado; los contratos pinnean el comando.
- **Autorización:** orden directa del 2026-10-29.

## #37 — menú slash y marca de cancelación

- **Archivos:** `src/miniswe/tui/slash_commands/command_specs.zig`,
  `src/miniswe/tui/app.zig`, `src/miniswe/tui/transcript/*` y sus tests.
- **Cambio:** las subcadenas ambiguas (`/ba`, `/a`, `/c`, `/le`) dejan de
  completarse; las únicas siguen disponibles. Los comandos con argumentos
  completan con espacio. El texto de cancelación cambia la marca `tx` por
  `Thrifty`.
- **Justificación:** clusters `menu-enter-prefijo-ambiguo`,
  `menu-sin-espacio-args` y `marca-tx-en-cancelacion`.
- **Autorización:** orden directa del 2026-10-29.

## #38 — cierre de los clusters restantes de la auditoría

- **Archivos:** `src/miniswe/tui/app.zig`, `src/miniswe/tui/session/session_history.zig`,
  `src/miniswe/tui/compaction/*`, `src/miniswe/tui/execution/edit_radius.zig`,
  `src/miniswe/tui/images/clipboard_image.zig`, `src/miniswe/models/*`,
  `src/bin/mini_tui.zig`, `tests/helpers.zig`, e2e/unit/integration citados en
  `PLAN_ARREGLOS_AUDITORIA.md`.
- **Cambio (aditivo o endurecimiento):** el cierre conversacional exige
  `finish_reason=stop`; el resumen con tool call no se guarda como texto; la
  compactación no resume la cabeza política y el overflow sin ventana usa el
  piso conservador; el footer usa la próxima petición estimada. Sesiones ganan
  scope por subdirectorio, historial de prompts y preferencias globales en
  `meta`; se restauran imágenes visualmente y se exporta markdown/JSON. El
  texto del modelo se sanea antes del terminal, los links muestran su URL, la
  banda asentada borra filas vacías con DL y el statusline no hereda la rama
  del padre. Imágenes pasa a 8/6 MiB con conversores HEIC/TIFF/BMP y
  portapapeles Linux. El radio distingue callers actualizados en el mismo
  comando. Los e2e terminan hijos de PTY drenando el master antes de esperar.
  Algunos contratos exactos se actualizan para pinnear estas semánticas.
- **Justificación:** clusters restantes de la auditoría del 2026-10-28/29
  (`PLAN_ARREGLOS_AUDITORIA.md`): respuesta final, compactación/costos,
  sesiones, imágenes/render/seguridad, Grepy radio, Linux/UX y tests.
- **Autorización:** cubierta por la orden directa del 2026-10-29
  («cierra con lo que falta»).

## #39 — el entorno real sale del system prompt (cache entre proyectos)

- **Archivos:** `src/miniswe/tui/config/system_prompt.zig`,
  `src/bin/mini_tui.zig`, `src/miniswe/tui/app.zig` y los contratos
  `unit:tui-system-prompt`, `integration:tui-system-prompt`,
  `e2e:tui-system-prompt`, `e2e:tui-teclas-kitty`.
- **Cambio:** el system prompt de fábrica ya no incrusta `{{cwd}}`,
  `{{system}}`, `{{locale}}` ni `{{timeout}}`: queda byte-idéntico entre
  proyectos y el prefijo del cache de prompt del proveedor se reusa entre
  sesiones. Esas variables viajan como `<harness_note>` en el PRIMER turno
  del usuario (`system_prompt.environmentNote`, sembrada por el binario vía
  `initial_harness_note`), con re-siembra en `/clear`, `/new` y `/resume` (la
  sesión restaurada conserva la nota de sus turnos históricos). Los templates
  propios del YAML (`agent.tui_system_template`) siguen recibiendo las
  mismas variables.
- **Justificación:** cluster `cwd-en-system-prompt` (conocido de la
  auditoría): el cwd dentro del prefijo rompía el cache de prompt entre
  proyectos.
- **Autorización:** orden directa del 2026-10-29 («continua con todos los
  puntos pendientes»).

## #40 — guardado de sesión en worker de fondo (`guardado-bloquea-ui`)

- **Archivos:** `src/miniswe/tui/app.zig`
  (`PersistJob`, `drainPersistJob`, `finishPersistJob`,
  `commitPersistedState`, `retryPersistWithFreshId`, `persistSession`,
  `persistOnExit`, `deinit`) y
  `tests/unit/tui_ux_parity_test.zig`.
- **Cambio:** `syncSession` ya NO escribe la sesión de forma síncrona: arma
  un snapshot (deepCopy + sanitizado + JSON) en un arena propio y lo manda a
  un worker (`std.Thread`) que hace el `store.write` en SQLite. El hilo UI
  nunca espera al commit por paso; solo drena (`drainPersistJob`) antes del
  siguiente persist, en `/clear`, `/new`, `/resume`, `/rename`, el picker de
  sesiones, `syncComposerHistory` y `persistOnExit`/`deinit`. El resultado
  del worker (creación, candado, `session_persisted`, `SessionIdTaken` con
  `freshId`, errores) se hace cargo el hilo UI en el drain, así el aviso
  «sesión guardada» de la salida sigue siendo verdad. La conexión SQLite ya
  abre con `SQLITE_OPEN_FULLMUTEX`; `busy_timeout` queda en 250 ms. Ventana
  de pérdida en kill -9: el paso en curso más el commit en vuelo (antes: solo
  el paso en curso).
- **Justificación:** cluster `guardado-bloquea-ui` — guardar en el hilo de
  la UI congelaba la TUI hasta `busy_timeout` cuando otra terminal retiene
  la base.
- **Autorización:** orden directa del 2026-10-29 («termina lo pendiente» /
  «el que queda ese uno solo hazlo»).

## #41 — multitask: el ejecutor del grupo reemplaza al worker viejo

- **Archivos:** `src/miniswe/tui/execution/parallel_execution.zig` (test
  inline `parallelWorkerSlot runs command and records result`, borrado) y
  `src/miniswe/tui/app.zig` (el guard destructivo se mudó sin cambios a
  `src/miniswe/tui/execution/command_guard.zig`).
- **Cambio:** `ParallelWorkerSlot`/`parallelWorkerMain` ya no existen: el
  grupo lo corre `Group` (como fx `runParallelCalls`), que devuelve un
  resultado por índice copiado a la memoria del dueño. El test inline del
  worker viejo se borró porque su API desapareció; la cobertura pasó a
  `unit:tui-multitask` (resultados por índice tras liberar las arenas,
  spawn que falla con y sin hermanos en vuelo, abort antes de arrancar,
  tope de 8 en vuelo). El guard destructivo conserva su lógica byte a byte;
  sus contratos (`tui-yolo`, `tui-ux-parity`) no cambian.
- **Justificación:** auditoría de multitask (2026-10-30): el worker viejo
  dejaba la entrega de un grupo apuntando a su arena liberada y obligaba a
  duplicar el post-proceso en `app.zig`.
- **Autorización:** orden directa del 2026-10-30 («Haz todos los fixes en
  el orden que indicas» y «si debemos romper algun TDD con tal de que esto
  quede bien optimizado te autorizo lo hagas»).

## #42 — medidor de cache honesto (PLAN_PARIDAD_CACHE_DSH fase B)

- **Archivos:** `src/miniswe/tui/render.zig` (tests inline
  `buildUsageBadge drops the window size before it drops a band` y
  `buildUsageBadge keeps the token bands when the window no longer fits`) y
  `tests/unit/tui_geometry_test.zig:461`.
- **Cambio:**
  - El badge angosto ya no cae a `in 3.1k+12.4k · out 800 · ctx 21%`: antes
    de soltar el hit prueba `hit 80% · out 800 · ctx 21%` (y `hit 80% · out
    800` sin ventana). Los dos tests inline pedían la forma sin hit.
  - La etiqueta en vivo del turno escribe `1.2M` en vez de `1200k` desde el
    millón. Bajo el millón la gramática de fx no cambia (los tests inline de
    `activity_status` siguen igual).
- **Justificación:** son los defectos T9 (por debajo de ~79 columnas el hit
  era lo primero que se perdía) y T3 (la etiqueta en vivo de un turno largo
  decía `↑12115k`) del análisis de paridad de cache con DSH. Los contratos
  fijaban el defecto, no una semántica de fx: fx solo garantiza que las
  bandas no se recorten a medias, y eso sigue igual.
- **Autorización:** orden directa del 2026-10-31 («adelante con el plan,
  ejecutar hasta terminar A,B, C. D, E, F»), sobre `PLAN_PARIDAD_CACHE_DSH.md`
  §7 fase B, puntos 2 y 6.

## #43 — codegraph no acepta `--limit` en `impact` (PLAN_GREPY_INDEXACION fase 2)

- **Archivo:** `tests/unit/grepy_test.zig`, test «concept y graph con
  filtros y query con guion».
- **Cambio:** el test esperaba `--limit 10` en `codegraph impact`. Ahora
  espera que no esté, y un test nuevo fija `--limit 10` en `callers`. La
  matriz completa (por op: `--file` solo en node/callers/callees/impact,
  `--limit` solo en callers/callees, `affected` con rutas posicionales) la
  fija `unit:grepy-commands`.
  - Mismo lote, sin cambio de aserciones: el test «exact: count, files y
    only_match son excluyentes con -n» decía en su nombre que `-o` va sin
    `-n`. `only_match` ahora lleva `-n`, porque sin número de línea la
    coincidencia no se puede ubicar (exact-shaping, defecto C8). Sus
    aserciones no cambian.
- **Justificación:** codegraph 1.6.2 rechaza `impact --limit` con rc 1
  («unknown option '--limit'»), así que el contrato fijaba un comando que
  fallaba (audit-model-guidance F6). Lo mismo pasa con `affected --file`,
  que el modelo mandó en 10 de 18 llamadas.
- **Autorización:** orden directa del 2026-10-31: «haz todos los cambios
  necesarios» (punto 5), sobre `PLAN_GREPY_INDEXACION.md` §6.

## #44 — `filename` con `file_type` filtra el nombre aparte (PLAN_GREPY_INDEXACION fase 3)

- **Archivo:** `tests/unit/grepy_test.zig`, test «filename busca por nombre
  de archivo sin find -name».
- **Cambio:**
  - Antes, con `file_type`, el comando esperado era `rg --files -t 'zig'
    --iglob='*q*' …`. Ahora es `set -o pipefail; rg --files -t 'zig' [path]
    | rg -i -- '<nombre escapado>' | head -n N`.
  - El query sigue citado e inerte. La aserción del glob `*audit; rm -rf /*`
    pasó a ser la del regex `'audit; rm -rf /'`; como el query trae `/`,
    esta forma ejercita la rama de ruta completa de `nameFilterRegex`.
  - El `' src/tui'` suelto quedó dentro del `startsWith`.
  - Sin `file_type` ni `include`, el comando histórico no cambia (lo fija
    `unit:grepy-commands`).
- **Justificación:** en rg un glob de include manda sobre `-t`, así que la
  forma vieja devolvía archivos de CUALQUIER tipo: 438 contra 1 en la
  medición de exact-shaping. El contrato fijaba ese defecto.
- **Autorización:** orden directa del 2026-10-31: «haz todos los cambios
  necesarios» (punto 5) y «necesito que le uso de las herramientas quede
  super optimizado» (punto 4).

## #45 — descripción y schema de Grepy v6d (PLAN_GREPY_INDEXACION fase 4)

- **Archivos:**
  - `tests/unit/grepy_graph_test.zig`, test «schema: cuándo mirar el radio,
    qué hace cada op, y el veto intacto»;
  - `tests/integration/tui_system_prompt_test.zig:231`.
- **Cambio:**
  - Las frases fijadas ("Before changing a function, run graph impact on
    it", "impact:", "callers/callees:", "node:", "affected:", "explore:"
    en la descripción de `graph_op`) y el enum de 6 ops pasan a la
    semántica de v6d.
  - Ahora se fija:
    - "before renaming, deleting or changing its signature";
    - una viñeta por op en la descripción del tool;
    - "default impact" en `graph_op`;
    - un enum de 5 ops sin `explore`.
  - Un test nuevo fija que el parser sigue aceptando `explore`.
  - Se conservan "ONLY way to search" y "default impact".
  - `required` pasa a `["query","mode"]`; el parser sigue aceptando
    llamadas sin `mode` (contrato «parse: el tool call que manda el modelo
    ({query, graph_op} sin mode) corre codegraph», intacto).
- **Texto final:** "V6R", que es v6d más la frase completa de multiline
  con el corte real. El gate final (PLAN_GREPY_INDEXACION §9.4) dio, contra
  la descripción anterior:
  - recall en tareas de forma +0.17 [+0.06, +0.27];
  - precisión 0.60 → 0.995;
  - controles 25/25.
- **Justificación:** v6d se midió con el request real capturado (70
  escenarios × 6 muestras):
  - +18 pp en la primera llamada contra la descripción vieja en
    glm-5.3-flash (p = 4·10⁻⁶);
  - +22 pp en DeepSeek (p = 1.2·10⁻⁴);
  - el modo explícito pasa de 44 % a 95 %.
  `explore` tuvo 0 usos reales en 407 llamadas y vuelca ~20 KB.
- **Autorización:** orden directa del 2026-10-31: «necesito que le uso de
  las herramientas quede super optimizado, que entren siempre que deban
  entrar» (punto 4) y «haz todos los cambios necesarios» (punto 5).

## #46 — el e2e del radio fija los motores clásicos (PLAN_GREPY_INDEXACION fase 8)

- **Archivo:** `tests/e2e/edit_radius_test.zig` (entorno del binario).
- **Cambio:** el test agrega `MSWEA_GREPY_ENGINES=classic` al entorno del
  binario. Nada de lo que comprueba cambia: codegraph impact real, callers
  en la observación, orden Update → Grepy.
- **Justificación:**
  - Este contrato usa el PATH real del host, así que encuentra `uv`.
  - Con los motores nuevos que ganaron el versus (semble para concept, cbm
    para Rust y Zig), Thrifty ofrece instalarlos con [Y/n] en el HOME
    aislado del test, y el prompt tapaba la TUI.
  - `classic` deja solo zg + codegraph, que es justo lo que este contrato
    prueba. La variable es pública (documentada en `Grepy.md`) para quien
    quiera los motores de antes.
  - El primer build de un repo chico sigue siendo bloqueante, como lo exige
    el contrato.
- **Autorización:** orden directa del 2026-10-31: «si las hay reemplazalos,
  pero para dictaminar que realmente lo hacen mejor has versus» y «si hay
  que agregar un tercero hazlo» (punto 3).

## #47 — cbm `affected` usa el archivo pedido (pendientes de Grepy, 2026-11-01)

- **Archivo:** `tests/unit/grepy_shape_test.zig`, test «cbm: cada op arma su
  comando, escapado dos veces».
- **Cambio:**
  - La aserción fijaba `detect_changes --project 'grepy-abc' --scope impact
    --since HEAD --depth 3` para `affected`.
  - Ahora fija `query_graph` con `MATCH (c)-[:CALLS*1..3]->(f) WHERE
    f.file_path = 'src/a.zig' AND c.file_path <> 'src/a.zig'`, y que
    `detect_changes` ya no aparece.
  - Lo demás del test (callers, callees, node, el nombre del proyecto)
    sigue igual.
- **Justificación:**
  - `detect_changes --since HEAD` ignoraba el archivo que pedía el modelo
    y contestaba con lo que difería de HEAD. Lo encontró la auditoría A del
    2026-11-01 (PLAN_GREPY_INDEXACION §9.6), y quedó pendiente en
    `Grepy.md` (Pendientes #10).
  - Verificado en vivo con cbm 0.12.1 real (§9.7):
    - oxi: 5 archivos de test para `src/secrets.rs` (codegraph daba 62),
      más el aviso de los tests internos del archivo;
    - Thrifty: 10 para `src/miniswe/grepy.zig`.
- **Cambios aditivos en la misma tanda, sin aserciones tocadas:**
  - `tests/e2e/grepy_lifecycle_test.zig`: el servidor falso acepta una
    lista de calls, y `Project` gana `files`, `classic` (default `true`,
    el entorno de siempre), `cbm_bin` y `git_init` para la e2e nueva con
    cbm real.
  - `tests/integration/grepy_v2_test.zig`: casos nuevos del cbm falso
    para `CALLS*1..3` y `MATCH (n)`.
- **Autorización:** orden directa del 2026-11-01: «termina pues los
  pendientes», sobre la lista de Pendientes #10 de `Grepy.md`.

## #48 — la e2e del ciclo de vida fija el rebuild en sombra (pendiente #4 de Grepy, 2026-11-01)

- **Archivo:** `tests/e2e/grepy_lifecycle_test.zig` (entorno del binario y el
  codegraph falso).
- **Cambio:**
  - `start()` pasa `MSWEA_GREPY_SHADOW` al binario. El default de `Project`
    es `"0"`: los tests de siempre siguen con el `sync` de siempre, sin
    importar la memoria libre de la máquina.
  - La e2e nueva del rebuild en sombra pasa `"1"`.
  - El codegraph falso respeta `CODEGRAPH_DIR` en `init` y `status`, y
    anota `init-done dir=<carpeta>`. Las aserciones que buscan `init-done`
    siguen encontrándolo.
  - Ninguna aserción existente cambió.
  - Los puertos del servidor falso de este archivo pasan de 20981–20987 a
    21091–21097. `tui-latency` (e2e e integration) y `answer-render`
    (integration) usan los mismos números, y la suite corre los binarios en
    paralelo.
- **Justificación:**
  - El rebuild en sombra elige su camino según los archivos pendientes y la
    memoria libre (al menos 6 GB).
  - La e2e «índice viejo» tiene 4 384 pendientes. En una máquina con más
    memoria libre habría tomado la sombra y esperado un `sync-done` que no
    llega.
  - Fijar la política deja cada e2e determinista y prueba los dos caminos.
- **Autorización:** orden directa del 2026-11-01: «HAZ LOS PENDIENTES no
  quiero nada pendiente».

## #49 — el radio consulta un nivel más arriba (pendiente #7 de Grepy, 2026-11-01)

- **Archivo:** `tests/integration/edit_radius_test.zig`, test «firma cambiada:
  radio del símbolo viejo antes del sync, en la observación y en pantalla».
- **Cambio:** la secuencia de comandos que el test fija pasa de
  `impact … --depth 1 --json` + `sync -q` a
  `impact … --depth 1 --json` + `impact … --depth 2 --json` + `sync -q`.
  Lo demás del test (la observación, la pantalla, el orden respecto del sync)
  sigue igual.
- **Justificación:**
  - El radio era solo de profundidad 1 (pendiente #7 de `Grepy.md`).
  - Ahora, cuando hay dependientes directos, se consulta un nivel más y la
    observación gana una sola línea con los indirectos («One level further,
    N more symbols…»).
  - Con codegraph real, en vivo, `price` → `useAll:27` lista además
    `checkout (src/checkout.ts)`.
  - Sin dependientes directos no hay consulta extra.
- **Autorización:** orden directa del 2026-11-01: «HAZ LOS PENDIENTES no
  quiero nada pendiente».

## #58 — la compactación sigue la regla del usuario y no se atasca (2026-11-11)

> Numeración: en esta rama el registro llegaba al #49. Los #50–#56 viven en
> `fix/auditoria-2026-11-03` y el #57 era el de la primera versión de esta
> misma regla (2026-11-04), que quedó sin confirmar en un worktree que ya no
> existe. Se salta a #58 para no chocar al juntar ramas.

- **Motivo:** sesión real `fvq5rr77` (Fable 5.2, 1M). La automática y
  `/compact` contestaban «compactar: no hay frontera de turno o paso válida
  para recortar» antes de cada request mientras el contexto subía de 406K a
  667K. Dos causas:
  - `slice.plan` exigía un mensaje del usuario en el tramo a descartar. Tras
    un corte a mitad de turno ese tramo son puros pasos (223 mensajes).
  - El disparo usaba tokens del proveedor y lo que se conserva (200K) se
    aplicaba en caracteres/4. Con Fable 5.2 (×1.89) eran ~380K reales: la
    pasada ×2 anunció «474k → 194k» y el siguiente request midió 367 388.
- **Regla (del usuario, 2026-11-04):** «esta función debe ser abstracta, no
  importa qué modelo… cuenta la orden manual o llegar a los 400k, el modelo
  no debe tener nada que ver» y «debo ser capaz de compactar manualmente a la
  hora que yo quiera siempre y cuando se rebasen los 50k». Con el límite real
  aprendido: automática al 80% de ese límite.

### Contratos cambiados

- **`tests/unit/compaction_test.zig`**
  - Cabecera: describe la regla nueva.
  - «presupuesto: 300K y 250K compactan en 200K» → «con un límite real
    conocido compacta al 80%, con tope en 400K»: `thresholdFor(300_000)` pasa
    de 200K a 240K (desaparece el tope de 200K para ventanas medianas);
    250K sigue en 200K.
  - «presupuesto: sin ventana conocida no hay compactación» → «sin límite real
    conocido compacta en 400K, sea cual sea el modelo»: `thresholdFor(null)`
    pasa de `null` a 400K y `thresholdFor(32_000)` de `null` a 25.6K.
  - `thresholdFor` devuelve `usize` (siempre hay umbral) y su argumento es el
    límite REAL conocido, no la ventana del catálogo.
- **`tests/integration/compaction_app_test.zig`**
  - «#/compact sin ventana conocida avisa y no toca el historial» (esperaba
    «ventana de contexto desconocida») → dos contratos: «#/compact sin ventana
    conocida compacta igual: el modelo no cuenta» y «#/compact por debajo de
    50K avisa con la regla y no toca el historial».
- **`tests/e2e/tui_compact_test.zig`**
  - `MINI_CONFIG`: `context_window: 64000` → `100000`, y el payload pasa de
    `prompt_tokens` 42000 a 60000. La orden manual ahora pide rebasar 50K; con
    60K medidos y un límite de 100K (automática en 80K) el escenario sigue
    probando sólo `/compact`. Las aserciones de los dos escenarios no cambian.
  - `runScenario` delega en `runScenarioWith` (opciones para los escenarios
    nuevos); los dos tests de siempre lo llaman igual.
- **`tests/integration/cache_meter_test.zig`**, test «/compact: el resumen
  entra al badge y a /usage, y -c lo restaura con el mismo N y $»
  - El proveedor falso medía 13K en los dos turnos: por debajo de los 50K de
    la orden manual. Los dos mensajes pasan del prefijo `charla ` a
    `CONTEXTO-GRANDE `, para el que el servidor gana una rama nueva que mide
    60K (las ramas de siempre no cambian), y la app del test pasa de un
    límite de 64K a 1M (con 64K la automática entraría sola a los 51.2K).
  - Las aserciones del resumen (×1, ↑25k, cached 24k 96%, 3 calls, mismo N y
    $ al restaurar) no cambian.

### Contratos nuevos (aditivos)

- unit: corte en un tramo sin mensajes del usuario, corte en paso completo,
  cabeza política sola, `choose` (último paso completo si nada cabe), escala
  proveedor→estimación, constantes de la orden manual, resumen de respaldo
  que conserva el anterior.
- integration: `/compact` a 100K con ventana de 1M, aviso veraz sin
  «frontera», 400K con cualquier modelo, la ventana del catálogo no adelanta
  el umbral, 80% del límite que dio el proveedor, dos pasadas dentro del
  mismo turno, la forma exacta de `fvq5rr77`, escala ×1.9, automática sin
  avisos cuando no hay qué recortar (ni en el transcript ni en el footer),
  un proveedor que cuenta menos que la estimación, recompactar sin modelo.
- e2e: la regla de la orden manual sin ventana conocida, y un turno de 26
  pasos que compacta dos veces (con el binario anterior: «no hay frontera»
  7 veces y 79.7K enviados contra un límite de 64K).

- **Autorización:** «Autorizo, con registro», respuesta directa del usuario
  del 2026-11-04 ~10:00 CST sobre esta regla, y orden directa del 2026-11-11:
  «arregla eso la compactación tanto manual como automática debe funcionar de
  inmediato cuando se requiera según su regla como cualquier otro arnés».

## #59 — lo que se envía durante el turno queda en cola a la vista (2026-11-13)

- **Motivo:** un mensaje enviado mientras el turno trabajaba desaparecía del
  composer y no volvía a verse hasta que entraba a la conversación. La cola
  existía (`steering_queue`) pero el footer la recibía con
  `banner_active = false`: nunca se pintó. Además entraba a media tarea: con
  un comando corriendo, en el siguiente paso; con el modelo pensando, cortando
  la respuesta en curso. No había forma de ver lo encolado, cambiarlo ni
  quitarlo sin cortar el turno con Esc.
- **Regla (del usuario, 2026-11-13):** «los prompts que envíe mientras el
  harness está trabajando se miren visualmente como encolados, listos para
  procesarse en el momento oportuno después de [que] termine la task actual»,
  con «formas de cancelarlos mientras no se envíen o modificarlos».
  - Enter con el turno en vuelo **encola**: el mensaje espera en el panel
    «En cola» sobre el composer y sale al cerrar el turno, un mensaje por
    turno y en su orden, como un prompt cualquiera.
  - ↑ con el composer vacío sube a la cola; ↑↓ eligen; Enter sube el elegido
    al composer (y Enter lo devuelve a su lugar); Backspace o Supr lo quitan;
    Esc vuelve al composer sin cortar el turno.
  - **«Enviar ya»** (Enter con el composer vacío) es el steering de antes,
    ahora a pedido: lo encolado para el modelo entra en el siguiente paso,
    envuelto en `<user_steering>`, y si el modelo está pensando se le corta
    esa respuesta y se vuelve a pedir con el mensaje.
  - Si el turno no termina (error del proveedor, límite de pasos, oferta de
    compactar cancelada), lo encolado vuelve al composer en vez de mandarse
    solo. Esc sigue devolviéndolo al composer, como antes.

### Contratos cambiados

En todos, el único cambio es la tecla que pide el steering: donde se tecleaba
`mensaje⏎` ahora se teclea `mensaje⏎⏎` (encolar y «enviar ya»). Las
aserciones no cambian: el steering a pedido se comporta como el de antes.

- **`tests/unit/tui_interrupt_test.zig`**
  - Cabecera: describe la cola y «enviar ya».
  - «steering: el mensaje entra en el boundary de herramientas y el turno
    sigue»: `"usa python mejor\r"` → `"usa python mejor\r\r"`.
  - «steering mientras el modelo piensa: corta la respuesta y la vuelve a
    pedir con el mensaje (fx)»: igual.
- **`tests/integration/tui_composer_turno_test.zig`**, «el composer en turno
  edita y su Enter viaja como steering real»: `"uno\x1b\rdos\x01X\r"` →
  `"uno\x1b\rdos\x01X\r\r"`.
- **`tests/integration/tui_live_steps_test.zig`**, «steer con el request en
  vuelo: se corta y se vuelve a pedir con el mensaje»: `"mejor en rust\r"` →
  `"mejor en rust\r\r"`.
- **`tests/integration/stream_abort_test.zig`**, «steering con el stream a
  medias corta y vuelve a pedir con el mensaje»: igual. (Sin el segundo Enter
  el servidor del contrato se queda 30 s en silencio y el test no termina.)
- **`tests/integration/aider_test.zig`**, casos o, p y q (steering que saca o
  pone el modo de solo análisis): el texto del `SteerHook` gana el segundo
  `\r`; el hook queda documentado.
- **`tests/e2e/tui_composer_turno_test.zig`**, «e2e: el composer activo edita
  y Enter viaja como steering»: `"uno\x1b\rdos\x01X\r"` →
  `"uno\x1b\rdos\x01X\r\r"`.

### Contratos nuevos (aditivos)

- **unit `prompt-queue`** (35): el panel (título con la cuenta y cuándo
  salen, mensajes numerados, dos filas por mensaje con `…`, bytes de control
  como texto, ningún ancho de 3 a 200 se pasa, teclas que se acortan, ventana
  «6 de 9», el elegido siempre a la vista, terminal baja); las teclas durante
  el turno (↑↓, Enter, Backspace, Supr, Esc, Ctrl+C, escribir, borrador en el
  composer); «enviar ya»; un comando `/` ya completo se encola con Enter;
  `/help`.
- **integration `prompt-queue`** (11), con HTTP y bash reales: lo encolado
  espera al cierre del turno y sale tal cual; no corta al modelo; varios en
  orden, uno por turno; editar y quitar; «enviar ya» con un comando corriendo
  y con el modelo pensando; un comando `/` no se adelanta; turno fallido,
  límite de pasos y Esc devuelven la cola al composer; la cola sigue a la
  vista durante el turno encolado.
- **integration `tui-auto-retry`** (+2): un mensaje encolado durante la espera
  del reintento no la corta; «enviar ya» sí.
- **e2e `prompt-queue`** (4), binario real en un PTY con la pantalla
  reproducida en `test_vt`: el panel entre la fila de actividad y el composer,
  quitar, editar y salida al cerrar el turno; «enviar ya»; el modelo pensando
  no se corta; Esc devuelve lo encolado al composer.

- **Autorización:** orden directa del usuario del 2026-11-13 («…trabaja en
  ello») y, a la pregunta de cuándo debe salir un mensaje de la cola —cuya
  opción recomendada decía «Al terminar toda la tarea… Cambia lo de hoy, que
  los mete a media tarea»—, su respuesta: «haz lo recomendado pero quiero que
  visualmente se vean encolados ya sea al terminar cola o tarea tú ahí ve qué
  conviene».

## #60 — compactación automática en 300K (~100K conservados) y compactación manual sin piso ni errores

- **Motivo:** en 500K cada paso arrastraba cientos de miles de tokens en la
  banda cara (>200K) y cualquier miss de cache costaba la conversación entera;
  además `/compact` rechazaba contextos ≤50K o ≤20K, dejaba `No context to
  compact.` fijo en el footer (`RenderContext.now_ms` iba en 0) y no reintentaba
  por transcripción limpia cuando el proveedor rechazaba el prefijo literal.
- **Regla (del usuario):** compactación automática al rebasar **300K** tokens
  (conservando ~100K literales para caer bajo el escalón caro de 200K y
  preservar continuidad con petición activa, archivos editados y checklist
  `todo_write`) y compactación manual (`/compact`) libre de piso artificial y
  de errores en cualquier momento en que exista conversación previa.

### Contratos cambiados

- **`src/miniswe/tui/compaction/budget.zig`** y **`tests/unit/compaction_test.zig`**:
  `auto_threshold_tokens` `500_000` → `300_000`, `keepBudgetFor` acotado a
  `threshold / 3` (`100_000` en 300K; 20% para límites menores conocidos) y
  `manual_min_context_tokens` `50_000` → `0`.
- **`tests/integration/compaction_app_test.zig`**: umbrales automáticos 500K →
  300K, escala ×1.9 ajustada a conservar 100K del proveedor (~52.6K estimados)
  y `/compact` bajo 50K verifica que compacta sin rechazo ni carteles pegados
  en el footer.
- **`tests/e2e/tui_compact_test.zig`**: el escenario manual a 30K verifica que
  `/compact` compacta desde el primer turno (`compactado ×1`) y vuelve a
  compactar en el siguiente (`compactado ×2`) sin conocer la ventana.

### Contratos nuevos (aditivos)

- **unit `compaction`**: `chooseManual` bajo 20K, validación de prefijo de
  replay (`isReplayPrefixValid`), guarda contra `tool` huérfanos en la vista,
  soporte de `response` / `function_call_output` (Responses API) y extracción
  de petición activa a mitad de turno, archivos editados y checklist `todo_write`.
- **integration `compaction-app`**: recuperación automática por transcripción
  de un solo uso sin `tools` cuando el replay devuelve HTTP 400, y preservación
  de la checklist activa de `todo_write` en la vista enviada tras compactar.

- **Autorización:** orden directa del usuario en sesión («también quiero
  establecer compactación automática dando los 300k, debes optimizar esa
  compactación, que al compactar no afecte la tarea y tengamos lo necesario
  para continuarla… También que cuando yo quiera hacer compactación manual no
  haya ningún tipo de error» + actualización en vivo «el umbral automatico que
  sea a las 300k mejor»).

## #61 — modo yolo (`full access`) activado por defecto en `thrifty` y apagable con `/yolo`

- **Motivo:** el usuario pidió que el modo yolo (`full_access`) quede siempre
  activado por defecto al arrancar `thrifty`, de modo que ningún comando ni la
  instalación de Grepy pidan confirmación salvo que el usuario lo apague con
  `/yolo` (o `--no-yolo` al lanzar).
- **Regla (del usuario):** `src/bin/mini_tui.zig` arranca con
  `yolo_override = true` (`full_access = true`, `confirm_mode = false`,
  política Grepy `.assume_yes`); dentro de la sesión, `/yolo` sin argumentos
  alterna `!self.full_access` (`src/miniswe/tui/app.zig`) para apagarlo o
  volverlo a encender en caliente.

### Contratos cambiados

- **`tests/e2e/tui_yolo_test.zig`**: verifica que `--help` documenta
  `--yolo`, `--full-access` y `--no-yolo`, que por defecto (sin banderas) el
  binario arranca en `full access` ejecutando `rm -rf` e instalando Grepy sin
  confirmación y `/yolo` lo apaga en caliente (`ask · ` + `Approve command?`),
  y que `--no-yolo` arranca pidiendo aprobación y `/yolo` lo enciende.
- **`tests/e2e/tui_approval_card_test.zig`**,
  **`tests/e2e/tui_resize_esc_test.zig`** y
  **`tests/e2e/tui_resize_medido_test.zig`**: pasan `--no-yolo` al binario
  porque prueban la tarjeta `Approve command?` frente a un `rm -rf`.
- **`tests/e2e/tui_historial_tmux_test.zig`**,
  **`tests/e2e/tui_resize_medido_test.zig`**,
  **`tests/e2e/tui_resize_rafaga_tmux_test.zig`**,
  **`tests/e2e/tui_resize_repite_tmux_test.zig`**,
  **`tests/e2e/tui_resize_terminales_test.zig`**,
  **`tests/e2e/tui_resize_turno_test.zig`** y
  **`tests/e2e/tui_salida_borde_test.zig`**: `isBandRow` reconoce también la
  fila de estado `full access ·` además de `ask ·`.

### Contratos nuevos (aditivos)

- **`tests/unit/tui_yolo_test.zig`** y
  **`tests/integration/tui_yolo_test.zig`**: casos que arrancan con
  `full_access = true, confirm_mode = false` (como el binario por defecto) y
  verifican que `/yolo` sin argumentos lo apaga (`ask · `) y vuelve a exigir
  confirmación para `rm -rf`.

- **Autorización:** orden directa del usuario en sesión («haz que el modo yolo
  siempre este activado por default, ya si el usuario no lo quiere que ejecute
  "/yolo"»).
