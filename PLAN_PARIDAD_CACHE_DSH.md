# Paridad de cache-hit con el harness de DeepSeek (análisis + plan)

Fecha: 2026-10-31. Las secciones 0–8 son el análisis original, de solo
lectura. La sección 9 registra la ejecución del plan, hecha el mismo día.

Fuentes:

- Las 18 sesiones reales de DSH (`~/.dsh/sessions/**/session.v4.jsonl.zstd`) y
  las 52 de Thrifty (`~/.thrifty/sessions/sessions.db`): 7 412 llamadas
  facturadas.
- Lectura de código de los dos repos y del runtime instalado de DSH
  (`~/.local/lib/node_modules/@deepseek-ai/dsh`).
- Unas 600 llamadas en vivo a `zai/glm-5.3-flash`, incluida la captura byte a
  byte del binario real `thrifty` a través de un proxy que reenviaba a z.ai.
- 8 investigaciones, cada una con un verificador adversarial que la contrastó.

Los scripts y datos crudos quedaron en el scratchpad de la sesión (temporal), en
`/private/tmp/claude-501/-Users-tonnydev-Documents-TonnyDev-Thrifty/f63621e9-278b-48b3-ad60-abc440d866e7/scratchpad/`.
Las cifras clave están copiadas abajo para que este documento se sostenga solo.

---

## 0. Conclusión en cinco líneas

1. **El 99.5% de DSH lo pone DeepSeek, no el harness.** La API de DeepSeek
   cachea también los tokens que el modelo **generó** en la llamada anterior.
   DSH los reenvía tal cual (thinking + firma + texto + tool_use) por el
   endpoint Anthropic Messages de DeepSeek.
2. **GLM (z.ai) no cachea lo generado con ninguna forma de request.** Se
   probaron 10 variantes: replay, `clear_thinking`, stream, la forma exacta de
   DSH y otras. Sobre GLM no hay nada que clonar: Thrifty ya manda un prefijo
   byte-estable y ya está **a la par o mejor que DSH por llamada**.
3. **La diferencia que se ve en GLM es de forma de sesión.** DSH tiene sesiones
   de 900 a 1 200 llamadas con prompts promedio de unos 255k tokens; Thrifty,
   de 20 a 250 llamadas con unos 103k. A igual número de llamadas las curvas se
   superponen.
4. **La TUI calcula bien el hit (misma fórmula que DSH), pero lo muestra mal.**
   Hay 16 defectos de presentación y contabilidad; los principales:
   - redondea un hit parcial a 100%;
   - el badge y `/usage` dan cifras distintas para la misma sesión;
   - la línea por turno muestra solo la última llamada y no da el hit del turno;
   - las escrituras de cache de Claude aparecen como "uncached";
   - las llamadas de resumen y las abortadas no se cuentan.
5. **Para tener el 99.5% real en Thrifty hay que correr DeepSeek** con un
   transporte que haga replay literal (sección 7, fase D). Antes hace falta
   **una medición en vivo contra DeepSeek, que requiere tu autorización**.

Fuera de cache aparecieron dos bugs serios:

- **Crash (panic) de la TUI** al presionar Esc o mandar steering durante una
  respuesta en streaming (`httpclient.zig:290` y `:298`, `bodyErr().?`).
  Reproducido 2 de 2 veces.
- **Ventana mal registrada de muse-wonder.** El registro dice 1M, pero el
  proveedor colapsó a los 262 144 tokens. Eso dejó 223 llamadas al 56.5% de hit
  y el modelo perdió contexto.

---

## 1. De dónde sale el 99.5% de DSH (medido)

| DSH, sesión / modelo | llamadas | hit publicado | con compactación incluida |
|---|---|---|---|
| 483878 · deepseek-v4-flash | 804 | **99.73%** | 99.13% |
| 771df4 · deepseek-v4-flash | 557 | 99.47% | 99.05% |
| f4412c · glm-5.3 | 928 | 99.18% | 98.68% |
| da41d7 · glm-5.3 | 1 071 | 98.80% | 98.19% |
| 81a2db · glm-5.3-flash | 75 | 93.83% | — |

- **DeepSeek cachea lo generado.** En la llamada n, `cacheRead_n` supera al
  prompt de la llamada n-1 en el 98.4% y el 99.5% de los pares. Lo que cachea
  de más es casi toda la salida anterior: mediana de 510 a 576 tokens frente a
  salidas de 579 a 658. El corte cae entre 20 y 90 tokens antes del final de
  esa salida, en bloques de 64. Si DeepSeek cacheara solo el prompt, como hace
  GLM, DSH estaría en 99.39 / 99.26 / 98.73%.
- **Cómo lo aprovecha DSH:**
  - usa `https://api.deepseek.com/anthropic/v1/messages`, no chat completions;
  - reenvía cada turno del assistant literal: el `thinking` con su firma (solo
    si es el mismo modelo), el `text` y el `tool_use`, en el mismo orden;
  - mantiene el razonamiento entre turnos del usuario: tras una respuesta final
    se vuelve a cachear todo salvo unos 122 a 146 tokens;
  - no manda pistas de cache (ni `cache_control` ni `prompt_cache_key`), y sus
    headers `x-deepseek-harness-*` no influyen en el KV;
  - fija por conversación `thinking`, `output_config.effort` y `max_tokens`.
  - Citas: `packages/llm/llm-deepseek/src/serialize.ts:15-39,118-168`,
    `replay.ts:29-63`, `translate.ts:34-58`.
- **El 99.5% excluye la compactación.** El contador de DSH no incluye las
  llamadas de resumen (`token-meter/src/usage-projection.ts:83-84,122`). En
  DeepSeek esas llamadas salieron casi sin cache: 5 llamadas dejaron 1.98M
  tokens uncached, más que las 1 361 llamadas normales juntas. La causa es que
  el resumidor de DSH no pasa `reasoningEffort`
  (`compaction-basic/src/summarizer.ts:152-162`), así que cambia la config de
  la llamada. Thrifty ya corrigió ese mismo bug (`PORT_CACHE_HIT_DSH.md` §11.2):
  **en compactación Thrifty le ganaría a DSH**.
- **Qué número viste en DSH.** El pill de sesión de DSH es entero y en estos
  datos no pasa de 99% en ninguna sesión completa. Lo más probable es que hayas
  visto el panel por turno (`TurnUsagePanel`, con un decimal): en
  deepseek-v4-flash su mediana es 99.89-99.93%.

## 2. Thrifty vs DSH sobre el mismo proveedor (GLM)

| comparación | Thrifty+GLM | DSH+GLM |
|---|---|---|
| uncached por llamada normal (mediana de deltas) | **1 138 tok** | 1 763 tok |
| hit con prompt de 100-200k | **99.27%** | 98.65% |
| hit con prompt de 200-400k | **99.69%** | 99.49% |
| hit acumulado a las 100 llamadas | 96.4-98.3% | 96.2-98.5% |
| hit acumulado a las 200 llamadas | 97.4-98.9% | 97.0-98.2% |
| prompt promedio | 103k | 255k |

- **Thrifty ya cumple la invariante de DSH.** De 33 pares de requests
  consecutivos capturados del binario real, 31 son extensiones byte-exactas del
  anterior; los 2 restantes son la compactación, que reescribe a propósito. Lo
  comprobado:
  - tool loops y llamadas paralelas;
  - turnos del usuario;
  - steering durante un comando y durante el thinking;
  - Esc;
  - `/thinking` on y off;
  - `/effort max`;
  - `-c` tres veces.

  `tools` y `system` salieron idénticos en los 37 requests.
- **Las hipótesis de ruptura por el harness quedaron refutadas:** steering,
  cierre conversacional, toggle de stream, resume, orden de llaves JSON, orden
  de tools paralelas y campos que varían por llamada.
- **`mh8pqgxk` seq 31 no fue el steering.** Fue un cambio de modelo, de GLM a
  Claude, que arranca con cache frío.

## 3. A dónde se va el uncached de Thrifty+GLM (techo real)

Agregado de las 10 sesiones GLM con 20 o más llamadas: 2.21M tokens uncached,
**98.17%** de hit.

| causa | % del uncached | ¿lo arregla el harness? |
|---|---|---|
| Expiración por inactividad (5 eventos: 38 min, 55 min y de 8 a 10 h) | 34.5% | no; un keep-alive acotado podría (sin validar) |
| Fallas del proveedor con poco tiempo entre llamadas (servido desde una réplica vieja) | 5.0% | no; DSH las sufre más |
| Redondeo a bloques de 64 | 1.7% | no |
| Primera llamada en frío | 0.35% | no |
| Deltas normales: salida previa reenviada (~40%) + tool results (~60%) | ~58% | solo bajando tokens, sin subir el % |

Escenarios hipotéticos sobre el agregado:

| escenario | hit |
|---|---|
| sin expiración por TTL | 98.80% |
| sin TTL ni fallas de proveedor | 98.89% |
| además, si GLM cacheara la salida como DeepSeek | 99.2-99.4% |

Hechos medidos en vivo sobre z.ai:

- **Regla del cache.** `cached_n = floor64(prompt_{n-1})` en 128 de 133
  llamadas, y nunca más que eso.
- **Particiones por effort.** z.ai guarda caches separados según la config de
  razonamiento:
  - comparten partición: sin effort (`auto`), `high`, `max` y
    `thinking: enabled`;
  - tienen partición propia: `low`, `medium` y `thinking: disabled`. Pasar a
    cualquiera de ellas, o volver de ella, cuesta el prompt completo.
- **Eviction variable, no un TTL fijo.**
  - En DSH hubo hits hasta 989 s de inactividad y 10 de 11 pérdidas totales
    desde 1 225 s.
  - En Thrifty hubo hits aislados a unos 1 433 s y unos 3 320 s.
  - En las sondas, ninguna de 7 sobrevivió a 1 500 s o más, y hubo pérdidas
    agrupadas desde los 5 s.
  - Regla práctica: no contar con más de unos 15 min; a los 25 min casi
    siempre se perdió.
- **Ningún campo cambia el ruteo del cache.** Se probaron `prompt_cache_key`,
  `user_id`, `x-session-id`, `request_id` y `user-agent`. DSH probablemente
  mandaba `prompt_cache_key` + `prompt_cache_retention: 24h` (por
  `PI_CACHE_RETENTION=long` en `~/.zshrc:408`) y tampoco le sirvió.
- **El razonamiento reenviado se cobra completo.** Reenviar `reasoning_content`
  suma exactamente sus `reasoning_tokens` al prompt (62 de 62 casos), y z.ai
  nunca lo descarta. En `knbh6yfv` es el 24.8% de todos los tokens de prompt.
  Quitarlo baja el uncached entre 29 y 37%, **pero también baja el hit%** (por
  ejemplo, de 98.05% a 97.66%). El hit% no es el objetivo correcto: lo es el
  uncached.

## 4. Auditoría de la TUI (¿se muestran bien los datos?)

**Lo que está bien:**

- La fórmula de sesión es la misma que la del pill de DSH: `/usage` coincide
  con DSH en 49 de 49 sesiones.
- Los totales restaurados son exactos: 0 discrepancias en 2 720 llamadas.
- El uso por streaming en GLM es completo (`cached_tokens` llega en el chunk
  final).
- Multitask no agrega llamadas, y los reintentos y el fallback de stream
  facturan una sola vez.
- Pasan 78 de 78 tests unit/integration y 2 de 2 e2e de `usage-cache`.

**Lo que está mal (presentación y contabilidad; ninguno cambia el hit real):**

| # | defecto | dónde | efecto |
|---|---|---|---|
| T1 | `hitPercent` redondea un hit parcial a 100% (DSH lo prohíbe y `PORT_CACHE_HIT_DSH` §2.5 dice que se portó) | `app.zig:6337-6343` | 788 de 2 579 lecturas por llamada dicen "100%" sin serlo |
| T2 | El badge trunca y `/usage` redondea | `render.zig:482-487` vs `app.zig:6337` | difieren en 17 de 49 sesiones (`n5tz2vja`: badge 98%, `/usage` 99%) |
| T3 | La línea de fin de turno muestra solo la ÚLTIMA llamada; la etiqueta en vivo suma lo cacheado sin unidad M (`↑12115k`); no hay hit por turno | `app.zig:7250-7280`, `:6960-6967`; `activity_status.zig:297-306` | es la causa más probable de la impresión de "no optimizado" |
| T4 | `prompt_tokens_details.cache_write_tokens` no se lee | `usage_tokens.zig:81-90` | en Claude vía cliproxy, entre 48% y 99.6% de lo que aparece como "uncached" son escrituras |
| T5 | La llamada de resumen de compactación no entra al badge, a `/usage` ni a la serie (y `CONTRATO_CACHE_TOKENS.md:17` dice que sí) | `app.zig:6825-6880`, `:6384-6395` | subconteo en cada `/compact` |
| T6 | Al reanudar, el número de llamadas cuenta mensajes assistant y no llamadas facturadas; el costo del cierre conversacional se pierde | `app.zig:4955-4972`, `:3741-3768` | 19 de 52 sesiones muestran otro N |
| T7 | Una respuesta sin `usage` se guarda como ceros | `litellm.zig:459-465`; `app.zig:6444` | `↑0 ↓0`, y el segmento ctx desaparece |
| T8 | El SSE ignora `choices[].usage` (estilo Moonshot/Kimi) | `sse_stream.zig:120-122` | perdería todo el uso en Kimi con `/thinking` on |
| T9 | El badge angosto descarta el hit% antes que el ctx% | `render.zig:588-607` | por debajo de unas 79 columnas no se ve el hit |
| T10 | Imprime `1000k` entre 999 950 y 999 999, y `1000M` | `render.zig:452-463` | cosmético |
| T11 | La serie no distingue entre 93% y 100% y promedia sin ponderar | `usage_series.zig:21-49` | las llamadas frías no se ven |
| T12 | Las llamadas cortadas por steering o Esc no registran uso (si z.ai las cobra está sin verificar) | `app.zig:3677-3716` | subconteo |
| T13 | El cierre conversacional y el FormatError se guardan sin `timestamp` ni `response` | `app.zig:3741-3771`; `litellm.zig:1080-1100` | no se puede distinguir expiración de otras pérdidas |
| T14 | `sessions.model` guarda solo el último modelo; el baseline no se reinicia al cambiar de modelo | esquema de `session_history.zig` | diagnósticos falsos |
| T15 | El aviso de `/effort` siempre dice "sin cache", pero `high`↔`max`↔`auto` comparten partición | `app.zig:4283` | sobre-aviso |
| T16 | `submissionMessage` copia el uso del paso, que queda contado dos veces (latente) | `app.zig:3397-3418` | 0 casos en la DB |

---

## 5. Bugs colaterales (no de cache, pero aparecieron en la captura)

- **B1 · Crash con Esc o steering durante streaming (ALTA).**
  - Sigue en el árbol actual, en `httpclient.zig:290` y `:298`:
    `error.ReadFailed => return response.bodyErr().?`. Si se cancela después
    de que llegó el head del SSE, `bodyErr()` vale null y la TUI hace panic.
  - El streaming está activo por defecto (`show_thinking`).
  - Reproducido 2 de 2 veces.
  - Probable segunda ruta (inferida): el timeout de 600 s a mitad del body.
- **B2 · Ventana de muse-wonder.** `model_registry.zig:260-266` dice 1 048 576
  (marcado "inferido"), pero el proveedor cortó a 262 144.
  - El umbral de 400k nunca se activa; entra el overflow y se recorta la vista
    en cada paso.
  - Resultado: 223 llamadas al 56.5% de hit, y el modelo repitió trabajo.
  - Fue en el build del 10-28. Falta verificar si el árbol actual (después de
    `381aa7e`) todavía puede recortar en cada paso.
- **B3 · `PORT_CACHE_HIT_DSH.md` §11.4 está desactualizado.** Dice que Thrifty
  no reenvía `reasoning_content` (lo hace desde `66b7d83`) y que
  cwd/sistema/locale van en el system prompt (ahora van en `<harness_note>`).

---

## 6. Qué NO portar (con su porqué)

| idea | por qué no |
|---|---|
| La forma de request de DSH para GLM (`thinking{enabled, clear_thinking:false}`, `reasoning_effort`, `max_tokens`) | medida en vivo: cache idéntico a la de Thrifty |
| `prompt_cache_key` / `user_id` / headers de sesión en z.ai | sin efecto medido, y DSH los mandaba sin beneficio |
| PTC (`run_code` como tool única) | 1.2 a 1.6 subtools por llamada contra 1.1 a 1.5 de Thrifty; sin beneficio de cache |
| Umbral de compactación de 800k o un system prompt grande | solo infla el % y cuesta más tokens cacheados |
| La compactación de DSH | en DeepSeek y GLM sale casi sin cache; la de Thrifty es mejor |
| `x-deepseek-harness-*`, `dsh_session_log` | identifican a DSH o son telemetría; sin efecto en el KV |
| Spill / pruner de DSH | el tope de Thrifty (10k chars) ya es más estricto |

---

## 7. Plan por fases

Regla del proyecto: cada cambio es aditivo y va con tests unit + integration +
e2e (TDD). Cada contrato se verifica al revés: debe fallar si se revierte el
fix.

### Fase A · Instrumentación (prerrequisito de todo lo demás)

1. **Cierre conversacional y FormatError completos.** Guardar `timestamp`,
   `cost`, `cache_write_tokens` y `response.{id, model, usage}` en el mensaje
   sintético (`app.zig:3741-3771`) y en el extra del FormatError
   (`litellm.zig:1080-1100`). Sin esto no se puede distinguir expiración de
   ruteo (los 440k tokens de `knbh6yfv` que no se pudieron clasificar).
   *Contratos:* unit (claves del extra), integration (turno de texto que
   persiste el timestamp), e2e (`-c` muestra el mismo `$` y el mismo N).
2. **Guardar el uso de llamadas auxiliares.** Persistir el uso del resumen como
   ítem de sesión que se cuenta pero no se envía (T5). Registrar las llamadas
   abortadas como "abortadas" (T12), sin inventar tokens.
3. **Modelo por llamada.** Tomar el modelo de `response.model` en el análisis y
   en la UI (T14), y reiniciar el baseline de "última llamada" al cambiar de
   modelo.
4. **Guardián de regresión del prefijo.** Un e2e con proxy de captura y fake
   server que exija que cada body sea un prefijo de bytes del siguiente. Debe
   cubrir: tool loop, tools paralelas, steering, Esc, `/thinking`, `/effort` y
   `-c`. La captura de este análisis es la plantilla.

### Fase B · TUI honesta (port del medidor de DSH)

1. **Un solo formateador** (T1, T2, T10), portado de `formatCacheHitPercent`
   (`ui-chat/.../token-format.ts:59-98`):
   - redondeo half-up;
   - nunca 100% con un hit parcial;
   - decimales solo cuando el entero llegaría a 100;
   - `null` si no hubo entrada.

   Se usa en el badge, en `/usage` (sesión y última llamada) y en la serie.
2. **Línea por turno real** (T3): totales del turno y hit con un decimal, como
   en `TurnUsagePanel`, por ejemplo `19s (↑44.2k nuevos · 12.1M cache 99.6% ↓37k)`.
   La etiqueta en vivo pasa a k/M redondeado.
3. **Banda de escrituras** (T4): leer `prompt_tokens_details.cache_write_tokens`
   y `cached_creation_tokens`. Mostrar "write" solo si es mayor que 0 y
   acumular el uncached por llamada.
4. **Uso faltante** (T7, T8): marcar `usage_missing` en vez de guardar ceros;
   usar `choices[].usage` como respaldo en el SSE; mostrar "N llamadas sin
   usage" en `/usage`.
5. **Resume** (T6): contar llamadas con `usageOf != null` y restaurar el costo.
6. **Badge angosto que conserva el hit%** (T9), por ejemplo
   `hit 98% · out 171k · ctx 29%`.
7. **Llamadas frías visibles** (T11): en `/usage`, listar las llamadas con más
   de 50% de miss y prompt de 10k o más (en `knbh6yfv`, 4 llamadas son el 67.6%
   del uncached), con el idle previo y el motivo probable (expiración, cambio de
   effort o de modelo, proveedor). Ponderar la serie por tokens.
8. **Aviso de `/effort` preciso** (T15): avisar solo si el cambio cruza de
   partición (`low`, `medium` o `disabled`). Ningún request auxiliar puede usar
   `thinking: disabled` dentro de una conversación.
9. **Corregir la doc**: `CONTRATO_CACHE_TOKENS.md:17` y
   `PORT_CACHE_HIT_DSH.md` §2.3, §2.5 y §11.4 (B3).

### Fase C · GLM: palancas de costo (no de %)

Ninguna sube el hit% de forma material. Bajan uncached y costo.

1. **Experimento opcional: no reenviar `reasoning_content` en la ruta zai.**
   Ahorra entre 29 y 37% del uncached en estado estable.
   - Debe ser un flag congelado al crear la sesión: cambiarlo a media sesión
     reescribe el historial y rompe todo.
   - Requiere un A/B de calidad, porque z.ai recomienda preserved thinking para
     agentes.
   - Hay que decidirlo midiendo el uncached, no el hit%.
2. **Keep-alive acotado (experimental; validar antes de construir).**
   - Validar primero que un ping que pega extiende la vida del entry. Un
     verificador vio un ping a los 600 s que pegó y aun así el entry se perdió
     a los 1 200 s.
   - Si se valida: solo con idle de hasta unos 60 min, ping con `max_tokens`
     mínimo y el body y config exactos.
   - Un keep-alive para todo idle sale a pérdida (unos -1.8M token-equivalentes
     a razón 0.2). El mejor caso acotado es +0.36 pp.
   - Antes hay que confirmar cómo factura el coding plan.
3. **Tope de observación de 4k chars (experimento de costo).** El hit queda
   igual (98.17% → 98.18%) y el uncached baja entre 4 y 39% por sesión, a costa
   de más vueltas por truncado.
4. **Si el approval gate o una tool larga dejan el request esperando más de unos
   15 min, avisar que el cache probablemente expiró** (`gm1stjzr` seq 221: 9.7 h
   esperando una aprobación).

### Fase D · DeepSeek: la paridad real del 99.5%

Requiere autorización para llamadas en vivo a DeepSeek; la autorización actual
cubre solo GLM.

0. **Sonda decisiva** (de 3 a 4 requests por endpoint): `/v1/chat/completions`
   (la ruta actual `deepseek/`, `provider_routes.zig:70`) contra
   `/anthropic/v1/messages`. Medir para cada endpoint:
   - ¿`cached_n` llega a `prompt_{n-1}` o a `prompt_{n-1} + completion_{n-1}`?
   - ¿Se mantiene el razonamiento después de un turno de texto?
   - ¿Qué parámetro de effort acepta?

   Si chat completions ya cachea lo generado, se salta al paso 2.
1. **Transporte DeepSeek Messages (componente nuevo)**, espejo de
   `llm-deepseek/src/serialize.ts` y `translate.ts`:
   - bloques `thinking` con firma (solo mismo modelo), `text` y
     `tool_use{input}`;
   - tool_results unidos en un solo mensaje user;
   - `thinking` / `output_config.effort` congelados por sesión;
   - mapeo de uso Anthropic: `prompt = input + cache_read + cache_creation`. Sin
     este mapeo, `usage_tokens.normalize` mostraría `cached 0 0%` (riesgo
     confirmado).
2. **Replay literal en todos los caminos**:
   - El cierre conversacional conserva el mensaje del proveedor tal cual
     (razonamiento y firma); hoy guarda solo `{role, content}`. Vale de 68 a
     70k tokens cacheados por sesión larga.
   - `repairMessage` (reparación de mojibake, `app.zig:3887-3906`) solo se
     aplica en la ruta zai.
   - Opcional: conservar la salida parcial al abortar.
   - Baja prioridad, porque toca contratos: el FormatError conserva el turno
     del assistant.
3. **Medir contra DSH, incluyendo la compactación en ambos lados.** Meta:
   99.4% o más por modelo en sesiones largas. Con el resumen en la misma config,
   Thrifty debería superar el 99.05-99.13% real de DSH, compactación incluida.

### Fase E · Ruta Claude (vía cliproxy)

1. `cache_control` con `ttl: "1h"` donde la ruta lo soporte. Hoy es 5 min
   (`cache_control.zig:18-20`); DSH pide 1h por `PI_CACHE_RETENTION=long`, y en
   los datos sobrevive a idles de 20 a 32 min. Se necesita autorización para
   verificarlo en vivo.
2. Baja prioridad: un breakpoint intermedio si un paso agrega más de unos 18
   bloques (10 o más tools paralelas), por el lookback de ~20 bloques.

### Fase F · Bugs

1. **B1 crash**: con `ReadFailed` y `bodyErr() == null`, devolver
   `error.Aborted` si hay cancelación y, si no, el error de lectura. Agregar un
   e2e: stream y Esc después del primer chunk.
2. **B2 muse-wonder**: medir la ventana real y corregir el registro. Agregar un
   test de overflow con un límite del proveedor menor que la ventana
   registrada.
3. **T16** (doble conteo de `submissionMessage`).

---

## 8. Cómo medir el éxito (no con el % crudo)

- **Uncached por llamada** (la métrica de costo real) y **hit a igual número de
  llamadas**. El hit de sesión premia los contextos grandes y caros.
- **Hit por turno con un decimal**, que es lo que muestra DSH.
- **Separar los eventos fríos** (expiración, effort, modelo, proveedor) del
  estado estable. En GLM el estado estable de Thrifty ya está en el techo del
  proveedor: `cached = floor64(prompt anterior)`.

---

## 9. Ejecución (2026-10-31)

Orden del usuario: «adelante con el plan, ejecutar hasta terminar A, B, C, D,
E, F», más autorización explícita para llamadas en vivo a DeepSeek. Todo es
aditivo, con contratos unit + integration + e2e. Hay tres contratos nuevos:
`stream-abort`, `cache-meter` y la entrada #42 de
`contratos_violados_autorizados.md`.

### 9.1 Fase D, paso 0: la sonda decisiva contra DeepSeek (en vivo)

Sesión sintética de 9 llamadas (prompt inicial ~10k): 5 pasos de tool loop,
un reporte y 3 turnos cortos del usuario. Mismo modelo (`deepseek-v4-flash`)
y misma conversación en los dos endpoints:

| variante | hit de sesión | sin la primera llamada |
|---|---|---|
| chat completions + `reasoning_content` reenviado (lo que hace Thrifty) | 88.18% | 96.88% |
| Anthropic Messages + `thinking` con firma (lo que hace DSH) | 88.09% | 96.91% |
| chat completions SIN reenviar el razonamiento | 85.22% | 93.62% |
| Messages SIN reenviar el thinking | 85.54% | 94.14% |

- **Chat completions ya cachea lo generado.** En los pasos del tool loop,
  `cached_n` supera al `prompt_{n-1}` con parte de la salida anterior, igual
  que en Messages (por ejemplo, +865 tokens de una salida de 985).
- **No reenviar el razonamiento rompe el cache en el turno siguiente del
  usuario:** el hit cae al prefijo del system y se pierden 3.3–3.9k tokens.
- **Conclusión:** por la regla del plan («si chat completions ya cachea lo
  generado, se salta al paso 2»), el transporte DeepSeek Messages (D1) **no
  se construye**. La paridad depende del replay literal (D2).
- Tras una respuesta final sin razonamiento, los dos endpoints dejan de 64 a
  250 tokens sin cachear al final. Es un efecto del proveedor y DSH lo sufre
  igual (§1, «salvo unos 122 a 146 tokens»).

### 9.2 Qué se implementó

| ítem | qué | dónde |
|---|---|---|
| F1 · B1 | `readFailure`: el `ReadFailed` sin error de cuerpo devuelve el error de la conexión (o `ReadFailed`), nunca `.?`. Esc, steering y plazo con el stream a medias ya no hacen panic (antes: 2/2) | `httpclient.zig` |
| A1 · T13 | El FormatError guarda `timestamp`, `model` y `effort`. El cierre conversacional guarda además `cost`, `cache_write_tokens`, `usage_missing` y `response{id,model,created,usage}` | `litellm.zig`, `app.zig` |
| A2 · T5/T12 | Ledger auxiliar (`aux_calls`, columna `sessions.aux_usage` sin subir `user_version`): los resúmenes de `/compact` entran al badge, a `/usage` y a `-c`; las llamadas cortadas con Esc o steering quedan como «abortadas», sin tokens inventados | `app.zig`, `session_history.zig` |
| A3 · T14 | Modelo y effort por llamada (`extra.model`, `extra.effort`). El medidor separa un cambio de modelo o de effort de una expiración | `litellm.zig`, `cache_meter.zig` |
| A4 | Guardián del prefijo: cada request es extensión byte a byte del anterior (bytes crudos de cada mensaje y de `tools`). Integration: tools paralelas, cierre y turno nuevo. E2E en el binario: tools paralelas, charla, `/thinking` apagado, `/effort`, Esc en vuelo y `-c` | `cache_meter_test.zig` (integration y e2e) |
| B1 · T1/T2/T10 | `formatCacheHitPercent` de DSH portado (`hitPercentText`): half-up, nunca 100% con un hit parcial, decimales solo cuando hacen falta. Lo usan el badge, `/usage` y la línea del turno. `1000k` → `1M` | `cache_meter.zig`, `render.zig` |
| B2 · T3 | La línea del turno suma todas sus llamadas, como el `TurnUsagePanel` de DSH: `19s (↑1.2k new · 20k cached 94.3% ↓80)`. La etiqueta en vivo usa M (`↑12.1M`, no `↑12115k`) | `app.zig`, `activity_status.zig` |
| B3 · T4 | Escrituras de cache leídas en el dialecto chat y en Anthropic Messages, con banda `write` propia en el badge, `/usage` y la línea del turno | `usage_tokens.zig`, `render.zig` |
| B4 · T7/T8 | `usage_missing`: los ceros no entran al hit, a «last call» ni al ctx. El SSE toma `choices[].usage` (Kimi) como respaldo | `litellm.zig`, `sse_stream.zig` |
| B5 · T6 | `-c` cuenta llamadas facturadas (y resúmenes), no mensajes assistant, y restaura el costo del cierre conversacional | `app.zig` |
| B6 · T9 | Badge angosto: `hit 80% · out 800 · ctx 21%` antes de soltar el hit (contrato #42) | `render.zig` |
| B7 · T11 | `/usage`: serie ponderada por tokens, `uncached/call`, `summary ×N`, llamadas sin usage, abortadas y las 5 llamadas frías más caras con idle y motivo (expirado, cambio de effort o de modelo, compactación, proveedor) | `app.zig`, `usage_series.zig`, `cache_meter.zig` |
| B8 · T15 | `/effort` en z.ai avisa «sin cache» solo si cruza de partición (low/medium/off); `high`↔`max`↔`auto` dicen «mismo cache que el anterior». Sin medición del proveedor se avisa como siempre | `app.zig`, `cache_meter.zig` |
| B9 · B3 | Docs: `CONTRATO_CACHE_TOKENS.md` y `PORT_CACHE_HIT_DSH.md` §2.3, §2.5 y §11.4 | docs |
| C1 | `model.replay_reasoning: false` o `THRIFTY_REPLAY_REASONING=0`: no reenvía el razonamiento. Default sin cambio. **No usar en DeepSeek** (§9.1) | `litellm.zig`, `models.zig` |
| C3 | Sin código: el tope de 10k chars vive en el `observation_template` del `mini.yaml`. Para el experimento basta con bajar `10000` y `5000` en esa plantilla | config |
| C4 | Antes de cada request: si desde la última llamada pasó más que la expiración medida de la ruta (z.ai 15 min, Anthropic 5 min) y el prompt pesa ≥10k, se avisa que el cache probablemente expiró | `app.zig` |
| D2 | El cierre conversacional reenvía su `reasoning_content` (era lo único del historial que no viajaba literal). `repairMessage` (mojibake) reescribe el historial solo en la ruta zai; la pantalla repara aparte | `app.zig` |
| E1 | `THRIFTY_CACHE_TTL=1h`: los puntos de cache piden `ttl: "1h"`. Es opt-in: verificarlo por cliproxy requiere una llamada en vivo a Claude, que no está autorizada | `cache_control.zig`, `litellm.zig` |
| E2 | Tercer punto de cache cuando un paso agrega más de 18 bloques (10 o más tools paralelas), en la cola del request anterior | `cache_control.zig` |
| F2 · B2 | muse-wonder (las 4 variantes) queda en la ventana observada de 262 144. Y en general: si el proveedor rechaza por tamaño, la TUI toma el límite del texto del error (o lo que se mandaba) como ventana efectiva y la compactación automática corre antes del próximo overflow (sin esto, el contrato vio 2 overflows; con esto, 1) | `model_registry.zig`, `context_windows.zig`, `app.zig` |
| F3 · T16 | La entrega por COMPLETE_TASK ya no copia el costo ni el uso del paso | `app.zig` |

### 9.3 Mediciones en vivo después de implementar

Todas con el binario nuevo en un PTY, sesiones en un directorio aparte (no
tocan el historial del usuario).

**D3 · Thrifty + DeepSeek (`deepseek-v4-flash`)**

- Sesión de 29 llamadas sobre una copia del módulo de compactación (prompts
  de 1k a 71k), 5 turnos:

  | turno | línea del turno |
  |---|---|
  | 1 (leer los archivos uno por uno) | `102s (↑26k new · 332k cached 92.6% ↓5.7k)` |
  | 2 | `175s (↑1.3k new · 299k cached 99.6% ↓26k)` |
  | 3 | `11s (↑1.3k new · 119k cached 98.9% ↓1.4k)` |
  | 4 | `50s (↑1.8k new · 127k cached 98.6% ↓7.6k)` |
  | 5 | `2s (↑190 new · 70k cached 99.7% ↓56)` |

  - Hit de la sesión: 96.81%, con el arranque en frío y ~25k tokens de
    salidas de `cat` que llegan nuevas.
  - En los 11 pares con salida previa de 300 tokens o más, el cache se
    extendió en los 11 y cubrió entre el 87% y el 99.9% de esa salida. Es lo
    mismo que hace DSH (§1).
  - Los 4 pares que quedan por debajo del prompt anterior siguen a salidas de
    70 a 145 tokens. DeepSeek cachea en bloques de 64 y suelta los últimos
    ~20–90 tokens generados: es granularidad del proveedor, no un corte del
    prefijo.
- El 99.5% de sesión de DSH sale de contextos de ~255k tokens. A esta
  escala, los turnos ya caen entre 98.6% y 99.7%.

**C1 · `THRIFTY_REPLAY_REASONING=0` en GLM (A/B 2×2, tarea de bugs + test)**

| brazo | uncached total | uncached/llamada (sin la 1.ª) | tests al final |
|---|---|---|---|
| con replay (default) | 5 262 / 3 465 | 680 / 326 | OK / OK |
| sin replay | 3 715 / 2 879 | 422 / 282 | OK / OK |

El uncached baja ~24% sin pérdida de calidad visible en esta tarea. Queda
opt-in, y prohibido en DeepSeek.

**C2 · Keep-alive en GLM: NO VALIDADO, no se construye**

Seis sesiones de ~12.4k tokens con sonda a los ~1 830 s:

| brazo | pings (resultado) | sonda |
|---|---|---|
| sin ping (×2) | — | 0 cacheado |
| ping cada 600 s (×2) | 602 s ✓, 1 201 s ✓ | 0 cacheado (634 s después de un ping que pegó) |
| ping cada 300 s (×2) | 302 ✓, 603 ✓, 902 ✓, 1 202 ✓, **1 502 ✗** | ✓, pero solo porque el ping fallido de 1 502 s recreó la entrada |

La entrada de z.ai vive unos 20–25 min desde su creación, y pegarle no la
extiende. Un ping solo paga para recrearla, cosa que el próximo request real
ya hace. Esto también confirma que el aviso de C4 (idle desde la última
llamada) mide lo correcto: cada llamada crea la entrada de su propio
prefijo.

**C3 · Tope de observación 4k vs 10k en GLM (A/B 2×2, tarea de leer código)**

| tope | llamadas | uncached total |
|---|---|---|
| 10k | 18 / 18 | 43 496 / 50 020 |
| 4k | 17 / 39 | 39 243 / 44 611 |

El uncached baja ~10% en promedio, pero una corrida necesitó más del doble
de vueltas por el truncado. Se deja como palanca de config (§9.2), sin
cambiar el default.

### 9.4 Contratos

- Nuevos:
  - `stream-abort` (unit 3, integration 2, e2e 1). Se verificó que fallan
    sin el fix, con el panic.
  - `cache-meter` (unit 32, integration 7, e2e 2). El de overflow se
    verificó en rojo: sin el aprendizaje de la ventana hay 2 overflows en
    vez de 1.
- Cambiados con autorización: la entrada #42 (badge angosto y `1.2M`).
- Suites:
  - integration 39/39 archivos;
  - e2e 37/37 archivos contra el binario nuevo;
  - unit completa: `zig build test:unit` 199/199 pasos;
  - y una segunda corrida de los e2e relacionados contra el binario final:
    `cache-meter`, `stream-abort`, `usage-cache`, `tui-sessions`, `compact`,
    `tui-thinking` y `tui-live-steps`.
- Durante la ejecución, otra sesión de Claude (`04c427a8`, pool keep-alive
  HTTP y latencia) editó el mismo árbol en paralelo (`httpclient.zig`,
  `litellm.zig`, `providers.zig`, `app.zig`, contratos `tui-latency`). Sus
  cambios conviven con estos. Los números de las suites incluyen su trabajo
  en curso.

### 9.5 No hecho, y por qué

- **D1, transporte DeepSeek Messages:** innecesario según §9.1.
- **FormatError que conserva el turno del assistant** (D2, baja prioridad):
  toca contratos del arnés; no se tocó.
- **Conservar la salida parcial al abortar** (D2, opcional): no se hizo.
- **E1 en vivo:** `ttl: "1h"` queda opt-in hasta verificar que cliproxy lo
  acepta (necesita una llamada a Claude).
