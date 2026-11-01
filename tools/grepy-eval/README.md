# Harness de evaluación de Grepy

Las mediciones con las que se decidió Grepy v2 (`PLAN_GREPY_INDEXACION.md` y
`Grepy.md`), en una forma que se puede repetir. Todo es Python de la
biblioteca estándar y corre con `python3 -I`. Las claves salen del entorno o
de `--env-file` (por defecto `~/Library/Application Support/mini-swe-agent/.env`)
y nunca se imprimen.

El contrato `integration:grepy-eval-sync` exige dos cosas:
- que el brazo `v6r` produzca exactamente el tool Grepy que manda el código;
- que el bloque `v6r_blk_new` sea el `search_template` del `mini.yaml` builtin.

Además corre cada harness sin red sobre sus fixtures. Si cambias la
descripción de Grepy, primero mídela aquí y después actualiza `variants.json`.

| Carpeta | Qué mide | Necesita |
|---|---|---|
| `first_call/` | La primera decisión del modelo (qué tool, modo y op elige) con el request real de la TUI, por brazo de descripción. | GLM o DeepSeek (`--provider`) |
| `exact_shaping/` | Recall y precisión en tareas de forma de exact (multilínea, el corte de la salida) con el request real. | GLM, rg y los repos |
| `graph/` | F1 de callers, callees e impact por motor (codegraph, cbm, rg) contra una verdad clasificada a mano. | Los motores y los repos |
| `concept/` | Recall de concept por motor (semble, zg) contra una verdad clasificada a mano. | Los motores y los repos |
| `usage/` | Lo que hace el modelo con cada salida Grepy en sesiones reales de varios pasos (registro local de uso + `sessions.db`). | El binario y, para sesiones nuevas, GLM |

## Sin red

```sh
python3 -I first_call/eval.py --emit-tool v6r          # el tool del brazo
python3 -I first_call/eval.py --arms v6r --dry          # el request completo
python3 -I first_call/analyze.py first_call/fixtures/results_sample.jsonl --arms v6r,v6d
python3 -I graph/run_graph.py report graph/fixtures/codegraph_oxi-gui_sample.json
python3 -I concept/run_concept.py report concept/fixtures/concept_semble-k30_thrifty_sample.json
python3 -I exact_shaping/gate.py exact_shaping/fixtures/ab_sample.jsonl
python3 -I usage/analyze.py --selftest
```

## Con el modelo real

```sh
# Primera llamada: brazos en una sola cola barajada, 6 muestras por escenario.
python3 -I first_call/eval.py --arms v6r,original \
  --scenarios first_call/scenarios/scen_main_old.json,first_call/scenarios/scen_heldout_old.json \
  --samples 6 --concurrency 4 --repo oxi=../oxi-gui --tag mi_prueba
python3 -I first_call/analyze.py first_call/results/mi_prueba.jsonl --arms v6r,original

# Sesiones reales: el binario con tu config, en clones desechables y con un
# HOME aislado (las sesiones no se mezclan con tu historial).
python3 -I usage/drive_real.py zig-out/bin/mini-tui <home_aislado> <copia_del_config> tareas.json salida/ 480
python3 -I usage/analyze.py <home_aislado>/.thrifty/cache/grepy/usage.jsonl salida/sessions/sessions.db
```

`tareas.json` es una lista de `{"id", "cwd", "prompt"}`. Haz las tareas que
editan en clones desechables. El registro de uso está en
`~/.thrifty/cache/grepy/usage.jsonl`, una línea por llamada, y nunca sale de
la máquina:
- modo, op y motor;
- tamaños;
- qué hizo el arnés con la salida (un recorte, una nota de frescura, un contraste con exact, una espera…).

No guarda consultas ni rutas. `MSWEA_GREPY_USAGE_LOG=0` lo apaga.

## Reglas de los datos

- Solo corpus propios o públicos: oxi-gui y el propio Thrifty. Ningún
  escenario, verdad ni ruta de repos de trabajo.
- Las verdades de `graph/` y `concept/` se construyeron sobre oxi-gui
  `f5d49ee0` y Thrifty `3551cbd`. `concept/run_concept.py check-gt` dice si
  un checkout todavía coincide.
- Los resultados van a `*/results/` y el estado de los motores a `*/work/`
  (o `$GREPY_EVAL_WORK`). Las dos carpetas están ignoradas por git.
