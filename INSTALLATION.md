# Instalación de Thrifty

## Requisitos

| Qué | Para qué | macOS | Linux |
|---|---|---|---|
| Zig **0.17.0** | compilar | tarball de ziglang.org/download | tarball de ziglang.org/download |
| Toolchain de C (libc) | compilar | Xcode Command Line Tools | `build-essential` o equivalente |
| **SQLite 3** (librería de desarrollo) | historial de sesiones (`-c`, `-r`, `/resume`) | ya viene con el sistema | ver abajo |
| ripgrep (`rg`) | Grepy, búsquedas exactas | `brew install ripgrep` | `apt install ripgrep` |
| npm, pnpm o bun | Grepy instala solo `zg` y `codegraph` la primera vez | `brew install node` | el de tu distro |
| python3 | solo para los tests de integración y e2e | ya viene | el de tu distro |

### SQLite en Linux

Thrifty enlaza la `libsqlite3` del sistema. En Linux el paquete de ejecución
(`libsqlite3-0`) no basta: el linker necesita `libsqlite3.so`, que viene en el
paquete de desarrollo.

```sh
# Debian / Ubuntu
sudo apt install libsqlite3-dev

# Fedora / RHEL
sudo dnf install sqlite-devel

# Arch
sudo pacman -S sqlite

# Alpine
sudo apk add sqlite-dev
```

Si falta, `zig build` falla al enlazar con un error parecido a
`unable to find dynamic system library 'sqlite3'`.

## Compilar

```sh
zig build install:thrifty
```

Deja el binario diario en `zig-out/thrifty/bin/thrifty`, siempre en
**ReleaseSafe** (conserva los checks de pánico y no convierte fallos en UB).
`zig build` sin argumentos compila
todo **y corre todos los contratos**, así que tarda bastante más.

## Comando `thrifty`

El binario se llama `mini-tui`; el comando `thrifty` es un enlace a él:

```sh
mkdir -p ~/.local/bin
ln -sf "$PWD/zig-out/thrifty/bin/thrifty" ~/.local/bin/thrifty
```

`~/.local/bin` tiene que estar en el `PATH`. Como es un enlace, cada
`zig build install:thrifty` actualiza `thrifty`; las sesiones que ya estén
abiertas siguen con el binario anterior hasta que las reinicies.

## Configuración

Las claves y la configuración global viven en:

- macOS: `~/Library/Application Support/mini-swe-agent/`
- Linux: `~/.config/mini-swe-agent/`
- `MSWEA_GLOBAL_CONFIG_DIR` cambia esa carpeta.

Ahí van `.env` (las claves) y `mini.yaml` (la configuración). Ejemplo de `.env`:

```sh
GLM_API_KEY=...
KIMI_API_KEY=...
OPENAI_API_KEY=...
ANTHROPIC_API_KEY=...
OPENROUTER_API_KEY=...
```

Solo hacen falta las de los proveedores que vayas a usar. Otras variables útiles:

| Variable | Efecto |
|---|---|
| `MSWEA_MODEL_NAME` | modelo por defecto (o `thrifty -m <modelo>`) |
| `MSWEA_CONFIG_DIR` | carpeta con un `mini.yaml` que reemplaza al integrado |
| `MSWEA_SEARCH_TOOL=bash` | apaga Grepy (no hacen falta `rg`, `zg` ni `codegraph`) |
| `THRIFTY_SESSIONS_DIR` | dónde se guardan las sesiones (default `~/.thrifty/sessions`) |
| `ZAI_API_BASE`, `KIMI_API_BASE`, `CLIPROXY_API_BASE`, `OPENAI_API_BASE` | redirigen cada proveedor a otra URL |
| `THRIFTY_HTTP_TIMEOUT` | plazo total de cada request al modelo, en segundos (default `600`; `0` = sin plazo). Vencido, se reintenta una vez y el turno se cierra con `TimeoutError` |
| `MSWEA_MODEL_RETRY_STOP_AFTER_ATTEMPT` | tope de intentos ante errores transitorios (default `10`; ver «Política de reintentos») |

También hay `thrifty --version` y prompt inicial posicional:

```sh
thrifty --version
thrifty -m zai/glm-5.3-flash "resume qué hiciste en el último turno"
```

Los comandos ejecutados por el modelo no heredan credenciales del host
(`*_TOKEN`, `*_SECRET`, `*_PASSWORD`, `*_API_KEY`, `*_PRIVATE_KEY`, claves
`AWS_*` ni `*_KEY`); `PATH`, `HOME` y las variables explícitas del config sí.

El costo usa `cache_input_cost_per_token` cuando la tabla de precios lo
declara. Si un modelo no declara precio de lectura de cache, Thrifty cobra esa
parte al precio de input fresco para no subreportar el gasto.

El plazo también se fija por modelo en `mini.yaml` con `model.model_kwargs.timeout` (segundos, como en litellm), que gana a `THRIFTY_HTTP_TIMEOUT`.

### Política de reintentos

Se reintentan (con backoff exponencial de 4 a 60 s): 408, 429, 5xx y los errores de transporte. Cortan el turno a la primera: 400/401/403/404/413/426, cualquier otro 4xx (402, 409, 422…), los 3xx (`UnexpectedRedirectError`) y la cuota agotada de z.ai (429 con `error.code` 1113 o 1308). Un 429/503 con cabecera `Retry-After` se respeta si pide hasta 120 s, y mientras se espera el footer muestra «⚠ reintentando n/max en Ns · HTTP 503 | sin conexión | sin respuesta»; un `Retry-After` mayor corta con `RateLimitError`. Los errores de conexión tienen tope propio de 3 intentos (el menor frente a `MSWEA_MODEL_RETRY_STOP_AFTER_ATTEMPT`), y una URL inválida corta sin reintentar. Esc interrumpe la espera. `ProviderModel` (openrouter/portkey/requesty) conserva su clasificación propia con paridad de Python.

### Limitaciones: proxies

Thrifty detecta `HTTP_PROXY`, `HTTPS_PROXY` y `ALL_PROXY` (con las variantes
minúsculas y respetando `NO_PROXY`), pero **todavía no implementa túneles
CONNECT**: los requests al modelo salen directos. Al arrancar verás un aviso
si tu configuración usaría proxy, y el error de conexión lo vuelve a decir.
Loopback (`127.0.0.0/8`, `::1`, `localhost` y `*.localhost`) nunca usa proxy,
así que gateways locales como cliproxy siguen funcionando.

### Rutas por prefijo

En la clase litellm (la del `mini.yaml` integrado) el prefijo del modelo decide a qué proveedor va el request y con qué clave:

| Prefijo | Base por defecto | Variable de base | Clave |
|---|---|---|---|
| `zai/` | `open.bigmodel.cn/api/coding/paas/v4` | `ZAI_API_BASE` | `GLM_API_KEY` |
| `anthropic/…` | `api.anthropic.com/v1` | — | `ANTHROPIC_API_KEY` |
| `openrouter/` | `openrouter.ai/api/v1` | `OPENROUTER_API_BASE` | `OPENROUTER_API_KEY` |
| `gemini/` | `generativelanguage.googleapis.com/v1beta/openai` | `GEMINI_API_BASE` | `GEMINI_API_KEY` |
| `deepseek/` | `api.deepseek.com/v1` | `DEEPSEEK_API_BASE` | `DEEPSEEK_API_KEY` |
| `groq/` | `api.groq.com/openai/v1` | `GROQ_API_BASE` | `GROQ_API_KEY` |
| `mistral/` | `api.mistral.ai/v1` | `MISTRAL_API_BASE` | `MISTRAL_API_KEY` |
| `xai/` | `api.x.ai/v1` | `XAI_API_BASE` | `XAI_API_KEY` |
| `moonshotai/` | `api.moonshot.ai/v1` | `MOONSHOT_API_BASE` | `MOONSHOT_API_KEY` |
| `openai/`, `openai-` | `api.openai.com/v1` | `OPENAI_API_BASE` | `OPENAI_API_KEY` |

Sin prefijo conocido, el modelo va al fallback OpenAI (`OPENAI_API_BASE` o `api.openai.com`, sin exigir clave). Reglas de corte ANTES de enviar: si el prefijo exige clave (`zai/`, `openrouter/`, `gemini/`, …) y falta su `*_API_KEY`, el turno cierra con `falta <KEY> para <proveedor>` en vez de esperar reintentos de un 401 (Kimi del catálogo exige `KIMI_API_KEY`; ya NO cae a `OPENAI_API_KEY`). Los prefijos `azure/`, `google/`, `portkey/` y `requesty/` no tienen ruta en esta clase: usa la `model_class` de ese proveedor o `openai/<id>` con `OPENAI_API_BASE`. En `/model`, un id que no está en el catálogo y no lleva prefijo se rechaza con una sugerencia (un typo ya no manda la conversación a api.openai.com).

## Primer arranque

```sh
cd tu/proyecto
thrifty
```

Con Grepy activo, el primer arranque en un proyecto instala `zg` y `codegraph`
(si faltan) y construye su índice; lo avisa en la terminal.

Las sesiones se guardan en `~/.thrifty/sessions/sessions.db`:

El directorio de sesiones se crea con permisos `0700` y `sessions.db`, sus
archivos WAL/SHM y los candados quedan en `0600`: otras cuentas locales no
pueden leer las conversaciones.

```sh
thrifty sessions        # las de este directorio (--all: todas)
thrifty -c              # retoma la última de este directorio
thrifty -r <id>         # retoma una por id (basta un prefijo); sin id, elige de la lista
thrifty sessions rm <id>          # borra una sesión (falla si sigue abierta)
thrifty sessions export <id>      # markdown seguro por stdout
thrifty sessions export <id> --json sesion.json
thrifty sessions prune --days 30 --keep 20
                                   # poda las viejas conservando las 20 más recientes
thrifty sessions prune --days 30 --dry-run
                                   # muestra lo que borraría, sin tocar la base
thrifty /revert                  # dentro de la TUI, deshace los archivos editados en el último turno
```

`/revert` sólo cubre archivos de texto que los comandos del agente nombraron
(máximo 24 por comando y 1 MiB por archivo), conserva hasta 10 turnos y no
revierte un archivo que tú hayas cambiado después del turno. No ve cambios de
generadores ni formatters que el comando no nombró.

Dentro de la TUI, `/theme light|dark`, `/verbose on|off` y `/tools on|off`
persisten en la misma base privada y se restauran al arrancar. El tema se
detecta del terminal (OSC 11 o `COLORFGBG`) antes de aplicar la preferencia
guardada. `/paste` usa `osascript` en macOS y `wl-paste` o `xclip` en Linux;
`/image` acepta rutas con espacios escapados, comillas y `~`. El turno admite
hasta 8 imágenes y 6 MiB en conjunto; HEIC/HEIF/TIFF/BMP se convierten a PNG
si el sistema tiene `sips`, `heif-convert`, ImageMagick o `ffmpeg`.

## Tests

```sh
zig build test:unit
zig build test:integration   # necesita python3
zig build test:e2e           # necesita python3; compila los binarios antes de correr
zig build test               # los tres
```

Las tres suites también necesitan SQLite: los tests se enlazan con la misma
`libsqlite3`.
