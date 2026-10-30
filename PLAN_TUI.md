# PLAN_TUI v2 — el cascarón TUI de fx, VERBATIM, alojando a Thrifty

> **Estado (29-oct-2026): plan HISTÓRICO cerrado.** Las fases A–D ya se
> ejecutaron y después llegaron las oleadas de auditoría/UX descritas en
> `PLAN_ARREGLOS_AUDITORIA.md` (composer en turno, sesiones SQLite, compactación,
> imágenes, Grepy, undo, exportación y saneo terminal). Este archivo conserva
> las decisiones de porte verbatim y no debe leerse como lista de trabajo viva.

**Regla maestra (decisión del usuario, 25-oct):** portar VERBATIM la TUI de
`/Users/tonnydev/Documents/TonnyDev/fx` — el cascarón completo con su lógica
real: event loop con sus invariantes, parser de escapes completo (CSI/SS3/kitty),
decoder, shortcuts, primitivas de render. La implementación mínima anterior
(738 líneas, reescritura) queda DESCARTADA y se reemplaza en la fase B.
El tallado de archivos fx (quitar features de app incrustadas) está
AUTORIZADO por el usuario; el código del arnés que se conserva va verbatim.
**Cero modificaciones a los 54 contratos originales.** Si algo los exigiera
→ parar y discutir con el usuario. Los 6 contratos `tui-*` son de este
feature y SÍ se endurecen para forzar el verbatim.

Este documento es el plan; los contratos están en `tests/`.

---

## 1. Estado y fases

- **Fase A (COMPLETA, 25-oct):** 16 archivos nuevos del arnés — `shared/` 7
  (types tallado, io tallado 480, profile_paths tallado, debug_trace/display_
  width/text_utils/unicode_display_data VERBATIM byte-idénticos), `input/` 4
  (input_action y escape_parser VERBATIM; question_prompt y
  approval_decision tallados a enums inertes), `terminal/` + `footer/` +
  `render_engine/` + `theme.zig` + `record_tape.zig` 5 — más los 6 contratos
  `tui-*` v2 endurecidos. Verificación: ast-check/fmt verde en todo;
  `unit:serialize` (control) verde; los tui-* rojos de forma quirúrgica
  (shell 15/27 en runtime, el resto por pins nuevos). Un stub fiel con las
  fuentes reales de fx hizo pasar los contratos de arnés 62/62: el objetivo
  de la fase B está validado. Hallazgos que la fase B incorpora:
  `paste_framing` (§3.7) y el paso `tui-harness` (§4).
- **Fase B (COMPLETA, 25-oct):** dividida en dos:
  - **B1 (portadores):** sobrescritos `event_loop.zig` (VERBATIM con tests
    in-file de fx), `shell_runtime.zig` (tallado §3.1), `input/shortcuts.zig`
    y `input/terminal_action_decoder.zig` (VERBATIM); creado
    `input/paste_framing.zig` (tallado §3.7).
  - **B2 (integración): COMPLETA.** `mod.zig` creado; `host.zig` reescrito;
    `miniswe.zig` exporta `tui`; archivos del cascarón viejo borrados
    (`terminal.zig` plano, `input/action.zig`, `input.zig`, `render.zig`,
    `render/`, `tui.zig`); `link_libc` en `build.zig` + paso `tui-harness`
    registrados; binario arreglado (`--help` antes de la config global,
    saltos `\n` reales).
    **Cierre verificado (25-oct, sesión de revisión):** `zig build` completo
    verde con los 54 contratos originales + 6 `tui-*` + `tui-harness`
    (= 61 pasos) pasando, y corrida manual del binario en PTY real: boot,
    frames, hint honesto, `/exit` → exit 0 con secuencia de restauración.
    *Nota del harness PTY:* el input escrito en el master ANTES de que el
    binario habilite raw mode puede perder el byte terminador (la line
    discipline canónica consume `\r`/`\x03`); con input posterior al raw
    mode —el caso real de uso— la salida es limpia. Es un artefacto del
    harness de prueba, no del porte: la integración `tui-boot` escribe su
    script tras `enableRawMode` y pasa.

## 2. Mapeo verbatim (layout espejo de fx)

| Archivo Thrifty | Fuente fx | Modo |
|---|---|---|
| `tui/event_loop.zig` | `ui/event_loop.zig` | VERBATIM (600 líneas, tests propios incluidos) |
| `tui/shell_runtime.zig` | `ui/shell_runtime.zig` | TALLADO (ver §3.1) |
| `tui/terminal/terminal.zig` | `ui/terminal/terminal.zig` | VERBATIM |
| `tui/input/input_action.zig` | `core/input/input_action.zig` | VERBATIM |
| `tui/input/question_prompt.zig` | `core/agent/question_prompt.zig` | TALLADO (enum inerte) |
| `tui/input/approval_decision.zig` | `core/permissions/approval_decision.zig` | TALLADO (enum inerte) |
| `tui/input/escape_parser.zig` | `ui/input/escape_parser.zig` | VERBATIM |
| `tui/input/shortcuts.zig` | `ui/input/shortcuts.zig` | VERBATIM |
| `tui/input/terminal_action_decoder.zig` | `ui/input/terminal_action_decoder.zig` | VERBATIM |
| `tui/input/paste_framing.zig` | `core/input/paste_framing.zig` | TALLADO (matcher de fin de paste, §3.7) |
| `tui/footer/row_text.zig` | `ui/footer/row_text.zig` | VERBATIM (swap `render.zig`→`theme.zig` + remoción de los imports de imagen/VT y su único test dependiente, fx:169-186, por §5; documentado en la cabecera del archivo) |
| `tui/render_engine/terminal_diff.zig` | `ui/render_engine/terminal_diff.zig` | PIEZAS PURAS verbatim (4 tipos) |
| `tui/shared/types.zig` | `core/shared/types.zig` | TALLADO (Layout + Metrics, fx:6-22) |
| `tui/shared/io.zig` | `core/shared/io.zig` | TALLADO (ver §3.2) |
| `tui/shared/debug_trace.zig` | `core/shared/debug_trace.zig` | VERBATIM |
| `tui/shared/profile_paths.zig` | `core/shared/profile_paths.zig` | TALLADO (lo que debug_trace usa) |
| `tui/shared/display_width.zig` + `unicode_display_data.zig` | idem | VERBATIM |
| `tui/shared/text_utils.zig` | `core/shared/text_utils.zig` | VERBATIM |
| `tui/theme.zig` | `core/shared/theme.zig` (fx_dark) | NUEVO (valores literales fx_dark) |
| `tui/record_tape.zig` | — | NUEVO (stub no-op) |
| `tui/host.zig` | — | NUEVO (reescritura: línea con Decoder+shortcuts) |
| `tui/mod.zig` | — | NUEVO (agregador) |

Únicas ediciones permitidas a archivos VERBATIM: reescritura de rutas de
`@import` y lo que la tabla indica explícitamente. Todo tallado se documenta
en un comentario de cabecera (qué se quitó, con líneas de fx, y por qué).

**Superficie pública** (plana, vía `mod.zig`; 12 nombres): `event_loop`,
`shell_runtime`, `terminal`, `input_action`, `escape_parser`, `shortcuts`,
`terminal_action_decoder`, `paste_framing`, `row_text`, `terminal_diff`,
`theme`, `host`.
Export en `src/miniswe.zig`: `pub const tui = @import("miniswe/tui/mod.zig");`

## 3. Decisiones fijadas

1. **Tallado de `shell_runtime` (§3.1):** se conserva verbatim `PollResult`,
   `TerminalState` (sin `alternate_screen_owner` ni `alternate_frame_layout`),
   `ensureInteractive`, `captureOriginalTermios`, `enableRawMode`,
   `disableRawMode`, `vminIndex`/`vtimeIndex`, `queryLayout`, `pollInput`,
   `read`, y los tests PTY (`TestPty` + preservación de input encolado y CR).
   Se quita: `AlternateScreenOwner`, métodos de theme protocol, helpers tmux,
   señales de resize, `queryCursorPosition`, las 16 funciones libres de
   activity/transcript/resize, y el bloque condicional wasm.
2. **Tallado de `io` (§3.2):** sólo lo que el arnés usa — `getIo`/`setIo`
   (con el patrón de fx: `std.testing.io` en builds de test; documentar cómo
   fx inicializa el Io global en `main`), `getenv`, `milliTimestamp`,
   `sleep`, `tcgetattr`, `tcsetattr` y el helper de escritura que usa
   `shell_runtime`. Sin `darwin_process_spawn`, sin archivos durables, sin
   gestión del environ map salvo lo que `getenv` exija.
3. **`flushFrame` + motor VT diferidos** (fase 2 opcional): el cascarón
   commitea frames con full-repaint vía `row_text`. Las 4 piezas puras de
   `terminal_diff` (`ShadowCommitState`, `FrameReset`,
   `TerminalMovementSegment`, `FrameScrollAttribution`) sí van verbatim.
4. **`link_libc = true`** en los módulos de `build.zig` (fase B):
   `debug_trace` verbatim usa `std.heap.c_allocator`; además arregla el link
   de Linux (`extern "c"` isatty/ioctl ya presentes). Verificar que los 54
   contratos originales siguen verdes.
5. **`theme.zig` mínimo:** valores literales de `fx_dark` de fx
   (`divider_style`, `reset_style`, `dim_style` y cualquier estilo que
   `row_text` use). Sin carga de temas JSON ni env vars.
6. **`record_tape.zig`:** stub no-op `pub fn recordStdin([]const u8) void`;
   los call sites del event loop quedan verbatim.
7. **Host:** línea de entrada con `Decoder`+`shortcuts` — flechas y escapes
   consumidos por el decoder (nunca bytes crudos a la línea), backspace,
   paste entre marcadores `ESC[200~…ESC[201~`, submit con Enter crudo,
   Ctrl+C (0x03) en reposo = salir, hint honesto ("ctrl+c: salir").
   `Options` según sección 4 original MÁS `model: ?Model` y `frame_sink`
   (adiciones documentadas para el binario); `step_limit: usize = 10`
   respetado de verdad. Enum `Action`/`ShortcutAction`/`MoveKind` COMPLETOS
   de fx (nada de variantes recortadas); `approval_decision`/
   `question_prompt` como vocabulario inerte.
   Semántica de entrada fijada por los hallazgos de fase A: el host trata
   `\r` Y `\n` crudos como submit (fx mapea `\n` al atajo `insert_newline`
   — el host no lo sigue); todo `remapped_byte` de kitty/modifyOtherKeys se
   enruta igual que su byte C0 crudo (incluidos Ctrl+A/W/U, Backspace,
   Enter y Ctrl+C); con `paste_active=true` el decoder verbatim
   entrega TODO byte como `paste_byte` (incluido el ESC del marcador de
   cierre), así que el host detecta el fin de paste con el matcher tallado
   de `paste_framing` (`advanceEndMatcher`, `paste_end_marker`), filtra
   bytes no imprimibles del paste y respeta límites básicos de entrada.
8. **Binario `mini-tui`:** conserva la resolución de modelo litellm real
   (es el valor del cascarón alojando a Thrifty) pero arregla: escapes
   `"\\n"` literales (bug, 13 sitios), `--help` procesado ANTES de cargar
   config global (hoy `env -i mini-tui --help` muere con `NoHomeDirectory`).

## 4. Contratos v2 (endurecimiento — sólo los 6 `tui-*`)

- `unit:tui-shell`: 7 campos de `EventLoopCallbacks` (ya pineado) + tope de
  32 lecturas por ciclo (anti-starvation), sin `commit_frame` tras
  `requested_exit`, commit final tolerante a error en EOF, orden de
  `settle_delivery_epoch`, `ExitCause`, `PollResult`.
- `unit:tui-input`: tabla completa de `fromControlByte`, flechas CSI y SS3,
  kitty `CSI u` (p.ej. ctrl+c → `CSI 99;5u`), modificadores (`ESC[1;5C`),
  marcadores de bracketed paste, descarte de CSI desconocido, vencimiento de
  secuencia atascada vía `flush(now, timeout, paste_active)`.
- `unit:tui-render`: pins existentes de `row_text` + divisor con
  `theme.divider_style` y cierre `reset_style`.
- `unit:tui-hosting`: API de sección 4 + adiciones, y COMPOSICIÓN: `ESC[A`
  no contamina la línea, `0x7f` borra, `ESC[200~hola ESC[201~` agrega
  "hola", `step_limit` respetado, `/exit` y Ctrl+C en reposo, EOF con commit
  final, transcript usuario+asistente. **Endurecimiento post-cierre (25-oct,
  sesión de verificación):** el contrato pinea que el turno del usuario entra
  a `host.messages` antes del query (orden user→assistant, contenido exacto)
  — sin eso el query salía con `messages=[]` y la API real rechazaba el
  request (bug hallado en la corrida viva con modelo real; fix en
  `host.zig` `submitLine`, dupe antes de limpiar la línea).
- `integration:tui-boot`: PTY real (ya existe) + flechas y Ctrl+C por PTY.
- `e2e:tui-cli`: `--help` con saltos de línea REALES (regresión del bug
  `\\n`), exit codes, `NotATerminal`.
- `tui-harness` (NUEVO, fase B2): paso de test con raíz `tui/mod.zig` que
  corre los tests in-file verbatim del arnés (fx `event_loop.zig:124-599`,
  `shortcuts.zig`, `terminal_action_decoder.zig`, `row_text.zig`,
  `terminal.zig`, y los de `shared/`). Zig no cruza la frontera del módulo
  `miniswe` para descubrir tests (verificado en fase A), así que requieren
  un paso propio registrado en `build.zig` (aditivo).

## 5. Qué NO entra (features de fx-app)

Menús (model/mcp/skills/settings/fork/resume/help), `approval_screen`,
`full_transcript_screen`, `ask_presentation`, pacer/shimmer, `render.zig` de
fx, transcript runtime de fx, activity overlay, theme monitor/protocol,
`input/runtime.zig` completo y composer de `core/input` (fase 2),
`AlternateScreenOwner`, resize runtime, cursor probe, motor VT
(`core/terminal/engine.zig`) y `flushFrame` (fase 2), helpers tmux de
shell_runtime, dotenv/config dentro del arnés (sólo el binario, tras
`--help`).

## 6. No-rotura y autorizaciones

- Los **54 contratos originales: intocables** (verificado en fase B con
  `zig build` completo + muestra individual de pasos).
- Los **6 `tui-*`: se endurecen** (son de este feature, no originales).
- `build.zig`: sólo las adiciones ya hechas + `link_libc` en fase B.
- Ventana e2e roja transitoria en fase B (documentada en §1).
- Ya no aplica la autorización pendiente de PLAN.md:377-388 (las correcciones
  a los contratos tui-* nuevos ya están aplicadas y son de este feature).
