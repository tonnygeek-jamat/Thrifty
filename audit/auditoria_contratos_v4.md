# Auditoría v4 — Contratos TDD del clon Zig (Thrifty) vs mini-swe-agent v2.4.6

Auditoría independiente de los 46 contratos (36 unit + 6 integration + 4 e2e) contra la fuente Python real.
Método: 4 auditorías de dominio en paralelo (models; agents+environments; config/utils/run-core; benchmarks+CLI/e2e)
+ verificación propia de cada hallazgo crítico (lectura directa de ambos lados y reproducción empírica con CPython / zig build).

**Veredicto**: los contratos son sustanciales y en general fieles (~527 tests / ~1.600 aserciones; strings
exactos, argv, órdenes de operación y quirks upstream bien pineados), el estado contract-first se cumple
(zig build truena completo hoy) y las simplificaciones grandes están declaradas en PLAN.md. PERO la sospecha
del usuario es correcta en dos frentes:

1. **5 contratos pinean comportamiento DISTINTO al de Python** (sección B). Uno es insatisfacible sin
   desviarse de la fuente; dos dejarían pasar implementaciones que rompen comportamiento observable real
   (trayectoria por defecto, costo estricto).
2. **Existen gaps NO declarados** (sección A), incluida una env var funcional del CLI (MSWEA_MINI_CONFIG_PATH),
   el comportamiento default de -o, el kill del grupo de procesos en LocalEnvironment (con test upstream
   dedicado) y el wiring del registro de costos de litellm.

---

## B) MISMATCHES — contratos que NO cumplen la funcionalidad real (corregir sí o sí)

| # | Gravedad | Contrato | Problema | Evidencia Python |
|---|---|---|---|---|
| B1 | GRAVE | tests/unit/swebench_single_test.zig:97 | Pinea model.model_name == null con config default. El MISMO test exige otros valores del mismo yaml (step_limit 250, cwd /testbed, bash -c, docker) → contrato internamente insatisfacible sin borrar model_name del merge. | config/benchmarks/swebench.yaml:180 define model_name anthropic/claude-sonnet-4-5-20250929; el override UNSET no borra claves (utils/serialize.py:20-21; swebench_single.py:53,81,87) |
| B2 | Alto | tests/integration/cli_config_test.zig:26 y tests/unit/swebench_single_test.zig:96 | Pinean output_path == null cuando no se pasa -o. Python SIEMPRE deja output_path (default del typer) → guarda trayectoria e imprime "Saved trajectory to" en toda corrida default. Los e2e siempre pasan -o explícito, así que la divergencia queda latente. | run/mini.py:64,82,103-104; swebench_single.py:55,77; default global_config_dir/last_mini_run.traj.json (mini.py:23) |
| B3 | Moderado | tests/unit/providers_test.zig:578-590 | Query de openrouter_response sin usage.cost, sin registro de costos y con cost_tracking estricto (default) DEBE tener éxito. Python hereda _calculate_cost estricto → RuntimeError. Además contradice la propia declaración de PLAN.md ("costo strict > 0 salvo ignore_errors" para variantes Responses). | openrouter_response_model.py:31 (no sobreescribe); openrouter_model.py:119-130 (cost <= 0.0 → raise) |
| B4 | Menor | tests/unit/model_registry_test.zig:192-201 | Exige set_cache_control "default_end" en el dump serializado de un modelo *deterministic* con nombre anthropic. La inyección existe, pero DeterministicModelConfig (pydantic, extra=ignore) NO tiene el campo → el dump de Python no lo contiene. Testearlo con clase litellm sí sería correcto. | models/__init__.py:55-60; models/test_models.py:90-101,135-143 |
| B5 | Menor | tests/unit/batch_progress_test.zig:36-38 | updateInstanceStatus sin on_instance_start debe funcionar. Python hace self._spinner_tasks[instance_id] → KeyError. El contrato exige comportamiento MÁS permisivo que upstream. | run/benchmarks/utils/batch_progress.py:128-133 |

## A) GAPS — funcionalidad real SIN contrato

### No declarados en PLAN.md (incompletos sin excusa)
1. **MSWEA_MINI_CONFIG_PATH** (run/mini.py:22): reemplaza el config default del binario mini.
   Cero menciones en tests y PLAN. Gap funcional del CLI.
2. **Comportamiento default de -o** (ligado a B2): correr mini sin -o debe guardar last_mini_run.traj.json
   e imprimir "Saved trajectory to '...'". Ningún e2e corre sin -o.
3. **kill del grupo de procesos en timeout de LocalEnvironment** (environments/local.py:84-91:
   start_new_session + os.killpg SIGKILL). Upstream tiene test dedicado (tests/environments/test_local.py:137-167).
   El contrato solo pinea returncode -1 + salida parcial → riesgo de procesos huérfanos en el clon.
4. **Wiring del registro de modelos litellm**: campo litellm_model_registry + env LITELLM_MODEL_REGISTRY_PATH
   + carga desde archivo en init (litellm_model.py:32,61-62; portkey_model.py:70-71; portkey_response_model.py:56-57;
   test upstream test_litellm_textbased_model.py:35-61). registerCosts existe aislado pero nada contrata el wiring.
5. Menores sin declaración: print "Logging to '{path}'" (log.py:29); formato consola %(name)s: %(levelname)s:
   %(message)s (log.py:16); cuerpo de _SETUP_HELP con modelos sugeridos y URLs (config.py:34-52); help/docstring
   de la app config; mkdir del dir global al arrancar (__init__.py:27); líneas exactas del docstring de
   mini-extra y prog_name; DeterministicResponseAPIToolcallModel.format_message (test_models.py:234-243);
   strings observables de interactive.py sin pin ("Waiting for the LM to respond...", prompts de interrupción
   y de salida); exit code 1 + traceback ante excepción no-flow del agente; ValueError ante límites nuevos no
   numéricos; índice de outputs agotado en DeterministicModel.

### Declarados en PLAN.md (simplificaciones/pendientes legítimos — solo listar)
- TUI interactivo del inspector (+ inspector.tcss, MSWEA_INSPECTOR_STYLE_PATH).
- Runners: multihilo de swebench y docker de programbench (las piezas puras SÍ están contratadas).
- Entornos swerex_*/contree (dependen de SDKs Python — verificado) y bubblewrap (contractable: es puro
  subprocess tipo docker/singularity; decisión pendiente).
- Resolución por import-path completo en registros (solo shortcuts).
- classifyHttpError/tabla de costos como aproximación de litellm; secuencia random de roulette;
  rich→texto plano; binario extra mini-hello-world.

## C) CONTRATOS DÉBILES — existen pero no fijan el comportamiento real (selección)

1. Yamls embebidos solo smoke-check: ningún valor de mini_textbased.yaml está pineado; default.yaml
   (step_limit 0 / cost_limit 0), swebench.yaml (BASH_ENV, model_kwargs, parallel_tool_calls, PAGER...) y
   action_regex de swebench_xml.yaml tampoco desde config. La lista exacta de configs builtin no se pinea
   (names.len >= 8, config_test.zig:220).
2. CLI defaults sin pin: subset=lite, split=dev, workers=1, -i default 0 (= primera instancia ordenada;
   sin NINGÚN contrato), redo_existing=false.
3. Regex anclado: nada distingue re.match de "contains" (patrón test1 NO matchea django__test1);
   las aserciones actuales pasan con un impl "contains".
4. Multimodal nunca ejercitado donde SÍ aplica (actions_text/actions_toolcall siempre pasan regex vacío;
   irónicamente el quirk de NO aplicar en Responses sí está pineado).
5. openrouter_response casi sin contrato de ejecución y requesty sin query a nivel modelo.
6. Pins de solo prefijo: "Limits exceeded." sin "Limits: {N} steps, ${X}.\nCurrent spend: ...";
   "Execute 1 action(s)?" sin la cola de opciones.
7. Docker: distinción pull_timeout (start) vs timeout (exec) sin pin; fallo de arranque (check=True);
   cleanup no-op sin container_id.
8. RepeatedFormatError sin content/submission exactos; precedencia step/cost vs wall-time sin pin;
   cambio de modo durante Ctrl-C (flujo compuesto) sin pin; límites sucesivos solo una vez.
9. Wizard: defaults desde env en prompts (MSWEA_MODEL_NAME) y _reload_config sin contrato.
10. get_config_path: candidato CWD (default ".") nunca ejercitado; reemplazo de sufijo .txt→.yaml sin
    test; -l 0 vía flag (no kv) sin test; exit code exacto 2 para flag inválido (solo !=0).
11. Portkey chat: aceptación de costo 0 en modo estricto (assert cost >= 0) sin pin; asimetría openrouter
    <= 0.0 vs requesty == 0.0 (costo negativo pasa en requesty).
12. Stats globales en camino FormatError (suman ANTES del parse en Python) sin pin; {{has_tool_calls}} sin
    render en el parser Responses; ramas menores de content_string (output string, tool_result no-string).

## D) VERIFICADO CORRECTO (highlights, con verificación propia además de las auditorías)

- Estado contract-first real: zig build falla hoy en TODOS los contratos (FileNotFound de src/miniswe.zig) —
  reclamo de PLAN.md verificado.
- Orden shuffle seed-42 reproducido con CPython real: IDÉNTICO al pineado (swebench_test.zig:140-161 vs
  swebench.py:184-187).
- Backoff de tenacity [4,4,4,8,16,32,60...] con clamp min/max — coincide con wait_exponential(1,4,60).
- Off-by-one global de llamadas (call_limit < n_calls + 1 tras incrementar: límite 1 = cero llamadas) y
  mensajes "$X.4f / N" exactos.
- E2E exit-statuses: los 4 estados van en la TRAYECTORIA con proceso exit 0 — correcto (InterruptAgentFlow
  se atrapa en run()); LimitsExceeded se chequea ANTES de query (api_calls 1).
- Entry points = build.zig exes (mini, mini-swe-agent, mini-extra, mini-e + mini-hello-world declarado);
  dispatch de mini-extra (docstring exit 0, desconocido→ayuda, set/unset/edit con comillas simples de
  dotenv, EDITOR); gate del wizard (MSWEA_CONFIGURED, "Config finished."); banner/versión 2.4.6/dotenv
  con override=False.
- Agentes: flujo default completo (FormatError facturado → LimitsExceeded n_calls 3/cost 3.0, reset del
  contador, excepción no capturada con save en finally), interactive con todos los modos/comandos y quirks
  (stdin no interactivo, TimeExceeded sin prompt).
- Entornos local/docker/singularity: argv exactos, orden forward_env/env (docker: gana config env — el
  comentario upstream miente, el contrato pinea el código), cleanupCommand, retries de sandbox,
  checkFinished con lstrip/keepends.
- serialize (UNSET anidado, null vs UNSET), config kv-spec (json.loads tipado), template
  (format_error_template EXACTO de mini.yaml), exceptions, content_string, cache_control, anthropic_utils,
  litellm/response/textbased engines, roulette.

## Prioridades sugeridas

1. Corregir B1 (model_name) y B2 (output_path) — bugs del contrato que envenenan el TDD.
2. Contratar: default sin -o (e2e), MSWEA_MINI_CONFIG_PATH, killpg en local timeout, wiring
   LITELLM_MODEL_REGISTRY_PATH, y corregir B3/B4/B5.
3. Endurecer C1 (valores de yamls embebidos + lista exacta), C2 (CLI defaults, -i 0) y C3 (regex anclado).
4. Decidir bubblewrap (contractable) y, si se quiere paridad total, los runners declarados pendientes.

## Anexos
- Auditoría de dominio agents+environments persistida por el subauditor en audit/agents_environments_audit.md.
- Los reportes de models, config/run-core y benchmarks/e2e fueron entregados en este documento consolidado.
## Estado tras esta auditoría

Los 5 mismatches (B1-B5) fueron CORREGIDOS en los contratos y los gaps de la sección A
contratados (ver "Correcciones de contratos (auditoría v4)" en PLAN.md). Además se
corrigieron 3 bugs latentes de compilación (std.ArrayList sin alocador en docker,
singularity y hello-world). zig build sigue fallando en su totalidad (contrato-first).
