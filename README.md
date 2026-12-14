<div align="center">

<pre>
   ▐▌
▗▄████▄▖
██ ██ ██
▝▀█▄▄█▀▘
</pre>

# Thrifty

### Un agente de programación para la terminal, escrito 100 % en Zig.

**Nativo · un solo binario · multiproveedor · pensado para gastar pocos tokens y aprovechar el caché**

[![Zig](https://img.shields.io/badge/Zig-0.17.0-F7A41D?logo=zig&logoColor=white)](https://ziglang.org)
[![Versión](https://img.shields.io/badge/versi%C3%B3n-2.4.6-6E56CF)](#)
[![Plataformas](https://img.shields.io/badge/plataformas-macOS%20%C2%B7%20Linux-2EA44F)](#-instalación)
[![Contratos](https://img.shields.io/badge/contratos-787-0A7EA4)](#-pruebas-desarrollo-guiado-por-contratos)
[![Arranque](https://img.shields.io/badge/arranque-7%20ms%20%2861%C3%97%20m%C3%A1s%20r%C3%A1pido%29-E11D48)](#-rendimiento-zig-frente-al-original-en-python)
[![Líneas de Zig](https://img.shields.io/badge/Zig-~287k%20l%C3%ADneas-F7A41D)](#-el-proyecto-en-números)
[![Dependencias](https://img.shields.io/badge/dependencias-libc%20%2B%20sqlite3-lightgrey)](#-instalación)
[![Basado en](https://img.shields.io/badge/n%C3%BAcleo-port%20de%20mini--swe--agent-black)](https://github.com/SWE-agent/mini-swe-agent)

[Qué es](#-qué-es-thrifty) ·
[Características](#-características) ·
[Rendimiento](#-rendimiento-zig-frente-al-original-en-python) ·
[Arquitectura](#-arquitectura) ·
[Grepy](#-grepy-búsqueda-de-código-unificada) ·
[Instalación](#-instalación) ·
[Uso](#-uso) ·
[Pruebas](#-pruebas-desarrollo-guiado-por-contratos) ·
[English](#-english-summary)

</div>

---

## 🧭 ¿Qué es Thrifty?

**Thrifty** (en inglés, *ahorrativo*) es un agente de programación que vive en tu terminal: lee tu repositorio, ejecuta comandos, edita archivos y comprueba sus cambios con tus propios tests, todo dentro de una interfaz de texto rica y rápida.

Tiene dos capas:

1. **Un port completo de [mini-swe-agent](https://github.com/SWE-agent/mini-swe-agent) a Zig.** Es el agente minimalista del equipo de SWE-agent, el que se usa para medir modelos en SWE-bench. Conserva el mismo bucle de agente, las configuraciones YAML, las plantillas tipo Jinja, los entornos (local, Docker, Singularity, bubblewrap), los CLI `mini` / `mini-extra` y los runners de **SWE-bench** y **ProgramBench**. Sin Python ni intérprete: un binario nativo.
2. **Una TUI completa encima de ese agente.** Agrega búsqueda de código semántica y por grafo (**Grepy**), subagentes en paralelo, modo plan, objetivos autónomos, compactación de contexto, sesiones persistentes en SQLite, `/revert`, sandbox del sistema operativo, terminales PTY persistentes, LSP, imágenes y más de 100 modelos de 10+ proveedores.

El nombre viene de su principio de diseño: **no desperdiciar tokens**. El prefijo del prompt se mantiene idéntico byte a byte entre llamadas para acertar en el KV-cache, el footer muestra en vivo el porcentaje de caché, Gemini usa caché explícito, Grepy devuelve resultados compactos (un radio de impacto de ~1 KB en vez de volcar 20 KB de código) y cada cambio en la descripción de una herramienta se mide con modelos reales antes de adoptarse.

> **En tres datos:** el CLI `mini` en Zig arranca en **7 ms** frente a 431 ms del original en Python (**61× más rápido**) y usa **24× menos memoria**. El binario diario `thrifty` pesa **6,2 MB** y solo enlaza libc y libsqlite3. Y todo está cubierto por **787 contratos** de prueba, muchos de ellos contra el binario real dentro de un PTY o de un tmux de verdad.

### Así se ve (captura del binario dentro de tmux, con la ruta anonimizada)

```text
   ▐▌      𝒕hrifty v2.4.6 · full access
▗▄████▄▖   ◆ gemini-4-hydrogen
██ ██ ██   ~/proyectos/mi-app · ⎇ main
▝▀█▄▄█▀▘   Run /help for commands · /model · /theme · @files
────────────────────────────────────────────────────────────────────────────────────────
┃ /
────────────────────────────────────────────────────────────────────────────────────────
Results 42 · type to filter                                                         1–6
  /help      show this list                                                     General
  /clear     clear conversation and transcript                                  General
  /new       start a new session (the current one stays saved)                  Session
  /resume    restore a saved session (Tab: every directory)                     Session
  /rename    name this session for /resume                                      Session
  /compact   summarize old turns into a fresh window                            Session
────────────────────────────────────────────────────────────────────────────────────────
↑↓ navigate     enter use     esc close
```

La TUI trabaja **en línea** (no ocupa la pantalla alterna): la conversación queda en el scrollback nativo de tu terminal y puedes seguir usando la búsqueda y el scroll de siempre. Se probó en tmux, iTerm2, Ghostty y terminales desconocidos, con soporte del protocolo de teclado de Kitty, detección por `XTVERSION` y manejo de cambios de tamaño a mitad de un turno.

---

## ✨ Características

| | Característica | Qué hace |
|---|---|---|
| ⚡ | **Nativo en Zig** | Un binario `ReleaseSafe` sin runtime. Solo enlaza libc y libsqlite3. No usa paquetes de Zig externos (no hay `build.zig.zon`). |
| 🔎 | **Grepy** | Un buscador para el modelo con cinco modos: `exact` (ripgrep), `filename`, `concept` (búsqueda semántica), `graph` (callers, callees, impacto) y `auto`. Indexa en segundo plano y se instala solo. |
| 🧵 | **Multitarea** | Las llamadas a Grepy y los comandos bash de solo lectura de un mismo paso se ejecutan en paralelo (hasta 8 a la vez). Cada escritura va sola y en orden, y funciona como barrera. |
| 🤖 | **Subagentes** | `spawn` (contexto limpio), `fork` (hereda el contexto del padre y aprovecha su KV-cache), fan-out paralelo, background y `send_message` para continuarlos. Tienen un inspector en vivo con `Ctrl+G`. |
| 🗺️ | **Modo plan** | `/plan`: explora en solo lectura, pregunta con opciones (`ask_user_question`) y pide aprobar el plan (`exit_plan_mode`) antes de tocar nada. |
| 🎯 | **Objetivos y Ralph** | `/goal` hace rondas autónomas hasta cumplir los criterios. `/ralph` hace rondas que empiezan con el contexto 100 % limpio y se pasan un *handoff* estructurado. |
| 🧠 | **Compactación** | Automática al pasar los 300K tokens (conserva ~100K literales) y manual con `/compact` (conserva ~20K). Los turnos recientes no se parafrasean y los originales se pueden buscar con `/records`. |
| 💾 | **Sesiones** | Cada paso se guarda en SQLite (`~/.thrifty/sessions/sessions.db`) desde un worker en segundo plano. Hay `-c`, `-r`, `/resume`, exportación a Markdown/JSON y poda. |
| ↩️ | **`/revert`** | Un diario de ediciones deshace los cambios a archivos del último turno, incluidos los de `run_code` y los de `worktree apply`. |
| 🛡️ | **Seguridad** | Modo `--no-yolo` con tarjeta de aprobación para comandos destructivos, más un sandbox de SO opcional (`--sandbox`: Seatbelt en macOS, bubblewrap en Linux). |
| 🌳 | **Worktrees** | Copias aisladas en `.thrifty/worktrees/<slug>` con `diff` y `apply`. Los subagentes paralelos pueden editar cada uno en la suya sin pisarse. |
| 🖥️ | **Terminales y jobs** | Terminales PTY persistentes (REPLs, depuradores, `cd`/`export` que se conservan) y procesos en segundo plano (`bg_job`, `/jobs`) que avisan al terminar. |
| 🧩 | **Skills** | Detecta archivos `SKILL.md` del proyecto y globales (`~/.agents/skills`, `~/.claude/skills`, `~/.thrifty/skills`) y los carga solo cuando hacen falta. |
| 🔬 | **LSP y PTC** | `lsp_query` da definición, referencias, implementaciones y hover. `run_code` ejecuta un script Python con un SDK `thrifty` para cruzar muchos archivos en un solo paso. |
| 🖼️ | **Imágenes** | Puedes pegar imágenes con `Ctrl+V` o usar `/image ruta.png`, y el modelo tiene `read_image`. El catálogo sabe qué modelos aceptan visión. |
| 🌐 | **Multiproveedor** | 114 modelos en el catálogo y rutas por prefijo para OpenRouter, Gemini, Vertex AI, DeepSeek, Groq, Mistral, xAI, Moonshot/Kimi, z.ai (GLM), Anthropic, OpenAI y cualquier endpoint compatible con OpenAI, incluidos modelos locales. |
| 📊 | **Costos y caché** | `/usage` muestra costo, tokens y aciertos de caché. `/limits` controla los pasos y el costo. El footer separa los tokens cacheados, los no cacheados y los de salida. |
| 🔁 | **Resiliencia** | Si el proveedor falla de forma transitoria (timeout, conexión, 5xx), el paso se reintenta solo durante hasta 8 horas, con esperas crecientes. `Esc` lo cancela. |
| 🎨 | **Temas** | `dark`, `aurora`, `tokyo`, `amber`, `light` y `auto` (lee el fondo del terminal con OSC 11). |
| 🧪 | **787 contratos** | Pruebas unitarias, de integración y end-to-end contra el binario real (PTY, tmux real, servidores HTTP falsos, disco lleno simulado). |

```mermaid
mindmap
  root((Thrifty))
    Agente
      Port de mini-swe-agent
      Bucle con herramientas
      Multitarea paralela
      Subagentes spawn y fork
      Plan, Goal y Ralph
    Contexto
      Grepy
      Compactación
      Caché de prompt
      Sesiones en SQLite
      Mapas de archivo
    Seguridad
      Aprobación de comandos
      Sandbox de SO
      Revert por turno
      Worktrees aislados
    Terminal
      TUI en línea
      Temas
      Kitty, tmux, iTerm2, Ghostty
      Imágenes y portapapeles
    Modelos
      114 en el catálogo
      10+ proveedores
      Vertex con OAuth
      Endpoints locales
```

---

## ⚡ Rendimiento: Zig frente al original en Python

Medí el CLI `mini` de Thrifty (Zig, `ReleaseSafe`) contra `mini-swe-agent==2.4.6` instalado desde PyPI. Los dos mostraban su ayuda (`mini --help`) con la misma configuración global, vacía y aislada. Hice 2 corridas de calentamiento y 20 medidas.

| Métrica | mini-swe-agent 2.4.6 (Python 3.12) | Thrifty `mini` (Zig) | Diferencia |
|---|---|---|---|
| Arranque, mediana | 431,5 ms | **7,1 ms** | **61× más rápido** |
| Arranque, p95 | 577,1 ms | **10,3 ms** | 56× |
| Memoria máxima (RSS) | 45,2 MiB | **1,9 MiB** | **24× menos** |
| Tamaño instalado | 504 MB (venv con dependencias) | **2,5 MB** (un binario) | ~200× menos |

```mermaid
%%{init: {"themeVariables": {"xyChart": {"plotColorPalette": "#E11D48"}}}}%%
xychart-beta
    title "Arranque de mini --help: mediana en ms (menos es mejor)"
    x-axis ["mini-swe-agent (Python)", "Thrifty mini (Zig)"]
    y-axis "milisegundos" 0 --> 500
    bar [431.5, 7.1]
```

```mermaid
%%{init: {"themeVariables": {"xyChart": {"plotColorPalette": "#0A7EA4"}}}}%%
xychart-beta
    title "Memoria máxima en MiB (menos es mejor)"
    x-axis ["mini-swe-agent (Python)", "Thrifty mini (Zig)"]
    y-axis "MiB" 0 --> 50
    bar [45.2, 1.9]
```

> **Condiciones:** Apple M5, 16 GB de RAM, macOS 26.4, diciembre de 2026. Esto mide el arranque y la memoria del proceso, no la velocidad del modelo, porque en una sesión real la mayor parte del tiempo es la respuesta del proveedor. Lo que cambia en el uso diario es que no hay que esperar a que arranque un intérprete, no hay un entorno de Python que mantener y el binario ocupa unos pocos megas.

---

## 🆚 Thrifty y mini-swe-agent

| | mini-swe-agent (Python) | Thrifty (Zig) |
|---|---|---|
| Instalación | `pip` / `uv` con sus dependencias | Un binario: `mini` 2,5 MB · `thrifty` 6,2 MB |
| Bucle del agente, `DefaultAgent` e `InteractiveAgent` | ✓ | ✓ port fiel |
| Configuraciones YAML y plantillas | ✓ Jinja2 | ✓ subconjunto de Jinja propio, con contrato |
| Entornos local, Docker, Singularity y bubblewrap | ✓ | ✓ |
| `mini`, `mini-extra`, SWE-bench, ProgramBench e inspector | ✓ | ✓ mismos nombres, flags y versión |
| Cliente de modelos | librería litellm | Cliente HTTP propio con la interfaz de litellm (chat y responses API, SSE) |
| **Lo que agrega Thrifty** | | TUI en línea, Grepy, multitarea, subagentes, plan, goal, Ralph, compactación, sesiones en SQLite, `/revert`, sandbox de SO, worktrees, terminales PTY, LSP, PTC, imágenes, caché explícito de Gemini, catálogo de 114 modelos |

---

## 📈 El proyecto en números

| Métrica | Valor |
|---|---|
| Código Zig en `src/` | **~287 000 líneas** en 365 archivos |
| Código de pruebas en `tests/` | **~156 000 líneas** en 795 archivos |
| Contratos registrados en `build.zig` | **787** (309 unitarios · 239 de integración · 239 e2e) |
| Herramientas que ve el modelo | **19** (`bash`, `Grepy` y 17 nativas) |
| Comandos slash de la TUI | **29** |
| Modelos en el catálogo | **114**, más rutas por prefijo |
| Binario `thrifty` | **6,2 MB**, enlaza solo libSystem/libc y libsqlite3 |
| Historial | **134 commits** en todas las ramas desde el 26-oct-2026 |

### Dónde vive el código

```mermaid
pie showData
    title Líneas de Zig por subsistema (src/)
    "TUI (render, input, transcript, footer…)" : 233981
    "Núcleo del agente (herramientas, sesiones, sandbox…)" : 20017
    "Modelos y proveedores" : 11156
    "Grepy" : 10744
    "AIDER (revisión, menciones, convenciones)" : 4324
    "CLI y runners (mini, mini-extra, SWE-bench)" : 4817
    "Agentes y entornos" : 2093
```

<details>
<summary><b>Desglose de la TUI por módulo</b></summary>

```mermaid
%%{init: {"themeVariables": {"xyChart": {"plotColorPalette": "#F7A41D"}}}}%%
xychart-beta horizontal
    title "TUI: miles de líneas por módulo"
    x-axis ["transcript", "footer", "render_engine", "input", "shared", "agent", "terminal", "output", "execution", "assistant", "usage", "compaction"]
    y-axis "miles de líneas" 0 --> 50
    bar [49.2, 28.5, 19.8, 18.6, 17.4, 9.9, 8.1, 7.9, 5.5, 4.2, 4.2, 3.3]
```

| Módulo | Qué contiene |
|---|---|
| `transcript/` | Almacén, viewport y pintado de la transcripción, el visor completo de `Ctrl+O` y la poda |
| `output/` | Filas de herramientas (⏺ título, ⎿ comando, vista previa), diffs lado a lado y por palabra, tarjeta de aprobación y vista previa del razonamiento |
| `footer/` | El composer en pantalla, menús, pickers, preguntas, cola de prompts y línea de estado |
| `render_engine/` | Construcción de frames en línea, layout, diff contra el terminal y plan de scroll |
| `input/` | Decoder de escapes (incluido el protocolo de Kitty), edición del composer, pegado, kill ring, deshacer y autocompletado de archivos |
| `terminal/` | Detección del terminal y del tema, modelo de resize y restauración segura al salir o fallar |
| `compaction/` | Presupuesto, corte, resumen, registros y ajuste al caché |
| `execution/` | Ejecución paralela, guardas, diario de `/revert` y radio de impacto |

</details>

---

## 🏗️ Arquitectura

```mermaid
flowchart TB
    U(["👤 Usuario en la terminal"])
    TUI["🖥️ <b>Carcasa TUI</b><br/>input · event_loop · render_engine<br/>transcript · footer · temas"]
    APP["⚙️ <b>ThriftyApp</b> · app.zig<br/>comandos slash · ejecución paralela + barrera<br/>guardas de aprobación · compactación"]
    CORE["🧠 <b>Núcleo</b> · port de mini-swe-agent<br/>agents · config · yaml · template · message"]
    MODELS["🔌 <b>Modelos</b><br/>litellm · sse_stream · provider_routes<br/>model_registry · cache_control · gemini_cache"]
    TOOLS["🧰 <b>Herramientas</b><br/>bash · Grepy · 17 nativas"]
    ENV["📦 <b>Entornos</b><br/>local · docker · singularity · bubblewrap<br/>sandbox SO: Seatbelt / bwrap"]
    DB[("SQLite<br/>sessions.db")]
    P(["☁️ Proveedores LLM<br/>OpenAI-compatible · Anthropic · Vertex…"])
    IDX[("Índices Grepy<br/>zg · semble · codegraph")]

    U <--> TUI
    TUI <--> APP
    APP --> CORE
    APP -- "cada paso" --> DB
    CORE --> MODELS
    CORE --> TOOLS
    MODELS <-- "HTTP + SSE" --> P
    TOOLS --> ENV
    TOOLS --> IDX

    classDef tui fill:#EDE9FE,stroke:#6E56CF,color:#1F1147
    classDef app fill:#E0F2FE,stroke:#0A7EA4,color:#082F49
    classDef core fill:#FEF3C7,stroke:#D97706,color:#451A03
    classDef mdl fill:#DCFCE7,stroke:#16A34A,color:#052E16
    classDef tool fill:#FFE4E6,stroke:#E11D48,color:#4C0519
    classDef env fill:#F1F5F9,stroke:#475569,color:#0F172A
    class TUI tui
    class APP app
    class CORE core
    class MODELS,P mdl
    class TOOLS,IDX tool
    class ENV,DB env
```

| Capa | Dónde | Responsabilidad |
|---|---|---|
| Carcasa TUI | `src/miniswe/tui/` | Terminal en raw mode, teclado, render en línea, transcripción, menús y temas |
| ThriftyApp | `src/miniswe/tui/app.zig` | Anfitrión del agente: comandos slash, ejecución de herramientas, aprobaciones, compactación, sesiones |
| Núcleo | `src/miniswe/*.zig`, `agents/` | Port de mini-swe-agent: agente, configuración, plantillas, mensajes y serialización |
| Modelos | `src/miniswe/models/` | Cliente HTTP, streaming SSE, rutas por proveedor, catálogo, caché, reintentos y Vertex OAuth |
| Herramientas | `grepy*.zig`, `native_tools.zig` y módulos propios | Lo que el modelo puede invocar |
| Entornos | `src/miniswe/environments/`, `sandbox.zig` | Dónde y cómo corren los comandos |

### Un turno, paso a paso

```mermaid
sequenceDiagram
    autonumber
    actor U as Usuario
    participant T as TUI
    participant A as ThriftyApp
    participant M as Modelo (SSE)
    participant X as Ejecución
    participant D as sessions.db

    U->>T: Escribe un prompt (con @archivos o imágenes)
    T->>A: submit
    A->>A: Nota del turno (convenciones, mapas, orientación de Grepy)
    loop Hasta la respuesta final o el límite de pasos
        A->>M: Request con prefijo estable (KV-cache)
        M-->>T: Streaming de razonamiento y texto en vivo
        M-->>A: tool_calls
        alt Tramo de solo lectura
            A->>X: En paralelo (Grepy y bash de solo lectura, hasta 8)
        else Escritura o herramienta nativa
            A->>X: Sola y en orden, con aprobación si hace falta
        end
        X-->>A: Observaciones (recortadas, spill a disco si son enormes)
        A->>D: Guarda el paso (worker en segundo plano)
        A->>A: ¿Pasa del presupuesto? Compacta
    end
    A-->>T: Respuesta final con markdown, tablas y diffs
    Note over U,A: Esc corta en cualquier momento la llamada HTTP, el proceso o el turno.<br/>Lo que escribas a mitad de turno se encola como steering.
```

### Multitarea con barreras

```mermaid
flowchart LR
    S["tool_calls de un paso"] --> C{"¿Las siguientes<br/>son de solo lectura?"}
    C -- "sí: Grepy y bash de lectura" --> PAR["Corren en paralelo<br/>hasta 8, cada hilo con su arena"]
    C -- "no: escritura, nativa o destructiva" --> SER["Corre sola"]
    PAR --> BAR["Barrera"]
    SER --> BAR
    BAR --> MORE{"¿Quedan más?"}
    MORE -- sí --> C
    MORE -- no --> OBS["Observaciones al modelo"]
```

Un comando destructivo nunca entra en un grupo paralelo, y las herramientas nativas (`edit_file`, `terminal`, `lsp_query`…) corren en el hilo principal. Con `--no-multitask`, `THRIFTY_MULTITASK=0` o `agent.multitask: false` en el `mini.yaml`, todo corre en serie.

### Capas de seguridad

```mermaid
flowchart TB
    C["Acción del modelo"] --> G2{"¿Modo yolo?"}
    C -. "llamadas idénticas" .-> REP["Guarda de repeticiones<br/>recordatorio a las 3, 5 y 8"]
    G2 -->|"no, con --no-yolo"| G3{"¿Destructiva?<br/>rm -rf, push --force, sudo…"}
    G3 -- sí --> CARD["Tarjeta de aprobación"]
    G3 -- no --> RUN
    CARD -- aprobada --> RUN
    G2 -- sí --> RUN["Ejecuta"]
    RUN --> SB{"--sandbox"}
    SB -- activo --> BOX["Seatbelt / bwrap:<br/>solo escribe en el workspace y /tmp"]
    SB -- inactivo --> HOST["Proceso normal"]
    BOX -. "sandbox_escalate" .-> HUMAN["Aprobación humana<br/>(siempre, incluso en yolo)"]
    RUN --> J["Diario de ediciones"] --> REV["/revert deshace el turno"]
```

La guarda de repeticiones no bloquea nada. Cuando el modelo repite la misma llamada con los mismos argumentos 3, 5 y 8 veces, agrega un recordatorio al final del contexto, sin tocar el prefijo del caché.

> **Valores por defecto:** `--yolo` está encendido (ningún comando pide confirmación) y el sandbox y los subagentes están apagados.
>
> ⚠️ **Sobre la seguridad:** Thrifty ejecuta comandos con tus permisos de usuario. `--no-yolo` y `--sandbox` son capas de defensa que siguen en desarrollo, no un aislamiento fuerte. Para trabajar con código en el que no confías, ejecuta Thrifty dentro de un contenedor o una máquina virtual.

---

## 🔎 Grepy: búsqueda de código unificada

Grepy es la herramienta de búsqueda que ve el modelo. Junta en una sola llamada lo que normalmente harían `rg`, `find`, un índice semántico y un grafo de código. Cada argumento que manda el modelo se cita con comillas simples antes de llegar al shell, así que un patrón malicioso no hace nada.

```mermaid
flowchart LR
    Q["Llamada Grepy<br/>query + mode"] --> AUTO{"mode"}
    AUTO -- exact --> RG["ripgrep<br/>texto literal o regex"]
    AUTO -- filename --> FN["nombres de<br/>archivo o carpeta"]
    AUTO -- concept --> SEM["zg / semble<br/>comportamiento descrito en palabras"]
    AUTO -- graph --> CG["codegraph / codebase-memory-mcp<br/>callers · callees · impact · explore · node · affected"]
    AUTO -- auto --> R{"Forma del query"}
    R -- "regex o identificador" --> RG
    R -- "frase en lenguaje natural" --> SEM
    R -- "graph_op sin modo" --> CG
    RG & FN & SEM & CG --> SH["Post-proceso<br/>recorte en líneas enteras,<br/>verificación cruzada, frescura"]
    SH --> OUT["Resultado compacto<br/>para el contexto"]
```

| Modo | Motor | Úsalo para | Ejemplo de query |
|---|---|---|---|
| `exact` | ripgrep | Texto literal, regex, todas las apariciones | `TODO\(auth\)` |
| `filename` | búsqueda por ruta | Parte del nombre de un archivo o carpeta | `session_history` |
| `concept` | zg / semble | Un comportamiento descrito con palabras | `dónde se reintenta una petición HTTP fallida` |
| `graph` | codegraph / codebase-memory-mcp | Funciones, métodos, clases o tipos por su identificador | `resolveRoute` con `graph_op: callers` |
| `auto` | el arnés decide | Cuando no está claro cuál usar | |

En `graph`, si el modelo no pide otra operación, Grepy usa `impact`: el radio de impacto del símbolo, unos 1 KB. `explore` vuelca el código de todo lo que se parece al símbolo, unos 20 KB en un repo mediano, así que solo corre si se pide.

### Ciclo de vida

| Etapa | Qué pasa |
|---|---|
| Instalación | Si falta, se instala al arrancar: `npm install -g` de `@zvec/zvec-grep` y `@colbymchenry/codegraph`, y en `~/.thrifty/tools`, `semble` (con `uv`) y `codebase-memory-mcp` (descarga con versión fija y sha256 verificado). |
| Presupuesto | Las instalaciones del arranque tienen **20 s** en total (`MSWEA_GREPY_PREFLIGHT_BUDGET_S`). Con `--yolo` instala sin preguntar y con `--no-yolo` pregunta `[Y/n]`. |
| Si falla | La sesión sigue con búsqueda por bash y no reintenta por **1 h**, luego por **6 h** y luego por **24 h**. `MSWEA_GREPY_REQUIRED=1` hace que se detenga en vez de seguir. |
| Primer índice | En un repo chico se espera hasta **12 s** (`MSWEA_GREPY_INITIAL_BUILD_BUDGET_S`). El resto se construye en segundo plano sin bloquear la TUI. |
| Lectura | Al leer un archivo grande, el modelo recibe primero un mapa de símbolos. Thrifty evita las lecturas repetidas y corta siempre en líneas enteras. |
| Edición | Si el modelo cambia la firma de una definición, Thrifty le muestra quién la usa (`codegraph impact`) antes de seguir. |
| Sin Grepy | `MSWEA_SEARCH_TOOL=bash` la apaga del todo, instalaciones incluidas. |

### Decisiones medidas, no intuidas

Cada cambio a la descripción de Grepy se mide en `tools/grepy-eval/` con el request real de la TUI y modelos reales, y se adopta solo si mejora sin empeorar otra familia de escenarios. La descripción vigente, **v8a**, salió de esta prueba de primera llamada (396 muestras por brazo, modelo GLM):

```mermaid
%%{init: {"themeVariables": {"xyChart": {"plotColorPalette": "#F7A41D"}}}}%%
xychart-beta
    title "Elección correcta del modo concept (25 escenarios)"
    x-axis ["v6r (referencia)", "v8a (adoptada)", "v8b", "v8c"]
    y-axis "% de aciertos" 0 --> 100
    bar [72, 84, 88, 77.3]
```

| Brazo | `concept` | Δ vs referencia | IC 95 % | p (test de signos) | Peor otra familia | ¿Adoptado? |
|---|---|---|---|---|---|---|
| v6r (referencia) | 72 % | | | | | |
| **v8a** | **84 %** | **+12 pts** | [+4, +20.7] | **0.021** | z = 0.95 | ✅ **sí** |
| v8b | 88 % | +16 pts | [+8.7, +23.3] | 0.001 | z = 1.71 (control) | ❌ no: empeora el control |
| v8c | 77.3 % | +5.3 pts | [−4, +14.7] | 0.48 | z = 1.88 | ❌ no: no es significativo |

v8b acertaba más en `concept`, pero empeoraba la familia de control, así que se eligió v8a.

Después se midió en **sesiones reales de varios pasos** cuánto usa el modelo la búsqueda por concepto. Antes de este trabajo era el 1 % de 413 búsquedas:

```mermaid
%%{init: {"themeVariables": {"xyChart": {"plotColorPalette": "#16A34A"}}}}%%
xychart-beta
    title "Cuota de búsquedas concept en sesiones reales"
    x-axis ["Antes (413 búsquedas)", "Tras el plan concept (77)", "Tras la auditoría (118)"]
    y-axis "% de búsquedas" 0 --> 20
    bar [1.0, 14.3, 16.1]
```

> Nota de honestidad: los prompts de las sesiones en vivo describían comportamientos, una forma que favorece a `concept`, mientras que la línea base mezclaba trabajo de edición y de análisis. Los detalles están en `tools/grepy-eval/usage/fixtures/`.

| Carpeta de `tools/grepy-eval/` | Qué mide |
|---|---|
| `first_call/` | La primera decisión del modelo (herramienta, modo y operación) con el request real, por brazo |
| `next_call/` | La decisión n-ésima, con un historial de llamadas previas |
| `exact_shaping/` | Recall y precisión de `exact` en búsquedas multilínea y con la salida recortada |
| `graph/` | F1 de callers, callees e impacto por motor, contra una verdad clasificada a mano |
| `concept/` | Recall de `concept` por motor, contra una verdad clasificada a mano |
| `usage/` | Qué hace el modelo con cada salida de Grepy en sesiones reales |

Todo es Python de la biblioteca estándar, corre sin red sobre sus fixtures y un contrato (`integration:grepy-eval-sync`) obliga a que el harness y el código manden la misma descripción.

---

## 🧰 Herramientas del agente

| Herramienta | Para qué sirve | Cuándo está | Para apagarla |
|---|---|---|---|
| `bash` | Tests, builds, git, leer y listar | Siempre | |
| `Grepy` | Búsqueda exacta, por nombre, por concepto y por grafo | Por defecto | `MSWEA_SEARCH_TOOL=bash` |
| `edit_file` | Edición precisa de un archivo ya leído | Con Grepy | `MSWEA_EDIT_TOOL=0` |
| `todo_write` | Lista de tareas visible del turno | Por defecto | `MSWEA_TODO_TOOL=0` |
| `ask_user_question` | Preguntas con opciones al usuario | Por defecto | `MSWEA_ASK_USER_TOOL=0` |
| `exit_plan_mode` | Pide aprobar el plan en `/plan` | Por defecto | `MSWEA_PLAN_TOOL=0` |
| `session_query` | Busca en los registros originales M#/T# tras compactar | Por defecto | `MSWEA_SESSION_QUERY_TOOL=0` |
| `bg_job` | Servidores dev, watchers y suites largas en segundo plano | Por defecto | `MSWEA_JOBS_TOOL=0` |
| `goal_update` | Reporta el avance de `/goal` | Por defecto | `MSWEA_GOAL_TOOL=0` |
| `skill` | Carga un `SKILL.md` bajo demanda | Por defecto | `MSWEA_SKILL_TOOL=0` |
| `read_image` | Mira imágenes del proyecto | Por defecto | `MSWEA_READ_IMAGE_TOOL=0` |
| `ralph` | Rondas con contexto limpio y handoff | Por defecto | `MSWEA_RALPH_TOOL=0` |
| `worktree` | Copias aisladas de git | Por defecto | `MSWEA_WORKTREE_TOOL=0` |
| `terminal` | PTY persistente (REPL, depurador) | Por defecto | `MSWEA_TERMINAL_TOOL=0` |
| `lsp_query` | Definición, referencias, implementaciones y hover | Por defecto | `MSWEA_LSP_TOOL=0` |
| `run_code` | Script Python con el SDK `thrifty` (`files`, `search`, `read`, `shell`) | Por defecto | `MSWEA_PTC_TOOL=0` |
| `subagent` | Crea subagentes (`spawn` / `fork`) | Con `--subagents` | |
| `send_message` | Continúa un subagente con su caché | Con `--subagents` | |
| `subagent_control` | Estado y detención de subagentes | Con `--subagents` | |

La tabla única de herramientas nativas está en `src/miniswe/models/native_tools.zig`, y un contrato comprueba que el parser, el request y el binario coincidan con ella. Cada herramienta que apagas también achica el request, porque su descripción deja de enviarse.

### AIDER: ideas de aider, bajo una bandera

Viene encendido por defecto y se apaga con `MSWEA_AIDER=0`.

| Pieza | Qué hace |
|---|---|
| `edit_check` | Después de editar, revisa la sintaxis del archivo (Zig, Python, JS y JSON). Solo los errores **nuevos** llegan al modelo. |
| `mentions` | Si nombras un archivo largo en tu mensaje, adjunta su mapa de Grepy en la nota del turno. |
| `analysis_only` | Si escribes "solo análisis" o "no modifiques nada", agrega un aviso. `MSWEA_AIDER_ANALYSIS_VETO=1` además bloquea los comandos que escriben. |
| `conventions` | Agrega `AGENTS.md`, `CONVENTIONS.md` o `CLAUDE.md` (recortado) cuando no está ya en el contexto: en el primer turno y en el siguiente a una compactación. |
| `usage` | Registro local de uso, una línea JSON por evento. Lo resume `tools/aider/usage.py`. |

### Subagentes

```mermaid
flowchart TB
    O["🧠 Orquestador<br/>modelo principal"]
    O -- "spawn: contexto limpio,<br/>modelo del pool" --> S1["sub-1<br/>auditar auth"]
    O -- "spawn" --> S2["sub-2<br/>auditar pagos"]
    O -- "fork: hereda el contexto<br/>y su KV-cache" --> S3["sub-3<br/>edge cases del cambio"]
    O -. "background" .-> S4["sub-4<br/>revisar logs"]
    S1 & S2 & S3 -- "resumen" --> O
    O -- "send_message<br/>reutiliza su caché" --> S4
    S1 -. "worktree: true" .-> W1[(".thrifty/worktrees/…")]
    S2 -. "worktree: true" .-> W2[(".thrifty/worktrees/…")]
```

- **`spawn`** arranca un hijo con contexto limpio. Puede usar el modelo del orquestador (`inherit`) o uno del pool autorizado.
- **`fork`** copia el contexto ya leído y aprovecha el KV-cache del padre, sin ensuciar el hilo principal.
- **Fan-out paralelo:** varios hijos corren a la vez en hilos aislados y devuelven sus resúmenes en un solo paso.
- **Background y `send_message`:** un hijo puede seguir trabajando mientras tú editas. Después le mandas instrucciones y reutiliza su caché.
- **Gobierno de modelos:** `--subagent-model`, `--subagent-effort` y `--subagent-models` (o `/settings`) definen el modelo por defecto, el esfuerzo y qué modelos del catálogo puede elegir el orquestador para cada subtarea.
- **Inspector:** `Ctrl+G` o `/subagentes ver` abre una vista en vivo con una pestaña por hijo.

### Plan, Goal y Ralph

| Modo | Cómo se usa | Qué hace |
|---|---|---|
| Plan | `/plan Migrar autenticación a Ed25519` | Solo lectura: explora, pregunta con opciones y pide aprobar el plan antes de editar. `/plan off` sale. |
| Goal | `/goal Dejar zig build test en 0 errores` | Rondas autónomas en la misma sesión hasta cumplir todos los criterios. Se puede pausar, reanudar o borrar. |
| Ralph | `/ralph --rounds 4 Migra los módulos legacy` | Cada ronda nace con el contexto **100 % limpio**. La memoria entre rondas es el disco más un handoff acotado (`status`, `summary`, `evidence`, `next_steps`, `blocker`). |

---

## 🧠 Contexto, caché y resiliencia

### Compactación

```mermaid
flowchart LR
    H["Historial"] --> B{"¿Supera el<br/>presupuesto?"}
    B -- no --> SEND["Se envía tal cual<br/>(prefijo estable = cache hit)"]
    B -- sí --> CUT["Corte en frontera de turno"]
    CUT --> KEEP["Turnos recientes<br/>intactos"]
    CUT --> OLD["Turnos viejos"]
    OLD --> SUM["Resumen que se actualiza<br/>en vez de rehacerse"]
    OLD --> REC[("Registros M#/T#<br/>/records, session_query")]
    SUM & KEEP --> SEND
```

Un solo camino cubre `/compact`, la compactación automática y la recuperación cuando el proveedor rechaza un request por tamaño. Los mensajes del usuario y las respuestas finales nunca se parafrasean, y cuando el resumen no cabe, solo se sacrifican las salidas viejas de herramientas.

| Situación | Cuándo compacta | Qué conserva literal |
|---|---|---|
| `/compact` manual | En cualquier momento en que haya algo que resumir | ~20K tokens |
| Automática, sin límite real conocido | Al pasar **300K** tokens, con cualquier modelo | ~100K tokens (queda por debajo del escalón caro de 200K) |
| Límite fijado a mano o informado por el proveedor | Al **80 %** de ese límite (300K → 240K, 64K → 51,2K) | Proporcional |

Los tokens se cuentan como los cuenta el proveedor. Thrifty corrige la estimación cuando un proveedor cuenta distinto: uno que contaba 1,9 veces más hacía que se conservaran 380K reales creyendo que eran 200K. La ventana que declara el catálogo no adelanta la compactación. Para fijar un límite real usa `MSWEA_CONTEXT_WINDOW` o `model.context_window`.

### Caché de prompt

| Mecanismo | Detalle |
|---|---|
| Prefijo estable | Las plantillas del sistema no llevan variables, así que el prefijo es idéntico byte a byte entre llamadas. |
| Afinidad de sesión | Cada sesión manda su `prompt_cache_key` (`thrifty-<id>`). `THRIFTY_CACHE_SESSION` fija una propia. |
| Anthropic | Marcas de `cache_control` en el prefijo. `THRIFTY_CACHE_TTL=1h` pide el TTL extendido (opcional). |
| Gemini y Vertex | Caché explícito con `cachedContents` para el prefijo (instrucciones, herramientas y turnos cerrados), así los contextos de 100K a 500K tokens no se desalojan durante pasos largos de razonamiento. Se crea cuando el prefijo llega a 32 768 tokens (`THRIFTY_GEMINI_CACHE_MIN_TOKENS`), se reemplaza por uno más adelantado cuando el prefijo crece otros 32 768 (`THRIFTY_GEMINI_CACHE_STEP_TOKENS`), dura 30 minutos por defecto y se borra al salir, salvo con `THRIFTY_GEMINI_KEEP_CACHE_ON_EXIT=1`. `THRIFTY_GEMINI_EXPLICIT_CACHE=0` lo apaga. |
| Medición | El footer y `/usage` separan los tokens cacheados, los no cacheados y los de salida, y muestran el porcentaje de aciertos. |

### Resiliencia ante fallos del proveedor

```mermaid
stateDiagram-v2
    [*] --> Enviando
    Enviando --> Recibiendo: llegan datos
    Recibiendo --> [*]: respuesta completa
    Recibiendo --> Corte: 600 s sin datos o 3600 s en total
    Enviando --> Corte: timeout, conexión o 5xx
    Corte --> Esperando: fallo transitorio
    Esperando --> Enviando: reintenta tras 15 s, 30 s, 1 min, 2 min, 5 min
    Esperando --> Cancelado: Esc
    Esperando --> Falla: pasan 8 h sin éxito
    Cancelado --> [*]
    Falla --> [*]
```

| Variable | Default | Qué controla |
|---|---|---|
| `THRIFTY_HTTP_TIMEOUT` | `600` | Segundos sin recibir nada del modelo antes de cortar |
| `THRIFTY_HTTP_TOTAL_TIMEOUT` | `3600` | Tope total de una respuesta (`0` = sin tope) |
| `THRIFTY_AUTO_RETRY_WINDOW` | `28800` | Durante cuánto tiempo se reintenta solo (8 h; `0` lo apaga) |
| `THRIFTY_AUTO_RETRY_BASE_DELAY` | `15` | Espera base, que se multiplica por 1, 2, 4, 8 y 20 |

Los comandos del modelo no tienen límite de tiempo en la TUI, así que los builds y las suites largas terminan normalmente. `Esc` los corta, y `environment.tui_timeout: N` en el `mini.yaml` les pone un tope de N segundos.

---

## 🤝 Modelos y proveedores

```mermaid
pie showData
    title Catálogo de modelos por ruta
    "Gateway local (cliproxy)" : 80
    "z.ai / GLM" : 20
    "Kimi" : 10
    "DeepSeek" : 2
    "Vertex AI" : 2
```

| Prefijo / ruta | Proveedor | Clave |
|---|---|---|
| catálogo `cliproxy` | Gateway local en `127.0.0.1:18317` | sin clave (`CLIPROXY_API_BASE`) |
| `zai/`, `glm-*` | z.ai (GLM coding plan) | `GLM_API_KEY` |
| `kimi-*`, `k3*` | Kimi | `KIMI_API_KEY` |
| `deepseek/`, `deepseek-*` | DeepSeek | `DEEPSEEK_API_KEY` |
| `vertex/<modelo>` | Vertex AI (OAuth de service account) | `VERTEX_CREDENTIALS`, `VERTEX_PROJECT_ID` |
| `gemini/` | Gemini Developer API | `GEMINI_API_KEY` |
| `openrouter/` | OpenRouter | `OPENROUTER_API_KEY` |
| `groq/` · `mistral/` · `xai/` · `moonshotai/` | Groq · Mistral · xAI · Moonshot | `GROQ_API_KEY` · `MISTRAL_API_KEY` · `XAI_API_KEY` · `MOONSHOT_API_KEY` |
| `anthropic…` | Anthropic | `ANTHROPIC_API_KEY` |
| `openai/` o sin prefijo | OpenAI o **cualquier servidor compatible** (Ollama, vLLM, LM Studio…) | `OPENAI_API_KEY` / `OPENAI_API_BASE` |

- Cada ruta acepta su variable `*_API_BASE` para apuntar a tu propio endpoint.
- La base, la clave y el estilo de autenticación de cada modelo se resuelven en un solo lugar (`provider_routes.zig`). Por eso OpenRouter o Kimi nunca reciben la clave de OpenAI, y en los proveedores que exigen clave la petición se corta antes de enviarse si falta.
- **Vertex AI sin gcloud:** `VERTEX_CREDENTIALS` apunta al JSON de un service account. Thrifty firma el JWT RS256 con la biblioteca estándar de Zig (sin openssl), lo cambia por un token OAuth2 de una hora y lo renueva 5 minutos antes de que venza. `VERTEX_LOCATION` es `global` por defecto, y el proyecto sale de `VERTEX_PROJECT_ID` o `GCP_PROJECT_ID`.
- **Búsqueda web nativa:** en los modelos del gateway que la soportan se ofrece la búsqueda web del proveedor. `THRIFTY_NATIVE_WEB_SEARCH=0` la apaga.
- **Catálogo:** cada modelo declara su ventana de contexto, su salida máxima, sus niveles de esfuerzo y si acepta imágenes. `/model` filtra mientras escribes y `/effort` cambia el esfuerzo en vivo.

---

## 📦 Instalación

### Requisitos

| Requisito | Para qué |
|---|---|
| **Zig 0.17.0** | Compilar |
| **libsqlite3** | Historial de sesiones (macOS ya la trae. En Linux: `libsqlite3-dev`) |
| macOS (plataforma principal) o Linux x86_64 / aarch64 | La rama de Linux se compila en cada `zig build test` con `check:linux` |
| *Opcional:* `rg`, Node/npm, `uv` | Grepy (se instala solo la primera vez) |
| *Opcional:* `python3` | `run_code` y `tools/grepy-eval` |
| *Opcional:* Docker, Singularity, `bwrap`, `tmux` | Entornos alternativos, sandbox en Linux y algunos e2e |

### Compilar

```sh
git clone https://github.com/tonnygeek-jamat/Thrifty.git
cd Thrifty

# Binario diario, optimizado (ReleaseSafe) → zig-out/thrifty/bin/thrifty
zig build install:thrifty

# Opcional: añadirlo al PATH
export PATH="$PWD/zig-out/thrifty/bin:$PATH"
thrifty --version
```

> ⚠️ `zig build` sin argumentos ejecuta **todos** los contratos, porque ese es el paso por defecto. Para solo compilar usa `zig build check` o `zig build install:thrifty`.

| Paso de build | Qué hace |
|---|---|
| `zig build install:thrifty` | Instala `thrifty` (ReleaseSafe) en `zig-out/thrifty/bin` |
| `zig build install -Doptimize=ReleaseSafe` | Instala todos los binarios optimizados en `zig-out/bin` |
| `zig build install:<binario>` | Instala uno solo: `mini`, `mini-extra`, `mini-tui`… |
| `zig build check` | Compila sin ejecutar pruebas |
| `zig build check:linux` | Compila los objetos de `thrifty` y `mini` para Linux x86_64 y aarch64, sin enlazar |
| `zig build fmt` | Verifica el formato de `src/` y `build.zig` |
| `zig build test` | Corre los 787 contratos |
| `zig build test:unit` · `test:integration` · `test:e2e` | Corre una capa |
| `zig build unit:<nombre>` | Corre un contrato, por ejemplo `zig build unit:grepy` |
| `-Dstrip=true` | Quita los símbolos de depuración de los binarios |

### Binarios que se generan

| Binario | Qué es |
|---|---|
| `thrifty` / `mini-tui` | La TUI (`thrifty` es el build ReleaseSafe de uso diario) |
| `mini` / `mini-swe-agent` | El CLI clásico de mini-swe-agent |
| `mini-extra` / `mini-e` | Subcomandos: `config`, `inspect`, `swebench`, `swebench-single`, `programbench` |
| `mini-hello-world` | Ejemplo mínimo del agente |

---

## 🚀 Uso

### Configura una clave

Thrifty lee un `.env` global, compatible con mini-swe-agent:

- macOS: `~/Library/Application Support/mini-swe-agent/.env`
- Linux: `~/.config/mini-swe-agent/.env` (o `$XDG_CONFIG_HOME/mini-swe-agent/.env`)
- En cualquier sistema, `MSWEA_GLOBAL_CONFIG_DIR` cambia esa carpeta.

```sh
# ejemplo de .env
MSWEA_MODEL_NAME=glm-5.3
GLM_API_KEY=tu-clave
# o, para un modelo local compatible con OpenAI:
# OPENAI_API_BASE=http://localhost:11434/v1
```

### Arranque

```sh
thrifty                                   # abre la TUI en el directorio actual
thrifty "Revisa los tests que fallan y corrígelos"   # con un prompt inicial
thrifty -m claude-opus-5-5 -c             # otro modelo y continúa la última sesión
thrifty -r                                # elige una sesión para restaurar
thrifty --no-yolo --sandbox               # modo prudente: aprobación + sandbox de SO
thrifty --subagents --subagent-model gemini-3.8-flash \
        --subagent-models gemini-3.8-flash,claude-opus-5-5
```

| Flag | Qué hace |
|---|---|
| `-m`, `--model` | Modelo (por defecto, `MSWEA_MODEL_NAME`) |
| `-c`, `--continue` | Restaura la sesión más reciente de este directorio |
| `-r`, `--resume [ID]` | Restaura una sesión por ID o prefijo. Sin ID abre la lista |
| `--yolo` / `--no-yolo` | Acceso total (por defecto) o aprobación para comandos destructivos |
| `--multitask` / `--no-multitask` | Lecturas en paralelo (por defecto) o todo en serie |
| `--sandbox` | Sandbox de SO `workspace-write` |
| `--subagents` | Activa `subagent`, `send_message` y `subagent_control` |
| `--subagent-model`, `--subagent-effort`, `--subagent-models` | Modelo, esfuerzo y pool de los subagentes |
| `--version`, `--help` | Versión y ayuda |

La TUI necesita un TTY real en stdin.

### Sesiones desde la línea de comandos

```sh
thrifty sessions                          # sesiones de este directorio
thrifty sessions --all -n 50              # de todos los directorios
thrifty sessions export <id> sesion.md    # a Markdown (o --json)
thrifty sessions rm <id|prefijo>          # respeta el candado si la sesión está abierta
thrifty sessions prune --days 30 --keep 10 --dry-run
```

`THRIFTY_SESSIONS_DIR` cambia la carpeta del historial. Sin `HOME` ni esa variable no hay historial, y Thrifty nunca lo escribe en tu directorio de trabajo.

### Comandos dentro de la TUI

<details open>
<summary><b>Los 29 comandos slash</b></summary>

| Categoría | Comando | Descripción |
|---|---|---|
| General | `/help [tema]` | Ayuda y recetario (`/help subagentes`, `/help sandbox`…) |
| | `/clear` | Limpia la conversación |
| | `/quit` (`/exit`) | Termina la sesión |
| Sesión | `/new` | Empieza una sesión nueva (la actual queda guardada) |
| | `/resume [id\|n]` | Restaura una sesión (Tab: todos los directorios) |
| | `/rename <título>` | Renombra la sesión |
| | `/compact [guía]` | Resume los turnos viejos |
| | `/records [texto]` | Busca en lo que resumió la última compactación |
| | `/revert` | Deshace las ediciones del último turno |
| Flujos | `/plan [off\|tarea]` | Modo plan de solo lectura |
| | `/goal [objetivo\|pause\|resume\|clear]` | Objetivo autónomo de varias rondas |
| | `/ralph [--rounds N] <tarea>` | Rondas con contexto 100 % limpio |
| | `/skills [nombre]` | Lista o carga skills (`/<skill>` también) |
| | `/worktree [list\|create\|diff\|apply\|remove]` | Worktrees aislados |
| | `/terminals [list\|close <id\|all>]` | Terminales PTY persistentes |
| | `/jobs [kill\|<pgid>]` | Procesos en segundo plano |
| | `/subagentes [on\|off\|status\|ver\|stop]` | Subagentes en caliente |
| Modelo | `/model <id-o-filtro>` | Cambia de modelo en vivo (`Ctrl+P`) |
| | `/effort [auto\|low\|medium\|high]` | Esfuerzo de razonamiento |
| | `/settings […]` | Modelos y pool de subagentes |
| Cuenta | `/usage` | Costo, tokens y caché de la sesión |
| | `/limits [steps N] [cost X]` | Límites de pasos y de costo |
| Medios | `/image <ruta>` (`/img`) | Adjunta una imagen |
| | `/paste` | Imagen del portapapeles (`Ctrl+V`) |
| Vista | `/verbose`, `/tools`, `/thinking` `[on\|off]` | Qué se muestra en vivo |
| | `/yolo [on\|off]` | Acceso total o con aprobación |
| | `/theme [dark\|aurora\|tokyo\|amber\|light\|auto]` | Tema de color |

</details>

### Atajos

| Atajo | Acción |
|---|---|
| `Enter` | Enviar |
| `Alt+Enter` o `Ctrl+J` | Nueva línea en el composer |
| `Esc` | Corta el turno en vuelo (HTTP, proceso o paso) o cierra un menú |
| `Ctrl+C` (dos veces) | Salir |
| `Ctrl+P` | Selector de modelo (conserva tu borrador) |
| `Ctrl+O` | Visor de la transcripción completa (`PgUp`/`PgDn` para desplazarte) |
| `Ctrl+G` | Inspector de subagentes |
| `Ctrl+V` | Pegar una imagen del portapapeles |
| `Ctrl+K` / `Ctrl+U` / `Ctrl+W` | Borrar hasta el final de la línea, hasta el inicio o la palabra anterior |
| `Ctrl+Y` | Pegar lo último que borraste con `Ctrl+K` o `Ctrl+U` |
| `Ctrl+_` | Deshacer en el composer |
| `Ctrl+←` / `Ctrl+→` | Saltar por palabras |
| `Ctrl+L` | Redibujar la pantalla |
| `Ctrl+Z` | Suspender (vuelves con `fg`) |
| `@ruta/archivo` | Adjunta el mapa de símbolos de un archivo |
| `@sesion:last` · `@session:<id>` | Trae el contexto reciente de otra sesión del mismo workspace |

---

## ⚙️ Configuración

<details>
<summary><b>Variables de entorno principales</b></summary>

| Variable | Default | Qué controla |
|---|---|---|
| `MSWEA_MODEL_NAME` | | Modelo por defecto |
| `MSWEA_SEARCH_TOOL` | `grepy` | `bash` desactiva Grepy |
| `MSWEA_AIDER` | encendido | Revisión de sintaxis tras editar, menciones y convenciones (`0` la apaga) |
| `MSWEA_AIDER_ANALYSIS_VETO` | apagado | `1`: con "solo análisis", bloquea los comandos que escriben |
| `MSWEA_<X>_TOOL` | encendido | `0` apaga una herramienta nativa (ver la tabla de herramientas) |
| `MSWEA_GREPY_REQUIRED` | | `1`: no arranca sin Grepy |
| `MSWEA_GREPY_PREFLIGHT_BUDGET_S` | `20` | Segundos para instalar Grepy al arrancar |
| `MSWEA_GREPY_INITIAL_BUILD_BUDGET_S` | `12` | Espera del primer índice |
| `MSWEA_CONTEXT_WINDOW` | | Límite real de contexto para la compactación |
| `MSWEA_GLOBAL_CONFIG_DIR` | según el SO | Carpeta del `.env` y del `mini.yaml` globales |
| `THRIFTY_SESSIONS_DIR` | `~/.thrifty/sessions` | Dónde vive el historial |
| `THRIFTY_MULTITASK` | `1` | `0`: todo en serie |
| `THRIFTY_DESCRIBE_COMMANDS` | `1` | `0`: el modelo no titula cada comando |
| `THRIFTY_CACHE_SESSION` | `thrifty-<id>` | `prompt_cache_key` propia |
| `THRIFTY_CACHE_TTL` | | `1h`: TTL extendido de caché |
| `THRIFTY_GEMINI_EXPLICIT_CACHE` | encendido | `0` apaga el caché explícito de Gemini/Vertex |
| `THRIFTY_NATIVE_WEB_SEARCH` | encendido | `0` apaga la búsqueda web nativa |
| `THRIFTY_HTTP_TIMEOUT` | `600` | Segundos de silencio del modelo antes de cortar |
| `THRIFTY_HTTP_TOTAL_TIMEOUT` | `3600` | Tope total de una respuesta |
| `THRIFTY_AUTO_RETRY_WINDOW` | `28800` | Ventana de reintento automático |
| `THRIFTY_AUTO_RETRY_BASE_DELAY` | `15` | Espera base entre reintentos |
| `VERTEX_CREDENTIALS` · `VERTEX_PROJECT_ID` · `VERTEX_LOCATION` | · · `global` | Vertex AI |
| `TX_THEME` | auto | `light` o `dark` sin preguntarle al terminal |

</details>

La configuración del agente (plantillas de sistema e instancia, límites, entorno) sigue el formato YAML de mini-swe-agent. Las configuraciones integradas están en `src/miniswe/config/`: `default`, `mini`, `mini_textbased` y, en `benchmarks/`, `swebench*.yaml` y `programbench.yaml`.

- **La TUI** usa el `mini.yaml` de la carpeta de configuración global si existe, y si no, el integrado.
- **`mini` y `mini-extra`** aceptan `-c` varias veces, con un archivo (`-c mi_config.yaml`) o con un valor suelto (`-c agent.step_limit=50`).
- **Convenciones del proyecto:** `AGENTS.md`, `CONVENTIONS.md` y `CLAUDE.md` se agregan a la nota del turno cuando no están ya en el contexto.

---

## 🧪 Benchmarks y compatibilidad con mini-swe-agent

```sh
mini -m glm-5.3 -t "Arregla el bug de paginación"              # agente clásico, sin TUI
mini-extra swebench --subset verified --split test -w 8 -o resultados/   # lote en paralelo
mini-extra swebench-single --subset verified --instance <id>    # una sola instancia
mini-extra programbench -o resultados-pb/                       # ProgramBench
mini-extra inspect resultados/                                  # explorador de trayectorias
```

| Subcomando | Flags principales |
|---|---|
| `swebench` | `--subset`, `--split`, `--slice`, `--filter`, `--shuffle`, `-w/--workers`, `-m/--model-name`, `-c/--config`, `-o/--output-path` |
| `swebench-single` | `--subset`, `--split`, `--instance`, `-m`, `--model-class`, `--agent-class`, `-y/--yolo`, `-l/--cost-limit`, `-c`, `-o` |
| `programbench` | `--slice`, `--filter`, `--shuffle`, `-w`, `-m`, `-c`, `-o` |
| `inspect` | `PATH`, `--reasoning`, `--steps`, `--mode` |

La versión (`2.4.6`) y los nombres de los binarios (`mini-swe-agent`, `mini-e`) siguen a los de upstream para que los scripts existentes funcionen igual.

---

## ✅ Pruebas: desarrollo guiado por contratos

Thrifty se construyó **contrato por contrato**. Cada archivo en `tests/` es un contrato registrado en `build.zig`. Al principio importaban módulos que todavía no existían, así que `zig build` fallaba completo y se fue desbloqueando a medida que se implementaba cada módulo.

```mermaid
%%{init: {"themeVariables": {"xyChart": {"plotColorPalette": "#6E56CF"}}}}%%
xychart-beta
    title "Contratos por capa"
    x-axis ["Unitarios", "Integración", "End-to-end"]
    y-axis "contratos" 0 --> 350
    bar [309, 239, 239]
```

```mermaid
flowchart LR
    subgraph U["Unitarios · 309"]
        u1["Módulos puros<br/>yaml, template, grepy, retry…"]
    end
    subgraph I["Integración · 239"]
        i1["ThriftyApp con transporte<br/>HTTP y shell reales"]
    end
    subgraph E["End-to-end · 239"]
        e1["El binario real en un PTY,<br/>tmux real, servidor HTTP falso,<br/>disco lleno con hdiutil…"]
    end
    U --> I --> E
```

Lo que cubren los e2e va más allá de lo habitual:

- ráfagas de cambios de tamaño en un tmux real, y `Esc` a los 0, 50 y 100 ms después de un resize;
- salidas de 70 MB y sesiones de más de 1 MiB;
- disco lleno durante `edit_file` y `/revert` (con un volumen creado con `hdiutil`);
- subagentes paralelos sobre el mismo archivo;
- procesos en segundo plano sin huérfanos tras `SIGHUP` y `SIGTERM`;
- temas en terminales de 256 colores, y cómo se ve todo en iTerm2, Ghostty y terminales desconocidos.

Varios contratos usan `tests/vt_scrollback.zig`, un emulador VT con scrollback, para comprobar lo que de verdad quedaría en la pantalla y en el historial del terminal.

**Regla del proyecto:** ningún contrato se modifica sin una entrada justificada y autorizada en [`contratos_violados_autorizados.md`](contratos_violados_autorizados.md).

### Auditorías adversariales

Además de los contratos, el proyecto pasa por auditorías periódicas con varios revisores por área y un verificador adversarial para cada hallazgo. La auditoría del 7-dic-2026 usó 26 auditores y conservó 410 de 415 hallazgos (403 confirmados) en las categorías de bugs, regresiones, gaps, seguridad, rendimiento y pruebas. Cada hallazgo corregido entra como contrato de regresión en `build.zig` (los comentarios `// auditoría 2026-12-07 …`).

```sh
zig build test            # todo
zig build test:unit       # rápido
zig build e2e:tui-yolo    # un contrato e2e
```

---

## 🗂️ Estructura del repositorio

```text
Thrifty/
├── build.zig                    # binarios, 787 contratos y pasos de build
├── contratos_violados_autorizados.md
├── src/
│   ├── bin/                     # puntos de entrada: mini, mini-extra, mini-tui (thrifty)
│   ├── miniswe.zig              # raíz del módulo (≈ minisweagent/__init__.py)
│   └── miniswe/
│       ├── agents/              # DefaultAgent, InteractiveAgent
│       ├── environments/        # local, docker, singularity, bubblewrap
│       ├── models/              # litellm, proveedores, rutas, SSE, caché, Vertex OAuth
│       ├── run/                 # CLI, SWE-bench, ProgramBench, inspector
│       ├── config/              # YAML integrados (default, mini, benchmarks/)
│       ├── aider/               # revisión de sintaxis, menciones, convenciones
│       ├── grepy*.zig           # Grepy: rutas, índice, lectura, forma, semble, cbm
│       ├── subagent.zig · ralph.zig · goal.zig · worktree.zig · sandbox.zig
│       ├── bg_jobs.zig · persistent_pty.zig · lsp_bridge.zig · ptc.zig
│       ├── yaml.zig · template.zig · serialize.zig · httpclient.zig …
│       └── tui/                 # la carcasa TUI
│           ├── app.zig          # ThriftyApp: el anfitrión del agente
│           ├── input/ · render_engine/ · terminal/ · event_loop.zig
│           ├── transcript/ · footer/ · output/ · assistant/
│           ├── compaction/ · execution/ · permissions/ · session/
│           └── slash_commands/ · usage/ · workspace/ · auth/ · mcp/
├── tests/
│   ├── unit/ · integration/ · e2e/
│   ├── helpers.zig
│   └── vt_scrollback.zig        # emulador VT con scrollback para los contratos
└── tools/
    ├── grepy-eval/              # harness de evaluación de Grepy (Python stdlib)
    ├── aider/usage.py           # resumen del registro de uso
    └── debug/                   # utilidades de depuración de requests
```

---

## 🧱 Limitaciones conocidas

- **Windows no está soportado.** Las plataformas son macOS y Linux.
- **Proxies HTTP:** si hay un proxy configurado en el entorno, Thrifty lo avisa, pero las peticiones al modelo van directas.
- **MCP:** la carcasa trae los menús y el contrato de datos de MCP, pero el runtime todavía no está portado.
- **Seguridad:** `--no-yolo` y `--sandbox` siguen en desarrollo. Para código no confiable, usa un contenedor o una máquina virtual.
- **Tamaño del primer request:** con todas las herramientas encendidas, sus descripciones ocupan varios KB. Apagar las que no uses con `MSWEA_<X>_TOOL=0` lo reduce.
- **Linux:** se compila en cada `zig build test` (`check:linux`), pero el desarrollo y las pruebas diarias se hacen en macOS. Algunos e2e usan herramientas exclusivas de macOS, como `hdiutil`.

## 🛠️ Solución de problemas

| Síntoma | Qué hacer |
|---|---|
| Grepy no se instala (sin red, sin npm) | La sesión sigue con bash. Para no intentarlo, usa `MSWEA_SEARCH_TOOL=bash`. |
| "Requiere un TTY real" | Ejecuta `thrifty` directamente en una terminal, no con la entrada redirigida. |
| El modelo no responde y se corta | Sube `THRIFTY_HTTP_TIMEOUT` para modelos que piensan mucho antes de emitir. |
| Los colores se ven mal | Fuerza el tema con `TX_THEME=dark` o `TX_THEME=light`, o usa `/theme`. |
| Falta una clave | El aviso dice qué variable falta y para qué proveedor, por ejemplo `falta GLM_API_KEY para z.ai`. |
| Quieres empezar de cero | `/new` abre una sesión limpia y `thrifty sessions prune` borra las viejas. |

---

## 🛣️ Historia del proyecto

```mermaid
%%{init: {"theme": "base", "themeVariables": {"cScale0": "#6E56CF", "cScaleLabel0": "#ffffff", "cScale1": "#0A7EA4", "cScaleLabel1": "#ffffff", "cScale2": "#16A34A", "cScaleLabel2": "#ffffff"}}}%%
timeline
    title De cero a agente completo
    section Octubre 2026
        26 oct : Primer commit, la TUI en Zig de mini-swe-agent
               : Paridad visual con fx y comandos en vivo
        29 oct : Ejecución paralela de herramientas con semántica de barrera
               : Persistencia en un worker de fondo
    section Noviembre 2026
        1 nov : Grepy v2 con semble, cbm e indexador de fondo
              : Grepy en la lectura con mapas de archivo
              : Bandera AIDER
        7 nov : concept en el día a día con re-rank y orientación del turno
        13 nov : Mejoras visuales, spinner vivo, temas, pickers y Ctrl+O
        19 nov : Auditoría integral de backend, TUI, CLI y runners
        28 nov : todo_write, edit_file, caché Gemini y Vertex, yolo por defecto
    section Diciembre 2026
        30 nov a 11 dic : Subagentes, sandbox, Ralph, worktrees, LSP, PTC y terminales
        7 dic : Auditoría adversarial con 26 auditores
```

### Hacia dónde va

- [ ] Releases con binarios precompilados para macOS (arm64/x86_64) y Linux (x86_64/aarch64)
- [ ] CI en GitHub Actions con `zig build test:unit`, `check:linux` y `fmt`
- [ ] Una sola puerta de aprobación para todas las herramientas que escriben, incluido el modo `--no-yolo`
- [ ] Runtime MCP (la carcasa ya trae los menús y el contrato de datos)
- [ ] Menos bytes en el primer request cuando hay muchas herramientas encendidas
- [ ] Publicar los resultados de SWE-bench Verified obtenidos con el runner nativo

---

## 🤲 Contribuir

1. Abre un issue con lo que quieres cambiar.
2. Si tu cambio agrega comportamiento, **primero escribe el contrato** en `tests/` y regístralo en `build.zig`.
3. Verifica con `zig build fmt`, `zig build test:unit` y el contrato de tu área (`zig build unit:<nombre>`, `integration:<nombre>`, `e2e:<nombre>`).
4. Si necesitas cambiar un contrato existente, agrega la justificación en `contratos_violados_autorizados.md`.
5. Si tocas la descripción de Grepy, mídela antes en `tools/grepy-eval/` (ver su [README](tools/grepy-eval/README.md)).

Los comentarios y los mensajes de commit del proyecto están en español. Los issues y los PR pueden estar en español o en inglés.

---

## 🙏 Créditos

- **[mini-swe-agent](https://github.com/SWE-agent/mini-swe-agent)**, del equipo de SWE-agent. El núcleo de Thrifty es un port a Zig de su agente, sus configuraciones y sus CLI.
- **fx**: la carcasa TUI (raw mode, decoder de teclas, event loop, render en línea, menús) se portó desde fx. Los archivos portados lo dicen en su encabezado.
- **DeepSeek harness** (`@deepseek-ai/dsh-*`): inspiró el diseño de los subagentes, el sandbox, Ralph, PTC, el puente LSP y la guarda de repeticiones.
- **[aider](https://github.com/Aider-AI/aider)**: inspiró la revisión de sintaxis tras editar, los mapas de archivos mencionados y las convenciones del proyecto (módulo `aider/`).
- **Grepy** se apoya en [ripgrep](https://github.com/BurntSushi/ripgrep), `@zvec/zvec-grep`, semble, [`@colbymchenry/codegraph`](https://www.npmjs.com/package/@colbymchenry/codegraph) y [codebase-memory-mcp](https://github.com/DeusData/codebase-memory-mcp).

---

## 🌎 English summary

**Thrifty** is a terminal coding agent written entirely in **Zig** (~287k lines, no Zig package dependencies, links only libc and libsqlite3). It has two layers:

- **A complete Zig port of [mini-swe-agent](https://github.com/SWE-agent/mini-swe-agent).** It keeps the agent loop, the YAML configs and templates, the local/Docker/Singularity/bubblewrap environments, the `mini` / `mini-extra` CLIs and the SWE-bench / ProgramBench runners, all in one native binary. The Zig `mini` starts in **7.1 ms** (median) versus 431.5 ms for the Python original (**61× faster**) and uses **1.9 MiB** of peak memory versus 45.2 MiB (24× less). Measured on an Apple M5 with macOS 26.4.
- **A full inline TUI on top of that agent.** It adds **Grepy**, a single search tool for the model with exact, filename, semantic and call-graph modes. It also adds parallel read-only tool execution with write barriers, subagents (spawn/fork/background, with KV-cache reuse), plan mode, autonomous goals, fresh-context "Ralph" rounds, budget-driven context compaction (300K trigger), SQLite-backed sessions, per-turn `/revert`, an optional OS sandbox (Seatbelt/bwrap), git worktrees, persistent PTYs, LSP queries, image input, explicit Gemini/Vertex context caching, pure-Zig Vertex AI OAuth, and 114 catalogued models across 10+ providers, plus any OpenAI-compatible endpoint.

It is built **contract-first**: 787 registered contracts (309 unit, 239 integration, 239 end-to-end against the real binary in a PTY and in real tmux). Search-tool changes are adopted only after A/B measurement with real models. For example, the current Grepy description improved correct `concept` routing from 72% to 84% (p = 0.021) with no significant regression elsewhere.

```sh
git clone https://github.com/tonnygeek-jamat/Thrifty.git && cd Thrifty
zig build install:thrifty        # Zig 0.17.0, macOS or Linux
./zig-out/thrifty/bin/thrifty
```

<div align="center">

**Hecho con Zig y con cuidado por [TonnyDev](https://github.com/tonnygeek-jamat).**

</div>
