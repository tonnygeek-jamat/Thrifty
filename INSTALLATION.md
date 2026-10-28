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
zig build install:mini-tui
```

Deja el binario en `zig-out/bin/mini-tui`. `zig build` sin argumentos compila
todo **y corre todos los contratos**, así que tarda bastante más.

## Comando `thrifty`

El binario se llama `mini-tui`; el comando `thrifty` es un enlace a él:

```sh
mkdir -p ~/.local/bin
ln -sf "$PWD/zig-out/bin/mini-tui" ~/.local/bin/thrifty
```

`~/.local/bin` tiene que estar en el `PATH`. Como es un enlace, cada
`zig build install:mini-tui` actualiza `thrifty`; las sesiones que ya estén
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

El plazo también se fija por modelo en `mini.yaml` con `model.model_kwargs.timeout` (segundos, como en litellm), que gana a `THRIFTY_HTTP_TIMEOUT`.

## Primer arranque

```sh
cd tu/proyecto
thrifty
```

Con Grepy activo, el primer arranque en un proyecto instala `zg` y `codegraph`
(si faltan) y construye su índice; lo avisa en la terminal.

Las sesiones se guardan en `~/.thrifty/sessions/sessions.db`:

```sh
thrifty sessions        # las de este directorio (--all: todas)
thrifty -c              # retoma la última de este directorio
thrifty -r <id>         # retoma una por id (basta un prefijo); sin id, elige de la lista
```

## Tests

```sh
zig build test:unit
zig build test:integration   # necesita python3
zig build test:e2e           # necesita python3; compila los binarios antes de correr
zig build test               # los tres
```

Las tres suites también necesitan SQLite: los tests se enlazan con la misma
`libsqlite3`.
