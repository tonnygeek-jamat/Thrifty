# Hallazgo: diferencias de UX entre la TUI de fx (tx) y nuestra TUI (Thrifty)

**Fecha:** 26-oct.
**Alcance:** sÃ³lo anÃ¡lisis, sin cambios de cÃ³digo.
**Comparados:** `/Users/tonnydev/Documents/TonnyDev/fx` (tx) contra
`Thrifty/src/miniswe/tui/` (el cascarÃ³n portado + `app.zig` + `src/bin/mini_tui.zig`).

---

## 0. Resumen en una lÃ­nea

**La biblioteca es fx; la experiencia no.** El cÃ³digo portado es verbatim auditable
(0 lÃ­neas de diferencia de cÃ³digo en `paint_plan`, `input_presentation`,
`surface_frame`, `painter`), pero el orquestador propio (`app.zig`, 1,028 lÃ­neas)
no cablea la mitad del motor: los frames se repintan enteros, el cursor fÃ­sico
nunca se posiciona, las acciones del decoder se descartan y el tema queda congelado.

---

## 1. Cifras del contraste

| Superficie | fx | Nuestra TUI |
|---|---|---|
| Carcasa visual | `src/ui/` 80 archivos / 132,768 lÃ­neas | `tui/` 209 archivos / 188,714 lÃ­neas (incluye lo portado de `core/`) |
| OrquestaciÃ³n (la "costura") | `src/core/app/` 36 archivos / **78,801 lÃ­neas** + `main.zig` 5,242 | `tui/app.zig` **1,028 lÃ­neas** + `src/bin/mini_tui.zig` 180 |
| Pipeline de frames | `app_render_runtime.flushRequestedFrame` â `terminal_diff.composeWireFrame` (dif por bandas) | `ThriftyApp.paintFrame()` + `FrameWriter` del binario |

Esa es la asimetrÃ­a central: **fx tiene ~84,000 lÃ­neas entre la UI y el agente;
nosotros tenemos ~1,200**. Lo que falta no es cÃ³digo portado (ya estÃ¡), es cableado.

VerificaciÃ³n de fidelidad del porte (diff sin comentarios):
`footer/paint_plan.zig` +10/â10 (sÃ³lo imports) Â· `footer/input_presentation.zig` +13/â13
(sÃ³lo imports) Â· `footer/surface_frame.zig` +18/â18 (sÃ³lo imports) Â·
`transcript/painter.zig` +8/â8 (sÃ³lo imports) Â· `footer/usage_presentation.zig` +4/â4.
Es decir: **la apariencia posible ya vive en el repo; no estÃ¡ siendo usada.**

---

## 2. Diferencias estructurales (las que definen la sensaciÃ³n)

### 2.1 Pantalla alterna vs scrollback â la divergencia de identidad
fx imprime la conversaciÃ³n **inline en el scrollback** (README: *"closer to a Unix
shell than an IDE... the conversation prints into your terminal's scrollback"*).
`ESC[?1049h` se reserva para pantallas de excepciÃ³n: approval screen
(`app_lifecycle.zig:1329`), full transcript (`:1446`) y catÃ¡logo (`:1363`).

Nuestro binario entra en alterna **siempre** (`mini_tui.zig:86`) y repinta el frame
completo en cada commit. Consecuencia: se pierden el scroll del terminal, la
bÃºsqueda, el copy-mode de tmux y la capacidad de copiar un turno anterior con el
ratÃ³n. Es la decisiÃ³n que mÃ¡s cambia cÃ³mo "se siente" la sesiÃ³n.

### 2.2 Commit de frames
- **fx** (`terminal_diff.zig:610-647`): `ESC[?2026h` (synchronized update), `ESC[?25l`,
  diff por bandas contra el Grid previo (`Grid.diffBand`), atribuciÃ³n de scroll
  nativo (`FrameScrollAttribution`), repaint window parcial, reposiciÃ³n de cursor y
  `ESC[?25h`. Coste proporcional a lo que cambiÃ³.
- **nosotros** (`mini_tui.zig:124-146`): `ESC[H` + lÃ­nea por lÃ­nea con `ESC[K` +
  `ESC[0J`. Coste O(pantalla) **por tecla**, flicker visible, y ningÃºn blindaje
  frente a un terminal lento (no hay sync updates ni reintento de frame parcial:
  `recoverPartialFrame` existe en fx para eso).

### 2.3 El cursor fÃ­sico nunca se posiciona
fx calcula `frame.cursor` y emite CUP a la columna visual exacta del composer
(`paint_plan.zig:1024` y `:1105-1107`, con ancho Unicode). Nosotros calculamos
`frame.cursor.row/col` en `renderFooter()` (y el contrato lo pinea: fila 4, col 5)
pero `FrameWriter` **lo ignora**: el caret queda siempre al final del hint. Editar
en medio de una lÃ­nea no muestra dÃ³nde se estÃ¡ escribiendo.

### 2.4 NavegaciÃ³n del composer: decodificada y descartada
El decoder verbatim entrega todo el vocabulario de fx
(`input_action.zig:70-102`: `history_up/down`, `cursor_*`, `word_left/right`,
`home`, `end`, `delete_word_*`, `delete_to_line_*`, `insert_newline`), y
`shortcuts.zig` mapea Ctrl+A/E/B/F/K/U/Y/N/underscore. Pero nuestro
`applyAction()` (`app.zig:283-295`) sÃ³lo atiende `paste_start` y
`remapped_byte(3)`; el resto cae en **`else => {}`**.

TraducciÃ³n prÃ¡ctica: sin flechas, sin historial con â, sin Ctrl+A/E, sin matar
palabra con Ctrl+W, sin undo. Es la diferencia de ediciÃ³n mÃ¡s grande del uso diario,
y la mÃ¡s barata de cerrar (todo el cÃ³digo que falta ya estÃ¡ portado y testado).

### 2.5 Composer de una sola fila visible
fx usa `inputRowLimit(content_bottom) = content_bottom/2 + 1` con ventana
deslizante (`footer/input_presentation.zig:263-266`). Nuestro `footerPlannerInput()`
pasa **`row_limit = 1` fijo** (`app.zig:902`). Con un pÃ¡rrafo largo sÃ³lo se ve la
Ãºltima lÃ­nea; en fx se ve media pantalla.

### 2.6 Tema congelado
fx: OSC 11 (`ESC]11;?`), `ESC[?996n`, fence `ESC[c`, monitor `?2031`
(`terminal/theme_*.zig`), truecolor, y `initTheme(light, rgb)` en el arranque
(`app_lifecycle.zig:923-942`). Nosotros: **cero llamadas a `initTheme`** en
`app.zig` y en el binario (verificado con grep = 0). `fx_dark` queda fijo:
sobre un terminal claro el hint (245) y el rail (255) pierden contraste, y no
hay modo claro.

### 2.7 RestauraciÃ³n del terminal incompleta (y las modalidades que se quedÃ³)
fx, al salir (`app_lifecycle.zig:43-48`):
`?2031l ?2026l ?1000l ?1002l ?1004l ?1006l ?1l > [4l ?6l [0m ?25h ?2004l` +
program-status clear + `ESC[<u ESC[>4;0m`, mÃ¡s handlers de SIGTERM/SIGHUP con
restore, rearme tras job control y ciclo completo de SIGWINCH.

Nuestro binario sÃ³lo emite `ESC[?1049l` + `ESC[?25l` + `\n` (`mini_tui.zig:177-178`).
Como `interactiveModeEnableSequence` activa `?2004h` (bracketed paste), `>1u`/`>4;2m`
(teclado kitty) y `?7l` (**autowrap off**), esas modalidades **se heredan al shell**
al salir; y una muerte externa (SIGTERM, crash) deja el terminal en raw mode.
Tampoco hay manejo de resize: la ventana cambiada de tamaÃ±o no repinta.

---

## 3. Diferencias de contenido en pantalla

| Elemento | fx | Nosotros |
|---|---|---|
| Statusline / hint | `ask Â· model Â· effort Â· â¡ Â· tÃ­tulo de sesiÃ³n Â· 45k/200k 22% Â· workspace/git` (`render.zig:389-431`) | `ask Â· thrifty`; el binario nunca pasa `model_label`, y `RenderContext` se construye con 5 de ~50 campos (`app.zig:907-921`) |
| Usage badge | cached / uncached / output + `/usage` con vista df (`usage_presentation.zig`, 2,460 lÃ­neas portadas y sin usar) | el costo sÃ­ se acumula (`total_cost`) pero **no se pinta** |
| Label de actividad | `â¢ Thinking (18m0s) (â4.3k â1.2M)`; fases Thinking/Generating/Running (`activity_status.zig:107-112`); **reloj congelado** al esperar input (`:160-171`); blink amarrado al reloj, half-period **500 ms** (`:123`); desglose "3 files read, 2 commands started" (`:217-233`) | `â¢ Thinking (193s) (â282000 â993)`: segundos crudos (no `1h2m3s`), tokens crudos (no `4.3k`), blink alternando por ciclo de poll de **160 ms** (`app.zig:520-521`) |
| Resumen de turno | `buildCompletedTurnLabel` persistente en la columna del marker (`:198-205`) | `19s (â4 â310)` dentro del transcript (`app.zig:858-872`) â aproximaciÃ³n razonable, pero no es la gramÃ¡tica de fx |
| CancelaciÃ³n | armado de esc-esc (`esc again to interrupt`, con variantes compactas), ctrl+c pendiente (`press ctrl+c again to exit`, `input_presentation.zig:490-510`), `â  Cancelled sleep 30 Â· What can tx do differently?` | Ctrl+C cancela a la primera, sin armado ni confirmaciÃ³n; notice siempre con la misma frase (`app.zig:743-750`) |
| MenÃºs y pickers | slash menu, `@` file picker, model/skills/help/settings/mcp/resume/fork, approval screens con `1â3 choose now Â· ââ options Â· tab amend` | **cero**; sÃ³lo `/exit`. El welcome promete "Run /help for commands" (`app.zig:177`) y `/help` no existe |
| Herramientas | bloques agrupados (`â Read`, `â Edited`, `â Ran`), diff, previews con handle al store (`tool_group_projection.zig`) | `â bash` + `$ cmd` + `exit 0 Â· 0.3s`: gramÃ¡tica correcta, pero la salida se recorta a 2,000 B y 15 lÃ­neas (`app.zig:666-693`) |
| Streaming | stream provider por chunks + `pacer` + shimmer (todo portado y **sin usar**) | query bloqueante en hilo; "pacer" simulado con trozos de 64 B + `sleep 18 ms` (`app.zig:819-844`) |
| Steering | preview en el footer + espera de boundary (`steering_messages`, hasta 3 filas) | cola simple: el enter queda diferido hasta que acaba el turno (`app.zig:708-710,1005-1010`) |
| Protocolos | Program Status Protocol, mouse `?1000/?1006`, focus `?1004` | ninguno |

---

## 4. DÃ³nde estamos igual â o por delante

- **Capa de entrada byte a byte, idÃ©ntica**: `escape_parser` (866â871), `decoder`
  kitty `CSI u` / CSI / SS3 / modificadores, `shortcuts`, `paste_framing` (652â660)
  con lÃ­mites y filtrado de no-imprimibles.
- **Footer real con bytes exactos**: rail `â` en 255, divisor `â` Ã80 en 240 y hint
  `ask Â· gpt-5.1` en 245, pineados por contrato (`tests/unit/tui_app_bridge_test.zig:145-181`).
- **Motor VT, terminal_diff, painter/store, transcript_blocks, markdown + code
  highlight**: verbatim (los tests in-file de fx corren contra el espejo).
- **Honestidad del agente**, que fx no tiene con esta forma: `step_limit 0 =
  ilimitado`, `LimitsExceeded` visible, un error de API **no mata** la TUI
  (`app.zig:566-577`), costo por query, y el input tecleado durante un turno entra
  al composer en vivo (post-entregas 9 y 10 de `PLAN_CARCASA.md`).

---

## 5. Brecha priorizada (sÃ³lo anÃ¡lisis; el orden es por relaciÃ³n impacto/esfuerzo)

1. **Cablear el commit por `terminal_diff`** en lugar del repintado del binario:
   dif por bandas + `?2026` + `?25l/25h`. Elimina el flicker y el coste por tecla;
   es la pieza con mayor retorno visual inmediato.
2. **Consumir `frame.cursor`** y emitir CUP real (con `moveCursorSequence`, ya
   portado). Sin esto, ninguna otra mejora de composiciÃ³n se nota del todo.
3. **Mapear los `Action` del decoder al composer** (navegaciÃ³n, historial, kill
   ring, undo): es rellenar un `switch`; el cÃ³digo destino ya estÃ¡ portado y testado.
4. **`row_limit` real** (`inputRowLimit`) y statusline con modelo, contexto y usage.
5. **Tema**: `initTheme` + queries OSC 11 al boot, con el `theme_monitor` ya portado.
6. **Salida y seÃ±ales**: secuencia de restore completa de fx + handlers
   SIGTERM/SIGHUP + SIGWINCH. Hoy se filtran modalidades al shell.
7. **Decidir inline vs alterna** (Â§2.1). Es una decisiÃ³n de producto, no tÃ©cnica:
   define si la TUI "se siente" fx o se siente un app de pantalla completa. Si se
   elige inline, el `AlternateScreenOwner` de fx ya estÃ¡ en el `shell_runtime`
   tallado y habrÃ­a que re-entrarlo.

---

## 6. MÃ©todo (reproducible)

- Inventario y diffs: `find` + `diff`/`cmp` archivo por archivo entre `fx/src/ui` y
  `Thrifty/src/miniswe/tui` (74 archivos con el mismo nombre; diffs medidos
  excluyendo comentarios de procedencia).
- Alcance real en runtime: caminata de `@import` desde `app.zig` â alcanza 202 de
  209 archivos (quedan fuera `surface_frame`, `surface_invalidation`, `shimmer_runtime`,
  `footer/runtime.zig` y las raÃ­ces de tests, que sÃ³lo compilan vÃ­a `mod.zig`/`harness`).
- Confirmaciones puntuales con `grep -c`: `initTheme` = 0, `frame.cursor` usado
  en el binario = 0, `else => {}` en `applyAction` = `app.zig:296`, `row_limit` fijo
  = `app.zig:902`, `?1049h` incondicional = `mini_tui.zig:86`.
