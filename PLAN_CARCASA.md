# PLAN_CARCASA v1 — la carcasa TUI de fx con el arnés de Thrifty

> **Estado (29-oct-2026): plan HISTÓRICO cerrado.** El estado actual y los
> contratos posteriores viven en `PLAN_ARREGLOS_AUDITORIA.md`; este documento
> conserva la trazabilidad de C1–C6 y las decisiones de producto originales.

**Estado: COMPLETA (26-oct, 13 rondas). C1–C6 ejecutadas; `zig build`
146/146 pasos verdes (~5,900 tests: ~5,300 in-file de fx corriendo contra el
espejo + contratos Thrifty). Cambios a contratos ejecutados según lo
autorizado: #26 (tui-hosting reescrito a ThriftyApp) y #27 (tui-boot golden
v3: contenido del pipeline real). Ver C6 ronda 13 abajo para el cierre.**

- **C1 (COMPLETA, 25-oct):** contratos `unit:tui-vt` (5 tests) y
  `unit:tui-styles` (4 tests) en rojo primero; porte VERBATIM del motor VT
  (`terminal/vt.zig` = fx engine.zig, 4900 líneas, 88 tests in-file corriendo
  en tui-harness; `terminal/contracts.zig` tallado a la familia snapshot
  fx:1039-1266 + límites; `shared/testing_allocator.zig` verbatim;
  `shared/theme.zig` tallado: Theme/fx_dark/fx_light/builtin/current/activate
  sin carga JSON) y `theme.zig` expandido al juego completo de alias de
  render.zig:17-45 + `palette`. Verificación: `zig build` completo
  **140/140 pasos, 820/820 tests**, fmt verde.

- **FIX POST-ENTREGA 25: MODELO INLINE de fx (26-oct, decisión del usuario
  "inline de una vez, que todo quede listo, no medias tintas"):** la sesión
  deja la pantalla alterna (CERO ?1049h en toda la sesión) y vive en el
  buffer PRIMARIO: la conversación se imprime al scrollback NATIVO del
  terminal (buscable, copiable, tmux) y la TUI solo posee la franja
  inferior (cola parcial del streaming + fila "• Thinking" + footer fx).
  - **Wire inline:** el documento (transcript) se emite con newlines al
    borde vivo — el terminal scrollea lo que no cabe hacia el scrollback;
    la cola parcial es fila propia (fx is_partial_tail) que se repinta
    hasta cerrar su línea y se libera sin duplicar; la franja se pinta con
    CUP absoluto y delta por cache; al desbordar, newlines de asiento
    scrollean el tope y anclan la banda al fondo (fx: adopción/release de
    filas propias).
  - **Arranque:** probe CPR (cursor_probe de fx verbatim; teclas capturadas
    se reinyectan) siembra la fila viva — welcome y composer caen bajo el
    prompt del shell. (Auditoría, arranque-borra-scrollback: ya no se
    borra pantalla ni scrollback con 2J+3J. Como fx startup_scrollback,
    las filas del shell por encima del cursor que da la sonda se EMPUJAN
    al scrollback con saltos de línea desde la última fila — la pantalla
    entera si no contesta — y `\x1b[H\x1b[J` deja el welcome en la fila
    1. El historial del shell, el banner y los avisos de Grepy quedan al
    hacer scroll. /clear conserva su 2J+3J.) Verificado en tmux (emulador real que responde DSR):
    welcome en fila 3, banda en filas 5-8, NO al fondo. Fallback sin
    respuesta: fila 1 (el arranque deja el cursor en home; auditoría,
    sonda-cpr-fallback — antes era el asiento al fondo y el header perdía
    título, modelo y cwd). La sonda vive en terminal/startup_probe.zig.
    Orden (auditoría, arranque-error-sin-restaurar): argv → historial/-r →
    gate de Grepy → ensureInteractive → config, modelo y plantillas →
    termios raw + modos → sonda. Un error de config sale en modo cocido
    sin haber tocado la pantalla; lo que falla ya armado (ThriftyApp.init,
    primer frame) sale por un errdefer con exit_guard.startup_abort_restore.
  - **Resize:** reconcile — limpia la pantalla visible (2J) y replaya la
    cola medida a las nuevas columnas; el scrollback refloweado del
    terminal se conserva. Aproximación documentada de la scroll
    attribution de fx (que usa cursor probe por resize).
  - **/clear:** reconstruye desde cero: 2J + 3J (pantalla Y scrollback).
  - **Salida:** prepareInlineExit borra la franja propia (CUP + ED 0J) y
    baja el cursor bajo el contenido; inline_exit_restore_sequence es el
    normal_exit_restore de fx VERBATIM (SIN ?1049l; ?2031l, ?2026l, ratón,
    ?1l/ESC>, 4l/?6l, ?2004l, program-status 7501 clear, <u, >4;0m). El
    handler de señales fatales conserva session_exit_restore_sequence (el
    catch-all ANORMAL de fx, con 1049l).
    Auditoría (autowrap-apagado-al-salir): el binario escribe
    exit_guard.inline_exit_full_restore = esa secuencia + SGR 0, ?7h y
    ?25h (la limpieza de fx emitShutdownCleanupAndResume); antes el ?7l
    del arranque nunca se revertía y el shell quedaba sin autowrap.
  - **Contratos:** tui-geometry reescrito al wire inline (18 → 22; ledger
    #32) + test in-file del restore inline en terminal.zig. Verificación
    PTY en vivo con GLM real + render VT Grid: cero ?1049h/?1049l en toda
    la sesión; turnos 1-15 y 16-35 scrollean (16-20 fuera de pantalla =
    scrollback nativo); statusline con contexto vivo 0k→2k; resize
    30x110→24x90 reconcilia y la banda sigue el borde vivo; /clear limpia
    pantalla+scrollback; /exit borra la franja y restaura sin 1049. zig
    build --summary all verde (150 pasos), zig fmt verde.

- **FIX POST-ENTREGA 10: semántica EXACTA de terminación del original
  (26-oct, reporte del usuario "mini-swe siempre da respuesta, nunca
  corta"):** el binario malinterpretaba step_limit=0 del config (que en
  default.py significa SIN límite) imponiendo un techo de 10 pasos y
  cortando en silencio. Ahora: (1) step_limit 0 = ilimitado (contrato);
  (2) al cortar por límite se pinta el exit "LimitsExceeded" visible
  (nunca silencio); (3) cost_limit del config se aplica ANTES de cada
  query como default.py query() (contrato), con el costo registrado por
  query — incluidos los FormatError facturados ("the call was billed
  before parsing failed"). VERIFICACIÓN EN VIVO: bug hunt sobre Thrifty
  190s SIN techo (189s turno, ↑282k tokens, 0 LimitsExceeded espurios,
  agente testeando activo al cierre de la ventana). zig build 148/148,
  11 contratos en tui_ux_parity.

- **FIX POST-ENTREGA 16-24: hallazgos del agente (26-oct, doc
  hallazgo_ux_fx_vs_tui.md del usuario, orden "ataca los abiertos y todo
  hallazgo que aun no esté cubierto"):**
  - **16 — gramática fx del label de actividad:** thinkingLabel usa
    activity_status.buildTurnLabel VERBATIM: fases • Thinking/• Running,
    duración humana (18m0s), tokens compactos (↑4.3k, formato k de fx) y
    resumen de turno humanizado.
  - **17 — blink de fx:** el marcador • sigue el reloj de
    activityBlinkVisible (half-period 500 ms anclado al arranque del
    turno), no el ciclo de poll (160→120 ms de repaint).
  - **18 — tema runtime:** /theme light|dark conmuta con
    render.initTheme (applyTheme de fx reasigna TODOS los alias en vivo).
  - **19 — statusline fx:** workspace del cwd + branch de git (leídos al
    init) + contexto 45k/200k 22% + uso de sesión en el RenderContext
    real (render.zig ya tenía los campos; ahora se pueblan).
  - **20 — steering de fx:** enter durante el turno mueve el mensaje a la
    cola de steering (preview en el footer vía ctx.steering_messages,
    fila por encima del composer como fx) y libera el composer; al
    boundary se envía en orden. Sustituye el deferred simple.
  - **21 — cancelación armada de fx:** primer Ctrl+C arma ("press
    ctrl+c again to exit", dim); el segundo cancela el turno.
  - **22 — composer multi-fila:** inputRowLimit de fx
    (content_bottom/2+1) con ventana deslizante — media pantalla para
    párrafos largos, no una sola fila.
  - **23 — protección de contexto:** la observación que va al modelo se
    recorta a 16 KB de cola con aviso "[salida recortada]" (el display
    conserva su recorte visual propio); /usage resume calls+costo+tokens;
    /clear vacía conversación y transcript.
  - **24 — terminal duro:** frames con synchronized updates (?2026h/l,
    fx terminal_diff) y handlers de SIGTERM/SIGHUP/SIGINT que restauran
    el terminal (write async-signal-safe + re-raise, patrón
    abnormalExitHandler de fx) — una muerte externa ya no deja raw mode.
  VERIFICACIÓN: zig build 150/150 pasos, 583/583 tests (9 contratos
  nuevos en tui-geometry en rojo primero; 2 contratos de tui-ux-parity
  actualizados a la gramática nueva — ledger #31) + PTY en vivo.

- **FIX POST-ENTREGA 11-15: auditoría de hallazgos (26-oct, doc
  HALLAZGOS_TUI_fx_Thrifty.md del usuario, orden "ok haz los fixes
  ahora"):**
  - **11 — race del allocator (§8):** cada query del modelo corre en SU
    arena (page_allocator) aislada del loop de render que pinta cada
    160 ms; vive hasta deinit porque la conversación referencia su
    memoria. Contrato: queryArenaCount == queries del turno.
  - **12 — composición con filas absolutas (§2/§3/§4/§6):** paintFrame
    emite CUP por fila absoluta: banda del transcript anclada ABAJO
    medida en filas visuales (visualRowsForLine, wrap/CJK-aware), fila
    "• Thinking" justo sobre la banda del footer, footer anclado con
    hint → layout.hint_row, cursor del composer posicionado + ?25h, y
    CERO newlines (el terminal nunca scrollea por el frame). Doble
    buffer: frameBytes = estado completo (contratos intactos), sink =
    delta de filas cambiadas (anti-flicker; la función del shadow grid
    de fx). El cuerpo habilita autowrap momentáneo (?7h/?7l) porque las
    líneas largas miden su alto visual en vez de pre-partirse.
  - **13 — resize (§5):** SizeProbe (TIOCGWINSZ) en cada commit de
    frame; al cambiar el tamaño, applyTerminalSize re-resuelve el
    layout e invalida la cache (repintado completo).
  - **14 — salida del terminal (§7):** session_exit_restore_sequence
    revierte TODO lo que el arranque habilita (?1049l, ?2004l, <u,
    >4;0m, ?7h, ?25h) — el shell del usuario queda limpio y con cursor.
    (Con la salida inline la secuencia pasó a ser
    exit_guard.inline_exit_full_restore, que también trae ?7h, SGR 0 y
    ?25h.)
  - **15 — edición fx (§9):** flechas/word/home/end vía moveInputCursor,
    historial ↑/↓ (composer_history.record al submit + navigate),
    Ctrl+W/U/D/Y/_ y undo/redo vía shortcuts del decoder, /help local
    (lista comandos sin tocar el modelo) y model_label real del config
    en el hint. LF (0x0a) sigue siendo submit como en el cascarón
    original. VERIFICACIÓN: zig build 150/150 pasos, 574/574 tests
    (suite nueva unit:tui-geometry, 9 contratos en rojo primero) +
    PTY render en vivo.

- **FIX POST-ENTREGA 9: la TUI nunca muere + input en vuelo (26-oct,
  reporte del usuario "por que paraste? y ya no responde"):** dos bugs
  raíz del hang. (1) ERRORES FATALES: un error de query (contexto lleno,
  red) se propagaba y mataba el event loop → TUI muerta en silencio.
  Ahora fetchReply NUNCA propaga (salvo OOM): notice "API: {error} — el
  turno se cerró; reintenta" en rojo + .done; submitLine envuelve el
  turno en runAgentTurn con catch-defensa; commit_frame ejecuta el enter
  diferido. Timeout del httpclient 300s→120s (stall visible, no congelado
  de 5 min). (2) INPUT DEVORADO: pollCancelled leía fd 0 para detectar
  Ctrl+C y DESCARTABA todo lo demás — el texto del usuario a mitad de
  turno se perdía (exactamente el reporte). Ahora handleTurnInput: bytes
  imprimibles al composer (visibles en vivo como fx), 0x7f borra, 0x03
  cancela, enter queda diferido y arranca solo al terminar el turno
  (commit_frame). CONTRATOS nuevos (8/8 en tui_ux-parity): "un error de
  query no mata la TUI" y "lo tecleado durante un turno entra al composer
  y el enter se difiere". VERIFICACIÓN EN VIVO: bug hunt en Thrifty +
  "por que paraste?" a t=47s → pregunta VISIBLE en el composer (283
  frames) con el turno vivo (Thinking (90s) (↑49208 ↓993)). zig build
  148/148.

- **FIX POST-ENTREGA 8: Ctrl+C a mitad de turno (26-oct, ronda 2 de
  autouso):** el event loop no leía input durante el turno — fx cancela
  al vuelo. Ahora pollCancelled() (hook inyectable; fd 0 con
  posix.poll timeout 0 en el binario) se consulta en cada tick del
  parpadeo y antes de cada comando; al detectar 0x03 se pinta el notice
  EXACTO de fx (lifecycleTerminalLine .cancelled):
  "■ Cancelled · What can tx do differently?" en warning_style, class
  turn_cancellation; el query en vuelo se espera y su resultado se
  descarta (transporte bloqueante, sin abort), el bucle se cierra y la
  TUI queda viva para el siguiente turno. CONTRATO nuevo en rojo
  ("Ctrl+C en vuelo cancela el turno con notice de fx", hook de prueba).
  VERIFICACIÓN EN VIVO: Ctrl+C a t=14.6s mid-turn → notice pintado (133
  frames), prompt usable, turno siguiente corrió bash con exit 0 · 0.1s y
  Thinking (7s) (↑1458 ↓54). zig build 148/148, 594 tests (7 contratos
  tui_ux-parity).

- **FIX POST-ENTREGA 7: depuración USANDO la TUI (26-oct, "tu mismo usa
  la tui"):** se condujo mini-tui por PTY (driver con timeline de
  timestamps + render de pantallas intermedias vía tui.vt.Grid) sobre el
  repo makito con "encuentra bugs, gaps y mejoras". Hallazgos y arreglos:
  (1) SEMÁNTICA DEL TURNO — texto sin tool calls NO es respuesta final:
  es FormatError del arnés → se realimenta el template y se reintenta
  (máx max_consecutive_format_errors; al límite se muestra la última
  narración como cierre) — igual que fx (↑4 = reintentos); FetchOutcome
  union {msg, retry, done}. (2) ENTREGA — echo COMPLETE_TASK_... →
  Submitted del entorno → la submission del arnés se renderiza como
  respuesta final (runActions devuelve bool de cierre; contrato nuevo
  "la entrega por COMPLETE_TASK se renderiza como respuesta final").
  (3) LABEL DE fx — "• Thinking (47s) (↑15485 ↓692)": elapsed del turno +
  tokens del turno (snapshot al inicio, cumulativeTokens), sufijo de
  tokens en dim (writeThinkingBlinkText); contrato "la fila Thinking
  muestra elapsed y tokens acumulados". (4) ESTATUS DE COMANDO —
  "exit N · X.Xs" en dim tras cada salida; contrato "cada comando marca
  su exit y duración". (5) PACER — la respuesta final se revela en trozos
  de 64 bytes con repaint cada 18ms (MarkdownProcessor.push incremental
  es seguro por líneas), en vez de saltar de golpe. (6) BUG visual
  capturado en pantalla: "\n" LITERAL tras "exit 0 · 0.0s" (escape
  duplicado) — corregido. VERIFICACIÓN EN VIVO (110s en makito): 2515
  filas ● bash, 1752 estatus exit, 182 labels Thinking con datos,
  COMPLETE_TASK presente, sin \n literal, respuesta final renderizada.
  zig build 148/148, 594 tests (6 contratos en tui_ux_parity).

- **FIX POST-ENTREGA 6: el BUCLE DEL AGENTE con estatus visible (26-oct,
  reporte del usuario "parece que esta muerto todo"):** la TUI hacía UN
  query por línea y nunca ejecutaba los tool calls del arnés — hoy corre
  el bucle completo de mini-swe-agent con la gramática visual de fx:
  query (hilo + "• Thinking" parpadeante) → tool calls → fila "● bash"
  (fx runtime.zig:11320) + "$ cmd" (fx approval_ui.zig:362) → ejecución
  real en LocalEnvironment (/bin/sh -c, cwd, timeout) → salida atenuada
  class command_output (cola 15 líneas / 2000 bytes) → observación por
  formatObservationMessages → siguiente query… hasta respuesta final sin
  tool calls (markdown + resumen "Ns (↑a ↓b)") o step_limit. El binario
  inyecta el system prompt del config (mini.yaml, AgentConfig) y el
  entorno local. CONTRATOS NUEVOS en rojo primero
  (tests/unit/tui_ux_parity_test.zig, step unit:tui-ux-parity):
  "el bucle del agente ejecuta bash, pinta ● bash + $ cmd + salida y
  responde" y "step_limit corta el bucle del agente" (Options.reply_values
  + Options.env). VERIFICACIÓN EN VIVO (PTY + glm-5.3-flash, tarea real
  "lista cuantos .zig hay"): 760 filas "● bash", "$ ls"/"$ find" pintadas,
  101 frames Thinking, salidas .zig renderizadas, resumen final
  "s (↑391 ↓241)". zig build 148/148, 596 tests.

- **FIX POST-ENTREGA 5: encoding, blink y welcome header (26-oct, reporte
  del usuario):** (1) ENCODING: probado determinístico (contrato nuevo "el
  pipeline no corrompe UTF-8") y en vivo — el pipeline NO re-codifica
  (¡,emoji,¿é,— intactos; 0 doble-codificación); el mojibake ocasional de
  las respuestas viene del PROPIO modelo (response crudo verificado con
  MSWEA_DEBUG_RESPONSE_FILE: unas respuestas llegan limpias, otras el
  modelo las emite ya mojibake — no es la carcasa). (2) BLINK: el query
  corre en un hilo (std.Thread + std.atomic.Value(bool)) y el loop
  principal repinta cada 160ms alternando el bullet "•" estilizado /
  espacio plano — exactamente como fx markerBlinkVisible; verificado en
  vivo: 41 frames visibles / 41 invisibles. sleepMs propio (patrón
  litellm.realSleep; Zig 0.17 sin std.Thread.sleep). (3) WELCOME HEADER:
  "𝒕hrifty v0.1.0 · Run /help for commands" como entrada .welcome del
  transcript al init (mismo formato/estilos que fx welcomeMessage:
  𝒕 matemática itálica + subtitle_style/dim_style), pintado inmediato al
  entrar a la pantalla alterna. El welcome desplaza el footer 2 filas →
  pines del golden test actualizados (divisor 1→3, input 2→4, hint 4→6,
  cursor row 2→4) — registrado en el ledger. zig build 146/146.

- **FIX POST-ENTREGA 4: igualar la UX de fx (26-oct, reporte del usuario
  "iguala la UX"):** tres brechas contra fx cerradas. (1) RESPUESTA REAL:
  cuando el modelo responde texto SIN tool calls, eso ES la respuesta final
  (semántica clásica de mini-swe-agent) — se pinta con el presentador
  markdown VERBATIM de fx (tui/agent/assistant_presentation.zig
  MarkdownProcessor: negritas, bullets, código, tablas) en vez del dump
  "Tool call error / No tool calls found". litellm.zig expone el contenido
  crudo como extra.raw_content (ADITIVO: el contrato format_error no
  cambia, solo se agregan atributos a extra). (2) "• Thinking": fila de
  actividad entre transcript y footer con el estilo EXACTO de fx (bullet en
  permission_auto_style 38;5;252, como shimmer_runtime.writeThinkingBlinkText
  con marcador visible) mientras el query está en vuelo. (3) LÍNEA RESUMEN
  del turno "Ns (↑in ↓out)" en dim bajo la respuesta, con los tokens del
  response (extra.prompt_tokens/completion_tokens, también aditivos).
  VERIFICACIÓN EN VIVO: PTY + modelo real (glm-5.3-flash), captura
  confirmada: "38;5;252m" ×2 (fila Thinking), respuesta con "[1m...[22m"
  (negritas markdown), 0 occurrences de "No tool calls found",
  "s (↑167 ↓489)" presente. zig build 146/146 (contrato nuevo: "el frame
  proyecta '• Thinking' mientras el query está en vuelo" en
  tui_app_bridge_test; ningún contrato existente tocado).

- **FIX POST-ENTREGA 3: pantalla en blanco (26-oct, reporte del usuario
  "no se ve nada"):** el borrado por renglón tenía el orden fatal
  texto+"\r"+ESC[K — el \r volvía a la columna 1 y el ESC[K BORRABA la
  línea recién escrita (pantalla vacía). FIX: quitar el "\r" final del
  renglón antes de emitir texto+ESC[K+CRLF (el borrado actúa a la derecha
  del texto). VERIFICACIÓN NUEVA (aprendizaje: verificar bytes no basta):
  la captura PTY se renderiza con el MOTOR VT VERBATIM de fx (tui.vt.Grid
  80x24) — lo que un terminal real muestra: "┃ hola" / divisor 80 / "┃ "
  input / "ask · thrifty" y resto limpio. zig build 146/146.

- **FIX POST-ENTREGA 2: higiene de pantalla (26-oct, tras la captura del
  usuario):** (1) el banner de arranque sangraba en la TUI y los frames se
  superponían dejando residuos → el binario entra a PANTALLA ALTERNA de fx
  (ESC[?1049h tras el banner; ESC[?1049l al salir, ya emisión verificada
  hasta EOF) y el FrameWriter repinta línea por línea con ESC[K. (2) la
  respuesta del modelo sin \n final se pegaba al divisor del footer →
  appendAssistant garantiza el cierre de línea. Verificado EN VIVO (PTY +
  modelo real): user cards en su propio renglón con rail ┃+bold, sin
  residuos, divisor propio, footer fx (divider+input+ask·thrifty), salida
  limpia de pantalla alterna. "Tool call error:" visible es el PROTOCOLO
  del clón (mini-swe-agent exige ≥1 tool call por respuesta; el modelo
  respondió sin) — arnés funcionando, no bug del TUI. `zig build` 146/146
  (592/592).

- **FIX POST-ENTREGA (26-oct, reporte del usuario "escribo doy enter y
  no pasa nada"):** dos causas. (1) commit_frame sólo emitía las rows del
  footer — el transcript (user cards + respuestas) nunca llegaba a
  pantalla. (2) El submit ejecuta la consulta de red dentro del mismo lote
  de bytes, así que el commit pintaba el estado POST-submit (composer ya
  vacío) y durante la consulta la UI quedaba congelada sin feedback. FIX:
  paintFrame() emite la cola del transcript ESTILIZADO del runtime real
  (los bytes fx: rail ┃ + bold de la user card, bloques assistant) seguida
  del footer fx; submitLine pinta ANTES del query (feedback inmediato) y
  tras la respuesta; el binario reporta errores del event loop en vez de
  tragarlos. VERIFICACIÓN EN VIVO (PTY + modelo real del usuario, BigModel):
  "hola" + Enter → user card pinta inmediato con estilo fx (┃+bold), el
  agente responde (83KB pintados), Ctrl+C sale limpio. `zig build` 146/146
  (574/574). Contratos intactos.

- **C6 CIERRE (26-oct ronda 13) — PLAN COMPLETO:** migración final según
  ledger #26/#27: binario mini_tui sobre ThriftyApp (CLI intacto: --help
  antes de config, NotATerminal, códigos de salida), unit:tui-hosting
  REESCRITO (9 pins migrados a ThriftyApp: pins de formato improvisado
  ">&lt;x" → contenido del pipeline real + frame con footer fx),
  integration:tui-boot golden v3 (contenido del TranscriptRuntime real),
  host.zig ELIMINADO (sin rastro del huésped improvisado; mod.zig exporta
  app=ThriftyApp). e2e:tui-cli verde. Verificación final: `zig build`
  **146/146 pasos** — 54 contratos originales + 13 tui-* intactos.

- **C6 FOOTER FX REAL EN ThriftyApp (26-oct ronda 12):** ThriftyApp gana
  renderFooter()/footerPlannerInput()/renderContext() — el pipeline REAL de
  fx (planFooterPaint + composeFooterFrame con visual_layout del composer) —
  y commit_frame emite las rows del footer al frame. CONTRATO GOLDEN
  (unit:tui-app-bridge, ahora 9/9): bytes EXACTOS del footer fx para el
  estado composer="hi" modelo="gpt-5.1": input row
  ESC[38;5;255m┃ESC[0m hi ESC[K (el rail blanco conectado de fx), hint row
  ESC[38;5;245m"ask · gpt-5.1"ESC[0m, divisor de 80 ─ con ESC[38;5;240m,
  cursor en fila 2 col 5 visible. commit_frame pinneado al frame. Es la
  primera vez que el cascarón produce la APARIENCIA REAL de fx (la queja
  original del usuario: "no tiene nada que ver con la apariencia visual").
  Verificación: `zig build` **146/146 pasos** (app-bridge 9/9), fmt verde.
  Pendiente ronda 13 (cierre): binario mini_tui sobre ThriftyApp,
  reescritura tui-hosting (ledger #26) y actualización tui-boot (ledger
  #27) a los goldens fx, e2e:tui-cli, contratos tui-footer/tui-transcript
  de superficie, goal complete.

- **C6 THRIFTYAPP (26-oct ronda 11):** contrato `unit:tui-app-bridge`
  (7 tests) en ROJO primero (falta tui.app); implementación tui/app.zig
  (~330 lín, módulo NUEVO de Thrifty): posee el composer REAL (C2 —
  inserción por bytes, borrado .character_left respetando UTF-8, paste
  framing al composer) y el TranscriptRuntime REAL (C5 —
  writeUserPromptCard para el turno del usuario, writeTranscript para la
  respuesta; el transcript vive en el runtime, no en un buffer
  improvisado), reusa el modelo determinista/litellm del host v2, expone
  callbacks() al event loop verbatim, y acumula costo por turno
  (registerTurnCost + lectura de msg.extra.cost). Convención arena en el
  contrato (como tui-hosting v2). Verificación: `zig build` **146/146
  pasos** (tui-app-bridge 7/7), fmt verde. Pendiente ronda 12:
  integration:tui-boot-v3 (golden first-frame con el pipeline fx real:
  footer compose + surface frame + painter), reescritura de tui-hosting
  (ledger #26) y tui-boot (#27), binario mini_tui sobre ThriftyApp,
  e2e:tui-cli.

- **C3/C4/C5 FOOTER COMPLETO (25-oct ronda 10):** los 13 archivos
  restantes del footer VERBATIM — approval_ui (3007), paint_plan footer
  (2187, composeFooterFrame), surface_frame (3137, SurfaceFooterFrame),
  surface_invalidation (723), footer/runtime (32, la fachada) y los 8 menús
  presentations (fork/help/settings/skills/mcp/model/resume/compact ~5500).
  Tallados crecidos a formas REALES donde fx es puro:
  workspace/workspace_menu VERBATIM completo, workspace_access (Entry real,
  fx:40-46), session/{store (SessionSummary con todos los campos fx y
  strings borrowed, documentado), catalog (fn puras VERBATIM:
  filteredCount/summaryAt/displayTitle/workspacePath/relativeActivityAge*),
  display_metadata (fallback_title)}, app/model_cache_runtime (todas las fn
  puras del menú VERBATIM), mcp/mcp_runtime (ResourceSummary/PromptSummary
  reales), app/app_mcp_runtime (MenuArgumentField real).
  ConversationLanguage entra a types.zig VERBATIM (struct, fx:2142).
  Verificación: `zig build` **144/144 pasos, 4782/4782 tests** (harness
  2443; antes 2271), fmt verde. Con esto el PORTE de C3 (footer), C4
  (pipeline) y C5 (transcript) está COMPLETO; los contratos de fase
  tui-footer/tui-transcript se escriben en C6 como contratos de integración
  de superficie (desviación del rojo-first por fase documentada aquí: la
  cobertura de regresión la dieron los tests in-file fx desde la ronda 3).

- **C3 HUBS DEL FOOTER (25-oct ronda 9):** los TRES hubs del footer
  VERBATIM — picker_presentation (2784), input_presentation (2043),
  render_input (1328, RenderContext completo) — más question_ui (1063) y
  mcp_host_menu_presentation (729). Módulos de menú VERBATIM:
  slash_commands/command_specs (2216, catálogo slash REAL de fx),
  builtins/commands (645), config/{settings_catalog 582,
  model_capabilities 491}, mcp/{menu_state 713, health 786, mcp_contract
  425}, mods/registry (139), gateway/model_catalog (942),
  shared/collections, auth/provider_catalog (85). Tallados CURADOS con
  piezas VERBATIM donde son puras: skills/skill_runtime (menú completo
  puro + Runtime con 16 campos verbatim y 13 métodos de menú verbatim;
  el web de refresco de catálogo en cáscaras inertes documentadas),
  app/model_cache_runtime, auth/{auth_runtime (PickerView real 154 lín),
  login_flow, credentials}, session/{adapter, store, catalog, usage_menu},
  workspace/{access, menu}, mcp_host/{runtime, verbs}, hosts/target.
  Verificación: `zig build` **144/144 pasos, 4610/4610 tests** (harness
  2271; antes 2009), fmt verde.

- **C3 AVANCE MAYOR (25-oct ronda 8):** usage/ COMPLETO VERBATIM (7
  archivos, 4119: report/policy/cache/view/codex/grok/usage.zig — el HTTP
  vive en el Host vtable que ThriftyApp inyectará en C6; la fila de uso se
  alimentará de msg.extra.cost según decisión aprobada),
  input/ui_runtime.zig VERBATIM (fx ui/input/runtime.zig 4958; RENOMBRADO
  porque el espejo fundido tiene DOS input/runtime.zig — el nombre
  runtime.zig queda para el composer fx core/input/runtime — consumidores
  apuntan a ../input/ui_runtime.zig; 4 tests de captura de imágenes tallados
  documentados), input/native_clear_probe, resize_runtime.zig VERBATIM
  (1387), footer/{interaction_state, question_freeform_layout,
  approval_readiness, usage_presentation 2452} VERBATIM. OPS: disco lleno
  (.zig-cache 14G) limpiado; la suite runtime_tests se separó a su PROPIO
  paso unit:tui-runtime-tests (raíz runtime_tests_root.zig, ReleaseSafe)
  porque su test de poda de 50k detalles tiene un límite de tiempo (<1s)
  pensado para código optimizado — en debug bajo carga flaquetea; misma
  aserciones, mismo contrato; runtime.zig editado (documentado) para no
  arrastrar la suite desde el harness (fx la corre en binario aparte).
  Verificación: `zig build` **144/144 pasos** (harness **2009/2009**,
  runtime-tests **1753/1753**), fmt verde.

- **C5 RUNTIME DEL TRANSCRIPT COMPLETO (25-oct rondas 6-7):**
  transcript/runtime.zig VERBATIM (14238 líneas: TranscriptRuntime — layout,
  scrolls, diff paints, streaming, viewer F2 — el mayor archivo del cascarón),
  ui/full_transcript_screen.zig VERBATIM (7032: proyección medible + render
  interrumpible), transcript/full_transcript_worker.zig VERBATIM (659),
  transcript/runtime_tests.zig VERBATIM (16870), footer/viewport.zig
  VERBATIM (541). Tallados inertes de los session stores fx (mandato):
  session/{session_child_store, result_store, command_replay_store} con la
  superficie exacta que el chrome consume (deinit/delete/createExclusiveFile/
  cloneReadOnly/openFileReadOnly/stat, ResultReader+readPage, Capture/
  Reader+Frame/Byte) y semántica ausente-by-design; single-fn tallados:
  workspace/diagnostics (fachada render → render_metrics VERBATIM 122),
  execution/managed_execution (modelOutputDelta fx:111-133),
  tooling/tool_result_errors (toolPermissionDenialReason fx:289-321). Leaves
  reales: shared/local_time, output/full_transcript_metadata,
  tooling/tool_result_display, output/full_transcript_page,
  workspace/render_metrics. Tests apartados documentados: 22 en screen + 2
  runtime + 1 worker (ejercían el almacenamiento real fx); vuelven si el
  arnés de Thrifty provee almacén compatible. Los tests de runtime de
  store/source_preparation se RESTAURARON verbatim. Nota ops: el build
  falló por disco lleno (.zig-cache 14G); limpiado y verde. Verificación:
  `zig build` **142/142 pasos, 2596/2596 tests** (antes 2138), fmt verde.

- **C5 PILA DEL TRANSCRIPT (25-oct ronda 5):** 15 archivos VERBATIM con la
  reescritura ../../core/→../: shared/{mem_utils, sort_utils},
  output/{transcript_release, transcript_presentation, worker_status},
  tooling/captured_command, transcript/{writer, io, viewport_runtime,
  shimmer_runtime, command_output_runtime, source_preparation, store 4273,
  painter 4339, tool_group_projection 3188}. types.zig +RouteRecovery*/
  ModelRecovery* (+~76 decls acumuladas del modelo). NOTA provisional
  documentada en store/source_preparation: los ~10 tests in-file que
  construían TranscriptRuntime se apartan (por balance de llaves) hasta que
  transcript/runtime.zig aterrice; vuelven VERBATIM. Análisis de la costura
  del viewer completo (F2): runtime.zig usa managed_execution (1 fn),
  diagnostics (4 símbolos → render_metrics 122), tool_result_errors (1 fn);
  el trío full_transcript_{worker,screen} arrastra los session stores de fx
  (SessionChildCapability 46 refs, result_store, command_replay_store) —
  decisión: stores inertes tipo runtime_menus + worker/screen/runtime
  VERBATIM (chrome real dormido hasta que ThriftyApp lo alimente), ronda 6.
  Verificación: `zig build` **142/142 pasos, 2138/2138 tests** (harness
  1551 directo; antes 1970), fmt verde.

- **C4/C5 BACKBONE (25-oct ronda 4):** render.zig TALLADO (build_options
  local estático, hosts/host.zig tallado a TerminalTitle fx:55-79,
  upgrade/update_target.zig tallado a Channel fx:11-24; resto verbatim con
  reescritura ../core/→raíz), agent/assistant_presentation.zig VERBATIM
  (3936: el presentador markdown completo), terminal/theme_detection,
  render_engine/transcript_blocks.zig VERBATIM (5215: medición/layout/render
  de bloques del transcript) y el PIPELINE DE FRAMES C4 COMPLETO VERBATIM:
  activity_placement, frame_layout, paint_plan, frame_surface,
  frame_cell_match, frame_fixed_point, frame_retention, viewport_selection,
  frame_builder, ui_observer, render_request + agregador render_engine.zig.
  terminal_diff.zig pasa de tallado v2 a FULL fx (4392 líneas, 70/73 tests;
  tallados SOLO los 3 tests que dependen de painter/resize_tests — vuelven
  con C5). shared/theme.zig crece con la región source/pin completa
  (fx:194-229) + closingFor/sgrHasParam (fx:328-405). Verificación: `zig
  build` **142/142 pasos, 1970/1970 tests** (harness 1383 directo; antes
  1464), fmt verde.

- **C3/C5 FUNDACIÓN (EN CURSO, 25-oct ronda 3):** bottom-up verificado por
  el grafo real de dependencias (el footer consume TranscriptRuntime y
  transcript_blocks; transcript_blocks consume el presentador). Dentro ya:
  cadena permisos/actividad/question completa VERBATIM (agent/question_prompt
  1697 — sustituye al inerte v2 —, output/diff 2823,
  tooling/file_mutation_contract, permissions/{permission_request,
  approval_amendment, approval_decision, session_permission_state,
  approval_prompt}, output/{activity_runtime, activity_status,
  compaction_activity}; permissions/permissions.zig tallado a
  permissionDecisionFromIndex; input_action.zig vuelve a imports 100% fx),
  lote render_engine/presentation/assistant VERBATIM (activity_overlay,
  build_checkpoint, footer_layout, frame_scroll_plan, transcript_measure,
  assistant_wrap, tooling/command_output_content, agent/presentation/*
  completo incl. code_highlight, ui/input/visual_layout,
  ui/terminal/{cursor_probe, theme_monitor, theme_protocol},
  assistant/{pacer, user_message_card}, workspace/record_tape 964 (fx;
  aparte del stub v2), config/{configured_provider, model_provider}).
  Tallados crecidos: shared/types.zig +~70 decls (modelo tool/turn/history/
  permiso — el corazón del transcript C5), shared/theme.zig +closingFor/
  sgrHasParam, shared/io.zig +makeDirRecursive/resetEnvironForTest,
  shared/profile_paths.zig +recordingsDir, images/image_attachments.zig
  +findImageIndexById. Renombe terminal/vt.zig → terminal/engine.zig
  (espejo exacto de fx; tui.vt conserva el nombre público). Convención ui/*:
  imports ../../core/ → ../ documentada en cada header.
  Verificación: `zig build` **142/142 pasos, 1464/1464 tests** (harness
  877/877; antes 427), fmt verde. Pendiente: assistant_presentation+render.zig
  tallado → transcript_blocks → frames (layout/surface/builder/retención) →
  footer presentations → transcript runtime tallado (feed propio) →
  terminal_diff full → contratos de fase en rojo (tui-footer/tui-frame/
  tui-transcript/tui-app-bridge) → C6 ThriftyApp.

- **C2 (COMPLETA, 25-oct):** contrato `unit:tui-composer` (9 tests) en rojo
  primero; porte del motor de edición del composer completo: 30 archivos
  VERBATIM byte-idénticos (editor_state, text_boundaries/scalar,
  edit_history, gesture_state, input_limit_rejection, pasted_blocks,
  file_picker_path, file_completion_state, picker_state 1.1k,
  registered_entities, composer_skill_binding, vertical/horizontal_navigation,
  kill_ring, input_reset, la familia composer_* completa y paste_framing 652
  líneas que VUELVE a verbatim puro — sus 3 tests v2 de Thrifty se
  reubicaron al contrato). Tallados documentados:
  `workspace/file_index.zig` (sólo tipos de datos, sin escaneo FS),
  `images/image_data.zig` (detección por magic bytes),
  `images/image_attachments.zig` (subconjunto placeholders/badges/clone/
  discard/expand ~1050 líneas; captura y serialización fuera),
  `shared/types.zig` crece con ImageAttachment+helpers (fx:1511-1533,
  3292-3366), `shared/io.zig` crece con nanoTimestamp+syncVerifiedDir
  (fx:580-583, 688-703), `input/runtime_menus.zig` NUEVO (5 menús inertes
  que sustituyen command_specs/settings_catalog/usage_menu/workspace_menu;
  runtime.zig tallado sólo en esos 4 imports y 5 tipos de campo), y
  `skills/skill_contract.zig` + `shared/{entity_spans,list_window}.zig`
  verbatim nuevos. picker/entities/menús quedan inertes por diseño: el
  cascarón no lleva arnés fx que los alimente. Verificación: `zig build`
  completo **142/142 pasos**, `unit:tui-harness` **427/427** (antes 155:
  +272 tests in-file de fx), `unit:tui-composer` **9/9**, fmt verde.

**Regla maestra (decisión del usuario, 25-oct noche):** invertir el enfoque
de PLAN_TUI v2. No es "el repo de Thrifty con archivos del arnés de fx" —
es **la carcasa TUI REAL de fx** (footer/composer, transcript, pipeline de
render: la apariencia visual y la experiencia) con **el arnés de Thrifty
debajo** (modelos/agentes/entornos del clon de mini-swe-agent). Sin dejar
rastro del arnés de fx: nada de gateway/agent-runtime/sessions/mcp/acp/
tools/builtins/usage/skills/auth/subagent entra jamás al repo.

**TDD estricto:** cada fase abre con sus contratos en rojo; el porte
(verbatim/tallado, con cabeceras de procedencia como en v2) los vuelve
verdes. Los **54 contratos originales de Thrifty son intocables** y se
verifican en cada fase. Los cambios a contratos `tui-*` se listan en §4
para aprobación conjunta ANTES de tocarlos.

---

## 1. La disección de fx (medida, líneas de código)

### La costura: core/app/
fx tiene un orquestador — el struct `App` — que es EXACTAMENTE el punto
donde su arnés se conecta a la UI:

- `main.zig` (5,242): raíz de composición → construye `App` → `App.run()`
  = `event_loop.run(terminal, &should_exit, timeout, callbacks)`.
- `core/app/` (78,801 líneas, 37 archivos): app_input_runtime 16k,
  app_session_runtime 11k, app_render_runtime 6.9k, app_commands 5.7k,
  app_worker_runtime 5.2k, app_mcp_runtime 4.3k, app_auth_runtime 3.7k,
  app_agent_runtime 3.3k, app_callbacks 3.1k, app_lifecycle 2.9k,
  input_submit_runtime 2.5k, input_completion_runtime 2.2k...
- `RenderAppRuntime.eventLoopCallbacks(app)` (app_render_runtime.zig:2057)
  implementa los `EventLoopCallbacks` que nuestro event loop verbatim
  (ya portado en v2) consume.

**Decisión: NO portamos el App de fx.** Escribimos el nuestro (estimado
1–2k líneas): implementa los mismos callbacks, posee composer/transcript/
activity, y donde fx llama a su agent-runtime/gateway, el nuestro llama a
`miniswe.models`/`miniswe.agents`. Ahí vive "nuestro arnés".

### La carcasa (lo que SÍ se porta)
| Área | Tamaño | Contenido | Modo |
|---|---|---|---|
| `ui/footer/` | 26,464 | composer visual: surface_frame 3.1k, paint_plan 2.2k, input_presentation 2.0k, render_input 1.3k, viewport 541, interaction_state 345, usage_presentation 2.5k, row_text (ya portado) | VERBATIM/TALLADO (menús fuera) |
| `ui/render_engine/` | 19,872 | frame_builder 1.3k, frame_layout 1.2k, frame_surface 1.1k, paint_plan 839, footer_layout 305, terminal_diff COMPLETO 4.4k, frame_cell_match, frame_retention | VERBATIM/TALLADO |
| `ui/render.zig` + `render_request.zig` | 2,181 | estilos reales fx_dark + invalidación por razones (first_frame/transcript/footer/...) | VERBATIM/TALLADO |
| `ui/transcript/` | ~22,000 | painter 4.3k, store, viewport_runtime, writer, tool_group_projection; runtime 14k (el más acoplado) | TALLADO AGRESIVO |
| `ui/input/visual_layout.zig` | 1,347 | geometría visual del composer | VERBATIM |
| `core/input/` (composer) | 10,612 | editor_state, kill_ring 806, composer_* (~2.5k), vertical/horizontal_navigation, edit_history, paste_framing completo | VERBATIM/TALLADO (picker/completion fuera) |
| `core/terminal/engine.zig` (VT) | 4,891 | Grid/celdas/estilos: lo exige surface_frame y painter | VERBATIM |
| `core/output/` | 9,223 | activity_runtime/status, transcript_presentation, diff, worker_status | VERBATIM/TALLADO |
| `core/agent/presentation/` | ~4,000 | block_parse/render, code_highlight (+languages), inline_render | VERBATIM/TALLADO |
| `core/shared/` | 23,454 | types, io, theme (fx_dark COMPLETO), display_width, text_utils... | YA PARCIALMENTE PORTADO (v2) |
| `ui/assistant/user_message_card.zig` | 842 | la tarjeta de mensaje del usuario | VERBATIM/TALLADO |

### El arnés de fx (lo que NUNCA entra — Thrifty lo reemplaza)
agent/ 78,927 · mcp/ 55,194 · session/ 47,701 · tooling/ 31,730 ·
gateway/ 24,343 · acp/ 20,016 · tools/ 18,699 · builtins/ 17,133 ·
auth/ 16,503 · permissions/ 12,529 · session_manager/ 11,583 ·
execution/ 11,562 · skills/ 9,914 · subagent/ 8,056 · usage/ 4,119 ·
images/ 6,232 (badges — fuera como en v2 §5) — total ~355k líneas
descartadas de entrada.

### Menús y pantallas (features de app, siguen fuera como en v2 §5)
approval_ui 3.0k, picker_presentation 2.8k, model/skills/settings/help/
mcp/resume/fork menus (~5.9k), approval_screen, full_transcript_screen,
ask_presentation, pacer/shimmer (streaming), activity overlay runtime,
question_ui. El composer debe compilarse sin ellos (tallado).

## 2. Fases (contratos → porte → verde)

- **C1 Fundación visual:** motor VT (`engine.zig` verbatim) + estilos
  reales (`render.zig` tallado a estilos + `shared/theme` fx_dark completo).
  *Contratos:* `unit:tui-vt` (tests in-file del engine, verbatim),
  `unit:tui-styles` (paleta fx_dark byte a byte, amplía tui-render).
- **C2 Composer:** `core/input/*` tallado (sin picker_state 1.1k,
  file_completion, skill_binding, command_specs). *Contratos:*
  `unit:tui-composer` (tests in-file verbatim del composer + pins de
  inserción/movimiento/borrado/kill-ring/undo/wrap/historial vía acciones
  del decoder YA portado).
- **C3 Footer (la cara que falta):** visual_layout, render_input,
  input_presentation (tallado ~40%), interaction_state, viewport,
  surface_frame (tallado), paint_plan (tallado), footer_layout,
  usage_presentation (tallado). *Contratos:* `unit:tui-footer` (golden
  rows del footer para estados pineados: input vacío, texto, wrap a 80
  cols, hint row, cursor) — LOS bytes de la apariencia de fx.
- **C4 Pipeline de frames:** render_request (reasons/invalidaciones),
  render_engine/* (paint_plan, frame_builder/layout/surface,
  terminal_diff completo, flushFrame — lo diferido en v2 §3.3).
  *Contratos:* `unit:tui-frame`.
- **C5 Transcript:** ui/transcript tallado + core/output presentación +
  agent/presentation bloques/código. La decisión dura: runtime 14k está
  acoplado a session stores. Propuesta: tallado agresivo con feed propio
  del App nuestro. *Contratos:* `unit:tui-transcript` (user card,
  assistant block, código con highlight — golden rows).
- **C6 ThriftyApp (el injerto):** nuestro App conecta composer →
  miniswe.models/agents → transcript → render_request. *Contratos:*
  `unit:tui-app-bridge` (LA COSTURA: submit → query Thrifty → respuesta
  en transcript → frame request; step_limit/cost del clon respetados),
  `integration:tui-boot-v3` (PTY real: golden bytes del PRIMER FRAME de
  fx), `e2e:tui-cli` (evoluciona: frames reales).

Orden C1→C6 es de dependencias; C3 es la que cambia la apariencia que
hoy echo de menos. Estimación honesta: multi-sesión.

## 3. Qué NO cambia

- El binario `mini-tui`, su CLI (`--help` antes de config, exit codes,
  `NotATerminal`), el modelo por config global.
- El layout espejo `src/miniswe/tui/` y la disciplina v2: verbatim con
  cabecera de procedencia, tallados documentados con líneas de fx.
- El arnés ya portado en v2 (event_loop, decoder, shortcuts, escape_parser,
  shell_runtime, terminal, shared/*): es la capa de entrada de la carcasa.

## 4. Contratos: inventario y destinos (APROBAR JUNTOS)

| Contrato | Destino | Detalle |
|---|---|---|
| 54 originales | INTACTOS | verificación `zig build` completa en cada fase |
| `unit:tui-shell`, `unit:tui-input`, `unit:tui-render` | SOBREVIVEN | pinean la capa de entrada que queda |
| `unit:tui-harness` | SE AMPLÍA | colecciona los tests in-file de los archivos nuevos (engine, composer, footer...) |
| `unit:tui-hosting` | **SE REESCRIBE** | host.zig (frame improvisado + submit propio) es reemplazado por composer fx + ThriftyApp. Los pins de composición (ESC[A no contamina, paste, step_limit, /exit, Ctrl+C) MIGRAN al nivel composer/App; el formato de transcript "> / <" desaparece por el real de fx | 
| `integration:tui-boot` | **CAMBIA** | los golden bytes del boot frame cambian al footer real |
| `e2e:tui-cli` | MAYORMENTE IGUAL | help/exit codes iguales; asserts de frames evolucionan |

**Pendiente de tu palabra:** ¿aprobamos el destino de tui-hosting y
tui-boot? Son los únicos cambios a contratos existentes (ambos tui-*,
del feature, no originales).

## 5. Decisiones abiertas (para analizar juntos)

1. `tui-hosting`/`tui-boot`: ¿se aprueba la reescritura/evolución de §4?
2. Alcance de C5: ¿transcript completo (code highlight incluido) o
   footer-first (C1–C4 + C6) y transcript como fase C7 aparte?
3. Usage row del footer: ¿alimentado por el cost tracking del clon
   (registerCosts/usage de Thrifty) o tallado a cero al inicio?
4. Composer: ¿kill-ring/undo/historial/stash completos (verbatim) o
   subconjunto mínimo para C2?
5. Estrategia C5-transcript: ¿tallado agresivo del runtime de fx con feed
   propio, o shim mínimo de los stores que consume?

## 6. Bitácora terminal (2026-10-29)

**tmux.** Si `TMUX` está definido, el arranque usa la secuencia interactiva
sin `CSI > 1 u`: tmux no reenvía esa negociación al terminal final. La salida
normal tiene la misma rama (`normalExitRestoreSequence(true)`) y tampoco emite
`CSI < u`; sólo apaga modifyOtherKeys y deja autowrap/cursor restaurados.

**Ctrl-Z (decisión adoptada: sólo en reposo).** El byte `0x1a` llama a un
`JobControl` inyectado por el binario. El ciclo restaura los modos y deja el
termios cocido antes de `raise(TSTP)`; al volver con `CONT` recapture el
termios, rearma raw y los modos interactivos, relee `TIOCGWINSZ` y reconstruye
el frame inline. Durante un turno en vuelo se ignora: no dejamos un comando
corriendo sin dueño ni congelamos su timeout real. Los contratos que no
inyectan `job_control` conservan el comportamiento anterior.

## 7. Reglas de verificación por fase

1. Contratos NUEVOS en rojo primero (compilan contra módulos inexistentes,
   como el resto del repo).
2. `zig build` completo verde: 54 originales + tui-* vigentes + pasos
   nuevos; ningún paso puede quedar rojo al cerrar fase.
3. Diffs verbatim auditables contra fx (solo cabeceras de procedencia e
   imports reescritos; tallados documentados con líneas fx).
4. Ledger (`contratos_violados_autorizados.md`): todo cambio a contrato
   existente se registra con autorización.
5. `zig fmt --check` verde en el alcance nuevo.
