# Auditoría TDD — Dominio AGENTES Y ENTORNOS (mini-swe-agent v2.4.6 ↔ Thrifty)

Leídos COMPLETOS: los 12 archivos Python del dominio, los 10 contratos Zig asignados, PLAN.md, y los tests de referencia Python (tests/agents/*.py, tests/environments/**). Prefijos: PY=/Users/tonnydev/Documents/TonnyDev/mini-swe-agent/src/minisweagent, ZIG=/Users/tonnydev/Documents/TonnyDev/Thrifty/tests.

## A) GAPS

### A1. Sin contrato NI declaración (único hallazgo con impacto conductual real + test upstream dedicado)
- **Local timeout no mata al grupo de procesos (killpg)**. PY/environments/local.py:84-91 (`start_new_session=os.name == "posix"`; en TimeoutExpired: `os.killpg(process.pid, signal.SIGKILL) if os.name == "posix" else process.kill()`) existe para que los hijos del shell no queden huérfanos; upstream lo prueba en tests/environments/test_local.py:137-167 (`test_local_environment_timeout_kills_child_process`). El contrato Zig solo pinea timeout→`returncode -1` + `TimeoutExpired` + salida parcial (ZIG/unit/local_env_test.zig:91-115); NADA verifica que el proceso/hijos mueran. PLAN.md no lo declara (revisado completo). Severidad: media (riesgo de procesos huérfanos en el clon; no rompe el flujo principal).

### A2. Sin contrato pero DECLARADOS en PLAN.md → ok (listar)
- **Entornos extra sin contrato de comportamiento**: swerex_docker.py, swerex_modal.py, contree.py, bubblewrap.py no tienen contraparte Zig de comportamiento; solo sus nombres en el registro (ZIG/unit/env_registry_test.zig:8-16). Declarado: PLAN.md:94-96 ("Entornos extra … están registrados a nivel registro") y PLAN.md:133-139 ("Pendientes declarados (sin contrato aún): … entornos swerex_*/bubblewrap/contree a nivel comportamiento (swerex/contree dependen de SDKs Python: no aplican al clon; bubblewrap es contractable…)").
- **Resolución por import-path completo en registros**: PY/agents/__init__.py:15-19 y PY/environments/__init__.py:20-24 aceptan rutas tipo `minisweagent.agents.default.DefaultAgent` (upstream: tests/agents/test_init.py:14-19, tests/environments/test_init.py:8-11). Zig solo shortcuts (ZIG/unit/agent_registry_test.zig:25-29; env_registry_test.zig:18-31). Declarado: PLAN.md:83-85 ("Rutas de clases por import path NO aplican en Zig: los registros aceptan solo los shortcuts").
- **Salida rich → texto plano** (decoración de console.print en interactive.py): Declarado PLAN.md:92-93 (los textos contractuales —banner, modos, help— se conservan; ver C5 para los que quedaron sin pin).

### A3. Sin contrato ni declaración, impacto menor (informativos)
- `cost_last_confirmed = 0.0` (PY/agents/interactive.py:38): atributo inicializado y jamás usado en el paquete (grep en src: única ocurrencia). Sin pin Zig.
- `run(task, **kwargs)`: los kwargs extra se fusionan en template vars (PY/agents/default.py:90) — solo `task` está pineado (ZIG/unit/agent_default_test.zig:271-288); `self.messages = []` reset en cada run (PY/default.py:91) sin pin.
- `copy.deepcopy(config)` en get_agent/get_environment (PY/agents/__init__.py:26; environments/__init__.py:31): sin pin (trivial).
- Strings observables de interactive.py sin NINGÚN pin: "Waiting for the LM to respond..." (PY/interactive.py:73), prompt de interrupción "Interrupted. Type a comment/command (/h for available commands)" (PY/interactive.py:115-118), prompt de salida "Agent wants to finish. Type new task or Enter to quit (/h for commands)" (PY/interactive.py:147-152). (El help /h y los mensajes de modo SÍ están pineados.)

## B) MISMATCHES

**Ninguno.** Todas las aserciones exactas (strings, argv, números) de los 10 contratos coinciden con la fuente Python. Casos límite verificados (coinciden, se documentan para que no se re-auditen):
- Precedencia env en docker: el COMENTARIO upstream (tests/environments/test_docker.py:161 "comes first") contradice al código; el código (PY/docker.py:108-112) pone forward_env primero y config env DESPUÉS (y en docker gana el último -e). Zig pinea config al final (ZIG/unit/docker_env_test.zig:149-156) = coincide con el CÓDIGO y con el comportamiento observable.
- "Limits exceeded." (con punto) — ZIG/unit/agent_interactive_test.zig:363 == PY/interactive.py:88-89.
- checkFinished con lstrip/keepends (submission preserva líneas siguientes) — ZIG/unit/local_env_test.zig:131-147 == PY/local.py:45-56.
- cleanupCommand exacto — ZIG/unit/docker_env_test.zig:210 == PY/docker.py:156.
- Mensaje human-mode "User command: \n\`\`\`bash\n{cmd}\n\`\`\`" (con espacio tras "User command:") — ZIG/unit/agent_interactive_test.zig:322-327 == PY/interactive.py:65-69.
- Números de format-error facturado (cost_limit 2.5 → n_calls 3, cost 3.0) — ZIG/unit/agent_default_test.zig:388-404 == tests/agents/test_default.py:530-544.

## C) CONTRATOS DÉBILES

1. **RepeatedFormatError**: pinea solo `extra.exit_status` (ZIG/unit/agent_default_test.zig:365-367); Python fija también content=="RepeatedFormatError" y submission=="" (PY/default.py:107-111).
2. **Precedencia de límites**: Python evalúa step/cost ANTES que wall-time (PY/default.py:132 vs 140); ningún contrato pinea cuál gana cuando ambos se exceden a la vez.
3. **Modo cambiado durante Ctrl-C**: input "/y" en el prompt de interrupción cambia el modo Y el mensaje se vuelve "Temporary interruption caught." (PY/interactive.py:114-122; upstream test_interactive.py:547-592). Zig pinea las piezas (modeCommandFor, promptAndHandleSlashCommands: ZIG 83-207) pero no ese flujo compuesto. Ídem re-prompt "/c"/"/y" en prompt de salida (PY/interactive.py:156-157).
4. **Límites sucesivos**: upstream sube límites varias veces (test_interactive.py:855-896); Zig solo una (ZIG/unit/agent_interactive_test.zig:346-366). Input no numérico → ValueError de int()/float() sin pinear (PY/interactive.py:92-93).
5. **Pins de solo prefijo**: "Limits exceeded." sin la cola "Limits: {N} steps, $ {X}.\nCurrent spend: {n} steps, $ {c:.2f}" (PY/interactive.py:88-91 vs ZIG:363-365); "Execute 1 action(s)?" sin "Enter to confirm, type comment to reject, or /h…" (PY/interactive.py:168-172 vs ZIG:222).
6. **Docker**: `pull_timeout=120` es el timeout del comando START (PY/docker.py:95) vs `timeout=30` del exec (PY/docker.py:119) — distinción sin pinear (FakeRunner ignora timeout). Falta: propagación de fallo de arranque (`check=True`, PY/docker.py:91-97), cleanup no-op si container_id None (PY/docker.py:155), `assert "Container not started"` (PY/docker.py:105).
7. **Local**: el contrato de timeout (ZIG/unit/local_env_test.zig:91-104) no verifica muerte del proceso/grupo (empata con A1). Casos triviales no espejados: comando inexistente, multiline, pipes (tests/environments/test_local.py:109-115, 219-263).
8. **Singularity**: formato del log de error de build "Error building image {image}, stdout: …, stderr: … (attempt {n}/{m})" (PY/singularity.py:60-62) sin pinear (cosmético). Los retries SÍ están bien pineados (ZIG/unit/singularity_env_test.zig:107-128).
9. **Registros**: textos de error "Unknown agent type: {spec} (resolved to {full_path}, available: …)" (PY/agents/__init__.py:21) y análogo de environments (PY/environments/__init__.py:26) sin pinear — inherente al modelo de errores Zig (error.UnknownAgent/UnknownEnvironment); aceptable, se nota.

## D) OK (cobertura confirmada)

- agents/__init__.py ↔ agent_registry_test.zig — shortcuts exactos, unknown, default_type vs agent_class (consume la clave), run mínimo: correcto.
- agents/default.py ↔ agent_default_test.zig + 3 integraciones — defaults de config (7 claves), límites step/cost/wall-time, FormatError facturado, RepeatedFormatError, reset del contador, excepción no capturada (exit con nombre+traceback+save en finally), serialize mini-swe-agent-1.1, save indent=2+mkdir+merge: correcto.
- agents/interactive.py ↔ agent_interactive_test.zig — modos, /u /c /y /h /m con textos exactos, whitelist con semántica re.match anclada, contenidos exactos de rechazo/nueva tarea/Switched-to-human, LimitsExceeded interactive y no-interactive, TimeExceeded sin prompt, human mode con n_calls=0, historial interactive_history.txt: correcto (debilidades en C).
- agents/utils/prompt_user.py ↔ agent_interactive_test.zig:644-665 — filename + append por línea: correcto (toolbar cosmético sin pin).
- environments/__init__.py ↔ env_registry_test.zig — 7 shortcuts exactos y en orden, unknown, override environment_class, kwargs: correcto.
- environments/local.py ↔ local_env_test.zig — defaults, cwd arg>config>getcwd, env override, dict de salida exacto, timeout+parcial, checkFinished completo (lstrip/primera línea/rc!=0/vacío), template vars (uname+os.environ), serialize: correcto (killpg → A1).
- environments/docker.py ↔ docker_env_test.zig — defaults (10 campos), MSWEA_DOCKER_EXECUTABLE, argv run/exec exactos, nombre 8 hex, id sin whitespace, orden forward/env, timeout→TimeoutExpired, cleanupCommand exacto, template vars SIN os.environ: correcto.
- environments/singularity.py ↔ singularity_env_test.zig — defaults, MSWEA_SINGULARITY_EXECUTABLE, build argv SIN global_args, retries exactos (3 y error al agotar), exec argv (regla --pwd, orden --env, --writable), timeout, template vars SIN uname ni environ, serialize+cleanup idempotente: correcto.
- environments/extra/{swerex_docker,swerex_modal,bubblewrap,contree}.py — sin contrato de comportamiento: DECLARADO en PLAN.md (A2).
- Integraciones — agent_local_run (default.yaml real; PAGER=cat verificado en config/default.yaml:108; elisión 10000 head/tail 5000), agent_toolcall_run y agent_response_api_run (espejan las ramas toolcall/response_api del fixture parametrizado de tests/agents/test_default.py, incluidas observaciones role=tool / function_call_output): correctos.

**Resumen ejecutivo**: 0 mismatches; 1 gap no declarado con impacto (killpg en local, con test upstream dedicado); 3 grupos de gaps declarados en PLAN.md (ok); ~9 puntos débiles de pin, ninguno que permita una implementación incorrecta del flujo principal.