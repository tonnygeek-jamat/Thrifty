<div align="center">

<pre>
   ▐▌
▗▄████▄▖
██ ██ ██
▝▀█▄▄█▀▘
</pre>

# Thrifty

### A terminal coding agent, written 100% in Zig.

**Native · one binary · multi-provider · built to spend few tokens and make the most of the cache**

[![Zig](https://img.shields.io/badge/Zig-0.17.0-F7A41D?logo=zig&logoColor=white)](https://ziglang.org)
[![Version](https://img.shields.io/badge/version-2.4.6-6E56CF)](#)
[![Platforms](https://img.shields.io/badge/platforms-macOS%20%C2%B7%20Linux-2EA44F)](#-installation)
[![Contracts](https://img.shields.io/badge/contracts-787-0A7EA4)](#-tests-contract-driven-development)
[![Startup](https://img.shields.io/badge/startup-7%20ms%20%2861%C3%97%20faster%29-E11D48)](#-performance-zig-vs-the-python-original)
[![Lines of Zig](https://img.shields.io/badge/Zig-~287k%20lines-F7A41D)](#-the-project-in-numbers)
[![Dependencies](https://img.shields.io/badge/dependencies-libc%20%2B%20sqlite3-lightgrey)](#-installation)
[![Based on](https://img.shields.io/badge/core-mini--swe--agent%20port-black)](https://github.com/SWE-agent/mini-swe-agent)

[What it is](#-what-is-thrifty) ·
[Features](#-features) ·
[Performance](#-performance-zig-vs-the-python-original) ·
[Architecture](#-architecture) ·
[Grepy](#-grepy-unified-code-search) ·
[Installation](#-installation) ·
[Usage](#-usage) ·
[Tests](#-tests-contract-driven-development)

</div>

---

## 🧭 What is Thrifty?

**Thrifty** is a coding agent that lives in your terminal. It reads your repository, runs commands, edits files and checks its own changes against your tests, all inside a fast, rich text interface.

It has two layers:

1. **A complete port of [mini-swe-agent](https://github.com/SWE-agent/mini-swe-agent) to Zig.** mini-swe-agent is the minimal agent from the SWE-agent team, the one used to benchmark models on SWE-bench. Thrifty keeps the same agent loop, YAML configs, Jinja-style templates, environments (local, Docker, Singularity, bubblewrap), the `mini` / `mini-extra` CLIs and the **SWE-bench** and **ProgramBench** runners. No Python, no interpreter: one native binary.
2. **A full TUI on top of that agent.** It adds semantic and call-graph code search (**Grepy**), parallel subagents, plan mode, autonomous goals, context compaction, persistent SQLite sessions, `/revert`, an OS sandbox, persistent PTY terminals, LSP, images and 100+ models from 10+ providers.

The name comes from its design principle: **don't waste tokens**. The prompt prefix stays byte-for-byte identical between calls so it hits the KV cache, the footer shows the cache hit rate live, Gemini uses explicit caching, Grepy returns compact results (a ~1 KB impact radius instead of dumping 20 KB of code), and every change to a tool description is measured against real models before it ships.

> **At a glance:** the Zig `mini` CLI starts in **7 ms** versus 431 ms for the Python original (**61× faster**) and uses **24× less memory**. The daily `thrifty` binary is **6.2 MB** and links only libc and libsqlite3. Everything is covered by **787 test contracts**, many of them run against the real binary inside a PTY or a real tmux.

### What it looks like (the binary inside tmux, path anonymized)

```text
   ▐▌      𝒕hrifty v2.4.6 · full access
▗▄████▄▖   ◆ gemini-4-hydrogen
██ ██ ██   ~/projects/my-app · ⎇ main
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

The TUI runs **inline**: it doesn't take over the alternate screen, so the conversation stays in your terminal's native scrollback and search and scrolling keep working as usual. It is tested on tmux, iTerm2, Ghostty and unknown terminals, with support for the Kitty keyboard protocol, `XTVERSION` detection and resizes in the middle of a turn.

---

## ✨ Features

| | Feature | What it does |
|---|---|---|
| ⚡ | **Native Zig** | A `ReleaseSafe` binary with no runtime. It links only libc and libsqlite3 and uses no external Zig packages (there is no `build.zig.zon`). |
| 🔎 | **Grepy** | One search tool for the model with five modes: `exact` (ripgrep), `filename`, `concept` (semantic search), `graph` (callers, callees, impact) and `auto`. It indexes in the background and installs itself. |
| 🧵 | **Multitasking** | Grepy calls and read-only bash commands in the same step run in parallel (up to 8 at a time). Each write runs alone and in order, acting as a barrier. |
| 🤖 | **Subagents** | `spawn` (clean context), `fork` (inherits the parent's context and reuses its KV cache), parallel fan-out, background runs and `send_message` to continue them. Live inspector with `Ctrl+G`. |
| 🗺️ | **Plan mode** | `/plan` explores read-only, asks multiple-choice questions (`ask_user_question`) and asks you to approve the plan (`exit_plan_mode`) before touching anything. |
| 🎯 | **Goals and Ralph** | `/goal` runs autonomous rounds until the criteria are met. `/ralph` runs rounds that each start with a 100% clean context and pass along a structured *handoff*. |
| 🧠 | **Compaction** | Automatic past 300K tokens (keeps ~100K verbatim) and manual with `/compact` (keeps ~20K). Recent turns are never paraphrased, and the originals stay searchable with `/records`. |
| 💾 | **Sessions** | Every step is saved to SQLite (`~/.thrifty/sessions/sessions.db`) by a background worker. Includes `-c`, `-r`, `/resume`, Markdown/JSON export and pruning. |
| ↩️ | **`/revert`** | An edit journal undoes the last turn's file changes, including the ones made by `run_code` and `worktree apply`. |
| 🛡️ | **Safety** | `--no-yolo` mode with an approval card for destructive commands, plus an optional OS sandbox (`--sandbox`: Seatbelt on macOS, bubblewrap on Linux). |
| 🌳 | **Worktrees** | Isolated copies in `.thrifty/worktrees/<slug>` with `diff` and `apply`. Parallel subagents can each edit in their own copy without stepping on each other. |
| 🖥️ | **Terminals and jobs** | Persistent PTY terminals (REPLs, debuggers, `cd`/`export` that stick) and background processes (`bg_job`, `/jobs`) that notify you when they finish. |
| 🧩 | **Skills** | Discovers project and global `SKILL.md` files (`~/.agents/skills`, `~/.claude/skills`, `~/.thrifty/skills`) and loads them only when needed. |
| 🔬 | **LSP and PTC** | `lsp_query` gives definitions, references, implementations and hover. `run_code` runs a Python script with a `thrifty` SDK to work across many files in a single step. |
| 🖼️ | **Images** | Paste images with `Ctrl+V` or use `/image path.png`, and the model has `read_image`. The catalog knows which models accept vision. |
| 🌐 | **Multi-provider** | 114 catalogued models and prefix routes for OpenRouter, Gemini, Vertex AI, DeepSeek, Groq, Mistral, xAI, Moonshot/Kimi, z.ai (GLM), Anthropic, OpenAI and any OpenAI-compatible endpoint, local models included. |
| 📊 | **Cost and cache** | `/usage` shows cost, tokens and cache hits. `/limits` controls steps and cost. The footer splits cached, uncached and output tokens. |
| 🔁 | **Resilience** | If the provider fails transiently (timeout, connection, 5xx), the step retries on its own for up to 8 hours with growing waits. `Esc` cancels it. |
| 🎨 | **Themes** | `dark`, `aurora`, `tokyo`, `amber`, `light` and `auto` (reads the terminal background via OSC 11). |
| 🧪 | **787 contracts** | Unit, integration and end-to-end tests against the real binary (PTY, real tmux, fake HTTP servers, simulated full disk). |

```mermaid
mindmap
  root((Thrifty))
    Agent
      Port of mini-swe-agent
      Tool loop
      Parallel multitasking
      Spawn and fork subagents
      Plan, Goal and Ralph
    Context
      Grepy
      Compaction
      Prompt caching
      SQLite sessions
      File maps
    Safety
      Command approval
      OS sandbox
      Per-turn revert
      Isolated worktrees
    Terminal
      Inline TUI
      Themes
      Kitty, tmux, iTerm2, Ghostty
      Images and clipboard
    Models
      114 in the catalog
      10+ providers
      Vertex with OAuth
      Local endpoints
```

---

## ⚡ Performance: Zig vs. the Python original

Thrifty's `mini` CLI (Zig, `ReleaseSafe`) was benchmarked against `mini-swe-agent==2.4.6` installed from PyPI. Both printed their help (`mini --help`) with the same empty, isolated global config, after 2 warm-up runs, over 20 measured runs.

| Metric | mini-swe-agent 2.4.6 (Python 3.12) | Thrifty `mini` (Zig) | Difference |
|---|---|---|---|
| Startup, median | 431.5 ms | **7.1 ms** | **61× faster** |
| Startup, p95 | 577.1 ms | **10.3 ms** | 56× |
| Peak memory (RSS) | 45.2 MiB | **1.9 MiB** | **24× less** |
| Install size | 504 MB (venv with dependencies) | **2.5 MB** (one binary) | ~200× smaller |

```mermaid
%%{init: {"themeVariables": {"xyChart": {"plotColorPalette": "#E11D48"}}}}%%
xychart-beta
    title "mini --help startup: median in ms (lower is better)"
    x-axis ["mini-swe-agent (Python)", "Thrifty mini (Zig)"]
    y-axis "milliseconds" 0 --> 500
    bar [431.5, 7.1]
```

```mermaid
%%{init: {"themeVariables": {"xyChart": {"plotColorPalette": "#0A7EA4"}}}}%%
xychart-beta
    title "Peak memory in MiB (lower is better)"
    x-axis ["mini-swe-agent (Python)", "Thrifty mini (Zig)"]
    y-axis "MiB" 0 --> 50
    bar [45.2, 1.9]
```

> **Setup:** Apple M5, 16 GB RAM, macOS 26.4, December 2026. This measures process startup and memory, not model speed: in a real session most of the time is spent waiting for the provider. What changes day to day is that there's no interpreter to wait for, no Python environment to maintain, and the binary is a few megabytes.

---

## 🆚 Thrifty vs. mini-swe-agent

| | mini-swe-agent (Python) | Thrifty (Zig) |
|---|---|---|
| Installation | `pip` / `uv` with its dependencies | One binary: `mini` 2.5 MB · `thrifty` 6.2 MB |
| Agent loop, `DefaultAgent` and `InteractiveAgent` | ✓ | ✓ faithful port |
| YAML configs and templates | ✓ Jinja2 | ✓ own Jinja subset, covered by a contract |
| Local, Docker, Singularity and bubblewrap environments | ✓ | ✓ |
| `mini`, `mini-extra`, SWE-bench, ProgramBench and the inspector | ✓ | ✓ same names, flags and version |
| Model client | the litellm library | Its own HTTP client with litellm's interface (chat and responses API, SSE) |
| **What Thrifty adds** | | Inline TUI, Grepy, multitasking, subagents, plan, goal, Ralph, compaction, SQLite sessions, `/revert`, OS sandbox, worktrees, PTY terminals, LSP, PTC, images, explicit Gemini caching, a 114-model catalog |

---

## 📈 The project in numbers

| Metric | Value |
|---|---|
| Zig code in `src/` | **~287,000 lines** in 365 files |
| Test code in `tests/` | **~156,000 lines** in 795 files |
| Contracts registered in `build.zig` | **787** (309 unit · 239 integration · 239 e2e) |
| Tools the model sees | **19** (`bash`, `Grepy` and 17 native tools) |
| TUI slash commands | **29** |
| Catalogued models | **114**, plus prefix routes |
| `thrifty` binary | **6.2 MB**, links only libSystem/libc and libsqlite3 |
| History | **134 commits** across all branches since Oct 26, 2026 |

### Where the code lives

```mermaid
pie showData
    title Lines of Zig by subsystem (src/)
    "TUI (render, input, transcript, footer…)" : 233981
    "Agent core (tools, sessions, sandbox…)" : 20017
    "Models and providers" : 11156
    "Grepy" : 10744
    "AIDER (checks, mentions, conventions)" : 4324
    "CLI and runners (mini, mini-extra, SWE-bench)" : 4817
    "Agents and environments" : 2093
```

<details>
<summary><b>TUI breakdown by module</b></summary>

```mermaid
%%{init: {"themeVariables": {"xyChart": {"plotColorPalette": "#F7A41D"}}}}%%
xychart-beta horizontal
    title "TUI: thousands of lines per module"
    x-axis ["transcript", "footer", "render_engine", "input", "shared", "agent", "terminal", "output", "execution", "assistant", "usage", "compaction"]
    y-axis "thousands of lines" 0 --> 50
    bar [49.2, 28.5, 19.8, 18.6, 17.4, 9.9, 8.1, 7.9, 5.5, 4.2, 4.2, 3.3]
```

| Module | What it contains |
|---|---|
| `transcript/` | Transcript store, viewport and painting, the full-screen `Ctrl+O` viewer, and pruning |
| `output/` | Tool rows (⏺ title, ⎿ command, preview), side-by-side and word-level diffs, the approval card and the reasoning preview |
| `footer/` | The on-screen composer, menus, pickers, questions, prompt queue and status line |
| `render_engine/` | Inline frame building, layout, diffing against the terminal and scroll planning |
| `input/` | Escape decoder (Kitty protocol included), composer editing, paste, kill ring, undo and file completion |
| `terminal/` | Terminal and theme detection, the resize model and safe restore on exit or crash |
| `compaction/` | Budget, cut, summary, records and cache fitting |
| `execution/` | Parallel execution, guards, the `/revert` journal and the impact radius |

</details>

---

## 🧱 Architecture

```mermaid
flowchart TB
    U(["👤 User in the terminal"])
    TUI["🖥️ <b>TUI shell</b><br/>input · event_loop · render_engine<br/>transcript · footer · themes"]
    APP["⚙️ <b>ThriftyApp</b> · app.zig<br/>slash commands · parallel execution + barrier<br/>approval guards · compaction"]
    CORE["🧠 <b>Core</b> · mini-swe-agent port<br/>agents · config · yaml · template · message"]
    MODELS["🔌 <b>Models</b><br/>litellm · sse_stream · provider_routes<br/>model_registry · cache_control · gemini_cache"]
    TOOLS["🧰 <b>Tools</b><br/>bash · Grepy · 17 native tools"]
    ENV["📦 <b>Environments</b><br/>local · docker · singularity · bubblewrap<br/>OS sandbox: Seatbelt / bwrap"]
    DB[("SQLite<br/>sessions.db")]
    P(["☁️ LLM providers<br/>OpenAI-compatible · Anthropic · Vertex…"])
    IDX[("Grepy indexes<br/>zg · semble · codegraph")]

    U <--> TUI
    TUI <--> APP
    APP --> CORE
    APP -- "every step" --> DB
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

| Layer | Where | Responsibility |
|---|---|---|
| TUI shell | `src/miniswe/tui/` | Raw-mode terminal, keyboard, inline rendering, transcript, menus and themes |
| ThriftyApp | `src/miniswe/tui/app.zig` | Hosts the agent: slash commands, tool execution, approvals, compaction and sessions |
| Core | `src/miniswe/*.zig`, `agents/` | The mini-swe-agent port: agent, config, templates, messages and serialization |
| Models | `src/miniswe/models/` | HTTP client, SSE streaming, per-provider routes, catalog, caching, retries and Vertex OAuth |
| Tools | `grepy*.zig`, `native_tools.zig` and their modules | What the model can call |
| Environments | `src/miniswe/environments/`, `sandbox.zig` | Where and how commands run |

### A turn, step by step

```mermaid
sequenceDiagram
    autonumber
    actor U as User
    participant T as TUI
    participant A as ThriftyApp
    participant M as Model (SSE)
    participant X as Execution
    participant D as sessions.db

    U->>T: Types a prompt (with @files or images)
    T->>A: submit
    A->>A: Turn note (conventions, file maps, Grepy orientation)
    loop Until the final answer or the step limit
        A->>M: Request with a stable prefix (KV cache)
        M-->>T: Reasoning and text streamed live
        M-->>A: tool_calls
        alt Read-only run
            A->>X: In parallel (Grepy and read-only bash, up to 8)
        else Write or native tool
            A->>X: Alone and in order, with approval if needed
        end
        X-->>A: Observations (trimmed, spilled to disk if huge)
        A->>D: Saves the step (background worker)
        A->>A: Over budget? Compact
    end
    A-->>T: Final answer with markdown, tables and diffs
    Note over U,A: Esc cancels the HTTP call, the process or the turn at any time.<br/>Anything you type mid-turn is queued as steering.
```

### Multitasking with barriers

```mermaid
flowchart LR
    S["tool_calls of one step"] --> C{"Are the next ones<br/>read-only?"}
    C -- "yes: Grepy and read-only bash" --> PAR["Run in parallel<br/>up to 8, each thread with its own arena"]
    C -- "no: write, native or destructive" --> SER["Runs alone"]
    PAR --> BAR["Barrier"]
    SER --> BAR
    BAR --> MORE{"Any left?"}
    MORE -- yes --> C
    MORE -- no --> OBS["Observations to the model"]
```

A destructive command never joins a parallel group, and native tools (`edit_file`, `terminal`, `lsp_query`…) run on the main thread. With `--no-multitask`, `THRIFTY_MULTITASK=0` or `agent.multitask: false` in `mini.yaml`, everything runs serially.

### Safety layers

```mermaid
flowchart TB
    C["Model action"] --> G2{"Yolo mode?"}
    C -. "identical calls" .-> REP["Repeat guard<br/>reminder at 3, 5 and 8"]
    G2 -->|"no, with --no-yolo"| G3{"Destructive?<br/>rm -rf, push --force, sudo…"}
    G3 -- yes --> CARD["Approval card"]
    G3 -- no --> RUN
    CARD -- approved --> RUN
    G2 -- yes --> RUN["Run"]
    RUN --> SB{"--sandbox"}
    SB -- on --> BOX["Seatbelt / bwrap:<br/>writes only to the workspace and /tmp"]
    SB -- off --> HOST["Normal process"]
    BOX -. "sandbox_escalate" .-> HUMAN["Human approval<br/>(always, even in yolo)"]
    RUN --> J["Edit journal"] --> REV["/revert undoes the turn"]
```

The repeat guard doesn't block anything. When the model repeats the same call with the same arguments 3, 5 and 8 times, it appends a reminder at the end of the context, without touching the cached prefix.

> **Defaults:** `--yolo` is on (no command asks for confirmation), and the sandbox and subagents are off.
>
> ⚠️ **About safety:** Thrifty runs commands with your user permissions. `--no-yolo` and `--sandbox` are defense layers that are still in development, not strong isolation. To work on code you don't trust, run Thrifty inside a container or a virtual machine.

---

## 🔎 Grepy: unified code search

Grepy is the search tool the model sees. A single call covers what `rg`, `find`, a semantic index and a code graph would normally do. Every argument the model sends is single-quoted before it reaches the shell, so a malicious pattern stays inert.

```mermaid
flowchart LR
    Q["Grepy call<br/>query + mode"] --> AUTO{"mode"}
    AUTO -- exact --> RG["ripgrep<br/>literal text or regex"]
    AUTO -- filename --> FN["file or folder<br/>names"]
    AUTO -- concept --> SEM["zg / semble<br/>behavior described in words"]
    AUTO -- graph --> CG["codegraph / codebase-memory-mcp<br/>callers · callees · impact · explore · node · affected"]
    AUTO -- auto --> R{"Query shape"}
    R -- "regex or identifier" --> RG
    R -- "natural-language phrase" --> SEM
    R -- "graph_op without a mode" --> CG
    RG & FN & SEM & CG --> SH["Post-processing<br/>whole-line cuts,<br/>cross-checks, freshness"]
    SH --> OUT["Compact result<br/>for the context"]
```

| Mode | Engine | Use it for | Example query |
|---|---|---|---|
| `exact` | ripgrep | Literal text, regex, every occurrence | `TODO\(auth\)` |
| `filename` | path search | Part of a file or folder name | `session_history` |
| `concept` | zg / semble | A behavior described in words | `where a failed HTTP request is retried` |
| `graph` | codegraph / codebase-memory-mcp | Functions, methods, classes or types by identifier | `leadingParallelGroup` with `graph_op: callers` |
| `auto` | the harness decides | When it's unclear which mode fits | |

In `graph` mode, if the model doesn't ask for another operation, Grepy runs `impact`: the symbol's impact radius, about 1 KB. `explore` dumps the code of everything that resembles the symbol, about 20 KB in a medium-sized repo, so it only runs when asked for.

### Lifecycle

| Stage | What happens |
|---|---|
| Install | If it's missing, it installs at startup: `npm install -g` of `@zvec/zvec-grep` and `@colbymchenry/codegraph`, and in `~/.thrifty/tools`, `semble` (via `uv`) and `codebase-memory-mcp` (pinned download, sha256-verified). |
| Budget | Startup installs get **20 s** in total (`MSWEA_GREPY_PREFLIGHT_BUDGET_S`). With `--yolo` it installs without asking; with `--no-yolo` it asks `[Y/n]`. |
| On failure | The session continues with bash search and doesn't retry for **1 h**, then **6 h**, then **24 h**. `MSWEA_GREPY_REQUIRED=1` makes it stop instead. |
| First index | On a small repo it waits up to **12 s** (`MSWEA_GREPY_INITIAL_BUILD_BUDGET_S`). The rest builds in the background without blocking the TUI. |
| Reading | When reading a large file, the model first gets a symbol map. Thrifty avoids repeated reads and always cuts at whole lines. |
| Editing | If the model changes a definition's signature, Thrifty shows it the callers (`codegraph impact`) before going on. |
| Without Grepy | `MSWEA_SEARCH_TOOL=bash` turns it off entirely, installs included. |

### Measured decisions, not hunches

Every change to Grepy's description is measured in `tools/grepy-eval/` with the TUI's real request and real models, and it's adopted only if it improves without hurting another scenario family. The current description, **v8a**, came out of this first-call test (396 samples per arm, GLM model):

```mermaid
%%{init: {"themeVariables": {"xyChart": {"plotColorPalette": "#F7A41D"}}}}%%
xychart-beta
    title "Correct choice of concept mode (25 scenarios)"
    x-axis ["v6r (baseline)", "v8a (adopted)", "v8b", "v8c"]
    y-axis "% correct" 0 --> 100
    bar [72, 84, 88, 77.3]
```

| Arm | `concept` | Δ vs. baseline | 95% CI | p (sign test) | Worst other family | Adopted? |
|---|---|---|---|---|---|---|
| v6r (baseline) | 72% | | | | | |
| **v8a** | **84%** | **+12 pts** | [+4, +20.7] | **0.021** | z = 0.95 | ✅ **yes** |
| v8b | 88% | +16 pts | [+8.7, +23.3] | 0.001 | z = 1.71 (control) | ❌ no: hurts control |
| v8c | 77.3% | +5.3 pts | [−4, +14.7] | 0.48 | z = 1.88 (control) | ❌ no: not significant |

v8b scored higher on `concept` but hurt the control family, so v8a was chosen.

The next step measured how often the model uses concept search in **real multi-step sessions**. Before this work it was 1% of 413 searches:

```mermaid
%%{init: {"themeVariables": {"xyChart": {"plotColorPalette": "#16A34A"}}}}%%
xychart-beta
    title "Share of concept searches in real sessions"
    x-axis ["Before (413 searches)", "After the concept plan (77)", "After the audit (118)"]
    y-axis "% of searches" 0 --> 20
    bar [1.0, 14.3, 16.1]
```

> Honesty note: the live-session prompts described behaviors, a shape that favors `concept`, while the baseline mixed editing and analysis work. The details are in `tools/grepy-eval/usage/fixtures/`.

| `tools/grepy-eval/` folder | What it measures |
|---|---|
| `first_call/` | The model's first decision (tool, mode and operation) with the real request, per arm |
| `next_call/` | The n-th decision, with a history of previous calls |
| `exact_shaping/` | Recall and precision of `exact` on multiline searches and trimmed output |
| `graph/` | F1 for callers, callees and impact per engine, against hand-labeled ground truth |
| `concept/` | `concept` recall per engine, against hand-labeled ground truth |
| `usage/` | What the model does with each Grepy output in real sessions |

Everything is standard-library Python that runs offline on its fixtures, and a contract (`integration:grepy-eval-sync`) forces the harness and the code to send the same description.

---

## 🧰 Agent tools

| Tool | What it's for | When it's available | To turn it off |
|---|---|---|---|
| `bash` | Tests, builds, git, reading and listing | Always | |
| `Grepy` | Exact, filename, concept and graph search | Default | `MSWEA_SEARCH_TOOL=bash` |
| `edit_file` | Precise edits to a file that was already read | With Grepy | `MSWEA_EDIT_TOOL=0` |
| `todo_write` | A visible task list for the turn | Default | `MSWEA_TODO_TOOL=0` |
| `ask_user_question` | Multiple-choice questions to the user | Default | `MSWEA_ASK_USER_TOOL=0` |
| `exit_plan_mode` | Asks you to approve the plan in `/plan` | Default | `MSWEA_PLAN_TOOL=0` |
| `session_query` | Searches the original M#/T# records after compaction | Default | `MSWEA_SESSION_QUERY_TOOL=0` |
| `bg_job` | Dev servers, watchers and long suites in the background | Default | `MSWEA_JOBS_TOOL=0` |
| `goal_update` | Reports `/goal` progress | Default | `MSWEA_GOAL_TOOL=0` |
| `skill` | Loads a `SKILL.md` on demand | Default | `MSWEA_SKILL_TOOL=0` |
| `read_image` | Looks at images in the project | Default | `MSWEA_READ_IMAGE_TOOL=0` |
| `ralph` | Fresh-context rounds with a handoff | Default | `MSWEA_RALPH_TOOL=0` |
| `worktree` | Isolated git copies | Default | `MSWEA_WORKTREE_TOOL=0` |
| `terminal` | Persistent PTY (REPL, debugger) | Default | `MSWEA_TERMINAL_TOOL=0` |
| `lsp_query` | Definitions, references, implementations and hover | Default | `MSWEA_LSP_TOOL=0` |
| `run_code` | Python script with the `thrifty` SDK (`files`, `search`, `read`, `shell`) | Default | `MSWEA_PTC_TOOL=0` |
| `subagent` | Creates subagents (`spawn` / `fork`) | With `--subagents` | |
| `send_message` | Continues a subagent with its cache | With `--subagents` | |
| `subagent_control` | Subagent status and stopping | With `--subagents` | |

The single table of native tools lives in `src/miniswe/models/native_tools.zig`, and a contract checks that the parser, the request and the binary all match it. Every tool you turn off also shrinks the request, since its description is no longer sent.

### AIDER: ideas from aider, behind one flag

AIDER is on by default. `MSWEA_AIDER=0` turns it off.

| Piece | What it does |
|---|---|
| `edit_check` | After an edit, it checks the file's syntax (Zig, Python, JS and JSON). Only **new** errors reach the model. |
| `mentions` | If you name a long file in your message, its Grepy map is attached to the turn note. |
| `analysis_only` | If you write "analysis only", "read-only" or "don't change anything" (Spanish phrasings work too), it adds a notice. `MSWEA_AIDER_ANALYSIS_VETO=1` also blocks the commands that write. |
| `conventions` | Adds `AGENTS.md`, `CONVENTIONS.md` or `CLAUDE.md` (trimmed) when it isn't already in the context: on the first turn and on the turn after a compaction. |
| `usage` | A local usage log, one JSON line per event, summarized by `tools/aider/usage.py`. |

### Subagents

```mermaid
flowchart TB
    O["🧠 Orchestrator<br/>main model"]
    O -- "spawn: clean context,<br/>model from the pool" --> S1["sub-1<br/>audit auth"]
    O -- "spawn" --> S2["sub-2<br/>audit payments"]
    O -- "fork: inherits the context<br/>and its KV cache" --> S3["sub-3<br/>edge cases of the change"]
    O -. "background" .-> S4["sub-4<br/>review logs"]
    S1 & S2 & S3 -- "summary" --> O
    O -- "send_message<br/>reuses its cache" --> S4
    S1 -. "worktree: true" .-> W1[(".thrifty/worktrees/…")]
    S2 -. "worktree: true" .-> W2[(".thrifty/worktrees/…")]
```

- **`spawn`** starts a child with a clean context. It can use the orchestrator's model (`inherit`) or one from the authorized pool.
- **`fork`** copies the context that was already read and reuses the parent's KV cache, without cluttering the main thread.
- **Parallel fan-out:** several children run at once in isolated threads and return their summaries in a single step.
- **Background and `send_message`:** a child can keep working while you edit. Later you send it instructions and it reuses its cache.
- **Model governance:** `--subagent-model`, `--subagent-effort` and `--subagent-models` (or `/settings`) set the default model, the effort level and which catalog models the orchestrator may pick for each subtask.
- **Inspector:** `Ctrl+G` or `/subagents ver` (`ver` is Spanish for *view*) opens a live view with one tab per child.

### Plan, Goal and Ralph

| Mode | How to use it | What it does |
|---|---|---|
| Plan | `/plan Migrate authentication to Ed25519` | Read-only: it explores, asks multiple-choice questions and asks you to approve the plan before editing. `/plan off` leaves plan mode. |
| Goal | `/goal Get zig build test to 0 errors` | Autonomous rounds in the same session until every criterion is met. It can be paused, resumed or cleared. |
| Ralph | `/ralph --rounds 4 Migrate the legacy modules` | Each round starts with a **100% clean** context. The memory between rounds is the disk plus a bounded handoff (`status`, `summary`, `evidence`, `next_steps`, `blocker`). |

---

## 🧠 Context, caching and resilience

### Compaction

```mermaid
flowchart LR
    H["History"] --> B{"Over the<br/>budget?"}
    B -- no --> SEND["Sent as is<br/>(stable prefix = cache hit)"]
    B -- yes --> CUT["Cut at a turn boundary"]
    CUT --> KEEP["Recent turns<br/>untouched"]
    CUT --> OLD["Old turns"]
    OLD --> SUM["A summary that is updated<br/>instead of rewritten"]
    OLD --> REC[("M#/T# records<br/>/records, session_query")]
    SUM & KEEP --> SEND
```

One code path covers `/compact`, automatic compaction and recovery when the provider rejects a request for size. User messages and final answers are never paraphrased, and when the summary doesn't fit, only old tool outputs are sacrificed.

| Situation | When it compacts | What it keeps verbatim |
|---|---|---|
| Manual `/compact` | Any time there is something to summarize | ~20K tokens |
| Automatic, no known real limit | Past **300K** tokens, with any model | ~100K tokens (dropping below the expensive 200K tier) |
| A limit set by hand or reported by the provider | At **80%** of that limit (300K → 240K, 64K → 51.2K) | Proportional |

Tokens are counted the way the provider counts them, and Thrifty corrects its estimate when a provider counts differently: one provider that counted 1.9× more had it keeping 380K real tokens while it believed it kept 200K. The context window declared in the catalog doesn't trigger compaction early. To set a real limit, use `MSWEA_CONTEXT_WINDOW` or `model.context_window`.

### Prompt caching

| Mechanism | Details |
|---|---|
| Stable prefix | The system templates carry no variables, so the prefix is byte-for-byte identical between calls. |
| Session affinity | Each session sends its own `prompt_cache_key` (`thrifty-<id>`). `THRIFTY_CACHE_SESSION` sets your own. |
| Anthropic | `cache_control` markers on the prefix. `THRIFTY_CACHE_TTL=1h` requests the extended TTL (optional). |
| Gemini and Vertex | Explicit caching with `cachedContents` for the prefix (instructions, tools and closed turns), so 100K–500K-token contexts aren't evicted during long reasoning steps. The cache is created once the prefix reaches 32,768 tokens (`THRIFTY_GEMINI_CACHE_MIN_TOKENS`) and replaced by a newer one when the prefix grows another 32,768 (`THRIFTY_GEMINI_CACHE_STEP_TOKENS`). It lasts 30 minutes by default and is deleted on exit unless `THRIFTY_GEMINI_KEEP_CACHE_ON_EXIT=1`. `THRIFTY_GEMINI_EXPLICIT_CACHE=0` turns it off. |
| Measurement | The footer and `/usage` split cached, uncached and output tokens and show the hit rate. |

### Resilience to provider failures

```mermaid
stateDiagram-v2
    [*] --> Sending
    Sending --> Receiving: data arrives
    Receiving --> [*]: complete response
    Receiving --> Cut: 600 s without data or 3600 s in total
    Sending --> Cut: timeout, connection error or 5xx
    Cut --> Waiting: transient failure
    Waiting --> Sending: retries after 15 s, 30 s, 1 min, 2 min, 5 min
    Waiting --> Cancelled: Esc
    Waiting --> Failed: 8 h without success
    Cancelled --> [*]
    Failed --> [*]
```

| Variable | Default | What it controls |
|---|---|---|
| `THRIFTY_HTTP_TIMEOUT` | `600` | Seconds without receiving anything from the model before cutting off |
| `THRIFTY_HTTP_TOTAL_TIMEOUT` | `3600` | Total cap for one response (`0` = no cap) |
| `THRIFTY_AUTO_RETRY_WINDOW` | `28800` | How long it keeps retrying on its own (8 h; `0` turns it off) |
| `THRIFTY_AUTO_RETRY_BASE_DELAY` | `15` | Base wait, multiplied by 1, 2, 4, 8 and 20 |

Model commands have no time limit in the TUI, so builds and long test suites finish normally. `Esc` stops them, and `environment.tui_timeout: N` in `mini.yaml` caps them at N seconds.

---

## 🤝 Models and providers

```mermaid
pie showData
    title Model catalog by route
    "Local gateway (cliproxy)" : 80
    "z.ai / GLM" : 20
    "Kimi" : 10
    "DeepSeek" : 2
    "Vertex AI" : 2
```

| Prefix / route | Provider | Key |
|---|---|---|
| `cliproxy` catalog | Local gateway at `127.0.0.1:18317` | no key (`CLIPROXY_API_BASE`) |
| `zai/`, `glm-*` | z.ai (GLM coding plan) | `GLM_API_KEY` |
| `kimi-*`, `k3*` | Kimi | `KIMI_API_KEY` |
| `deepseek/`, `deepseek-*` | DeepSeek | `DEEPSEEK_API_KEY` |
| `vertex/<model>` | Vertex AI (service account OAuth) | `VERTEX_CREDENTIALS`, `VERTEX_PROJECT_ID` |
| `gemini/` | Gemini Developer API | `GEMINI_API_KEY` |
| `openrouter/` | OpenRouter | `OPENROUTER_API_KEY` |
| `groq/` · `mistral/` · `xai/` · `moonshotai/` | Groq · Mistral · xAI · Moonshot | `GROQ_API_KEY` · `MISTRAL_API_KEY` · `XAI_API_KEY` · `MOONSHOT_API_KEY` |
| `anthropic…` | Anthropic | `ANTHROPIC_API_KEY` |
| `openai/` or no prefix | OpenAI or **any compatible server** (Ollama, vLLM, LM Studio…) | `OPENAI_API_KEY` / `OPENAI_API_BASE` |

- Each route accepts its own `*_API_BASE` variable to point at your own endpoint.
- Each model's base URL, key and auth style are resolved in one place (`provider_routes.zig`). That's why OpenRouter or Kimi never receive your OpenAI key, and for providers that require a key, the request is stopped before it's sent if the key is missing.
- **Vertex AI without gcloud:** `VERTEX_CREDENTIALS` points to a service account JSON. Thrifty signs the RS256 JWT with Zig's standard library (no openssl), exchanges it for a one-hour OAuth2 token and refreshes it 5 minutes before it expires. `VERTEX_LOCATION` defaults to `global`, and the project comes from `VERTEX_PROJECT_ID` or `GCP_PROJECT_ID`.
- **Native web search:** gateway models that support it are offered the provider's own web search. `THRIFTY_NATIVE_WEB_SEARCH=0` turns it off.
- **Catalog:** each model declares its context window, max output, effort levels and whether it accepts images. `/model` filters as you type, and `/effort` changes the effort live.

---

## 📦 Installation

### Requirements

| Requirement | What for |
|---|---|
| **Zig 0.17.0** | Building |
| **libsqlite3** | Session history (macOS ships it; on Linux, install `libsqlite3-dev`) |
| macOS (primary platform) or Linux x86_64 / aarch64 | The Linux build is compiled on every `zig build test` via `check:linux` |
| *Optional:* `rg`, Node/npm, `uv` | Grepy (it installs itself the first time) |
| *Optional:* `python3` | `run_code` and `tools/grepy-eval` |
| *Optional:* Docker, Singularity, `bwrap`, `tmux` | Alternative environments, the Linux sandbox and some e2e tests |

### Build

```sh
git clone https://github.com/tonnygeek-jamat/Thrifty.git
cd Thrifty

# Daily optimized binary (ReleaseSafe) → zig-out/thrifty/bin/thrifty
zig build install:thrifty

# Optional: add it to your PATH
export PATH="$PWD/zig-out/thrifty/bin:$PATH"
thrifty --version
```

> ⚠️ `zig build` with no arguments runs **all** the contracts, because that's the default step. To only build, use `zig build check` or `zig build install:thrifty`.

| Build step | What it does |
|---|---|
| `zig build install:thrifty` | Installs `thrifty` (ReleaseSafe) to `zig-out/thrifty/bin` |
| `zig build install -Doptimize=ReleaseSafe` | Installs every binary, optimized, to `zig-out/bin` |
| `zig build install:<binary>` | Installs a single one: `mini`, `mini-extra`, `mini-tui`… |
| `zig build check` | Builds without running tests |
| `zig build check:linux` | Compiles the `thrifty` and `mini` objects for Linux x86_64 and aarch64, without linking |
| `zig build fmt` | Checks the formatting of `src/` and `build.zig` |
| `zig build test` | Runs all 787 contracts |
| `zig build test:unit` · `test:integration` · `test:e2e` | Runs one layer |
| `zig build unit:<name>` | Runs one contract, for example `zig build unit:grepy` |
| `-Dstrip=true` | Strips debug symbols from the binaries |

### Binaries

| Binary | What it is |
|---|---|
| `thrifty` / `mini-tui` | The TUI (`thrifty` is the ReleaseSafe build for daily use) |
| `mini` / `mini-swe-agent` | The classic mini-swe-agent CLI |
| `mini-extra` / `mini-e` | Subcommands: `config`, `inspect`, `swebench`, `swebench-single`, `programbench` |
| `mini-hello-world` | A minimal agent example |

---

## 🚀 Usage

### Set up a key

Thrifty reads a global `.env` file, compatible with mini-swe-agent:

- macOS: `~/Library/Application Support/mini-swe-agent/.env`
- Linux: `~/.config/mini-swe-agent/.env` (or `$XDG_CONFIG_HOME/mini-swe-agent/.env`)
- On any OS, `MSWEA_GLOBAL_CONFIG_DIR` changes that folder.

```sh
# example .env
MSWEA_MODEL_NAME=glm-5.3
GLM_API_KEY=your-key
# or, for a local OpenAI-compatible model:
# OPENAI_API_BASE=http://localhost:11434/v1
```

### Launch

```sh
thrifty                                         # open the TUI in the current directory
thrifty "Review the failing tests and fix them" # with an initial prompt
thrifty -m claude-opus-5-5 -c                   # another model, continuing the last session
thrifty -r                                      # pick a session to restore
thrifty --no-yolo --sandbox                     # careful mode: approvals + OS sandbox
thrifty --subagents --subagent-model gemini-3.8-flash \
        --subagent-models gemini-3.8-flash,claude-opus-5-5
```

| Flag | What it does |
|---|---|
| `-m`, `--model` | Model (defaults to `MSWEA_MODEL_NAME`) |
| `-c`, `--continue` | Restores the most recent session for this directory |
| `-r`, `--resume [ID]` | Restores a session by ID or unique prefix; without an ID it opens the list |
| `--yolo` / `--no-yolo` | Full access (default) or approval for destructive commands |
| `--multitask` / `--no-multitask` | Parallel reads (default) or everything in series |
| `--sandbox` | `workspace-write` OS sandbox |
| `--subagents` | Enables `subagent`, `send_message` and `subagent_control` |
| `--subagent-model`, `--subagent-effort`, `--subagent-models` | Model, effort and pool for subagents |
| `--version`, `--help` | Version and help |

The TUI needs a real TTY on stdin.

### Sessions from the command line

```sh
thrifty sessions                          # sessions for this directory
thrifty sessions --all -n 50              # across all directories
thrifty sessions export <id> session.md   # as Markdown (or --json)
thrifty sessions rm <id|prefix>           # respects the lock if the session is open
thrifty sessions prune --days 30 --keep 10 --dry-run
```

`THRIFTY_SESSIONS_DIR` changes the history folder. Without `HOME` or that variable there's no history, and Thrifty never writes it to your working directory.

### Commands inside the TUI

<details open>
<summary><b>All 29 slash commands</b></summary>

| Category | Command | Description |
|---|---|---|
| General | `/help [topic]` | Help and cookbook (`/help subagents`, `/help sandbox`…) |
| | `/clear` | Clear the conversation and transcript |
| | `/quit` (`/exit`) | End the session |
| Session | `/new` | Start a new session (the current one stays saved) |
| | `/resume [id\|n]` | Restore a saved session (Tab: every directory) |
| | `/rename <title>` | Name this session for `/resume` |
| | `/compact [guidance]` | Summarize old turns into a fresh window |
| | `/records [text]` | Search what the last compaction summarized |
| | `/revert` | Undo the file edits of the last turn |
| Workflows | `/plan [off\|task]` | Enter read-only plan mode before editing |
| | `/goal [objective\|pause\|resume\|clear]` | Run or manage an autonomous multi-round goal |
| | `/ralph [--rounds N] <task>` | Multi-round loop where each round gets 100% fresh context |
| | `/skills [name]` | List or load discovered skills (`/<skill-name>` also works) |
| | `/worktree [list\|create\|diff\|apply\|remove]` | Manage isolated git worktrees |
| | `/terminals [list\|close <id\|all>]` | Inspect or close persistent PTY terminals |
| | `/jobs [kill\|<pgid>]` | List or stop this session's background processes |
| | `/subagents [on\|off\|status\|ver\|stop]` | Toggle, inspect or stop subagents live (alias of `/subagentes`) |
| Model | `/model <id-or-query>` | Choose the model, live (`Ctrl+P`) |
| | `/effort [auto\|low\|medium\|high]` | Choose how hard the model reasons |
| | `/settings […]` | Subagent catalog models and session preferences |
| Account | `/usage` | Session cost, tokens and cache hits |
| | `/limits [steps N] [cost X]` | Show or raise the step and cost limits |
| Media | `/image <path>` (`/img`) | Attach an image by path |
| | `/paste` | Attach an image from the clipboard (`Ctrl+V`) |
| Appearance | `/verbose`, `/tools`, `/thinking` `[on\|off]` | What is shown live |
| | `/yolo [on\|off]` | Full access, or approval for destructive commands |
| | `/theme [dark\|aurora\|tokyo\|amber\|light\|auto]` | Choose or preview the color theme |

</details>

### Shortcuts

| Shortcut | Action |
|---|---|
| `Enter` | Send |
| `Alt+Enter` or `Ctrl+J` | New line in the composer |
| `Esc` | Cancel the in-flight turn (HTTP, process or step) or close a menu |
| `Ctrl+C` (twice) | Quit |
| `Ctrl+P` | Model picker (keeps your draft) |
| `Ctrl+O` | Full transcript viewer (`PgUp`/`PgDn` to scroll) |
| `Ctrl+G` | Subagent inspector |
| `Ctrl+V` | Paste an image from the clipboard |
| `Ctrl+K` / `Ctrl+U` / `Ctrl+W` | Delete to the end of the line, to the start, or the previous word |
| `Ctrl+Y` | Paste back what you deleted with `Ctrl+K` or `Ctrl+U` |
| `Ctrl+_` | Undo in the composer |
| `Ctrl+←` / `Ctrl+→` | Jump by word |
| `Ctrl+L` | Redraw the screen |
| `Ctrl+Z` | Suspend (come back with `fg`) |
| `@path/to/file` | Attach a file's symbol map |
| `@session:last` · `@session:<id>` | Bring in the recent context of another session from the same workspace |

---

## 🔧 Configuration

<details>
<summary><b>Main environment variables</b></summary>

| Variable | Default | What it controls |
|---|---|---|
| `MSWEA_MODEL_NAME` | | Default model |
| `MSWEA_SEARCH_TOOL` | `grepy` | `bash` disables Grepy |
| `MSWEA_AIDER` | on | Syntax checks after edits, mentions and conventions (`0` turns it off) |
| `MSWEA_AIDER_ANALYSIS_VETO` | off | `1`: with "analysis only", blocks the commands that write |
| `MSWEA_<X>_TOOL` | on | `0` turns off a native tool (see the tools table) |
| `MSWEA_GREPY_REQUIRED` | | `1`: refuse to start without Grepy |
| `MSWEA_GREPY_PREFLIGHT_BUDGET_S` | `20` | Seconds for installing Grepy at startup |
| `MSWEA_GREPY_INITIAL_BUILD_BUDGET_S` | `12` | How long to wait for the first index |
| `MSWEA_CONTEXT_WINDOW` | | Real context limit for compaction |
| `MSWEA_GLOBAL_CONFIG_DIR` | depends on the OS | Folder of the global `.env` and `mini.yaml` |
| `THRIFTY_SESSIONS_DIR` | `~/.thrifty/sessions` | Where the history lives |
| `THRIFTY_MULTITASK` | `1` | `0`: everything in series |
| `THRIFTY_DESCRIBE_COMMANDS` | `1` | `0`: the model doesn't title each command |
| `THRIFTY_CACHE_SESSION` | `thrifty-<id>` | Your own `prompt_cache_key` |
| `THRIFTY_CACHE_TTL` | | `1h`: extended cache TTL |
| `THRIFTY_GEMINI_EXPLICIT_CACHE` | on | `0` turns off explicit Gemini/Vertex caching |
| `THRIFTY_NATIVE_WEB_SEARCH` | on | `0` turns off native web search |
| `THRIFTY_HTTP_TIMEOUT` | `600` | Seconds of model silence before cutting off |
| `THRIFTY_HTTP_TOTAL_TIMEOUT` | `3600` | Total cap for one response |
| `THRIFTY_AUTO_RETRY_WINDOW` | `28800` | Automatic retry window |
| `THRIFTY_AUTO_RETRY_BASE_DELAY` | `15` | Base wait between retries |
| `VERTEX_CREDENTIALS` · `VERTEX_PROJECT_ID` · `VERTEX_LOCATION` | · · `global` | Vertex AI |
| `TX_THEME` | auto | `light` or `dark` without asking the terminal |

</details>

The agent configuration (system and instance templates, limits, environment) follows mini-swe-agent's YAML format. The built-in configs live in `src/miniswe/config/`: `default`, `mini`, `mini_textbased` and, under `benchmarks/`, `swebench*.yaml` and `programbench.yaml`.

- **By default, the TUI** uses the `mini.yaml` in the global config folder if it exists, and the built-in one otherwise.
- **`mini` and `mini-extra`** accept `-c` several times, either with a file (`-c my_config.yaml`) or with a single value (`-c agent.step_limit=50`).
- **Project conventions:** `AGENTS.md`, `CONVENTIONS.md` and `CLAUDE.md` are added to the turn note when they aren't already in the context.

---

## 🏁 Benchmarks and mini-swe-agent compatibility

```sh
mini -m glm-5.3 -t "Fix the pagination bug"                      # classic agent, no TUI
mini-extra swebench --subset verified --split test -w 8 -o results/   # parallel batch
mini-extra swebench-single --subset verified --instance <id>     # a single instance
mini-extra programbench -o results-pb/                           # ProgramBench
mini-extra inspect results/                                      # trajectory browser
```

| Subcommand | Main flags |
|---|---|
| `swebench` | `--subset`, `--split`, `--slice`, `--filter`, `--shuffle`, `-w/--workers`, `-m/--model-name`, `-c/--config`, `-o/--output-path` |
| `swebench-single` | `--subset`, `--split`, `--instance`, `-m`, `--model-class`, `--agent-class`, `-y/--yolo`, `-l/--cost-limit`, `-c`, `-o` |
| `programbench` | `--slice`, `--filter`, `--shuffle`, `-w`, `-m`, `-c`, `-o` |
| `inspect` | `PATH`, `--reasoning`, `--steps`, `--mode` |

The version (`2.4.6`) and the binary names (`mini-swe-agent`, `mini-e`) follow upstream, so existing scripts keep working.

---

## ✅ Tests: contract-driven development

Thrifty was built **contract by contract**. Each file in `tests/` is a contract registered in `build.zig`. At first the contracts imported modules that didn't exist yet, so `zig build` failed outright and was unlocked step by step as each module was implemented.

```mermaid
%%{init: {"themeVariables": {"xyChart": {"plotColorPalette": "#6E56CF"}}}}%%
xychart-beta
    title "Contracts per layer"
    x-axis ["Unit", "Integration", "End-to-end"]
    y-axis "contracts" 0 --> 350
    bar [309, 239, 239]
```

```mermaid
flowchart LR
    subgraph U["Unit · 309"]
        u1["Pure modules<br/>yaml, template, grepy, retry…"]
    end
    subgraph I["Integration · 239"]
        i1["ThriftyApp with real<br/>HTTP transport and shell"]
    end
    subgraph E["End-to-end · 239"]
        e1["The real binary in a PTY,<br/>real tmux, fake HTTP server,<br/>full disk via hdiutil…"]
    end
    U --> I --> E
```

The e2e contracts go well beyond the usual:

- bursts of resizes in a real tmux, and `Esc` 0, 50 and 100 ms after a resize;
- 70 MB outputs and sessions larger than 1 MiB;
- a full disk during `edit_file` and `/revert` (on a volume created with `hdiutil`);
- parallel subagents working on the same file;
- background processes that leave no orphans after `SIGHUP` and `SIGTERM`;
- themes on 256-color terminals, and how everything looks on iTerm2, Ghostty and unknown terminals.

Several contracts use `tests/vt_scrollback.zig`, a VT emulator with scrollback, to check what would really end up on the screen and in the terminal's history.

**Project rule:** no contract changes without a justified, authorized entry in [`contratos_violados_autorizados.md`](contratos_violados_autorizados.md), the contract-change log (in Spanish).

### Adversarial audits

Besides the contracts, the project goes through periodic audits with several reviewers per area and an adversarial verifier for each finding. The December 7, 2026 audit used 26 auditors and kept 410 of 415 findings (403 confirmed), across bugs, regressions, gaps, security, performance and tests. Fixed findings are added to `build.zig` as regression contracts (the `// auditoría 2026-12-07 …` comments).

```sh
zig build test            # everything
zig build test:unit       # fast
zig build e2e:tui-yolo    # a single e2e contract
```

---

## 📁 Repository layout

```text
Thrifty/
├── build.zig                    # binaries, 787 contracts and build steps
├── contratos_violados_autorizados.md   # contract-change log
├── src/
│   ├── bin/                     # entry points: mini, mini-extra, mini-tui (thrifty)
│   ├── miniswe.zig              # module root (≈ minisweagent/__init__.py)
│   └── miniswe/
│       ├── agents/              # DefaultAgent, InteractiveAgent
│       ├── environments/        # local, docker, singularity, bubblewrap
│       ├── models/              # litellm, providers, routes, SSE, caching, Vertex OAuth
│       ├── run/                 # CLI, SWE-bench, ProgramBench, inspector
│       ├── config/              # built-in YAML (default, mini, benchmarks/)
│       ├── aider/               # syntax checks, mentions, conventions
│       ├── grepy*.zig           # Grepy: routing, index, reading, shaping, semble, cbm
│       ├── subagent.zig · ralph.zig · goal.zig · worktree.zig · sandbox.zig
│       ├── bg_jobs.zig · persistent_pty.zig · lsp_bridge.zig · ptc.zig
│       ├── yaml.zig · template.zig · serialize.zig · httpclient.zig …
│       └── tui/                 # the TUI shell
│           ├── app.zig          # ThriftyApp: the agent's host
│           ├── input/ · render_engine/ · terminal/ · event_loop.zig
│           ├── transcript/ · footer/ · output/ · assistant/
│           ├── compaction/ · execution/ · permissions/ · session/
│           └── slash_commands/ · usage/ · workspace/ · auth/ · mcp/
├── tests/
│   ├── unit/ · integration/ · e2e/
│   ├── helpers.zig
│   └── vt_scrollback.zig        # VT emulator with scrollback for the contracts
└── tools/
    ├── grepy-eval/              # Grepy evaluation harness (stdlib Python)
    ├── aider/usage.py           # usage log summary
    └── debug/                   # request debugging utilities
```

---

## 🚧 Known limitations

- **Windows is not supported.** The platforms are macOS and Linux.
- **HTTP proxies:** if a proxy is configured in the environment, Thrifty warns about it, but model requests go direct.
- **MCP:** the shell ships the MCP menus and data contract, but the runtime isn't ported yet.
- **Safety:** `--no-yolo` and `--sandbox` are still in development. For untrusted code, use a container or a virtual machine.
- **First request size:** with every tool on, their descriptions take up several KB. Turning off the ones you don't use with `MSWEA_<X>_TOOL=0` shrinks it.
- **Linux:** it's compiled on every `zig build test` (`check:linux`), but day-to-day development and testing happen on macOS. Some e2e contracts use macOS-only tools such as `hdiutil`.
- **Language:** code comments and commit messages are in Spanish. The interface is mostly in English, with some messages in Spanish.

## 🩺 Troubleshooting

| Symptom | What to do |
|---|---|
| Grepy doesn't install (no network, no npm) | The session continues with bash. To skip it entirely, use `MSWEA_SEARCH_TOOL=bash`. |
| The TUI won't start | It needs a real TTY on stdin: run `thrifty` directly in a terminal, without redirected input. |
| The model goes silent and gets cut off | Raise `THRIFTY_HTTP_TIMEOUT` for models that think for a long time before writing anything. |
| The colors look wrong | Force the theme with `TX_THEME=dark` or `TX_THEME=light`, or use `/theme`. |
| A key is missing | The message names the missing variable and the provider, for example `falta GLM_API_KEY para z.ai` ("GLM_API_KEY missing for z.ai"). |
| You want a fresh start | `/new` opens a clean session, and `thrifty sessions prune` deletes old ones. |

---

## 📅 Project history

```mermaid
%%{init: {"theme": "base", "themeVariables": {"cScale0": "#6E56CF", "cScaleLabel0": "#ffffff", "cScale1": "#0A7EA4", "cScaleLabel1": "#ffffff", "cScale2": "#16A34A", "cScaleLabel2": "#ffffff"}}}%%
timeline
    title From zero to a full agent
    section October 2026
        Oct 26 : First commit, the Zig TUI for mini-swe-agent
               : Visual parity with fx and live commands
        Oct 29 : Parallel tool execution with barrier semantics
               : Persistence in a background worker
    section November 2026
        Nov 1 : Grepy v2 with semble, cbm and a background indexer
              : Grepy in file reads, with file maps
              : The AIDER flag
        Nov 7 : Everyday concept search with re-ranking and turn orientation
        Nov 13 : Visual upgrades, live spinner, themes, pickers and Ctrl+O
        Nov 19 : Full audit of backend, TUI, CLI and runners
        Nov 28 : todo_write, edit_file, Gemini and Vertex caching, yolo by default
    section December 2026
        Nov 30 to Dec 11 : Subagents, sandbox, Ralph, worktrees, LSP, PTC and terminals
        Dec 7 : Adversarial audit with 26 auditors
```

### Where it's headed

- [ ] Releases with prebuilt binaries for macOS (arm64/x86_64) and Linux (x86_64/aarch64)
- [ ] GitHub Actions CI with `zig build test:unit`, `check:linux` and `fmt`
- [ ] A single approval gate for every tool that writes, including in `--no-yolo` mode
- [ ] An MCP runtime (the shell already ships the menus and the data contract)
- [ ] Fewer bytes in the first request when many tools are on
- [ ] Published SWE-bench Verified results from the native runner

---

## 🤲 Contributing

1. Open an issue describing what you want to change.
2. If your change adds behavior, **write the contract first** in `tests/` and register it in `build.zig`.
3. Check your work with `zig build fmt`, `zig build test:unit` and the contract for your area (`zig build unit:<name>`, `integration:<name>`, `e2e:<name>`).
4. If you need to change an existing contract, add the justification to `contratos_violados_autorizados.md`.
5. If you touch Grepy's description, measure it first in `tools/grepy-eval/` (see its [README](tools/grepy-eval/README.md), in Spanish).

Issues and pull requests are welcome in English or Spanish.

---

## 🙏 Credits

- **[mini-swe-agent](https://github.com/SWE-agent/mini-swe-agent)**, by the SWE-agent team. Thrifty's core is a Zig port of its agent, configs and CLIs.
- **fx:** the TUI shell (raw mode, key decoder, event loop, inline rendering, menus) was ported from fx. The ported files say so in their headers.
- **DeepSeek harness** (`@deepseek-ai/dsh-*`): inspired the design of the subagents, the sandbox, Ralph, PTC, the LSP bridge and the repeat guard.
- **[aider](https://github.com/Aider-AI/aider):** inspired the post-edit syntax checks, the maps of mentioned files and the project conventions (the `aider/` module).
- **Grepy** builds on [ripgrep](https://github.com/BurntSushi/ripgrep), `@zvec/zvec-grep`, semble, [`@colbymchenry/codegraph`](https://www.npmjs.com/package/@colbymchenry/codegraph) and [codebase-memory-mcp](https://github.com/DeusData/codebase-memory-mcp).

---

<div align="center">

**Built with Zig, and with care, by [TonnyDev](https://github.com/tonnygeek-jamat).**

</div>
