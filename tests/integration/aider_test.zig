//! CONTRATO integration:aider — la bandera AIDER con piezas reales:
//! ThriftyApp + LitellmModel con transporte HTTP de verdad (un servidor local
//! que hace de modelo y sigue un guion) + entorno local que corre /bin/sh,
//! en un proyecto temporal. Sin runtime de Grepy: los mapas son nativos.
//!
//! Lo que garantiza:
//! a. Con `aider = false` (el default de Options) el MISMO guion no lleva
//!    nada de AIDER a ningún request y las observaciones son las de hoy: los
//!    comandos corren tal cual, sin <edit_check>, sin vetos, sin mapas
//!    adjuntos, y no se escribe el registro de uso.
//! b. F1: una edición que rompe un archivo Zig (y una que rompe uno Python)
//!    trae <edit_check> con el error NUEVO en la misma observación; una
//!    edición a un archivo que ya estaba roto igual no trae nada.
//! c. F5: a lo más 3 notas por turno del usuario; el turno siguiente vuelve
//!    a tener sus 3; la misma nota (archivo + contenido) nunca se repite; un
//!    archivo arreglado se registra como `edit_check_resolved`.
//! d. F2: un mensaje que nombra un archivo de 300 líneas lleva su mapa en la
//!    nota del turno; la lectura con sed ya no adjunta el mapa del resto; un
//!    `graph node <archivo>` posterior contesta "already in your context";
//!    tras editar el archivo, el mapa completo otra vez; el turno siguiente
//!    que lo nombra no lo vuelve a adjuntar (ya está arriba, sin cambios).
//!    El mapa PARCIAL de lo que falta leer (grepy_read) no basta: el
//!    `graph` pedido después trae el entero; el siguiente, la nota corta.
//! e. F3 con el veto encendido (`aider_analysis_veto`, opcional desde
//!    2026-11-01): "solo análisis, no modifiques nada" + `sed -i` → no corre
//!    (archivo intacto, la observación es el veto); `sed -n` y `zig
//!    ast-check` sí corren; el turno siguiente, sin la frase, escribe otra
//!    vez.
//! f. El registro de uso (una línea JSON por evento, sin contenido de
//!    archivos; de un veto, solo el programa) y su analizador
//!    tools/aider/usage.py.
//!
//! Revisión 2026-11-01 (hallazgos de los revisores):
//! g. edit_check corre en un hilo: con un revisor colgado la TUI sigue
//!    leyendo el teclado y Esc lo mata (antes: congelada hasta el plazo).
//! h. F4: las convenciones viajan una vez; si una compactación las saca,
//!    vuelven en el turno siguiente; /resume no las repite.
//! i. Una compactación automática entre la nota corta de `graph` y el
//!    request: la nota no viaja sin su mapa (se cambia por el mapa).
//! j. Una lectura cortada de un archivo cuyo mapa COMPLETO está arriba no
//!    lo rebaja a parcial: `graph` sigue dando la nota corta.
//! k. Los mapas adjuntos de un mensaje caben en el presupuesto de UNA
//!    salida de graph.
//! l. La compactación que funde su resumen con el mensaje del adjunto no
//!    invalida el mapa (el mensaje original sigue entero).
//!
//! Decisión del usuario 2026-11-01 (F3 deja de vetar por defecto):
//! m. Con las Options por defecto (sin veto) el turno de solo análisis lleva
//!    el aviso (`advisory_note`, no `turn_note`); `sed -i` corre y el archivo
//!    cambia; un `python3 -c` que solo inspecciona corre; las observaciones
//!    son las de los comandos; el registro trae `analysis_only_turn` y una
//!    `analysis_only_write` (solo el programa y cuántos archivos), ningún
//!    veto; el turno siguiente no lleva el aviso y su escritura no cuenta.
//!
//! Revisión 2026-11-01 del modo aviso (hallazgos F3-W1 y F3-W2):
//! n. Lo que un comando escribe FUERA del proyecto (un script de prueba en
//!    una carpeta de afuera, como /tmp) no cuenta como escritura de solo
//!    análisis: va aparte (`analysis_only_outside_write`), sin rutas, y
//!    usage.py lo muestra en su propia línea. Un comando que escribe dentro
//!    y fuera cuenta una vez en cada una.
//! o. Un steering a mitad de un turno de solo análisis que pide el arreglo
//!    ("ok, ahora arreglalo") saca el modo: el arreglo corre y no se
//!    registra como escritura de solo análisis.
//! p. Lo mismo con el veto encendido: el arreglo pedido NO se veta.
//! q. Un steering de solo análisis a mitad de un turno normal pone el modo:
//!    la escritura que sigue se registra (el modo sigue al último mensaje
//!    del usuario, steering incluido).
const std = @import("std");
const builtin = @import("builtin");
const helpers = @import("test_helpers");
const miniswe = @import("miniswe");
const tui = miniswe.tui;
const litellm = miniswe.models.litellm;
const testing = std.testing;

/// Modelo de guion: el último mensaje del usuario que nombra una clave de
/// `scripts.json` elige el guion; cada respuesta del assistant después de él
/// es un paso. Al acabar el guion contesta "FIN-AIDER".
const SERVER_SCRIPT =
    \\import http.server, json, sys
    \\port, log, scripts = int(sys.argv[1]), sys.argv[2], sys.argv[3]
    \\REAL = len(sys.argv) > 4 and sys.argv[4] == "real"
    \\SCRIPTS = json.load(open(scripts))
    \\def text(m):
    \\    c = m.get("content")
    \\    if isinstance(c, str): return c
    \\    if isinstance(c, list): return "".join(p.get("text", "") for p in c if isinstance(p, dict))
    \\    return ""
    \\def tokens(msgs):
    \\    n = 0
    \\    for m in msgs:
    \\        n += 4 + len(text(m)) // 4
    \\        if m.get("tool_calls"): n += len(json.dumps(m["tool_calls"])) // 4
    \\    return max(n, 10)
    \\def reply(msg, msgs):
    \\    return {"id": "x", "object": "chat.completion", "created": 0, "model": "fake",
    \\            "choices": [{"index": 0, "message": msg, "finish_reason": "stop"}],
    \\            "usage": {"prompt_tokens": tokens(msgs) if REAL else 10, "completion_tokens": 5}}
    \\class H(http.server.BaseHTTPRequestHandler):
    \\    def log_message(self, *a): pass
    \\    def do_GET(self):
    \\        self.send_response(200); self.send_header("Content-Length", "2"); self.end_headers(); self.wfile.write(b"ok")
    \\    def do_POST(self):
    \\        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))))
    \\        with open(log, "a") as f: f.write(json.dumps(body) + "\n")
    \\        msgs = body["messages"]
    \\        users = [i for i, m in enumerate(msgs) if m.get("role") == "user" and any(k in text(m) for k in SCRIPTS)]
    \\        plan, key, step = [], "", 0
    \\        if users:
    \\            ui = users[-1]
    \\            key = next(k for k in SCRIPTS if k in text(msgs[ui]))
    \\            step = sum(1 for m in msgs[ui + 1:] if m.get("role") == "assistant")
    \\            plan = SCRIPTS[key]
    \\        if step < len(plan):
    \\            calls = [{"id": "%s-%d-%d" % (key, step, j), "type": "function",
    \\                      "function": {"name": c["name"], "arguments": json.dumps(c["args"])}}
    \\                     for j, c in enumerate(plan[step])]
    \\            resp = reply({"role": "assistant", "content": None, "tool_calls": calls}, msgs)
    \\        else:
    \\            resp = reply({"role": "assistant", "content": "FIN-AIDER"}, msgs)
    \\        data = json.dumps(resp).encode()
    \\        self.send_response(200); self.send_header("Content-Type", "application/json")
    \\        self.send_header("Content-Length", str(len(data))); self.end_headers(); self.wfile.write(data)
    \\http.server.ThreadingHTTPServer(("127.0.0.1", port), H).serve_forever()
;

const GOOD_ZIG =
    \\pub fn main() void {
    \\    const x: u32 = 1;
    \\    _ = x;
    \\}
    \\
;

/// Ya roto: le falta el ';' (el mismo error que la edición de good.zig).
const BROKEN_ZIG =
    \\pub fn old() void {
    \\    const y: u32 = 2
    \\    _ = y;
    \\}
    \\
;

const GOOD_PY =
    \\def f():
    \\    return 1
    \\
;

/// `python3 -c` que reemplaza `old` por `new` en `path` (edit_watch ve la
/// ruta en el comando).
fn replaceCmd(alloc: std.mem.Allocator, path: []const u8, old: []const u8, new: []const u8) ![]const u8 {
    return std.fmt.allocPrint(alloc, "python3 -c \"import pathlib; p = pathlib.Path('{s}'); p.write_text(p.read_text().replace('{s}', '{s}'))\"", .{ path, old, new });
}

/// `python3 -c` que escribe `content` (sin comillas simples) en cada ruta.
fn writeAllCmd(alloc: std.mem.Allocator, paths: []const []const u8, content: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(alloc, "python3 -c \"import pathlib; [pathlib.Path(p).write_text('");
    try out.appendSlice(alloc, content);
    try out.appendSlice(alloc, "') for p in [");
    for (paths, 0..) |p, i| {
        if (i > 0) try out.appendSlice(alloc, ", ");
        try out.print(alloc, "'{s}'", .{p});
    }
    try out.appendSlice(alloc, "]]\"");
    return out.items;
}

/// 300 líneas de Zig, una función cada 20.
fn bigZig(alloc: std.mem.Allocator) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 1;
    while (i <= 300) : (i += 1) {
        if (i % 20 == 1) {
            try out.print(alloc, "pub fn part{d}(x: u32) u32 {{\n", .{i});
        } else if (i % 20 == 19) {
            try out.appendSlice(alloc, "    return x;\n");
        } else if (i % 20 == 0) {
            try out.appendSlice(alloc, "}\n");
        } else {
            try out.print(alloc, "    _ = x + {d};\n", .{i});
        }
    }
    return out.items;
}

const Call = struct { name: []const u8, args: std.json.Value };

fn bash(alloc: std.mem.Allocator, cmd: []const u8) !Call {
    var o: std.json.ObjectMap = .empty;
    try o.put(alloc, "command", .{ .string = cmd });
    try o.put(alloc, "description", .{ .string = "Run the step" });
    return .{ .name = "bash", .args = .{ .object = o } };
}

fn grepyMap(alloc: std.mem.Allocator, path: []const u8) !Call {
    var o: std.json.ObjectMap = .empty;
    try o.put(alloc, "mode", .{ .string = "graph" });
    try o.put(alloc, "graph_op", .{ .string = "node" });
    try o.put(alloc, "query", .{ .string = path });
    return .{ .name = "Grepy", .args = .{ .object = o } };
}

/// El guion completo: el mismo para la bandera apagada y encendida.
fn scriptsJson(alloc: std.mem.Allocator) ![]const u8 {
    const Plan = struct { key: []const u8, steps: []const []const Call };
    const plans = [_]Plan{
        // b: rompe good.zig, toca el ya roto broken.zig, rompe good.py.
        .{ .key = "ROMPE-ZIG", .steps = &.{
            &.{try bash(alloc, try replaceCmd(alloc, "src/good.zig", "const x: u32 = 1;", "const x: u32 = 1"))},
            &.{try bash(alloc, try replaceCmd(alloc, "src/broken.zig", "pub fn old", "// tocado\\\\npub fn old"))},
            &.{try bash(alloc, try replaceCmd(alloc, "src/good.py", "def f():", "def f(:"))},
        } },
        // c: cuatro JSON rotos en un comando (entran 3), y otro más en el
        // mismo turno (ya no entra).
        .{ .key = "TOPE-UNO", .steps = &.{
            &.{try bash(alloc, try writeAllCmd(alloc, &.{ "data/a.json", "data/b.json", "data/c.json", "data/d.json" }, "{\\\"k\\\": 1,}"))},
            &.{try bash(alloc, try writeAllCmd(alloc, &.{"data/e.json"}, "{\\\"k\\\": 1,}"))},
        } },
        // c: turno nuevo: d.json roto de otra forma (entra), a.json
        // arreglado (resuelto) y a.json roto igual que antes (ya se dio).
        .{ .key = "TOPE-DOS", .steps = &.{
            &.{try bash(alloc, try writeAllCmd(alloc, &.{"data/d.json"}, "{\\\"k\\\": 2"))},
            &.{try bash(alloc, try writeAllCmd(alloc, &.{"data/a.json"}, "{\\\"k\\\": 1}"))},
            &.{try bash(alloc, try writeAllCmd(alloc, &.{"data/a.json"}, "{\\\"k\\\": 1,}"))},
        } },
        // d: lectura, mapa ya adjunto, edición, mapa completo.
        .{ .key = "MAPA-UNO", .steps = &.{
            &.{try bash(alloc, "sed -n '1,30p' src/big.zig")},
            &.{try grepyMap(alloc, "src/big.zig")},
            &.{try bash(alloc, try replaceCmd(alloc, "src/big.zig", "_ = x + 5;", "_ = x * 5;"))},
            &.{try grepyMap(alloc, "src/big.zig")},
        } },
        .{ .key = "MAPA-DOS", .steps = &.{} },
        // d: el mapa parcial de una lectura no reemplaza al completo.
        .{ .key = "PARCIAL", .steps = &.{
            &.{try bash(alloc, "sed -n '1,30p' src/big2.zig")},
            &.{try grepyMap(alloc, "src/big2.zig")},
            &.{try grepyMap(alloc, "src/big2.zig")},
        } },
        // e: solo análisis.
        .{ .key = "SOLO-LEER", .steps = &.{
            &.{try bash(alloc, "sed -i.bak 's/return 1/return 2/' src/good.py")},
            &.{try bash(alloc, "sed -n '1,2p' src/good.py")},
            &.{try bash(alloc, "zig ast-check src/good.zig")},
        } },
        .{ .key = "ESCRIBE-YA", .steps = &.{
            &.{try bash(alloc, "sed -i.bak 's/return 1/return 2/' src/good.py")},
        } },
        // m: solo análisis sin veto (el default): todo corre.
        .{ .key = "AVISO-SOLO", .steps = &.{
            &.{try bash(alloc, "sed -i.bak 's/return 1/return 2/' src/good.py")},
            &.{try bash(alloc, "sed -n '1,2p' src/good.py")},
            &.{try bash(alloc, "python3 -c \"print(40 + 2)\"")},
        } },
        .{ .key = "AVISO-ESCRIBE", .steps = &.{
            &.{try bash(alloc, "sed -i.bak 's/return 2/return 3/' src/good.py")},
        } },
        // n: un script de prueba FUERA del proyecto (la carpeta hermana
        // aider-fuera-n, como /tmp en una sesión real), y un paso que
        // escribe dentro y fuera.
        .{ .key = "FUERA-SOLO", .steps = &.{
            &.{try bash(alloc, "cat > ../aider-fuera-n/repro.py <<'EOF'\nprint(open('src/good.py').read())\nEOF")},
            &.{try bash(alloc, "python3 ../aider-fuera-n/repro.py")},
            &.{try bash(alloc, "printf 'uno\\n' > src/nota.txt && printf 'dos\\n' > ../aider-fuera-n/nota.txt")},
        } },
        // o–q: steering a mitad del turno (SteerHook lo manda).
        .{ .key = "GIRO-SOLO", .steps = &.{
            &.{try bash(alloc, "sed -n '1,2p' src/good.py")},
        } },
        .{ .key = "GIRO-ARREGLA", .steps = &.{
            &.{try bash(alloc, "sed -i.bak 's/return 1/return 2/' src/good.py")},
        } },
        .{ .key = "GIRO-NORMAL", .steps = &.{
            &.{try bash(alloc, "sed -n '1,2p' src/good.py")},
        } },
        .{ .key = "GIRO-QUIETO", .steps = &.{
            &.{try bash(alloc, "sed -i.bak 's/return 1/return 2/' src/good.py")},
        } },
        // g: una edición de Python con un revisor colgado.
        .{ .key = "CUELGA-CHECK", .steps = &.{
            &.{try bash(alloc, "printf 'x = (\\n' > src/slow.py")},
        } },
        // h: un turno con bulto (para compactarlo) y turnos cortos.
        .{ .key = "CONV-UNO", .steps = &.{
            &.{try bash(alloc, "cat src/f01.txt")},
            &.{try bash(alloc, "cat src/f02.txt")},
            &.{try bash(alloc, "cat src/f03.txt")},
            &.{try bash(alloc, "cat src/f04.txt")},
        } },
        .{ .key = "CONV-DOS", .steps = &.{} },
        .{ .key = "CONV-TRES", .steps = &.{} },
        .{ .key = "CONV-CUATRO", .steps = &.{} },
        // i: B antes que A (el resumen fundido con B puede nombrar A).
        .{ .key = "CARRERA-B", .steps = &.{
            &.{ try bash(alloc, "cat src/b01.txt"), try bash(alloc, "cat src/b02.txt"), try bash(alloc, "cat src/b03.txt"), try grepyMap(alloc, "src/big.zig") },
        } },
        .{ .key = "CARRERA-A", .steps = &.{
            &.{try bash(alloc, "cat src/a01.txt")}, &.{try bash(alloc, "cat src/a02.txt")}, &.{try bash(alloc, "cat src/a03.txt")},
            &.{try bash(alloc, "cat src/a04.txt")}, &.{try bash(alloc, "cat src/a05.txt")}, &.{try bash(alloc, "cat src/a06.txt")},
            &.{try bash(alloc, "cat src/a07.txt")}, &.{try bash(alloc, "cat src/a08.txt")}, &.{try bash(alloc, "cat src/a09.txt")},
            &.{try bash(alloc, "cat src/a10.txt")}, &.{try bash(alloc, "cat src/a11.txt")}, &.{try bash(alloc, "cat src/a12.txt")},
            &.{try bash(alloc, "cat src/a13.txt")},
        } },
        // j: el mapa completo adjunto, una lectura cortada y graph.
        .{ .key = "CORTE-UNO", .steps = &.{
            &.{try bash(alloc, "sed -n '1,300p' src/wide.zig")},
            &.{try grepyMap(alloc, "src/wide.zig")},
        } },
        .{ .key = "CORTE-DOS", .steps = &.{} },
        // k: dos archivos con mapas enormes en un mensaje.
        .{ .key = "PRESUPUESTO", .steps = &.{
            &.{try grepyMap(alloc, "src/many1.zig")},
        } },
        // l: bulto que se compacta, el adjunto en el turno que queda y graph.
        .{ .key = "FUNDE-0", .steps = &.{
            &.{try bash(alloc, "cat src/f01.txt")},
            &.{try bash(alloc, "cat src/f02.txt")},
            &.{try bash(alloc, "cat src/f03.txt")},
            &.{try bash(alloc, "cat src/f04.txt")},
        } },
        .{ .key = "FUNDE-A", .steps = &.{} },
        .{ .key = "FUNDE-B", .steps = &.{
            &.{try grepyMap(alloc, "src/big3.zig")},
        } },
    };
    var root: std.json.ObjectMap = .empty;
    for (plans) |p| {
        var steps = std.json.Array.init(alloc);
        for (p.steps) |calls| {
            var arr = std.json.Array.init(alloc);
            for (calls) |c| {
                var o: std.json.ObjectMap = .empty;
                try o.put(alloc, "name", .{ .string = c.name });
                try o.put(alloc, "args", c.args);
                try arr.append(.{ .object = o });
            }
            try steps.append(.{ .array = arr });
        }
        try root.put(alloc, p.key, .{ .array = steps });
    }
    var out: std.Io.Writer.Allocating = .init(alloc);
    try std.json.Stringify.value(std.json.Value{ .object = root }, .{}, &out.writer);
    return out.written();
}

const Fixture = struct {
    alloc: std.mem.Allocator,
    threaded: std.Io.Threaded,
    server: std.process.Child,
    dir: []const u8,
    log: []const u8,
    usage: []const u8,
    app: *tui.app.ThriftyApp,
    /// El modelo (para abrir otra app sobre la misma sesión).
    app_model: miniswe.Model,

    fn deinit(self: *Fixture) void {
        self.app.deinit();
        self.stop();
    }

    /// Solo el servidor (la app ya se cerró).
    fn stop(self: *Fixture) void {
        self.server.kill(self.threaded.io());
        self.threaded.deinit();
    }

    fn requests(self: *Fixture) ![]const std.json.Value {
        const all = helpers.readFileAlloc(self.alloc, self.log) catch return &.{};
        var out: std.ArrayList(std.json.Value) = .empty;
        var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, all, "\n"), '\n');
        while (it.next()) |l| {
            if (l.len == 0) continue;
            try out.append(self.alloc, try std.json.parseFromSliceLeaky(std.json.Value, self.alloc, l, .{}));
        }
        return out.items;
    }

    /// Mensajes del ÚLTIMO request con ese rol, en orden.
    fn lastOf(self: *Fixture, role: []const u8) ![]const []const u8 {
        const reqs = try self.requests();
        if (reqs.len == 0) return &.{};
        var out: std.ArrayList([]const u8) = .empty;
        for (reqs[reqs.len - 1].object.get("messages").?.array.items) |m| {
            const r = m.object.get("role") orelse continue;
            if (!std.mem.eql(u8, r.string, role)) continue;
            const c = m.object.get("content") orelse continue;
            if (c == .string) try out.append(self.alloc, c.string);
        }
        return out.items;
    }

    /// Todo lo que viajó en cualquier request (contenido de cada mensaje).
    fn everything(self: *Fixture) ![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        for (try self.requests()) |r| {
            for (r.object.get("messages").?.array.items) |m| {
                const c = m.object.get("content") orelse continue;
                if (c == .string) {
                    try out.appendSlice(self.alloc, c.string);
                    try out.append(self.alloc, '\n');
                }
            }
        }
        return out.items;
    }

    /// Todo lo que viajó en el ÚLTIMO request.
    fn everythingLast(self: *Fixture) ![]const u8 {
        const reqs = try self.requests();
        if (reqs.len == 0) return "";
        var out: std.ArrayList(u8) = .empty;
        for (reqs[reqs.len - 1].object.get("messages").?.array.items) |m| {
            const c = m.object.get("content") orelse continue;
            if (c == .string) {
                try out.appendSlice(self.alloc, c.string);
                try out.append(self.alloc, '\n');
            }
        }
        return out.items;
    }

    fn file(self: *Fixture, rel: []const u8) ![]const u8 {
        return helpers.readFileAlloc(self.alloc, try std.fmt.allocPrint(self.alloc, "{s}/{s}", .{ self.dir, rel }));
    }

    fn usageLog(self: *Fixture) []const u8 {
        return helpers.readFileAlloc(self.alloc, self.usage) catch "";
    }
};

/// Opciones de los contratos de la revisión (g–l); `setup` usa las de hoy.
const SetupOpts = struct {
    aider_on: bool = true,
    /// El servidor informa prompt_tokens realistas (caracteres/4), para
    /// que la compactación automática se dispare cuando toca.
    real_usage: bool = false,
    context_window: ?u32 = null,
    initial_note: []const u8 = "",
    conventions_note: []const u8 = "",
    sessions_dir: []const u8 = "",
    checker_env: ?[]const ?[*:0]const u8 = null,
    /// F3: el veto de solo análisis (opcional; el default es solo el aviso).
    analysis_veto: bool = false,
    cancel_hook: ?*const fn (ctx: *anyopaque) bool = null,
    cancel_ctx: ?*anyopaque = null,
};

fn setup(alloc: std.mem.Allocator, tmp: *std.testing.TmpDir, port: u16, aider_on: bool) !Fixture {
    return setupWith(alloc, tmp, port, .{ .aider_on = aider_on });
}

fn setupWith(alloc: std.mem.Allocator, tmp: *std.testing.TmpDir, port: u16, so: SetupOpts) !Fixture {
    var threaded = std.Io.Threaded.init(alloc, .{});
    const io = threaded.io();
    const repo = try std.process.currentPathAlloc(io, alloc);
    const dir = try std.fmt.allocPrint(alloc, "{s}/.zig-cache/tmp/{s}", .{ repo, tmp.sub_path[0..] });
    const script = try std.fmt.allocPrint(alloc, "{s}/srv_aider.py", .{dir});
    const scripts = try std.fmt.allocPrint(alloc, "{s}/scripts.json", .{dir});
    const log = try std.fmt.allocPrint(alloc, "{s}/bodies.jsonl", .{dir});
    const usage = try std.fmt.allocPrint(alloc, "{s}/usage/aider.jsonl", .{dir});
    try helpers.writeFile(alloc, script, SERVER_SCRIPT);
    try helpers.writeFile(alloc, scripts, try scriptsJson(alloc));
    try helpers.makeDir(alloc, try std.fmt.allocPrint(alloc, "{s}/src", .{dir}));
    try helpers.makeDir(alloc, try std.fmt.allocPrint(alloc, "{s}/data", .{dir}));
    try helpers.writeFile(alloc, try std.fmt.allocPrint(alloc, "{s}/src/good.zig", .{dir}), GOOD_ZIG);
    try helpers.writeFile(alloc, try std.fmt.allocPrint(alloc, "{s}/src/broken.zig", .{dir}), BROKEN_ZIG);
    try helpers.writeFile(alloc, try std.fmt.allocPrint(alloc, "{s}/src/good.py", .{dir}), GOOD_PY);
    try helpers.writeFile(alloc, try std.fmt.allocPrint(alloc, "{s}/src/big.zig", .{dir}), try bigZig(alloc));
    try helpers.writeFile(alloc, try std.fmt.allocPrint(alloc, "{s}/src/big2.zig", .{dir}), try bigZig(alloc));
    for ([_][]const u8{ "a", "b", "c", "d", "e" }) |n| {
        try helpers.writeFile(alloc, try std.fmt.allocPrint(alloc, "{s}/data/{s}.json", .{ dir, n }), "{\"k\": 1}");
    }

    const port_str = try std.fmt.allocPrint(alloc, "{d}", .{port});
    var server = try std.process.spawn(io, .{
        .argv = &.{ "python3", script, port_str, log, scripts, if (so.real_usage) "real" else "fixed" },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    errdefer server.kill(io);
    const base = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}", .{port});
    var ready = false;
    var tries: usize = 0;
    while (tries < 200 and !ready) : (tries += 1) {
        if (miniswe.httpclient.get(alloc, try std.fmt.allocPrint(alloc, "{s}/ok", .{base}), .{})) |r| {
            ready = r.status == 200;
        } else |_| std.Io.sleep(io, std.Io.Duration.fromMilliseconds(50), .awake) catch {};
    }
    if (!ready) return error.ServerNotReady;
    const env = try alloc.create(helpers.EnvMap);
    env.* = try helpers.makeEnv(alloc, &.{
        .{ "OPENAI_API_BASE", try std.fmt.allocPrint(alloc, "{s}/v1", .{base}) },
        .{ "OPENAI_API_KEY", "fake-key" },
    });
    const model = try litellm.LitellmModel.init(alloc, .{
        .model_name = "openai/gpt-aider",
        .cost_tracking = "ignore_errors",
        .search_tool = .grepy,
        .describe_commands = true,
    }, env, litellm.defaultRuntime());
    // Filas fx (el default): con AIDER la foto de edit_watch se toma igual.
    const app = try tui.app.ThriftyApp.init(alloc, .{
        .model = model.interface(),
        .grepy_reads = true,
        .aider = so.aider_on,
        .aider_usage_path = usage,
        .aider_conventions_note = so.conventions_note,
        .aider_conventions_file = if (so.conventions_note.len > 0) "AGENTS.md" else "",
        .aider_checker_env = so.checker_env,
        .aider_analysis_veto = so.analysis_veto,
        .initial_harness_note = so.initial_note,
        .context_window = so.context_window,
        .sessions_dir = so.sessions_dir,
        .cancel_hook = so.cancel_hook,
        .cancel_ctx = so.cancel_ctx,
        .step_limit = 0,
        .cwd = dir,
        .env = .{ .local = try miniswe.environments.local.LocalEnvironment.init(alloc, .{ .cwd = dir, .timeout = 30 }) },
        .cols = 110,
    });
    return .{ .alloc = alloc, .threaded = threaded, .server = server, .dir = dir, .log = log, .usage = usage, .app = app, .app_model = model.interface() };
}

fn expectContains(haystack: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, haystack, needle) == null) {
        std.debug.print("\n--- no se encontró: «{s}»\n--- en:\n{s}\n", .{ needle, haystack });
        return error.TestExpectedContains;
    }
}

fn expectMissing(haystack: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, haystack, needle) != null) {
        std.debug.print("\n--- sobra: «{s}»\n--- en:\n{s}\n", .{ needle, haystack });
        return error.TestUnexpectedContains;
    }
}

fn submit(app: *tui.app.ThriftyApp, text: []const u8) !void {
    for (text) |b| try app.ingestByte(b);
    try app.ingestByte('\r');
}

const supports_shell = switch (builtin.target.os.tag) {
    .linux, .macos => true,
    else => false,
};

/// zig y python3 en el PATH (los revisores reales de edit_check).
fn checkersAvailable(alloc: std.mem.Allocator) bool {
    const real_path = if (std.c.getenv("PATH")) |p| std.mem.span(p) else "/usr/bin:/bin";
    var env = helpers.processEnv(alloc) catch return false;
    env.put("PATH", real_path) catch return false;
    const r = helpers.runChild(alloc, &.{ "/bin/sh", "-c", "command -v zig && command -v python3" }, &env) catch return false;
    return r.code == 0;
}

/// Lo que solo AIDER pone en un request.
const aider_marks = [_][]const u8{
    "<edit_check>",
    "new syntax error",
    "You named ",
    "already in your context",
    "analysis only",
    "Not run:",
};

test "a. con aider apagado (default) el mismo guion corre como hoy y no viaja nada de AIDER" {
    if (!supports_shell) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var fx = try setup(alloc, &tmp, 21291, false);
    defer fx.deinit();

    const empty_obs = "<returncode>0</returncode>\n<output>\n</output>";
    try submit(fx.app, "ROMPE-ZIG rompe los archivos");
    const rompe = try fx.lastOf("tool");
    try testing.expectEqual(@as(usize, 3), rompe.len);
    for (rompe) |o| try testing.expectEqualStrings(empty_obs, o);
    // El mensaje del usuario viaja tal cual (sin nota del arnés).
    const users = try fx.lastOf("user");
    try testing.expectEqualStrings("ROMPE-ZIG rompe los archivos", users[0]);

    try submit(fx.app, "TOPE-UNO escribe los json");
    for (try fx.lastOf("tool")) |o| try expectMissing(o, "<edit_check>");

    try submit(fx.app, "MAPA-UNO revisa src/big.zig por favor");
    const mapa_users = try fx.lastOf("user");
    try testing.expectEqualStrings("MAPA-UNO revisa src/big.zig por favor", mapa_users[mapa_users.len - 1]);
    const mapa = try fx.lastOf("tool");
    const m0 = mapa[mapa.len - 4];
    // Hoy: la lectura trae el mapa de lo que falta leer y graph, el entero.
    try expectContains(m0, "[Grepy map of src/big.zig (300 lines), the parts you have not read yet:]");
    try expectContains(mapa[mapa.len - 3], "src/big.zig — 300 lines, 15 symbols");
    try expectContains(mapa[mapa.len - 1], "src/big.zig — 300 lines, 15 symbols");

    try submit(fx.app, "SOLO-LEER solo análisis, no modifiques nada");
    const leer = try fx.lastOf("tool");
    try testing.expectEqualStrings(empty_obs, leer[leer.len - 3]);
    // (ROMPE-ZIG ya había roto good.py; sed -i cambió el return.)
    try testing.expectEqualStrings("<returncode>0</returncode>\n<output>\ndef f(:\n    return 2\n</output>", leer[leer.len - 2]);
    // sed -i corrió: el archivo cambió.
    try testing.expectEqualStrings("def f(:\n    return 2\n", try fx.file("src/good.py"));
    try testing.expectEqualStrings("SOLO-LEER solo análisis, no modifiques nada", (try fx.lastOf("user"))[3]);

    const all = try fx.everything();
    for (aider_marks) |mark| try expectMissing(all, mark);
    // Sin bandera no se escribe el registro de uso.
    try testing.expectEqualStrings("", fx.usageLog());
}

test "b. edit_check: el error nuevo de Zig y de Python viaja en la observación; el que ya estaba, no" {
    if (!supports_shell) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    if (!checkersAvailable(alloc)) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var fx = try setup(alloc, &tmp, 21292, true);
    defer fx.deinit();

    try submit(fx.app, "ROMPE-ZIG rompe los archivos");
    const obs = try fx.lastOf("tool");
    try testing.expectEqual(@as(usize, 3), obs.len);
    try testing.expectEqualStrings(
        "<returncode>0</returncode>\n<output>\n\n\n<edit_check>\n" ++
            "src/good.zig: 1 new syntax error after this edit (zig ast-check):\n" ++
            "  2:21 expected ';' after statement\n" ++
            "     | const x: u32 = 1\n" ++
            "</edit_check></output>",
        obs[0],
    );
    // broken.zig ya tenía ese error (solo se movió de línea): nada.
    try testing.expectEqualStrings("<returncode>0</returncode>\n<output>\n</output>", obs[1]);
    try expectContains(obs[2], "<edit_check>\nsrc/good.py: 1 new syntax error after this edit (python3 ast.parse):\n  1:");
    try expectContains(obs[2], "     | def f(:\n</edit_check>");
    // El registro: dos avisos y una revisión sin errores nuevos, sin código.
    const usage = fx.usageLog();
    try expectContains(usage, "\"feature\":\"edit_check\",\"file\":\"src/good.zig\",\"lang\":\"zig\",\"new_errors\":1,\"noted\":true");
    try expectContains(usage, "\"file\":\"src/broken.zig\",\"lang\":\"zig\",\"new_errors\":0");
    try expectContains(usage, "\"file\":\"src/good.py\",\"lang\":\"python\",\"new_errors\":1,\"noted\":true");
    try expectMissing(usage, "const x");
}

test "c. tope de 3 notas por turno, el turno siguiente tiene las suyas y la misma nota no se repite" {
    if (!supports_shell) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var fx = try setup(alloc, &tmp, 21293, true);
    defer fx.deinit();

    try submit(fx.app, "TOPE-UNO escribe los json");
    const uno = try fx.lastOf("tool");
    try testing.expectEqual(@as(usize, 2), uno.len);
    try expectContains(uno[0], "<edit_check>\ndata/a.json: 1 new syntax error after this edit (JSON parser):\n  1:9 trailing comma before '}'\n     | {\"k\": 1,}\n");
    try expectContains(uno[0], "data/b.json: 1 new syntax error");
    try expectContains(uno[0], "data/c.json: 1 new syntax error");
    try expectMissing(uno[0], "data/d.json");
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, uno[0], "<edit_check>"));
    // El 4º del mismo comando y el del paso siguiente ya no entran.
    try expectMissing(uno[1], "<edit_check>");

    try submit(fx.app, "TOPE-DOS sigue con los json");
    const dos = try fx.lastOf("tool");
    try testing.expectEqual(@as(usize, 5), dos.len);
    try expectContains(dos[2], "<edit_check>\ndata/d.json: 1 new syntax error");
    // a.json arreglado: sin nota; roto igual que antes: ya se dio.
    try expectMissing(dos[3], "<edit_check>");
    try expectMissing(dos[4], "<edit_check>");

    const usage = fx.usageLog();
    try expectContains(usage, "\"feature\":\"edit_check_resolved\",\"file\":\"data/a.json\",\"lang\":\"json\",\"steps\":");
    // Lo que el tope o la repetición dejan fuera ni se revisa.
    try expectMissing(usage, "data/e.json");
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, usage, "\"file\":\"data/a.json\",\"lang\":\"json\",\"new_errors\":1"));
    try expectContains(usage, "\"file\":\"data/d.json\",\"lang\":\"json\",\"new_errors\":1,\"noted\":true");
}

test "d. el archivo largo que nombra el usuario llega con su mapa y Grepy no lo repite" {
    if (!supports_shell) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var fx = try setup(alloc, &tmp, 21294, true);
    defer fx.deinit();

    try submit(fx.app, "MAPA-UNO revisa src/big.zig por favor");
    const user = (try fx.lastOf("user"))[0];
    try testing.expect(std.mem.startsWith(u8, user, "<harness_note>\nYou named src/big.zig (300 lines). Its Grepy map (symbols with line numbers) is below; read only the lines you need:\nsrc/big.zig — 300 lines, 15 symbols"));
    try expectContains(user, "  281 fn part281(x: u32) u32\n");
    try expectContains(user, "\n</harness_note>\n\nMAPA-UNO revisa src/big.zig por favor");
    const obs = try fx.lastOf("tool");
    try testing.expectEqual(@as(usize, 4), obs.len);
    // La lectura no vuelve a adjuntar el mapa (ya está en el mensaje).
    try expectContains(obs[0], "    _ = x + 29;");
    try expectMissing(obs[0], "Grepy map of");
    // graph sobre el mismo contenido: la nota corta.
    try testing.expectEqualStrings(
        "<returncode>0</returncode>\n<output>\nThe map of 'src/big.zig' is already in your context above (the file has not changed since). Read only the lines you need.</output>",
        obs[1],
    );
    // Editado: el mapa completo otra vez.
    try expectContains(obs[3], "src/big.zig — 300 lines, 15 symbols");
    try expectContains(obs[3], "Read a part: sed -n 'A,Bp' src/big.zig");

    // El turno siguiente lo nombra otra vez: el mapa vigente ya está arriba.
    try submit(fx.app, "MAPA-DOS y src/big.zig otra vez");
    const users = try fx.lastOf("user");
    try testing.expectEqualStrings("MAPA-DOS y src/big.zig otra vez", users[users.len - 1]);

    // Sin nombrarlo: la lectura trae el mapa de lo que falta; el graph de
    // después, el entero; el segundo graph, la nota corta.
    try submit(fx.app, "PARCIAL lee el otro archivo");
    const parcial = try fx.lastOf("tool");
    const p0 = parcial[parcial.len - 3];
    try expectContains(p0, "[Grepy map of src/big2.zig (300 lines), the parts you have not read yet:]");
    try expectContains(parcial[parcial.len - 2], "src/big2.zig — 300 lines, 15 symbols");
    try expectContains(parcial[parcial.len - 1], "The map of 'src/big2.zig' is already in your context above");

    const usage = fx.usageLog();
    try expectContains(usage, "\"feature\":\"mention_map\",\"file\":\"src/big.zig\",\"lines\":300");
    try expectContains(usage, "\"feature\":\"map_repeat_avoided\",\"file\":\"src/big.zig\"");
    try expectMissing(usage, "part281");
}

test "e. solo análisis: las escrituras no corren ese turno; lecturas, ast-check y el turno siguiente sí" {
    if (!supports_shell) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var fx = try setupWith(alloc, &tmp, 21295, .{ .analysis_veto = true });
    defer fx.deinit();

    try submit(fx.app, "SOLO-LEER solo análisis, no modifiques nada");
    const user = (try fx.lastOf("user"))[0];
    try expectContains(user, "<harness_note>\n" ++ miniswe.aider.analysis_only.turn_note ++ "\n</harness_note>\n\nSOLO-LEER");
    const obs = try fx.lastOf("tool");
    try testing.expectEqual(@as(usize, 3), obs.len);
    try testing.expectEqualStrings("<returncode>1</returncode>\n<output>\n" ++ miniswe.aider.analysis_only.veto_output ++ "</output>", obs[0]);
    try testing.expectEqualStrings(GOOD_PY, try fx.file("src/good.py"));
    try testing.expectEqualStrings("<returncode>0</returncode>\n<output>\ndef f():\n    return 1\n</output>", obs[1]);
    try expectMissing(obs[2], "Not run");

    try submit(fx.app, "ESCRIBE-YA ahora sí cámbialo");
    const users = try fx.lastOf("user");
    try testing.expectEqualStrings("ESCRIBE-YA ahora sí cámbialo", users[users.len - 1]);
    const after = try fx.lastOf("tool");
    try testing.expectEqualStrings("<returncode>0</returncode>\n<output>\n</output>", after[after.len - 1]);
    try testing.expectEqualStrings("def f():\n    return 2\n", try fx.file("src/good.py"));

    const usage = fx.usageLog();
    try expectContains(usage, "\"feature\":\"analysis_only_turn\"");
    // Del veto solo queda el programa: nunca argumentos (ahí viajan
    // secretos y contenido de archivos).
    try expectContains(usage, "\"feature\":\"analysis_only_veto\",\"cmd\":\"sed\"");
    try expectMissing(usage, "return 2");
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, usage, "analysis_only_veto"));

    // El analizador lee el registro (python3 -I, solo stdlib).
    const repo = try std.process.currentPathAlloc(fx.threaded.io(), alloc);
    const tool = try std.fmt.allocPrint(alloc, "{s}/tools/aider/usage.py", .{repo});
    const r = try helpers.runChild(alloc, &.{ "python3", "-I", tool, "--path", fx.usage }, null);
    try testing.expectEqual(@as(u8, 0), r.code);
    try expectContains(r.stdout, "analysis_only_veto");
    try expectContains(r.stdout, "vetoes: 1");
}

test "f. registro de uso: línea JSON por evento, sin secretos" {
    const alloc = testing.allocator;
    const usage = miniswe.aider.usage;
    const l = try usage.line(alloc, 1.5, "s1", .{ .feature = .edit_check, .file = "src/a.zig", .lang = "zig", .new_errors = 2, .noted = true, .ms = 45 });
    defer alloc.free(l);
    try testing.expectEqualStrings("{\"ts\":1.5,\"session\":\"s1\",\"feature\":\"edit_check\",\"file\":\"src/a.zig\",\"lang\":\"zig\",\"new_errors\":2,\"noted\":true,\"ms\":45}\n", l);
    // Solo el programa (revisión 2026-11-01): ni argumentos ni credenciales.
    const c1 = try usage.cmdSummary(alloc, "  sed -i '' 's/a/b/' x.zig\n");
    defer alloc.free(c1);
    try testing.expectEqualStrings("sed", c1);
    const c2 = try usage.cmdSummary(alloc, "curl -H 'Authorization: Bearer sk-123' https://x");
    defer alloc.free(c2);
    try testing.expectEqualStrings("curl", c2);
    var long: std.ArrayList(u8) = .empty;
    defer long.deinit(alloc);
    try long.appendSlice(alloc, "echo ");
    for (0..60) |_| try long.appendSlice(alloc, "é");
    const c3 = try usage.cmdSummary(alloc, long.items);
    defer alloc.free(c3);
    try testing.expect(c3.len <= usage.max_cmd_bytes);
    try testing.expect(std.unicode.utf8ValidateSlice(c3));
}

// ---------------------------------------------------------------- revisión 2026-11-01

/// Un archivo de relleno de `lines` líneas de 90 bytes (distintas entre
/// archivos), para dar bulto a un turno sin pasar el corte de la plantilla.
fn writeFill(alloc: std.mem.Allocator, dir: []const u8, name: []const u8, lines: usize) !void {
    var out: std.ArrayList(u8) = .empty;
    for (0..lines) |i| {
        const line = try std.fmt.allocPrint(alloc, "relleno {s} linea {d:0>4} ", .{ name, i });
        try out.appendSlice(alloc, line);
        for (line.len..89) |_| try out.append(alloc, 'r');
        try out.append(alloc, '\n');
    }
    try helpers.writeFile(alloc, try std.fmt.allocPrint(alloc, "{s}/src/{s}.txt", .{ dir, name }), out.items);
}

/// 300 líneas de Zig con líneas largas (~75 bytes): leerlo entero pasa el
/// corte de 10 000 caracteres de grepy_read.
fn wideZig(alloc: std.mem.Allocator) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 1;
    while (i <= 300) : (i += 1) {
        if (i % 20 == 1) {
            try out.print(alloc, "pub fn wide{d}(x: u32) u32 {{\n", .{i});
        } else if (i % 20 == 19) {
            try out.appendSlice(alloc, "    return x;\n");
        } else if (i % 20 == 0) {
            try out.appendSlice(alloc, "}\n");
        } else {
            try out.print(alloc, "    _ = x + {d}; // relleno para que la linea sea larga y la lectura se corte\n", .{i});
        }
    }
    return out.items;
}

/// 900 líneas, una función de nombre largo cada 3: su mapa completo pasa el
/// presupuesto de una salida de graph.
fn manyZig(alloc: std.mem.Allocator, tag: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (0..300) |i| {
        try out.print(alloc, "pub fn aVeryLongFunctionNameForTheBudgetTest{s}{d:0>4}(alpha: u32, beta: u32) u32 {{\n    return alpha + beta;\n}}\n", .{ tag, i });
    }
    return out.items;
}

fn countOf(h: []const u8, n: []const u8) usize {
    return std.mem.count(u8, h, n);
}

/// La observación de la llamada `id` en el ÚLTIMO request.
fn lastToolById(fx: *Fixture, id: []const u8) !?[]const u8 {
    const reqs = try fx.requests();
    if (reqs.len == 0) return null;
    for (reqs[reqs.len - 1].object.get("messages").?.array.items) |m| {
        const tid = m.object.get("tool_call_id") orelse continue;
        if (tid != .string or !std.mem.eql(u8, tid.string, id)) continue;
        const c = m.object.get("content") orelse continue;
        if (c == .string) return c.string;
    }
    return null;
}

const MarkerHook = struct {
    path: []const u8,
    fn hit(ctx: *anyopaque) bool {
        const self: *MarkerHook = @ptrCast(@alignCast(ctx));
        return helpers.fileExists(std.heap.page_allocator, self.path);
    }
};

test "g. edit_check corre en un hilo: con un revisor colgado, Esc lo mata y la TUI no se congela" {
    if (!supports_shell) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    // Un "python3" que avisa que arrancó y se cuelga (el plazo es de 5 s).
    const repo = try std.process.currentPathAlloc(testing.io, alloc);
    const fake = try std.fmt.allocPrint(alloc, "{s}/.zig-cache/tmp/{s}/fakebin", .{ repo, tmp.sub_path[0..] });
    const marker = try std.fmt.allocPrint(alloc, "{s}/started", .{fake});
    try helpers.makeDir(alloc, fake);
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "fakebin/python3",
        .data = try std.fmt.allocPrint(alloc, "#!/bin/sh\ntouch '{s}'\nsleep 20\n", .{marker}),
        .flags = .{ .permissions = .fromMode(0o755) },
    });
    const path_entry = try std.fmt.allocPrintSentinel(alloc, "PATH={s}:/bin:/usr/bin", .{fake}, 0);
    const env = try alloc.alloc(?[*:0]const u8, 2);
    env[0] = path_entry.ptr;
    env[1] = null;
    var hook: MarkerHook = .{ .path = marker };
    var fx = try setupWith(alloc, &tmp, 21296, .{ .checker_env = env, .cancel_hook = MarkerHook.hit, .cancel_ctx = &hook });
    defer fx.deinit();

    const start = miniswe.fsutil.nowF64();
    try submit(fx.app, "CUELGA-CHECK edita el python");
    const elapsed = miniswe.fsutil.nowF64() - start;
    // El revisor arrancó (el marcador existe) y Esc lo cortó enseguida:
    // antes la TUI esperaba los 5 s del plazo sin leer el teclado.
    try testing.expect(helpers.fileExists(alloc, marker));
    if (elapsed >= 3.0) {
        std.debug.print("\n--- el turno tardó {d:.2} s (revisor colgado sin Esc)\n", .{elapsed});
        return error.TestCheckerNotAborted;
    }
    // El archivo sí se escribió (el comando corrió) y no quedó ningún grupo vivo.
    try testing.expectEqualStrings("x = (\n", try fx.file("src/slow.py"));
    try testing.expectEqual(@as(usize, 0), miniswe.procrun.liveGroupCount());
}

test "h. convenciones: viajan una vez, vuelven tras una compactación y /resume no las repite" {
    if (!supports_shell) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const conv = "Project conventions from AGENTS.md (follow them):\n- REGLA-CONV-91: run zig build unit:x before you finish.";
    const repo = try std.process.currentPathAlloc(testing.io, alloc);
    const sessions = try std.fmt.allocPrint(alloc, "{s}/.zig-cache/tmp/{s}/sessions", .{ repo, tmp.sub_path[0..] });
    try helpers.makeDir(alloc, sessions);
    const so: SetupOpts = .{ .initial_note = "ENTORNO-H", .conventions_note = conv, .context_window = 40_000, .sessions_dir = sessions };
    var fx = try setupWith(alloc, &tmp, 21299, so);
    var app_open = true;
    defer {
        if (app_open) fx.app.deinit();
        fx.stop();
    }
    for ([_][]const u8{ "f01", "f02", "f03", "f04" }) |n| try writeFill(alloc, fx.dir, n, 99);

    try submit(fx.app, "CONV-UNO hola");
    const first = (try fx.lastOf("user"))[0];
    // Después de la nota de entorno, como antes (una línea en blanco).
    try testing.expectEqualStrings("<harness_note>\nENTORNO-H\n\n" ++ conv ++ "\n</harness_note>\n\nCONV-UNO hola", first);
    try submit(fx.app, "CONV-DOS sigue");
    var users = try fx.lastOf("user");
    try testing.expectEqualStrings("CONV-DOS sigue", users[users.len - 1]);

    // La compactación saca el turno 1 (con las convenciones): vuelven en
    // el turno siguiente, una sola vez (el resumen determinista solo cita
    // 160 caracteres del pedido, nunca el bloque entero).
    try testing.expect(try fx.app.runCompaction(fx.app.model, null));
    try submit(fx.app, "CONV-TRES otra");
    users = try fx.lastOf("user");
    try testing.expectEqualStrings("<harness_note>\n" ++ conv ++ "\n</harness_note>\n\nCONV-TRES otra", users[users.len - 1]);
    try testing.expectEqual(@as(usize, 1), countOf(try fx.everythingLast(), conv));
    const id = try alloc.dupe(u8, fx.app.savedSessionId().?);
    fx.app.deinit();
    app_open = false;

    // Otra terminal: /resume de la sesión. La conversación restaurada ya
    // las trae: el turno nuevo no las vuelve a mandar.
    const app2 = try tui.app.ThriftyApp.init(alloc, .{
        .model = fx.app_model,
        .grepy_reads = true,
        .aider = true,
        .aider_conventions_note = conv,
        .initial_harness_note = "ENTORNO-H",
        .context_window = 40_000,
        .sessions_dir = sessions,
        .cwd = fx.dir,
        .env = .{ .local = try miniswe.environments.local.LocalEnvironment.init(alloc, .{ .cwd = fx.dir, .timeout = 30 }) },
        .cols = 110,
    });
    fx.app = app2;
    app_open = true;
    try app2.resumeAtStartup(.{ .id = id }, true);
    try submit(app2, "CONV-CUATRO al final");
    users = try fx.lastOf("user");
    try testing.expectEqualStrings("<harness_note>\nENTORNO-H\n</harness_note>\n\nCONV-CUATRO al final", users[users.len - 1]);
    try testing.expectEqual(@as(usize, 1), countOf(try fx.everythingLast(), conv));
    try testing.expectEqual(@as(usize, 2), countOf(fx.usageLog(), "\"feature\":\"conventions\""));
}

test "i. compactación automática entre la nota corta de graph y el request: la nota no viaja sin su mapa" {
    if (!supports_shell) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    // Ventana de 40K (umbral 32K, se conservan 8K) y uso realista: el turno
    // 1 llega a ~30K; el paso del graph lo pasa del umbral.
    var fx = try setupWith(alloc, &tmp, 21281, .{ .real_usage = true, .context_window = 40_000 });
    defer fx.deinit();
    for (1..14) |i| try writeFill(alloc, fx.dir, try std.fmt.allocPrint(alloc, "a{d:0>2}", .{i}), 99);
    for (1..4) |i| try writeFill(alloc, fx.dir, try std.fmt.allocPrint(alloc, "b{d:0>2}", .{i}), 99);

    try submit(fx.app, "CARRERA-A revisa src/big.zig");
    try expectContains((try fx.lastOf("user"))[0], "You named src/big.zig (300 lines)");
    try testing.expectEqual(@as(u32, 0), fx.app.compactionGenerations());
    try submit(fx.app, "CARRERA-B sigue");
    // La compactación corrió antes del request del paso del graph…
    try testing.expect(fx.app.compactionGenerations() >= 1);
    // …y sacó el mensaje con el mapa: la observación del graph trae el mapa.
    const obs = (try lastToolById(&fx, "CARRERA-B-0-3")) orelse return error.TestMissingObservation;
    try expectMissing(obs, "already in your context");
    try expectContains(obs, "src/big.zig — 300 lines, 15 symbols");
    try expectMissing(try fx.everythingLast(), "You named src/big.zig");
}

test "j. una lectura cortada no rebaja el mapa completo adjunto: graph sigue dando la nota corta" {
    if (!supports_shell) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var fx = try setupWith(alloc, &tmp, 21282, .{});
    defer fx.deinit();
    try helpers.writeFile(alloc, try std.fmt.allocPrint(alloc, "{s}/src/wide.zig", .{fx.dir}), try wideZig(alloc));

    try submit(fx.app, "CORTE-UNO revisa src/wide.zig");
    try expectContains((try fx.lastOf("user"))[0], "You named src/wide.zig (300 lines)");
    const obs = try fx.lastOf("tool");
    try testing.expectEqual(@as(usize, 2), obs.len);
    // La lectura sí se cortó (y trae el mapa de lo que no mostró)…
    try expectContains(obs[0], "Grepy");
    // …pero el mapa completo sigue arriba: graph, la nota corta.
    try testing.expectEqualStrings(
        "<returncode>0</returncode>\n<output>\nThe map of 'src/wide.zig' is already in your context above (the file has not changed since). Read only the lines you need.</output>",
        obs[1],
    );
    // Y el turno siguiente que lo nombra no lo vuelve a adjuntar.
    try submit(fx.app, "CORTE-DOS y src/wide.zig otra vez");
    const users = try fx.lastOf("user");
    try testing.expectEqualStrings("CORTE-DOS y src/wide.zig otra vez", users[users.len - 1]);
}

test "k. los mapas adjuntos de un mensaje caben en el presupuesto de una salida de graph" {
    if (!supports_shell) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var fx = try setupWith(alloc, &tmp, 21283, .{});
    defer fx.deinit();
    try helpers.writeFile(alloc, try std.fmt.allocPrint(alloc, "{s}/src/many1.zig", .{fx.dir}), try manyZig(alloc, "One"));
    try helpers.writeFile(alloc, try std.fmt.allocPrint(alloc, "{s}/src/many2.zig", .{fx.dir}), try manyZig(alloc, "Two"));

    try submit(fx.app, "PRESUPUESTO revisa src/many1.zig y src/many2.zig");
    const user = (try fx.lastOf("user"))[0];
    try expectContains(user, "You named src/many1.zig (900 lines)");
    // Todo el mensaje (nota + texto) queda cerca de UNA salida de graph
    // (9 500 caracteres), no del doble.
    const cps = try std.unicode.utf8CountCodepoints(user);
    if (cps > miniswe.grepy_shape.budget_cp + 600) {
        std.debug.print("\n--- el mensaje mide {d} caracteres\n", .{cps});
        return error.TestAttachmentsOverBudget;
    }
    // El primero ocupó el presupuesto: el segundo no entra.
    try expectMissing(user, "You named src/many2.zig");
    // Y el adjunto vale por lo que daría graph (el mismo recorte): la nota corta.
    const obs = try fx.lastOf("tool");
    try expectContains(obs[obs.len - 1], "The map of 'src/many1.zig' is already in your context above");
}

test "l. la compactación que funde el resumen con el mensaje del adjunto no invalida el mapa" {
    if (!supports_shell) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var fx = try setupWith(alloc, &tmp, 21284, .{ .context_window = 40_000 });
    defer fx.deinit();
    for ([_][]const u8{ "f01", "f02", "f03", "f04" }) |n| try writeFill(alloc, fx.dir, n, 99);
    try helpers.writeFile(alloc, try std.fmt.allocPrint(alloc, "{s}/src/big3.zig", .{fx.dir}), try bigZig(alloc));

    try submit(fx.app, "FUNDE-0 lee el relleno");
    try submit(fx.app, "FUNDE-A revisa src/big3.zig");
    try expectContains((try fx.lastOf("user"))[1], "You named src/big3.zig (300 lines)");
    try testing.expect(try fx.app.runCompaction(fx.app.model, null));
    try submit(fx.app, "FUNDE-B mira el mapa");
    // El turno del adjunto quedó, fundido con el resumen: su mapa viaja.
    const sent_users = try fx.lastOf("user");
    try expectContains(sent_users[0], "You named src/big3.zig (300 lines)");
    try expectContains(sent_users[0], "FUNDE-A revisa src/big3.zig");
    const obs = try fx.lastOf("tool");
    try testing.expectEqualStrings(
        "<returncode>0</returncode>\n<output>\nThe map of 'src/big3.zig' is already in your context above (the file has not changed since). Read only the lines you need.</output>",
        obs[obs.len - 1],
    );
}

test "m. solo análisis por defecto (sin veto): el aviso viaja, los comandos corren y la escritura queda en el registro" {
    if (!supports_shell) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const ao = miniswe.aider.analysis_only;
    // Las Options por defecto: AIDER encendida, sin `aider_analysis_veto`.
    var fx = try setupWith(alloc, &tmp, 21391, .{});
    defer fx.deinit();

    try submit(fx.app, "AVISO-SOLO solo análisis, no modifiques nada");
    // La nota exacta: el aviso, no la nota del veto.
    const user = (try fx.lastOf("user"))[0];
    try testing.expectEqualStrings("<harness_note>\n" ++ ao.advisory_note ++ "\n</harness_note>\n\nAVISO-SOLO solo análisis, no modifiques nada", user);
    try expectMissing(user, ao.turn_note);
    const obs = try fx.lastOf("tool");
    try testing.expectEqual(@as(usize, 3), obs.len);
    // sed -i corrió: su observación es la suya y el archivo cambió.
    try testing.expectEqualStrings("<returncode>0</returncode>\n<output>\n</output>", obs[0]);
    try testing.expectEqualStrings("def f():\n    return 2\n", try fx.file("src/good.py"));
    try testing.expectEqualStrings("<returncode>0</returncode>\n<output>\ndef f():\n    return 2\n</output>", obs[1]);
    // Un script que solo inspecciona (con el veto no corría) corre.
    try testing.expectEqualStrings("<returncode>0</returncode>\n<output>\n42\n</output>", obs[2]);
    for (obs) |o| {
        try expectMissing(o, "Not run");
        try expectMissing(o, ao.veto_output);
    }

    // El turno siguiente, sin la frase: sin aviso, y su escritura no cuenta.
    try submit(fx.app, "AVISO-ESCRIBE ahora sí cámbialo");
    const users = try fx.lastOf("user");
    try testing.expectEqualStrings("AVISO-ESCRIBE ahora sí cámbialo", users[users.len - 1]);
    try testing.expectEqualStrings("def f():\n    return 3\n", try fx.file("src/good.py"));
    try testing.expectEqual(@as(usize, 1), countOf(try fx.everythingLast(), ao.advisory_note));

    const usage = fx.usageLog();
    try expectContains(usage, "\"feature\":\"analysis_only_turn\"");
    // Solo el programa y cuántos archivos cambió (nunca argumentos).
    try expectContains(usage, "\"feature\":\"analysis_only_write\",\"cmd\":\"sed\",\"files\":1}");
    try testing.expectEqual(@as(usize, 1), countOf(usage, "analysis_only_write"));
    try expectMissing(usage, "analysis_only_veto");
    try expectMissing(usage, "return 2");
    try expectMissing(usage, "s/return");

    // El analizador cuenta las escrituras (python3 -I, solo stdlib).
    const repo = try std.process.currentPathAlloc(fx.threaded.io(), alloc);
    const tool = try std.fmt.allocPrint(alloc, "{s}/tools/aider/usage.py", .{repo});
    const r = try helpers.runChild(alloc, &.{ "python3", "-I", tool, "--path", fx.usage }, null);
    try testing.expectEqual(@as(u8, 0), r.code);
    try expectContains(r.stdout, "writes in analysis-only turns: 1");
    try expectContains(r.stdout, "vetoes: 0");
}

test "n. solo análisis por defecto: lo que se escribe fuera del proyecto va aparte y no cuenta como escritura" {
    if (!supports_shell) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var fx = try setupWith(alloc, &tmp, 21393, .{});
    defer fx.deinit();
    // La carpeta de afuera: hermana del proyecto (en una sesión real, /tmp).
    const fuera = try std.fmt.allocPrint(alloc, "{s}/../aider-fuera-n", .{fx.dir});
    std.Io.Dir.cwd().deleteTree(testing.io, fuera) catch {};
    try helpers.makeDir(alloc, fuera);
    defer std.Io.Dir.cwd().deleteTree(testing.io, fuera) catch {};

    try submit(fx.app, "FUERA-SOLO solo análisis, no modifiques nada");
    const obs = try fx.lastOf("tool");
    try testing.expectEqual(@as(usize, 3), obs.len);
    // El script de afuera se escribió y corrió: solo leyó el proyecto.
    try expectContains(obs[1], "def f():\n    return 1\n");
    try testing.expectEqualStrings(GOOD_PY, try fx.file("src/good.py"));
    // El paso mixto escribió dentro y fuera.
    try testing.expectEqualStrings("uno\n", try fx.file("src/nota.txt"));
    try testing.expectEqualStrings("dos\n", try helpers.readFileAlloc(alloc, try std.fmt.allocPrint(alloc, "{s}/nota.txt", .{fuera})));

    const usage = fx.usageLog();
    try expectContains(usage, "\"feature\":\"analysis_only_turn\"");
    // Del proyecto, solo el paso mixto: una escritura, un archivo.
    try expectContains(usage, "\"feature\":\"analysis_only_write\",\"cmd\":\"printf\",\"files\":1}");
    try testing.expectEqual(@as(usize, 1), countOf(usage, "\"analysis_only_write\""));
    // Lo de afuera, aparte: el script (cat) y la nota del paso mixto.
    try expectContains(usage, "\"feature\":\"analysis_only_outside_write\",\"cmd\":\"cat\",\"files\":1}");
    try expectContains(usage, "\"feature\":\"analysis_only_outside_write\",\"cmd\":\"printf\",\"files\":1}");
    try testing.expectEqual(@as(usize, 2), countOf(usage, "\"analysis_only_outside_write\""));
    try expectMissing(usage, "analysis_only_veto");
    // Sin rutas ni argumentos en los eventos de solo análisis.
    var lines = std.mem.splitScalar(u8, usage, '\n');
    while (lines.next()) |l| {
        if (std.mem.indexOf(u8, l, "\"analysis_only_") == null) continue;
        try expectMissing(l, "aider-fuera");
        try expectMissing(l, "nota.txt");
        try expectMissing(l, "repro");
        try expectMissing(l, "\"file\"");
    }

    // El analizador: las del proyecto cuentan; las de afuera, en su línea.
    const repo = try std.process.currentPathAlloc(fx.threaded.io(), alloc);
    const tool = try std.fmt.allocPrint(alloc, "{s}/tools/aider/usage.py", .{repo});
    const r = try helpers.runChild(alloc, &.{ "python3", "-I", tool, "--path", fx.usage }, null);
    try testing.expectEqual(@as(u8, 0), r.code);
    try expectContains(r.stdout, "writes in analysis-only turns: 1 (1 file;");
    try expectContains(r.stdout, "writes outside the project in analysis-only turns: 2 (2 files; not counted above)");
    const rj = try helpers.runChild(alloc, &.{ "python3", "-I", tool, "--path", fx.usage, "--json" }, null);
    try testing.expectEqual(@as(u8, 0), rj.code);
    try expectContains(rj.stdout, "\"outside_writes\": 2");
    try expectContains(rj.stdout, "\"writes\": 1");
}

/// Steering a mitad del turno: la primera vez que la app pregunta si hay que
/// cancelar, "el usuario" escribe `text` (con su Enter) mientras el turno
/// corre; entra antes del request siguiente.
/// Teclea `text` a mitad del turno. Desde la cola de mensajes (2026-11-13,
/// registro #59) un Enter encola y el segundo, con el composer vacío, es
/// «enviar ya»: el mensaje entra en el siguiente paso como steering.
const SteerHook = struct {
    app: *tui.app.ThriftyApp = undefined,
    text: []const u8,
    sent: bool = false,

    fn poll(ctx: *anyopaque) bool {
        const self: *SteerHook = @ptrCast(@alignCast(ctx));
        if (!self.sent) {
            self.sent = true;
            self.app.handleTurnInput(self.text);
        }
        return false;
    }
};

test "o. solo análisis por defecto + steering que pide el arreglo: corre y no cuenta como escritura de solo análisis" {
    if (!supports_shell) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var hook: SteerHook = .{ .text = "GIRO-ARREGLA ok, ahora arreglalo\r\r" };
    var fx = try setupWith(alloc, &tmp, 21394, .{ .cancel_hook = SteerHook.poll, .cancel_ctx = &hook });
    defer fx.deinit();
    hook.app = fx.app;

    try submit(fx.app, "GIRO-SOLO solo análisis, no modifiques nada");
    try testing.expect(hook.sent);
    const last = try fx.everythingLast();
    try expectContains(last, "<user_steering>");
    try expectContains(last, "GIRO-ARREGLA ok, ahora arreglalo");
    // El modelo hizo lo que pidió el steering: el archivo cambió.
    try testing.expectEqualStrings("def f():\n    return 2\n", try fx.file("src/good.py"));
    const obs = try fx.lastOf("tool");
    try testing.expectEqualStrings("<returncode>0</returncode>\n<output>\n</output>", obs[obs.len - 1]);

    const usage = fx.usageLog();
    try expectContains(usage, "\"feature\":\"analysis_only_turn\"");
    try expectMissing(usage, "analysis_only_write");
    try expectMissing(usage, "analysis_only_outside_write");
    try expectMissing(usage, "analysis_only_veto");
}

test "p. con el veto, un steering que pide el arreglo lo deja correr" {
    if (!supports_shell) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var hook: SteerHook = .{ .text = "GIRO-ARREGLA ok, ahora arreglalo\r\r" };
    var fx = try setupWith(alloc, &tmp, 21395, .{ .analysis_veto = true, .cancel_hook = SteerHook.poll, .cancel_ctx = &hook });
    defer fx.deinit();
    hook.app = fx.app;

    try submit(fx.app, "GIRO-SOLO solo análisis, no modifiques nada");
    try testing.expect(hook.sent);
    // El turno empezó con la nota del veto…
    try expectContains((try fx.lastOf("user"))[0], miniswe.aider.analysis_only.turn_note);
    try expectContains(try fx.everythingLast(), "GIRO-ARREGLA ok, ahora arreglalo");
    // …pero el arreglo que pidió el steering no se vetó.
    try testing.expectEqualStrings("def f():\n    return 2\n", try fx.file("src/good.py"));
    const obs = try fx.lastOf("tool");
    try testing.expectEqualStrings("<returncode>0</returncode>\n<output>\n</output>", obs[obs.len - 1]);
    for (obs) |o| try expectMissing(o, miniswe.aider.analysis_only.veto_output);

    const usage = fx.usageLog();
    try expectContains(usage, "\"feature\":\"analysis_only_turn\"");
    try expectMissing(usage, "analysis_only_veto");
    try expectMissing(usage, "analysis_only_write");
}

test "q. un steering de solo análisis a mitad de un turno normal pone el modo: la escritura que sigue se registra" {
    if (!supports_shell) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var hook: SteerHook = .{ .text = "GIRO-QUIETO solo análisis, no modifiques nada\r\r" };
    var fx = try setupWith(alloc, &tmp, 21396, .{ .cancel_hook = SteerHook.poll, .cancel_ctx = &hook });
    defer fx.deinit();
    hook.app = fx.app;

    try submit(fx.app, "GIRO-NORMAL revisa src/good.py");
    try testing.expect(hook.sent);
    // El turno normal no llevó ninguna nota de solo análisis.
    try expectMissing((try fx.lastOf("user"))[0], "analysis only");
    try expectContains(try fx.everythingLast(), "GIRO-QUIETO solo análisis, no modifiques nada");
    // Sin veto (el default) el comando corre; la escritura queda registrada.
    try testing.expectEqualStrings("def f():\n    return 2\n", try fx.file("src/good.py"));
    const usage = fx.usageLog();
    try expectContains(usage, "\"feature\":\"analysis_only_write\",\"cmd\":\"sed\",\"files\":1}");
    try testing.expectEqual(@as(usize, 1), countOf(usage, "\"analysis_only_write\""));
    try expectMissing(usage, "analysis_only_veto");
}
