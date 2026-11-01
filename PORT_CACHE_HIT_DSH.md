# Port de cache-hit del harness de DeepSeek (registro)

Este documento registra qué se copió del harness de DeepSeek (`deepseek-harness`,
abajo **DSH**) para subir el cache hit de Thrifty, por qué, y con qué evidencia.
No inventa métricas: lo que no se pudo medir está marcado como tal al final.

Los contratos de facturación (bandas cached / uncached / out) viven aparte, en
`CONTRATO_CACHE_TOKENS.md`. Aquí va sólo lo que tiene que ver con **reusar el
prefijo que el proveedor ya tiene cacheado**.

## 1. Resumen: los cinco commits

| commit | qué |
|---|---|
| `e3c0cca` | La cabeza del arnés sobrevive a la compactación; el turno de resumen manda el prefijo literal y la directiva al final |
| `e85d2c6` | `/usage` publica la banda de la sesión y la de la última llamada |
| `b30dd8e` | Ese contrato, documentado en `CONTRATO_CACHE_TOKENS.md` |
| `47891c5` | `cache_control` en el system prompt (cabeza + cola) para modelos Anthropic |
| `58b7c89` | Bug: el cierre conversacional perdía `cached_tokens` y publicaba `cached 0 0%` |

Antes de esto, el badge medía bien pero se optimizaba mal: el prefijo se
reescribía en cada compactación y el resumen se pagaba como entrada nueva.

## 2. Cómo lo hace DSH (lo que se copió)

DSH no tiene un "truco" de caché: tiene una invariante arquitectónica y tres
prácticas concretas. Cada una con su cita en el checkout
`/Users/tonnydev/Documents/TonnyDev/deepseek-harness`.

### 2.1 El pasado nunca se reescribe

El `Session` es un log append-only y cada request se **deriva** de una "surface":

```
session.append("user/message", ..., { surfaceOp: "append" })
```

→ `packages/core/agent-loop/src/agent.ts` (líneas ~460-469) y el comentario de
`agent.ts:648`: *"derive a frozen request from the admitted surface"*. Si nada
muta el historial, el prefijo es estable por construcción.

### 2.2 El contexto inyectado entra como mensaje `user` al final

- Instrucciones: `packages/context/agent-instructions/src/state.ts` — *"Build the
  user-role message"*, *"a user-role prefix message"*.
- Reloj: `packages/context/time-context/src/index.ts` — *"durable,
  source-attributed time readings added to the request history"*, con
  `refreshIntervalMs` por defecto **600000 ms (10 min)**. El reloj no va en el
  system prompt: si va, cada request lo invalida.
- Cuando el catálogo de skills cambia, DSH **anexa un aviso** de cambio en vez de
  reescribir el bloque original.

### 2.3 La compactación se paga a precio de caché

El resumen no es una llamada aparte: reconstruye el prefijo real de la última
request (system + tools + mensajes) y **agrega la directiva como último mensaje
de usuario**.

> *"Keeping the conversation’s own system prompt, tools, and message prefix in
> front of it makes the auxiliary call a genuine prefix of the last routed
> request, so the provider’s KV cache is reused instead of invalidated."*
> — `packages/compaction/compaction-basic/src/summarizer.ts` (comentario de
> `COMPACTION_INSTRUCTION`, líneas ~25-32)

La reconstrucción está en `region.ts` → `buildSummarizationInput`: system del
nodo 0, tools del request header, y el tramo en orden de superficie.

> **Corrección (2026-10-31, `PLAN_PARIDAD_CACHE_DSH.md` §1):** en la práctica
> el resumidor de DSH no pasa `reasoningEffort`
> (`compaction-basic/src/summarizer.ts:152-162`). La llamada cambia de config
> y en DeepSeek salió casi sin cache: 5 resúmenes dejaron 1.98M tokens
> uncached. Thrifty resume con la misma config (§11.2), así que en este punto
> es mejor que DSH.

### 2.4 La config de la llamada está congelada por conversación

`packages/llm/llm/src/call-config.ts`: provider, model, reasoning effort,
temperature y maxTokens son estado del request header; *"can affect cache reuse;
... the loop logs changed snapshots instead of allowing silent per-call drift"*.
Cambiar de modelo o de effort a media conversación tira el cache: por eso se
congela y se registra.

### 2.5 El medidor es honesto

- `packages/llm/token-meter/src/usage-projection.ts`: `prompt = input +
  cacheRead + cacheWrite` (lo cacheado **incluye** al prompt, no se suma aparte).
- `packages/client/ui-chat/src/client/chat/token-format.ts`:
  `formatCacheHitPercent` no redondea un hit parcial a 100%; "a rate over
  nothing is not zero, it is unknown".

> **Corrección (2026-10-31):** hasta esta fecha Thrifty solo copiaba la
> fórmula. `hitPercent` redondeaba un hit parcial a 100% (788 de 2 579
> lecturas reales) y el badge truncaba mientras `/usage` redondeaba. El
> formateador ya está portado tal cual en `src/miniswe/tui/cache_meter.zig`
> (`hitPercentText`), y lo usan el badge, `/usage` y la línea del turno
> (contrato `cache-meter`).

## 3. Qué estaba mal en Thrifty

1. **La cabeza se compactaba.** `buildQueryView` devolvía
   `[resumen] ++ messages[first_kept..]`, con `first_kept >= 1` porque el system
   prompt vive en el índice 0. Resultado: después de `/compact` el request salía
   **sin system prompt ni instance template**, y el prefijo divergía en el token
   0.
2. **El resumen nacía frío.** `summarizeWithModel` mandaba **un solo mensaje
   `user`** con una transcripción ya comprimida (tool outputs recortados a 200
   chars): hasta 30K tokens a precio de entrada nueva, y el modelo resumía una
   versión recortada.
3. **No había medición por llamada.** El badge publica el acumulado de la
   sesión; después de compactar no dice si *esa* petición pegó.
4. **Bug, encontrado de paso:** el cierre conversacional (respuesta sin tool
   calls) copiaba a mano `prompt_tokens` y `completion_tokens` y tiraba
   `cached_tokens` / `cache_miss_tokens`. Toda respuesta conversacional -- el
   caso más común de la TUI -- publicaba `cached 0 0%`.

## 4. Qué se implementó

### 4.1 La cabeza no se compacta -- `src/miniswe/tui/compaction/view.zig`

`buildQueryView` detecta los mensajes `system` que encabezan la conversación
(`leadingSystemCount`, `isSystemMessage`) y los reenvía literales; el resumen
entra después, o se funde con el primer usuario conservado como antes (para no
mandar dos turnos de usuario seguidos a proveedores estrictos).

```
[system prompt del arnés] ++ [resumen] ++ messages[first_kept..]
```

Si todo el historial queda compactado, viajan la cabeza y el resumen.

### 4.2 El resumen reusa el prefijo -- `view.zig` + `summary.zig` + `app.zig`

- `buildReplayPrefix(messages, state, cut)`: reconstruye con el **mismo
  constructor** de la vista el prefijo literal que la última request envió hasta
  `cut`. Al truncar la cola, la vista resultante es un prefijo genuino de la
  petición anterior (incluida la fusión del resumen con el primer usuario).
- `summary.buildDirective`: la instrucción del resumen sin la transcripción.
- `summary.appendDirective`: prefijo + directiva como último mensaje `user`.
- `summary.transcriptRequest`: el respaldo de siempre, con
  `transcript_marker` (`--- TRANSCRIPCIÓN ---`).
- `app.summarizeWithModel(..., first_kept)`: elige prefijo reusado o respaldo.
- `app.replayFitsWindow`: guarda de ventana -- `usado + max(ventana/5, 4000) <=
  ventana`. Si no cabe (o no hay ventana conocida), se cae a la transcripción
  comprimida, que respeta su propio presupuesto (`default_summary_input_tokens`
  = 30_000).

Forma de la llamada:

```
[system] ++ [tramo literal que se compacta] ++ [user: directiva]
```

### 4.3 Medición por llamada -- `app.zig`

- `TokenTotals.hitPercent()`: `cached / (cached + uncached)`, redondeo al alza en
  el empate medio. Sin entrada devuelve `null` (no inventa 0%).
- `app.usageOf(msg)`: uso de **un** mensaje facturado (cualquier rol), extraído
  para que `cumulativeTokens` y `lastCallTokens` lean la misma regla.
- `app.lastCallTokens()`: uso de la última llamada facturada.
- La tarjeta de `/usage` (en `handleComposer`) imprime:

```
usage
  2 calls · $0.00 · ↑44k ↓20
  cached 16k 36% · fresh 28k
  last call ↑24k ↓10 · cached 16k 67%
```

Ese `last call` es el instrumento: después de compactar, la llamada siguiente
debe volver a mostrar un porcentaje alto.

### 4.4 Cache control para Anthropic -- `src/miniswe/models/cache_control.zig`

`default_end` sólo marcaba el último mensaje. Ahora, si el primer mensaje es el
`system` del arnés, también lleva `{ "type": "ephemeral" }`. Son **2 de los 4**
puntos que admite Anthropic; el de la cabeza es el que sobrevive cuando la cola
se reescribe (poda de imágenes, compactación).

- Idempotente: primero se limpian todas las marcas, después se ponen las dos.
- Si el system es el único mensaje, la marca de cola ya lo cubre.
- El clon de `mini-swe-agent` queda idéntico para listas sin `system`.
- `prepareMessagesForApi` (litellm) promueve `content` string a bloque con
  `cache_control`, igual que ya hacía para la cola.

**Ojo con el mínimo de Anthropic.** Un prefijo sólo se cachea si tiene al menos
1 024 tokens (2 048 en Haiku). En el flujo actual de la TUI el system prompt es
la plantilla corta de `mini.yaml` (*"You are a helpful assistant that can
interact with a computer."*, ~17 tokens) y el instance template **no se manda
por este camino**: la TUI renderiza sólo `system_template` en
`src/bin/mini_tui.zig`. Con eso, el breakpoint de cabeza **hoy no cachea nada
por sí solo** — el que cachea de verdad es el de la cola, que cubre system +
tools + conversación. La marca queda puesta porque no cuesta nada (Anthropic
ignora los breakpoints bajo el mínimo, no falla) y pasa a servir en cuanto el
system prompt crezca (instrucciones tipo AGENTS.md) o se mueva ahí el instance
template.

### 4.5 El fix del cierre conversacional -- `app.zig`

Las cuatro cifras del uso viajan juntas:

```zig
for ([_][]const u8{ "prompt_tokens", "completion_tokens", "cached_tokens", "cache_miss_tokens" }) |key| {
```

`CONTRATO_CACHE_TOKENS`: el uso es un dato, no dos.

## 5. Contratos que lo pinnean

| contrato | qué fija |
|---|---|
| `unit:compaction` | la cabeza sobrevive a la compactación y aunque se compacte todo; el prefijo del resumen coincide mensaje a mensaje con la vista enviada; sin resumen vigente el prefijo es el historial hasta el corte |
| `integration:compaction-app` | la vista enviada conserva el system prompt; el resumen manda el tramo literal (30 000 caracteres intactos) con la directiva al final y sin marcador de transcripción; con un tramo que no cabe cae a la transcripción |
| `unit:usage-cache` | `/usage` publica la sesión (`cached 16k 36% · fresh 28k`) y la última llamada (`cached 16k 67%`); sin llamadas no inventa bandas |
| `unit:cache-control` | la cabeza lleva su breakpoint y la cola el suyo, el medio intacto; un `system` solo recibe UNA marca; aplicar dos veces no acumula |
| `unit:litellm-model` | `prepareMessagesForApi` con `system` deja marca en cabeza y cola |
| `integration:usage-cache` | el turno con respuesta de texto factura `cached = 12288` (el bug del cierre conversacional) |
| `unit:template` | **guardián de la invariante**: el system prompt de `builtin:mini.yaml` sale idéntico con reloj, fecha, cwd, rama, sesión, host, usuario, modelo y costo distintos; y no queda ningún `{{...}}` sin resolver |

Para que los contratos puedan afirmar qué viaja de verdad, el doble determinista
captura los mensajes de la última query (`DeterministicGen.last_messages`).

El guardián de `unit:template` se verificó al revés: metiendo `cwd={{cwd}}` en el
`system_template` de `mini.yaml` la suite falla con los dos renders impresos, y
al revertirlo vuelve a verde. Un test que no puede fallar no protege nada.

## 6. Compatibilidad con cliproxy (analizada en su código)

Chequeo sobre `/Users/tonnydev/Documents/TonnyDev/CLIProxyAPI` (el binario que
corre en `127.0.0.1:18317`):

### 6.1 `cache_control`

- `internal/translator/common/cache_control.go`: `AttachCacheControl`
  (nivel bloque), `AttachMessageCacheControl` (a nivel mensaje, **promueve
  string a array** -- el mismo workaround de `role: tool` que usa Thrifty) y
  `AttachToolMessageCacheControl` (lo sube al `tool_result`). Nada se descarta.
- `internal/runtime/executor/claude_executor_execute.go` (~línea 145): para
  entrypoints traducidos (Chat / Responses / Gemini) **el proxy se adueña** de la
  colocación y llama a `ensureCacheControl`.
- `ensureCacheControl` (`claude_executor_cloaking.go`): *"1. LAST system block
  when no system marker exists · 2. LAST cacheable message when that message has
  no marker"*. **El breakpoint de cabeza ya lo inyectaba cliproxy**; nuestra
  marca lo hace explícito y sirve para Anthropic directo, sin proxy.
- `injectSystemCacheControl` / `injectMessagesCacheControl` no tocan nada si ya
  hay marca: la nuestra gana.
- `enforceCacheControlLimit(body, 4)`: poda los system **más viejos** y preserva
  el último. Nunca excede los 4 puntos de Anthropic.

Verificado en vivo: `cache_control` dentro del mensaje `system` y la combinación
cabeza + cola devuelven `HTTP 200` con `claude-opus-4-6` (tanto en
`/v1/chat/completions` como en `/v1/messages`).

### 6.2 Reporte de uso

`internal/translator/claude/openai/chat-completions/claude_openai_response.go`:

```go
cachedTokens = u.CacheReadInputTokens
promptTokens = u.InputTokens + cachedCreationTokens + cachedTokens
```

y lo publica como `usage.prompt_tokens_details.cached_tokens` (+
`cache_write_tokens`). Es **la misma regla** de `CONTRATO_CACHE_TOKENS`: el
prompt incluye lo cacheado.

### 6.3 Lo que la ruta real hace (evidencia empírica)

7 llamadas reales al proxy, con prefijo de ~2 100 tokens repetido:

| prueba | resultado |
|---|---|
| `claude-opus-4-6`, system cacheado | `200`, ids `req_vrtx_...`, **sin** `prompt_tokens_details` |
| `claude-sonnet-4-6`, mismo patrón | `200`, ídem |
| con `prompt_cache_key` + `metadata.session_id` | `200`, usage en **ceros** (`0/0/0`) |
| `/v1/messages` nativo | `200`, sin `cache_read_input_tokens` |
| `claude-haiku-4-5-20251001` / `claude-fable-5` | `503 auth_unavailable` (refresh token del proxy) |

Conclusión honesta: **el código es compatible, el dato no llega**. La config usa
`routing.strategy: round-robin` con `session-affinity: true` (el cache es por
credencial; por eso Thrifty manda `prompt_cache_key`), y los ids `req_vrtx_`
indican un upstream Vertex, donde cliproxy sólo emite `cache_read_input_tokens`
si `cachedContentTokenCount > 0`. No se pudo distinguir entre "no hubo hit" y
"el hit se perdió en la ruta".

**Corrida en vivo (sesiones reales de la TUI, `gemini-3.8-flash` vía la misma
cliproxy).** Aquí el cache **sí llega**, pero tarde: en dos sesiones de 24 y 28
llamadas, las primeras ~20 devolvieron `cached_tokens: 0` aunque el prefijo ya
pasaba de 13 000 tokens; desde ahí el campo aparece y la sesión termina en
**82% y 86%** de hit. No está aislada la causa (afinidad de credencial con
`round-robin`, o el proveedor poblando el cache con retraso): se registra el
hecho medido, no una teoría. Es la primera evidencia empírica de que el split
que publica el footer es real y no un artefacto de los dobles de test.

## 7. Lo que NO se portó, y por qué

- **Breakpoint en los tools**: cliproxy documenta que un breakpoint en el system
  "already covers the tools prefix"; Anthropic no lo necesita aquí.
- **`time-context` de DSH**: es una *feature* (el modelo sabe la hora), no una
  optimización. Si algún día entra, debe ser append + throttle, jamás en el
  system prompt.
- **El motor de regiones de compaction-basic** (proyecciones, persistencia):
  demasiado para lo que aporta; el contrato útil cabía en dos funciones.
- **`call-config` congelado**: Thrifty ya no cambia provider/model a media
  conversación sin que el usuario lo pida (`/model`, `/effort`), así que no había
  nada que congelar. **Corregido en §11:** sí había uno, el resumen de
  compactación se pedía con effort `"low"`, y medido en GLM eso tira el cache.
- **El cinturón de observación (el tope al estilo `grep` de DSH)**: medido y
  descartado. El template de `default.yaml` ya acota a 10 000 caracteres con
  cabeza + cola + `elided_chars` y una instrucción de cómo acotar el comando; en
  60 observaciones reales el máximo fue 10.6 KiB. Se implementó un fusible de
  código (64 KiB / 4000 líneas) con sus contratos, y el contrato de integración
  —un `cat` de 1.2 MB por el `LocalEnvironment` real— lo delató: el mensaje ya
  llegaba en 10 327 bytes, el fusible no tenía nada que cortar. Revertido.

## 8. Cómo medirlo

1. **Badge del footer** (sesión): `cached 12.3k 75% · uncached 4.1k · out 800 ·
   ctx 16.4k/1M 1%`. A 80 columnas contrae a `ctx 1%` (contrato del badge).
2. **`/usage`** (sesión + última llamada): la línea `last call` es la que dice si
   el prefijo se reusó **ahora**.
3. **Serie histórica** (`/usage`, tercera línea): `cache hit ▁▆▇ 0%→80%`, un
   glifo por llamada facturada (`▁` 0% … `█` 100%). Muestra *cuándo* empezó a
   pegar el cache y si se sostuvo; con más llamadas que glifos agrupa en
   cubetas promediadas. Se deriva del historial: no añade llamadas ni toca el
   prefijo.
4. **Antes/después de compactar**: correr `/compact` y mirar el `last call` del
   turno siguiente. Con la cabeza estable y el prefijo reusado debe subir; un
   `0%` con `prompt > 0` significa que el proveedor no cacheó (o no lo reportó).

## 9. Límites conocidos

- Con Anthropic vía **cliproxy** (ruta Vertex) el mensaje `usage` llega sin
  métricas de cache en todas las pruebas hechas: la TUI mostrará `cached 0 0%`
  aunque el proveedor cobre cacheado. Es de la *ruta*, no del cliente: **Gemini
  por la misma cliproxy sí reporta** (ver §6.3, y allí el "llega tarde").
- El camino de resumen reusado puede mandar un request más grande que los 30K de
  la transcripción. Se paga a precio de cache-hit, pero si el cache está frío
  (proceso nuevo, credencial distinta, TTL vencido) sale más caro. La guarda
  `replayFitsWindow` sólo acota el tamaño, no el estado del cache.
- No hay medición automática de "hit rate" por turno en una serie histórica:
  `/usage` muestra la última llamada, no una gráfica.
- El breakpoint de cabeza de Anthropic es **inerte con el system prompt por
  defecto** (~17 tokens, muy por debajo del mínimo cacheable de 1 024). No
  rompe nada; simplemente todavía no gana nada.

## 10. Estado

- Suite completa: **verde** al cerrar este port, incluidos los dos contratos
  de cache-token que llevaban rondas en rojo (`integration:usage-cache` y
  `e2e:usage-cache`).
- `zig build test` corre todo; los pasos sueltos son `unit:compaction`,
  `integration:compaction-app`, `unit:usage-cache`, `unit:cache-control`,
  `unit:litellm-model`, `integration:usage-cache` y `e2e:usage-cache`.
- Repo: `tonnygeek-jamat/Thrifty`, rama `main`, commits `e3c0cca`, `e85d2c6`,
  `b30dd8e`, `47891c5`, `58b7c89` (port), `27a7b9b` (este registro),
  `d0f4f5b` (el breakpoint de cabeza es inerte), `29a732a` (guardián del
  system prompt, `unit:template`).
- Evidencia en vivo del split de cache: §6.3.
- **Serie histórica** construida: `/usage` publica ahora la evolución del hit
  por llamada (`cache hit ▁▆▇ 0%→80%`), además de la banda de sesión y la
  última llamada. Contratos: `unit:usage-series` (la serie pura) y dos casos
  nuevos en `unit:usage-cache` (la tarjeta real).

## 11. Segunda revisión contra DSH (2026-10-28)

Se repasó DSH completo (19 mecanismos de cache, con un agente de exploración
y lectura de código) contra lo portado, y se midió en GLM real
(`glm-5.3-flash`, ruta z.ai) lo que no estaba claro. Script de la medición:
tres conversaciones idénticas de 3 requests (petición → paso con herramienta
→ turno siguiente) con el prefijo real de Thrifty (system + tools + un
archivo de 9 KB); se lee `usage.prompt_tokens_details.cached_tokens`.

### 11.1 Medido

| tercer request | cacheado / prompt |
|---|---|
| igual que los anteriores | **3 392 / 3 468** (98%) |
| `reasoning_effort: "low"` sólo en ese request | **0 / 3 466** |
| `"low"` desde el primer request | **3 392 / 3 456** |

Repetido dos veces, mismo resultado. Usar `low` no rompe nada: lo que tira
el cache es **cambiar** la config de la llamada a media conversación.

Además: GLM cachea el *prompt* del request anterior en bloques de 64 tokens
(3 392 = 53 × 64, menor que los 3 438 del prompt previo); lo generado no
entra al cache del siguiente.

### 11.2 Qué se cambió

| cambio | por qué (DSH) | contrato |
|---|---|---|
| El resumen de compactación va con la MISMA config que la conversación (antes se reconstruía el modelo con effort `"low"`) | §2.4 call-config congelado; compaction-basic resume con el modelo de la conversación. Medido: el cambio dejaba el request más grande de la sesión en 0% de cache | `integration:cache-call-config` (verificado al revés: con el `"low"` de vuelta falla con `expected high, found low`) |
| `prompt_cache_key` = `thrifty-<id de sesión>` (antes, una por proceso): `thrifty -c`/`-r` vuelve a la credencial del gateway donde el prefijo puede seguir cacheado; también el resumen y los modelos reconstruidos (/model, /effort) la llevan. `THRIFTY_CACHE_SESSION` del usuario sigue mandando | DSH ata la sesión a su identidad; en cliproxy la afinidad es por esta clave | `integration:cache-call-config`, `unit:cache-hit-review`, `e2e:tui-sessions` |
| `/effort` a media conversación avisa: `effort low · el próximo request se cobra sin cache (cambió la config de la llamada)` | DSH "logs changed snapshots instead of allowing silent per-call drift" | `unit:cache-hit-review` |
| El medidor también lee `usage.cached_tokens` (Moonshot/Kimi), después de los campos de siempre | DSH mapea el uso de cada proveedor al mismo medidor (token-meter) | `unit:cache-hit-review` |

### 11.3 Ya estaba bien (verificado)

- **Prefijo estable request a request**: capturados 5 requests reales del
  binario (pasos con herramienta y tres turnos): cada uno es prefijo exacto
  del siguiente y `tools` es byte-idéntico (orden de tools y de llaves fijo;
  DSH #4).
- Las salidas de comandos se acotan al crearse (16 KB) y nunca se reescriben
  (DSH #12); los resultados entran en el orden de las llamadas (#15); un
  reintento reusa el mismo cuerpo (#16); Esc cierra el paso con resultados
  sintéticos en orden.
- El set de tools es fijo por proceso (bash [+ Grepy]): no hay churn (#3, #18).
- El medidor ya leía los campos de DeepSeek (`prompt_cache_hit_tokens` /
  `prompt_cache_miss_tokens`, #11).

### 11.4 Lo que NO se portó, y por qué

> **Desactualizado (corregido el 2026-10-31):** los dos primeros puntos ya no
> valen.
> - Thrifty reenvía `reasoning_content` en los pasos con herramientas desde
>   `66b7d83`. Desde el 31-oct también lo hace en el cierre conversacional: en
>   DeepSeek, que cachea lo generado, era la única parte del historial que no
>   viajaba literal (`PLAN_PARIDAD_CACHE_DSH.md` §9).
> - `cwd`, sistema y locale salieron del system prompt a `<harness_note>`
>   (contrato #39).
>
> El texto original sigue abajo como registro.

- **Reenviar `reasoning_content`** (DSH #6): en GLM el cache cubre el prompt
  anterior, no lo generado (§11.1), así que reenviarlo no sube el hit y sí
  suma tokens de entrada. En DSH es obligatorio por los adaptadores
  (firmas de Anthropic, modo thinking + tools de DeepSeek), rutas que el
  catálogo de Thrifty no tiene hoy.
- **Datos de la máquina fuera del system prompt** (DSH #5: `cwd` va en un
  mensaje de contexto, no en el prompt): el prompt de la TUI lleva `cwd`,
  sistema, locale y timeout. Es estable dentro de la sesión (el cache por
  sesión no se pierde); lo que se pierde es compartir system + tools entre
  proyectos distintos (~1.5 K tokens del primer request de cada sesión
  nueva). Moverlo cambia contratos firmados (`tui-system-prompt`, que fija
  "working in <cwd>"): queda como pendiente que requiere autorización en
  `contratos_violados_autorizados.md`.
- **Prompt nuevo como mensaje anexado** (DSH #1/#2): el system prompt de
  Thrifty no cambia dentro de un proceso. Al restaurar una sesión se usa el
  vigente; si el texto es el mismo, el mensaje sale idéntico byte a byte.
- **Imágenes por escalones** (DSH #13): Thrifty quita las imágenes de los
  turnos viejos en cuanto llega el siguiente (un miss por turno con imagen,
  después estable). Mantenerlas hasta un umbral cambia costo de imagen
  por request contra un miss; sin medición que lo decida, se deja.
- Deltas de tools, subagentes, headers propios de DeepSeek, campos extra del
  cuerpo (#3, #10, #17, #19): no aplican a Thrifty.
