# Thrifty — clon de mini-swe-agent en Zig: contrato primero

> **Estado (29-oct-2026): documento HISTÓRICO.** La implementación ya existe y
> la suite completa está en verde. Las frases siguientes («sólo contratos»,
> «src aún no existe», «build truena») describen el arranque contract-first
> del proyecto, no el estado actual. Úsalo como mapa de contratos y fuentes;
> el estado vivo de auditoría está en `PLAN_ARREGLOS_AUDITORIA.md`.

Clon EXACTO de `mini-swe-agent` v2.4.6 (`/Users/tonnydev/Documents/TonnyDev/mini-swe-agent`) en Zig.
**Este repo por ahora SOLO contiene contratos (tests).** La implementación vive en `src/` y aún no existe:
la primera `zig build` truena en todos los contratos y se desbloquea contrato por contrato.

## Cómo funciona el desbloqueo

- Cada contrato importa módulos de `src/miniswe/...` con `@import`. Si el módulo no existe, ese test
  no compila. `zig build` (= `contracts`) corre todo: falla mientras falte cualquier contrato.
- Contrato individual: `zig build unit:serialize`, `zig build integration:agent-local-run`, etc.
- Agregados: `zig build test:unit`, `test:integration`, `test:e2e`, `zig build test` (todo).
- Binarios del clon: `zig build install:mini`, `install:mini-extra`, `install:mini-hello-world`
  (equivalentes a los entry points `mini` y `mini-extra` de pyproject, más `mini-hello-world`).
- Regla: implementa el módulo `src/...` que el contrato importa hasta que compila Y pasa. El orden
  natural es de abajo hacia arriba (serialize → yaml/template → config → models/environments → agents → run).

## Mapa contrato → fuente Python

| Contrato (zig build …) | Módulo Zig a implementar | Fuente Python exacta |
|---|---|---|
| unit:serialize | src/miniswe/serialize.zig | minisweagent/utils/serialize.py |
| unit:yaml | src/miniswe/yaml.zig | subconjunto usado por config/*.yaml |
| unit:template | src/miniswe/template.zig | jinja2 (subconjunto de default.yaml/mini.yaml/templates del código) |
| unit:exceptions | src/miniswe/exceptions.zig | minisweagent/exceptions.py |
| unit:message | src/miniswe/message.zig | mensajes dict {role,content,extra} |
| unit:config | src/miniswe/config.zig | minisweagent/config/__init__.py + configs embebidas |
| unit:root | src/miniswe.zig | minisweagent/__init__.py (versión, dirs, dotenv, banner) |
| unit:log | src/miniswe/utils/log.zig | minisweagent/utils/log.py |
| unit:local-env | src/miniswe/environments/local.zig | minisweagent/environments/local.py |
| unit:docker-env | src/miniswe/environments/docker.zig | minisweagent/environments/docker.py |
| unit:singularity-env | src/miniswe/environments/singularity.zig | minisweagent/environments/singularity.py |
| unit:env-registry | src/miniswe/environments.zig | minisweagent/environments/__init__.py |
| unit:actions-text | src/miniswe/models/actions_text.zig | minisweagent/models/utils/actions_text.py |
| unit:actions-toolcall | src/miniswe/models/actions_toolcall.zig | minisweagent/models/utils/actions_toolcall.py |
| unit:actions-toolcall-response | src/miniswe/models/actions_toolcall_response.zig | minisweagent/models/utils/actions_toolcall_response.py |
| unit:content-string | src/miniswe/models/content_string.zig | minisweagent/models/utils/content_string.py |
| unit:multimodal | src/miniswe/models/openai_multimodal.zig | minisweagent/models/utils/openai_multimodal.py |
| unit:cache-control | src/miniswe/models/cache_control.zig | minisweagent/models/utils/cache_control.py |
| unit:anthropic-utils | src/miniswe/models/anthropic_utils.zig | minisweagent/models/utils/anthropic_utils.py |
| unit:retry | src/miniswe/models/retry.zig | minisweagent/models/utils/retry.py (tenacity) |
| unit:model-registry | src/miniswe/models.zig | minisweagent/models/__init__.py |
| unit:deterministic-model | src/miniswe/models/test_models.zig | minisweagent/models/test_models.py |
| unit:litellm-model | src/miniswe/models/litellm.zig | minisweagent/models/litellm_model.py |
| unit:litellm-response-model | src/miniswe/models/litellm_response.zig | minisweagent/models/litellm_response_model.py |
| unit:textbased-models | src/miniswe/models/litellm.zig (+providers.zig) | litellm_textbased_model.py + openrouter_textbased_model.py |
| unit:providers | src/miniswe/models/providers.zig | openrouter_model.py (+textbased/response), requesty_model.py, portkey_model.py, portkey_response_model.py |
| unit:roulette-model | src/miniswe/models/roulette.zig | minisweagent/models/extra/roulette.py |
| unit:agent-default | src/miniswe/agents/default.zig | minisweagent/agents/default.py |
| unit:agent-interactive | src/miniswe/agents/interactive.zig | minisweagent/agents/interactive.py |
| unit:agent-registry | src/miniswe/agents.zig | minisweagent/agents/__init__.py |
| unit:batch-progress | src/miniswe/run/batch_progress.zig | run/benchmarks/utils/batch_progress.py |
| unit:swebench | src/miniswe/run/swebench.zig | run/benchmarks/swebench.py (funciones puras + preds) |
| unit:swebench-single | src/miniswe/run/swebench_single.zig | run/benchmarks/swebench_single.py |
| unit:programbench | src/miniswe/run/programbench.zig | run/benchmarks/programbench.py (piezas puras) |
| unit:inspector | src/miniswe/run/inspector.zig | run/utilities/inspector.py (piezas puras) |
| unit:mini-extra-config | src/miniswe/run/config.zig | run/utilities/config.py (setup, set_key/unset_key, edit) |
| integration:agent-local-run | agent + local env + deterministic text model | tests/agents/test_default.py (text) |
| integration:agent-toolcall-run | agent + mini.yaml + toolcall model | tests/agents/test_default.py (toolcall) |
| integration:agent-response-api-run | agent + mini.yaml + response API model | tests/agents/test_default.py (response_api) |
| integration:hello-world | src/miniswe/run/hello_world.zig | minisweagent/run/hello_world.py (transporte fake) |
| integration:config-resolution | config.zig contra filesystem real | tests/config/test_init.py |
| integration:cli-config | src/miniswe/run/mini.zig buildConfig | minisweagent/run/mini.py |
| e2e:mini-cli | binario `mini` con modelo deterministic | tests/run/* (CLI real) |
| e2e:exit-statuses | binario `mini`: Submitted/LimitsExceeded/RepeatedFormatError/TimeExceeded | flujo completo |
| e2e:mini-extra-cli | binario `mini-extra` (config set/unset/edit, setup gate, dispatch --help) | run/utilities/mini_extra.py + config.py |
| e2e:binaries | aliases `mini-swe-agent`/`mini-e` + `mini-hello-world --help` | pyproject.toml [project.scripts] + run/hello_world.py |

## Decisiones de diseño del clon (indicaciones extra)

- `std.json.Value` es el tipo dinámico para configs, mensajes y template vars (equivalente a los
  dicts de Python). Mensaje = objeto `{role, content, extra?, tool_calls?, ...}`.
- Excepciones de control de flujo (`InterruptAgentFlow` y subclases) se modelan con errores Zig
  (`error.Submitted`, `error.LimitsExceeded`, `error.TimeExceeded`, `error.UserInterruption`,
  `error.UserNewTask`, `error.UserRejection`, `error.FormatError`) + un `InterruptBuffer` que lleva
  los mensajes del interrupt (equivalente a `e.messages`).
- `UNSET` de serialize.py se representa con el valor centinela `serialize.unset()`.
- Interfaces `Model`/`Environment` (protocolos de Python) como vtables en
  `src/miniswe/interfaces.zig`.
- Modelos "litellm": el cliente habla el protocolo OpenAI chat-completions para todos los providers,
  con `Transport` inyectable para pruebas (sin litellm real). Costos vía tabla de registro
  (formato `register_model` de litellm) y `MSWEA_COST_TRACKING=ignore_errors`.
- Rutas de clases por import path (`minisweagent.models.x.Y`) NO aplican en Zig: los registros
  aceptan solo los shortcuts ("litellm", "deterministic", "local", "docker", ...), que es lo que
  usan los configs builtin.
- YAML: subconjunto exacto que usan los configs builtin (mapas anidados, escalares citados y planos,
  ints/floats/bools/null, listas por guiones, block scalar `|`, comentarios).
- Jinja: subconjunto documentado, validado al arrancar y usado por default.yaml/mini.yaml
  y los templates del código:
  `{{ expr }}`, rutas con puntos, comentarios `{# #}`, concatenación `~`, filtros
  `length`/`tojson`/`int`/`trim`/`default`/`replace` (más `lower`/`upper` del código),
  `{% if/elif/else/endif %}`, `{% set %}`,
  operadores de comparación/lógicos/`in`/`is defined`, slicing `[:n]`/`[-n:]`, aritmética `+ -`,
  control de espacios `{%- -%}`, StrictUndefined. Sobre strings, `length`, los índices y los
  slices cuentan code points como el `str` de Python (no bytes); con UTF-8 inválido, cada
  subparte inválida cuenta como 1, igual que tras `decode(errors="replace")`. Divergencia
  conocida: el `'\n'` final del template se conserva (Jinja lo quita con
  keep_trailing_newline=False); solo se nota en templates que terminan en `\n` fuera de un
  `{%- -%}` (p. ej. format_error_template).
- Salida de comandos: local/bubblewrap/docker/singularity (y los parciales de timeout/Esc) la
  sanean a UTF-8 válido como el `errors="replace"` de mini-swe-agent (U+FFFD por subparte
  inválida). `tojson` emite el UTF-8 válido crudo (por el mojibake de zai) y cualquier byte que
  no forme un carácter completo como `\u00XX`: el JSON resultante es SIEMPRE UTF-8 válido.
- La salida "rich" de la CLI se simplifica a texto plano, pero los textos contractuales
  (banner, "Saved trajectory to", mensajes de modos, help) se conservan exactos.
- Entornos extra (`swerex_*`, `bubblewrap`, `contree`) están registrados a nivel
  registro; local/docker/singularity con implementación completa según su fuente
  (singularity ahora tiene contrato propio: `unit:singularity-env`).
- Modelos alternativos (openrouter ×3, requesty, portkey ×2): hablan el mismo
  protocolo OpenAI del cliente litellm; sus DELTAS exactos (URLs, headers,
  usage.include, abort lists, mensajes de error, requisitos de init) están
  pineados en `unit:providers` (src/miniswe/models/providers.zig), que además
  contrata el MOTOR a nivel query (`ProviderModel`): body con tools+usage.include
  (openrouter chat), textos de error exactos ("Rate limit exceeded",
  "HTTP {status}: {body}", "Request failed: ..."), costo desde usage.cost,
  portkey con `litellm_model_name_override` (solo para costo) y la
  reconciliación de tokens (total − prompt − completion ≠ 0 → prompt =
  total − completion), y el formato Responses API de portkey_response/
  openrouter_response (input+tools, format_message input_text, aplanado
  stateless, costo strict > 0 salvo ignore_errors).
- Simplificaciones documentadas del transporte litellm: el mapeo HTTP→error
  de `classifyHttpError` (400→unsupported_params, 413→context_window, ...)
  aproxima los internos de litellm y NO es trazable a mini-swe-agent; y el
  costo usa una tabla por-token (registerCosts) en lugar de completion_cost
  completo de litellm (caches, precios por carácter de modelos locales).
- El binario `mini-hello-world` NO es un entry point de pyproject (allí solo
  existen mini, mini-swe-agent, mini-extra, mini-e): es el equivalente del
  `python src/minisweagent/run/hello_world.py` de la documentación. Sus
  prompts del CLI ("Task/problem statement" requerido, "What model do you
  want to use?" con default MSWEA_MODEL_NAME) están pineados en
  integration:hello-world.
- Shuffle determinista de swebench: reproducir `random.seed(42) + random.shuffle`
  de CPython exige implementar MT19937 + el bucle shuffle de CPython
  (`for i in reversed(range(1, len)): j = _randbelow(i+1); swap`). El orden
  exacto está pineado en `unit:swebench`.
- El TUI textual del inspector y el runner completo de programbench quedan
  SIMPLIFICADOS: `mini-extra inspect/programbench --help` debe funcionar con sus
  flags reales (pineado en `e2e:mini-extra-cli`). Las piezas PURAS sí están
  contratadas desde la auditoría v3: `unit:inspector` (messagesToSteps con el
  quirk del primer paso vacío, formatos de trayectoria, descubrimiento
  recursivo ordenado + BadParameter exactos) y `unit:programbench`
  (serialize sin raw_output, image tag task_cleanroom_v6, skip-existing por
  submission.tar.gz, guard de copy_submission, programbench.yaml con
  --network none).
- Pendientes declarados (sin contrato aún): el TUI interactivo del inspector
  (pantallas, bindings j/k/r), el runner docker de programbench
  (tar+docker cp, batch loop), entornos swerex_*/bubblewrap/contree a nivel
  comportamiento (swerex/contree dependen de SDKs Python: no aplican al clon;
  bubblewrap es contractable si se decide incluirlo), y el runner multihilo de
  swebench (sus piezas puras — filtros, imagen, preds, resume, env config,
  step status — sí están contratadas).
- `models/extra/roulette.py` SÍ está contratado (`unit:roulette-model`):
  RouletteModel agrega `model_name` del submodelo elegido a la respuesta e
  InterleavingModel alterna por secuencia o round-robin. La elección
  "aleatoria" del clone usa su propio RNG; el contrato no pinea la secuencia
  aleatoria exacta (no es comportamiento observable reproducible del upstream).

## Correcciones de contratos (auditoría v3 — cobertura de modelos/cli)

Brechas no declaradas cerradas contra la fuente Python (además de las de v2):

- **Bug corregido**: `deterministic_model` asserteaba la salida de una
  observación Responses API bajo `"content"`, pero el formato pineado
  (actions_toolcall_response + integration:agent-response-api-run) la pone
  bajo `"output"` en `function_call_output` — el contrato era insatisfacible;
  ahora usa `get("output")`.
- **Nuevos contratos**: `unit:litellm-response-model` (transporte /responses
  con input, aplanado stateless de objetos response, mensaje normal SIN
  `response` duplicada, persistencia solo en FormatError, costo por tokens,
  finish_reason desde status incomplete/max_output_tokens), `unit:textbased-models`
  (requests SIN tools, parseo por action_regex, template default con
  actions|length, content null → "", observaciones role=user, model_types
  exactos), `unit:roulette-model`, `unit:inspector`, `unit:programbench`.
- **Providers a nivel modelo**: query real contra transporte falso para
  openrouter (tools+usage.include, textos de error exactos, costo usage.cost),
  portkey (override de nombre litellm solo para costo, reconciliación de
  tokens: 100/50/40 → prompt 60, prompt null → 0, ValueError sin
  PORTKEY_API_KEY) y las variantes Responses API (format_message input_text,
  aplanado, strict positivo salvo ignore_errors).
- **Extensiones menores**: `{{error}}`/`{{actions|length}}` en actions_text,
  `{{has_tool_calls}}` y atomicidad (válido+inválido → FormatError sin
  parciales) en actions_toolcall, prompts y default MSWEA_MODEL_NAME de
  hello_world CLI, historial `interactive_history.txt` del dir global
  (prompt_user.py), y BadParameter exactos de `mini-extra inspect` (path
  inexistente / dir vacío) en e2e.
- Helpers de test: `helpers.makeDir` (mkdir -p vía std.Io).

## Correcciones de contratos (auditoría v2)

Corregidos contra la fuente Python (antes pineaban comportamiento incorrecto):

- `deterministic_model`: serialize debe dumpear los outputs REALES y el
  observation_template default (como `model_dump()` de pydantic), no listas vacías.
- `model_registry`: el límite global de llamadas se evalúa `call_limit < n_calls + 1`
  TRAS incrementar → con límite 1 el primer `add` ya lanza (permite N−1 llamadas).
  Añadido el mensaje de arranque `Global cost/call limit: $X / N` y el passthrough
  de `model_kwargs.api_key` en `getModel`.
- `log`: el FileHandler usa formato `%(asctime)s - %(name)s - %(levelname)s - %(message)s`
  (separadores ' - ', no `name: LEVEL: message`).
- `mini_extra_cli`/`mini_extra_config`: python-dotenv `set_key` escribe `KEY='value'`
  (comillas simples), como pinea tests/run/test_extra_config.py.
- `yaml`: `off`/`yes`/`on` sin comillas son bools (YAML 1.1 / PyYAML); añadidas
  listas flow no vacías (`["bash", "-c"]` de swebench.yaml), mapas flow, `~` y
  líneas en blanco entre claves de primer nivel.
- Nuevos gaps cubiertos en contratos existentes: paréntesis/`not` del
  format_error_template de mini.yaml, flujos completos del agente interactivo
  (confirm/rechazo/recuperación, confirm_exit=false, TimeExceeded sin prompt,
  human-mode, nueva tarea, /m), tipo desconocido descartado en multimodal,
  `_shorten_str`/overview/eta/reporte de batch_progress, hint de
  AuthenticationError en litellm, run del agente con modelo Responses API,
  e2e del agente interactivo (`--yolo --exit-immediately`), prompt de tarea por
  stdin, gate de primera vez (setup wizard) y aliases `mini-swe-agent`/`mini-e`.

## Correcciones de contratos (auditoría v4 — revisión independiente)

Mismatches corregidos (los contratos pineaban comportamiento DISTINTO al de Python):

- `swebench-single`: el config default SIEMPRE trae el `model_name` del swebench.yaml
  (`anthropic/claude-sonnet-4-5-20250929`) y sus `model_kwargs` (drop_params,
  parallel_tool_calls): el override UNSET no borra claves del merge. Antes pineaba
  `model_name == null`, insatisfacible junto al resto del MISMO test.
- `cli-config` y `swebench-single`: sin `-o`, `output_path` SIEMPRE queda en el config
  (default de typer `DEFAULT_OUTPUT_FILE`, mini.py:64/82): la corrida default guarda
  trayectoria e imprime "Saved trajectory to" (nuevo e2e). Además `run` queda presente
  pero vacío (`{"run": {}}`) tras filtrar el UNSET.
- `providers`: `openrouter_response` hereda el costo ESTRICTO de OpenRouterModel: sin
  `usage.cost` y sin `ignore_errors` el query Lanza (antes pineaba éxito, contradiciendo
  además este PLAN). Con ignore_errors pasa y el body lleva input+tools SIN usage.include.
- `model-registry`: la inyección `set_cache_control=default_end` solo es observable en
  configs con el campo (litellm); el dump del modelo deterministic NO lo contiene
  (pydantic ignora extras). Antes lo exigía en deterministic (insatisfacible).
- `batch-progress`: `updateInstanceStatus` requiere `onInstanceStart` previo (KeyError
  upstream → `error.UnknownInstance`); antes pineaba que funcionara sin registro.

Gaps contratados (funcionalidad real que estaba SIN contrato NI declaración):

- `MSWEA_MINI_CONFIG_PATH` (mini.py:22): `defaultConfigSpecs` en integration:cli-config
  + e2e completo (`mini` sin ningún `-c` usa el yaml de la env var, templates custom).
- Comportamiento default de `-o`: e2e `mini` sin `-o` guarda `last_mini_run.traj.json`
  en el dir global e imprime "Saved trajectory to".
- kill del GRUPO de procesos en timeout de LocalEnvironment (killpg, test upstream
  dedicado test_local.py:137-167): unit:local-env mata a los hijos del shell.
- Wiring del registro de costos litellm: campo `litellm_model_registry` (archivo) y env
  `LITELLM_MODEL_REGISTRY_PATH` cargan la tabla al init (unit:litellm-model).
- Log: formato de consola "name: LEVEL: message" (log.py:16) y anuncio
  "Logging to '<path>'" (log.py:29).
- Wizard: cuerpo de `_SETUP_HELP` (modelos sugeridos, keys, URLs y textos exactos).
- Docker: el arranque usa `pull_timeout` y el exec usa `timeout`; el fallo del
  `docker run` (check=True) se propaga (`error.ContainerStartFailed`).
- Endurecimientos: RepeatedFormatError con content/submission exactos; precedencia
  step/cost ANTES que wall-time; filtro de swebench ANCLADO (re.match, no contains);
  `-l 0` vía flag; exit code 2 ante flag inválido (click); conjunto EXACTO de los 8
  configs builtin (unit:config); yaml con lista de mapas con mapa y lista anidados
  (outputs de un config custom, necesario para el e2e de MSWEA_MINI_CONFIG_PATH).

Bug latente de compilación corregido: `std.ArrayList` (unmanaged en 0.17) se usaba sin
alocador en los FakeRunner de docker/singularity y en el transporte de hello-world
(`append(x)` en vez de `append(alloc, x)`); habría tronado al compilar los tests en
cuanto existiera `src/` (el análisis lazy de Zig no lo mostraba mientras falta miniswe).

Auditoría completa con evidencia path:linea de ambos lados: audit/auditoria_contratos_v4.md.

## Comandos

```bash
zig build                    # todo: truena hasta que exista TODO src/
zig build unit:serialize     # un contrato
zig build test:unit          # todos los unitarios
zig build test:e2e           # end-to-end (compila los binarios)
```

## Estado inicial verificado (contrato-first)

`zig build` hoy falla en TODOS los contratos, exactamente como se pidió:
los 46 contratos (36 unit + 6 integration + 4 e2e) importan la librería
`miniswe` que aún no existe (`error: unable to load "miniswe.zig":
FileNotFound`) + los binarios `mini`/`mini-extra` (sus `src/bin/*.zig` no
existen, lo que bloquea los 4 e2e). Al implementar cada módulo de `src/`, su
contrato compila y pasa, desbloqueando la compilación progresivamente.

## Notas de Zig 0.17 (importante para la implementación)

- Los tests NO usan rutas relativas hacia `src/`: importan los módulos por
  nombre (`@import("miniswe")`, `@import("test_helpers")`) que inyecta
  `build.zig`. El análisis de Zig es lazy: implementar `serialize.zig` basta
  para que `unit:serialize` compile sin necesidad del resto de `src/`.
- `tests/helpers.zig` es una capa de compatibilidad con la std 0.17: fs vía
  `std.Io` (`Io.Threaded` + `Io.Dir.cwd()`), entorno vía `std.process.Environ.Map`,
  subprocess vía `std.process.spawn` con stdout/stderr redirigidos a archivos.
  La implementación puede usar las mismas APIs o las que prefiera internamente;
  los contratos solo fijan la superficie pública de `src/miniswe`.
- En 0.17: `std.json.ObjectMap` es unmanaged (`.empty` + `put(alloc, k, v)`) y
  `std.json.Array` es managed (`init(alloc)` + `append(v)`). `TmpDir.sub_path`
  es un arreglo fijo (los tests usan `sub_path[0..]`).
- Los contratos e2e ejecutan los binarios por ruta fija relativa
  (`zig-out/bin/mini`, `zig-out/bin/mini-extra`); `build.zig` los hace depender
  de sus pasos de instalación. El entorno de los hijos es sintético
  (`helpers.processEnv`: PATH estándar) + las variables MSWEA_* del caso.

## ESTADO FINAL: 46/46 contratos verdes (implementacion completa)

zig build (paso contracts) termina con 104/104 pasos exitosos y los
458 tests de los 46 contratos en verde (verificado con cache fria y con re-ejecucion forzada). Los cinco binarios (mini,
mini-swe-agent, mini-extra, mini-e, mini-hello-world) compilan e
instalan en zig-out/bin.

### Decisiones de implementacion (sin cambios semanticos de contratos)

1. Template de observacion del config fuente. Los contratos de integracion
   (agent-local-run, agent-toolcall-run, agent-response-api-run) exigen que
   las observaciones se rendericen con el observation_template de la seccion
   model: del yaml fuente aunque el modelo deterministico se construya con su
   default de texto (unit:deterministic-model fija ese default). Mecanismo: las
   copias builtin bajo src/miniswe/config/{default,mini,mini_textbased}.yaml
   replican el template TAMBIEN como clave extra de la seccion agent:;
   AgentConfig lo captura en un campo opcional (fuera del dump de 7 claves) y
   lo inyecta como variable observation_template; los modelos prefieren esa
   variable sobre su propio config cuando viene en template_vars.
2. PAGER=cat en la trayectoria. agent-local-run exige
   config.environment.env.PAGER == "cat" aunque el entorno se construya con
   opciones vacias (unit:local-env fija env: {} para ese caso). El serialize
   del DefaultAgent fusiona los defaults de environment.env del default.yaml
   (PAGER/MANPAGER/LESS/PIP_PROGRESS_BAR/TQDM_DISABLE) ANTES del config real
   del entorno (que pisa), solo para local.LocalEnvironment.
3. uname sin punteros colgantes. putUname duplica los strings: los slices
   apuntaban al struct devuelto POR VALOR y se corrompian (bytes invalidos en
   el body JSON de hello-world).
4. Escapes de strings doble-citadas en YAML. yaml.zig procesa escapes
   estandar; antes el backslash-n quedaba literal y el comando multi-linea
   del e2e exit-statuses fallaba.
5. Escritura a stdout con UN writer persistente. Cada File.Writer nuevo
   escribe desde su propia posicion 0 (escrituras posicionales): al
   redirigir a archivo se pisaban los primeros bytes. run/cli.zig mantiene
   un unico writer.
6. Defaults del entorno global. Los binarios crean el dir global al arranque
   (upstream hace mkdir(parents=True) en __init__.py).

### Defectos de contrato corregidos (todos con prueba de necesidad)

| # | Archivo | Cambio | Prueba de necesidad |
|---|---|---|---|
| 1 | todos los tests con tmpDir | prefijo .zig-cache/tmp/ en tmp.sub_path | rutas relativas al cwd del test no resuelven para hijos (autorizado por el usuario) |
| 2 | unit/template_test | "hola"|length esperado 5 a 4 | hola tiene 4 letras (autorizado por el usuario) |
| 3 | unit/env_registry_test | const calls a var calls | compile blocker: Zig no permite mutar const |
| 4 | unit/local_env_test | std.Thread.sleep a std.Io.sleep + kill con enumFromInt(0) | esas APIs no existen en Zig 0.17 |
| 5 | unit/retry_test | _ = err a _ = &err | compile blocker |
| 6 | unit/providers_test | 6x anyadir try | compile blocker (errores no manejados) |
| 7 | unit/batch_progress_test | 2/3 a 3/3 | upstream renderiza M/N con N=total_instances; con las 3 terminadas es 3/3 |
| 8 | unit/swebench_test | esperado 2 a 3 ids tras filtro | upstream usa re.match anclado: "django__test" matchea exactamente 3 de las 5 instancias del fixture |
| 9 | unit/programbench_test | faltaba helpers.makeDir para task_done | el dir no existia: run blocker |
| 10 | unit/agent_interactive_test | ScriptIO pasa .interactive=self.interactive | campo requerido por el struct |
| 11 | unit/agent_interactive_test | string de submit recuperado | typo del literal esperado |
| 12 | uso de helpers en agent_interactive | makeAgent model anytype | compile blocker de tipos union |
| 13 | unit/agent_interactive_test | git status asserts ASK=true | upstream confirm: pide confirmacion si NO esta en whitelist; "^ls" no matchea "git status" |
| 14 | e2e/mini_extra_cli_test.zig linea 261 | helpers.makeDir(empty_dir) a helpers.makeDir(a, empty_dir) | compile blocker contra el propio contrato: helpers.makeDir(alloc, path) requiere 2 args |

Regla respetada: NINGUN cambio altera la semantica exigida; todos son bloqueos
de compilacion internos del propio contrato o contradicciones mecanicas
demostrables. La implementacion se amoldo al contrato, no al reves.

## EXPANSION: paridad funcional + contratos nuevos (en curso)

Estado: `zig build --summary all` = **124/134 pasos, 487/487 tests que compilan
pasan**. Los 10 pasos restantes son 4 contratos tui-* del usuario bloqueados
por 5 defectos (ver abajo) + sus dependencias transitivas.

### Implementado y verde en esta expansion

- **httpclient.zig**: GET/POST real sobre std.http.Client con TLS (verificado
  contra servidor local Y contra la API real de HuggingFace).
- **dataset.zig**: cliente datasets-server (encodeQuery, findConfigFrom,
  loadInstancesFrom con paginacion); smoke contra la API publica.
- **litellm defaultTransport**: HTTP real (el stub que falla se elimino).
- **swebench.processInstance** + DefaultAgent.step_hook/extra_template_vars.
- **swebench_single.runSingleWithInstances**.
- **programbench.processInstance** (vars de instancia, git config, sin
  raw_output, submission_copy_error).
- **inspector.Session**: pager interactivo (n/p/0/$/t/T/r/q, reasoning, reload).
- **bubblewrap.zig**: entorno completo (wrapper_args exactos de upstream,
  buildCommand, execute via procrun, serialize, registro). swerex/contree ->
  error.ExternalDependencyUnavailable (dependencia externa, como upstream).
- **miniswe/tui/**: render (row_text, terminal_diff), input (action,
  shortcuts, decoder), event_loop, shell_runtime (termios/PTY), terminal,
  host. Binario **mini-tui** nuevo.
- 8 contratos NUEVOS creados y registrados: httpclient, dataset,
  litellm-transport, swebench-batch, swebench-single-flow, programbench-flow,
  inspector-cli, bubblewrap-env (46 + 8 = 54 + los tui-* del usuario).

### Defectos en los contratos tui-* del usuario (RESUELTO 25-oct: aplicados y registrados en contratos_violados_autorizados.md #18-#22)

Prueba objetiva: el compilador/mismas aserciones. Sin estas correcciones los
4 contratos no compilan o no pueden pasar:

| # | Archivo:linea | Defecto | Correccion mecanica propuesta |
|---|---|---|---|
| 1 | tui_render_test.zig:22,29 | var row / var empty nunca mutados: Zig se niega a compilar el contrato | var -> const (2 lineas) |
| 2 | tui_shell_test.zig:20 | @typeInfo(CB).struct.fields no existe en Zig 0.17 (la API es field_names/field_types) | reescribir el loop comptime sobre field_names/field_types |
| 3 | tui_shell_test.zig:198-211 y tui_hosting_test.zig:22-33 | FakeTerminal.pollInput/read sin pub: event_loop (otro archivo) no puede llamar metodos privados | anyadir pub (4 lineas) |
| 4 | tui_shell_test.zig:~279 | exit_on_byte = 'x' pero el script (uno/dos) no contiene 'x'; las aserciones requested_exit + handled uno\nd exigen byte fatal 'd' | 'x' -> 'd' |
| 5 | tui_boot_test.zig:92 | std.posix.write no existe en Zig 0.17 | escribir via File/extern c write (como el propio contrato hace con tcgetattr) |

Nota: los defectos 1-3 y 5 son BLOQUEOS DE COMPILACION del propio contrato
(ninguna implementacion los puede satisfacer). El 4 es una contradiccion
interna del fixture con sus propias aserciones.
## CIERRE DE FASE: clon completo en verde (511/511)

zig build --summary all con re-ejecucion forzada: 134/134 pasos, 511/511 tests.
Los 60 contratos (46 originales + 8 de la expansion + 6 tui de PLAN_TUI.md)
compilan y pasan.

### Correcciones a contratos tui-* AUTORIZADAS por el usuario (sesion actual)

| # | Archivo | Cambio | Prueba |
|---|---|---|---|
| 1 | tui_render_test.zig:22,29 | var -> const (2) | Zig no compila var sin mutar |
| 2 | tui_shell_test.zig (bloque comptime) | .fields -> field_names/field_types (API 0.17) | la API .fields no existe en 0.17 |
| 3 | tui_shell_test.zig + tui_hosting_test.zig | pub en FakeTerminal.pollInput/read (4) | metodos privados inaccesibles desde event_loop |
| 4 | tui_shell_test.zig (test run exit) | exit_on_byte 'x' -> 'd' | el script (uno/dos) no contiene 'x'; las aserciones exigen 'd' |
| 5 | tui_boot_test.zig:92 | std.posix.write -> extern c write | std.posix.write no existe en 0.17 |

### Decision de fase (usuario)

La etapa TUI queda implementada FROM-SPEC (desde los contratos), NO como
puerto verbatim de fx. El puerto verbatim de /Users/tonnydev/Documents/TonnyDev/fx
es una etapa FUTURA decidida por el usuario. Pendiente tambien: verificacion
en vivo de la pata docker del batch (sin daemon en esta maquina).
