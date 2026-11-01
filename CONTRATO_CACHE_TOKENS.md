# Contrato de tokens de cache (cached / uncached / out)

## Origen del mecanismo: Maka

El badge del footer no inventa nada: es el split tipo factura de Maka, portado
al fork **tx** de fx y de ahí a Thrifty.

Las **optimizaciones** que hacen que ese cache pegue (prefijo reusado en el
resumen, cabeza estable al compactar, breakpoint en el system prompt, medición
por llamada) tienen su propio registro en
[`PORT_CACHE_HIT_DSH.md`](PORT_CACHE_HIT_DSH.md). Este documento cubre sólo la
facturación.

**Actualización de precios (29-oct-2026):** si el registro declara
`cache_input_cost_per_token`, la lectura de cache se cobra a ese precio. Si no
lo declara, se cobra al precio de input fresco: subestimar el gasto es peor
que ser conservador. La llamada de resumen de compactación también se registra
en `/usage`, el badge y `cost_limit`.

**Actualización (31-oct-2026, `PLAN_PARIDAD_CACHE_DSH.md` fase B):** hasta esta
fecha la frase anterior solo era cierta para el costo; los tokens del resumen
no entraban al badge ni a `/usage`. Ahora sí:

- Cada resumen se guarda como registro auxiliar (`aux_calls`, columna
  `sessions.aux_usage`) con las mismas claves de uso que un mensaje. Entra al
  badge, a `/usage` (`summary ×N`), a la línea del turno y a `-c`.
- **Escrituras de cache:** `prompt_tokens_details.cache_write_tokens`,
  `cache_creation_tokens` y `cache_creation_input_tokens` se leen. El badge
  las publica como banda `write` solo si son mayores que 0; la banda
  `uncached` pasa a ser la entrada fresca sin escrituras. El denominador del
  hit no cambia.
- **Anthropic Messages:** si el uso trae `cache_read_input_tokens` o
  `cache_creation_input_tokens`, la entrada total es `input + read + write`.
- **Uso faltante:** una respuesta sin `usage` guarda los ceros de siempre
  más `usage_missing: true`. No entra al hit, ni a «last call», ni al
  segmento `ctx`. `/usage` dice cuántas fueron.
- **Porcentaje:** un solo formateador, el `formatCacheHitPercent` de DSH
  (`tui/cache_meter.zig`). Redondea half-up, nunca publica 100% con un hit
  parcial y usa decimales solo cuando hacen falta. El badge y `/usage`
  ahora coinciden.

- **Maka** (`apps/desktop/src/renderer/application/contracts/session-inspector/session-inspector-overview-model.ts`,
  `usageTokenSplit`): bandas `cacheRead` / `cacheMiss` / `output`; el total es
  la suma de las filas dibujadas ("the legend and its total cannot disagree");
  la tasa es `cacheRead / input` y sólo la banda cacheada lleva porcentaje.
- **Tests de Maka** (`apps/desktop/src/main/__tests__/session-inspector-usage-stats.test.ts`):
  "splits the session metered tokens the way a bill reads",
  "derives uncached input as the prompt residual when a provider reports only
  its cache", "keeps the ledger cacheMiss as a floor for records that reported
  no prompt total", "a session with nothing metered has no token split to show".
- **Fork tx de fx**: `46de4767 Rename the fork to tx`,
  `b59ef8ea Show the cache share on the footer's cached band` ("measured on a
  two-request DeepSeek session at 110 columns: `cached 0 · uncached 7.7k · out
  2` on the cold turn, then `cached 14.7k 95% · uncached 682 · out 19` once
  warm").

### Las dos reglas de Maka que mandan

1. **`cacheRead` se publica tal cual, sin clamp al prompt.**
   *«providers that itemize the cached share without a prompt total leave it
   larger than `input`, and clamping it here would erase exactly the sessions
   the split exists to describe.»*
2. **La entrada fresca es `max(input − cacheRead, cacheMiss, 0)`.**
   El residual cubre a los proveedores que sólo reportan el cache; el `miss`
   declarado queda como **piso** para los registros que lo reportaron sin
   total de prompt.

El clamp existe en Maka, pero para **otra pregunta**: la barra de contexto
(`contextBudget`, mismo archivo: `Math.min(cacheReadInputTokens, usedTokens)`,
*«a cache figure larger than the prompt it belongs to is not a fact about the
window»*). En este contrato sólo se factura: no se clampea.

### Desviación conocida del fork (documentada, no copiada)

`fx/src/core/app/app_render_runtime.zig:902` hace
`const cached = @min(session_cached_input_tokens, session_input_tokens)`, lo
que contradice la regla 1 de Maka. Thrifty **no** copia ese clamp. Si el fork
quiere fidelidad completa, ahí está el cambio pendiente.

Fuera de alcance (no hay ledger de procedencia en la TUI): Maka **oculta** la
tasa cuando hubo intentos con usage parcial o faltante (*«a rate over nothing
is not zero, it is unknown»*). Thrifty siempre tiene un número.

---

## Dialectos de `usage` (los del fork, no inventados)

1. **Chat completions / LiteLLM proxy** (`fx/gateway/chat_completions_protocol.zig`,
   `accept_usage` + `cachedPromptTokens`): `prompt = prompt_tokens` (incluye
   cache); `cached = prompt_tokens_details.cached_tokens ?? prompt_cache_hit_tokens ?? 0`;
   `cache_miss = prompt_cache_miss_tokens`; `completion = completion_tokens`.
2. **Responses API** (`fx/gateway/responses_protocol.zig`, `parseUsage`):
   `prompt = input_tokens`; `cached = input_tokens_details.cached_tokens`;
   `cache_write = input_tokens_details.cache_write_tokens`;
   `completion = output_tokens`.
3. **Sin total de prompt**: se conservan `prompt_cache_miss_tokens` /
   `prompt_cache_hit_tokens` para que el piso de la regla 2 siga funcionando
   (caso de test de Maka).

### Invariantes

- **I1** `cached` es el valor reportado; **no** se clampea a `prompt`.
- **I2** `uncached = max(prompt − cached, cache_miss, 0)`.
- **I3** El total publicado es `cached + uncached` (suma de filas dibujadas);
  sólo excede `prompt` cuando el proveedor itemiza cache sin total, y eso es
  el dato, no un error.
- **I4** Sin ninguna métrica de uso no se dibuja banda alguna (no hay ceros
  inventados).

### Agregación: por llamada facturada, no por rol

El uso viaja en el **mensaje que devolvió la llamada**, no en un rol. En el
camino `FormatError` el arnés realimenta el template como mensaje de rol
`user`, y ese mensaje es el que lleva `extra` — y `registerMsgCost`
(`app.zig:958`) ya lo cobra **sin mirar el rol**. Se agrega todo mensaje con
alguna métrica de uso y se descartan los que no la traen (system, prompt del
usuario, observación de bash).

Ese hallazgo destapó un doble conteo: el mensaje sintetizado de cierre copiaba
el `extra` del mensaje facturado. Ya no lo copia.

### Ventana de contexto: ocupación actual, denominador real

La métrica `ctx`/statusline no es una banda de factura: responde "¿qué tan
lleno está el contexto **ahora**?". Sus dos números estaban mal:

1. **Numerador = suma de la sesión** (`cum.prompt + cum.completion`). Inflaba
   sin techo y no medía ocupación. Correcto (fx `app_render_runtime`:
   `items.context_used = app.total_input_tokens`, y `agentReportUsage` lo
   **asigna** por llamada; Maka `contextBudget`: `usedTokens =
   diagnostics.inputTokens`, el prompt de la llamada más reciente):
   **prompt de la ÚLTIMA llamada facturada** (`ThriftyApp.contextTokens`).
2. **Denominador fijo `200_000`**. Un número inventado para cualquier modelo.
   Correcto, en este orden: `model.context_window` del config →
   `MSWEA_CONTEXT_WINDOW` → **tabla de ventanas verificadas** →
   **sin denominador** (`StatuslineItems.context_total` es opcional y el
   statusline ya sabe dibujar `17k` sin `/200k 0%`). Maka hace lo mismo con su
   `contextWindow` del catálogo: sin ventana no hay barra (`contextBudget`
   devuelve `undefined`).

   La tabla (`src/miniswe/models/context_windows.zig`) sólo carga cifras
   confirmadas: **GLM-5.3 y sus variantes son 1M**, no 200k —
   docs.z.ai (`GLM-5.3 currently supports text-only inputs, with a 1M-token
   context window and a maximum output length of 128K tokens`) y models.dev
   (`zai/glm-5.3-flash` → `limit.context 1.000.000`). Donde las fuentes
   discrepan (GLM-5 / 5.1 / 5.2 según proveedor) no se adivina: `null`.

3. **Formato**: el statusline de fx divide por 1000 (`{d}k/{d}k`), que lee
   `0k` para 800 tokens y `1000k` para una ventana de 1M. En vez de tocar ese
   código verbatim, el cascarón respeta el default del fork
   (`statusline_context = false`, `fx/src/core/app/app_lifecycle.zig:173`) y
   deja que la ventana la publique el **badge**, que ya usa la gramática
   compacta: `ctx 16.4k/1M 1%`, `ctx 800/200k 0%`. Forzar
   `context_in_statusline = true` era la desviación.

La suma de la sesión sigue viviendo donde corresponde: las bandas del badge.

`/usage` publica las dos lecturas que hacen falta para medir el cache: la
banda acumulada de la sesión y la de la **última llamada** facturada — la que
dice si el prefijo se reusó después de compactar. El badge sólo promedia la
sesión y esconde ese efecto:

    usage
      3 calls · $0.00 · ↑64k ↓30
      cached 32k 50% · fresh 32k
      last call ↑20k ↓10 · cached 16k 80%
      cache hit ▁▆▇ 0%→80%

La tasa es `cached / (cached + fresh)`; sin entrada no hay tasa (`-`), no un
0% inventado.

La tercera línea es la **serie histórica**: un glifo por llamada facturada
(`▁` 0% … `█` 100%), con el primer y el último valor publicados. Con más
llamadas que glifos se agrupa en cubetas que promedian su tramo, así que la
serie conserva la forma (cuándo empezó a pegar el cache) sin crecer. Se deriva
del historial ya facturado: no consulta al modelo, no añade llamadas y no toca
el prefijo del cache. Una llamada sin tasa publicada no inventa muestra.

---

## Contrato unitario

### `unit:usage-tokens` — `tests/unit/usage_tokens_test.zig`

Superficie: `miniswe.models.usage_tokens.normalize(?std.json.Value) Tokens`.

- Chat completions con `prompt_tokens_details.cached_tokens` ⇒ split exacto.
- Chat completions sin campos de cache ⇒ `cached = 0`, `uncached = prompt`.
- DeepSeek: `prompt_cache_hit_tokens` + `prompt_cache_miss_tokens` con
  `prompt_tokens` presente (hit = cached, miss = piso).
- Precedencia: `prompt_tokens_details` gana sobre `prompt_cache_hit_tokens`.
- **Sin clamp**: `cached = 250` con `prompt = 100` se publica 250 (regla 1).
- **Piso de miss**: sin total de prompt, `miss = 500` ⇒ `uncached = 500`
  (regla 2, caso de test de Maka).
- Responses: `input_tokens_details.cached_tokens` / `cache_write_tokens`.
- `usage` ausente / vacío ⇒ ceros (I4).

### `unit:usage-cache` — `tests/unit/usage_cache_test.zig`

Superficie: `ThriftyApp.cumulativeTokens()`, `ThriftyApp.renderContext()`,
`miniswe.tui.render.buildUsageBadge`.

- Agregación de prompt/completion/cached/cache_miss por llamada facturada,
  sin importar el rol; los mensajes sin métricas no aportan.
- Retro-compat: `extra` sin `cached_tokens` ⇒ `cached = 0`.
- `renderContext().statusline`: `cached` sin clamp, `uncached = max(prompt −
  cached, miss)`, `output_tokens`, `context_used = prompt + completion`.
- Badge con cache:
  `cached 12.3k 75% · uncached 4.1k · out 800 · ctx 17.2k/200k 8%`.
- Badge en turno frío: `cached 0 0% · uncached 37.1k · out 1.7k · ctx
  38.8k/200k 19%` (el 0 es el dato, como en el commit del fork).
- Badge con `cached` por encima del input: `cached 250 100% · uncached 0 · out 1`.
- Badge sin entrada: sólo `out …`.
- `contextTokens()` = prompt de la última llamada facturada, no la suma
  (dos llamadas de 40k/41.2k ⇒ 41.2k, con sesión en 81.2k).
- Sin ventana configurada ⇒ `context_total = null` (ningún `200k` inventado).
- Con `context_window = 1_048_576` ⇒ el total publicado es ese.
- `contextTokens` ignora mensajes sin facturación (tool/user).
- `/usage` (tarjeta del transcript): `cached 16k 36% · fresh 28k` de la
  sesión y `last call ↑24k ↓10 · cached 16k 67%` de la última llamada.
- `/usage` sin llamadas: `0 calls`, sin bandas ni tasa (no se inventa 0%).
- `/usage` dibuja la serie: `cache hit ▁▆▇ 0%→80%` para tres llamadas de 0%,
  67% y 80%; con una sola llamada no hay flecha (`cache hit ▇ 80%`).

---

## Contrato de integración

### `integration:usage-cache` — `tests/integration/usage_cache_test.zig`

Cadena completa en proceso: `LitellmModel` (transporte HTTP fake) → `msg.extra`
→ `ThriftyApp` → `renderFooter()` (pipeline fx real).

- Tool call `bash` con `prompt_tokens=16384`,
  `prompt_tokens_details.cached_tokens=12288`, `completion_tokens=800`,
  `step_limit=1` ⇒ footer con
  `cached 12.3k 75% · uncached 4.1k · out 800` (sin `ctx`: el statusline ya
  publica la ventana, `context_in_statusline = true`).
- Sin campos de cache ⇒ `cached 0 0% · uncached 37.1k · out 1.7k`.
- `prompt_cache_miss_tokens` sin total de prompt ⇒
  `cached 0 0% · uncached 500 · out 100` (piso de Maka de punta a punta).
- Turno `FormatError` (`format_error_limit=1`) ⇒ una sola factura, aunque el
  mensaje facturado tenga rol `user` y exista un cierre sintetizado.
- El `extra` persistido lleva `prompt_tokens`, `cached_tokens`,
  `cache_miss_tokens`, `cache_write_tokens`.
- Dos llamadas (mismo payload) ⇒ `contextTokens = 16.384` (última) mientras la
  sesión suma 32.768, y el statusline del footer publica `16k/200k 8%`
  (ventana real del config). Sin ventana, ningún `/200k`.

---

## Contrato end-to-end

### `e2e:usage-cache` — `tests/e2e/tui_usage_cache_test.zig`

Binario real `zig-out/bin/mini-tui` bajo PTY 24×80 contra un proveedor HTTP
local; config con `agent.step_limit=1` y `model.cost_tracking=ignore_errors`.

- Con `prompt_tokens_details`: el frame contiene `cached 12.3k 75%` y **no**
  `cached 0 0%`, y el statusline `16k/200k 8%` (ventana de 200k real,
  configurada en el `mini.yaml` de la prueba).
- Sin campos de cache: el frame contiene `cached 0 0% · uncached 37.1k`.

---

## Hallazgos del contrato

1. **La agregación no puede filtrar por rol**: los turnos `FormatError`
   facturan sobre un mensaje de rol `user`.
2. **Doble conteo del cierre sintetizado**: copiaba el `extra` del mensaje
   facturado; corregido.
3. **`Options.format_error_limit` se ignoraba**: `ThriftyApp.init` no lo
   copiaba al campo del app (quedaba siempre en `3`). Conectado.
4. **El badge no repite el contexto** cuando el statusline ya lo publica.
5. **Criterio propio revertido**: una primera versión sustituía `cached 0 0%`
   por `in 37.1k` cuando el proveedor no reportaba cache; contradecía al fork
   y se revirtió (badge verbatim).
6. **Dos desviaciones de fx respecto de Maka**, corregidas aquí: el `@min`
   sobre `cached` y la ausencia de piso para `cacheMiss`.

---

## Alcance (no-go)

- `buildUsageBadge` y `StatuslineItems` quedan **verbatim** del fork: sin
  campos ni bandas nuevas.
- No se toca ningún pin existente de `tests/`; sólo se añaden contratos.
- El clamp se queda donde Maka lo pone: en la pregunta de la ventana de
  contexto, no en la factura.
- La ocultación de la tasa por cobertura parcial (Maka) no se porta: la TUI no
  tiene ledger de procedencia.
- `ProviderModel` (portkey/requesty/openrouter_response) no persiste tokens
  hoy; fuera de alcance.
- El prompt caching del request (`cache_control`, hoy sólo `default_end`) es
  un eje independiente y merece su propio contrato.
