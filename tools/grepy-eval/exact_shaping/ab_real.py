#!/usr/bin/env python3
"""Real-request A/B for Grepy exact multiline + output shaping (stdlib only, run with python3 -I).

Request = ../first_call/request_template.json (--template; Thrifty system prompt, <harness_note>, tools bash+Grepy,
stream=true), only the working directory in the note (__CWD__) and the user message are swapped. Arms (request side):
  C    captured request untouched (Grepy description = actions_toolcall.zig at capture time)
  R3   C + `multiline` property + the R_DESC3 sentences (verbatim, incl. "outputs over 16 KB are cut")
  R3T  R3 with the size sentence corrected to the real cut ("outputs over 10,000 characters are cut")   [optional]
  V5   C with the v5_final description/params (arms/v5_final.json); V5R3 = V5 + the R3 additions
  V6R  the Grepy tool of the shipped binary, 2026-11-01 (arms/grepy_tool_v6r.json, = first_call arm v6r)
  V6F  the Grepy tool of the earlier v6d-final binary (arms/grepy_tool_v6f.json)
Display side (applied to the RECORDED first-response calls, so R3 plain vs shaped is a paired comparison):
  asis    grepy.zig buildCommand today, ported 1:1 (multiline ignored: Grepy has no such flag)
  plain   asis + `-U` when multiline:true (context still honoured)        -> "R3 description only"
  shaped  multiline:true -> rg -U --json, one line per match `path:line: <squeezed text <=200>`, no -C, limit = matches
  budget  shaped (or asis when not multiline) + harness budget: drop context lines, then cut at whole lines <= 9,000
          chars and append a footer with the per-file counts of what was cut                       (part 2 proposal)
Every observation is rendered like the user's real config: mini.yaml observation_template (>= 10,000 code points ->
<warning> + head 5,000 + elided + tail 5,000), then text_cap.zig (16,000 B, head 6,000) on the rendered text.
Only the task text + tool schema go to GLM; the recorded calls are executed locally (rg, codegraph) in the --repo dirs.
Tasks T1-T8 (oxi = oxi-gui, Rust; thr = Thrifty, Zig) are scored on recall/precision against gt/ (spans built on
oxi-gui f5d49ee0 and Thrifty 3551cbd: execute in checkouts of those commits); K1-K5 are first-call controls.
usage:
  python3 -I ab_real.py --arms C,R3 --tasks T1,T2 --samples 5 --out results/ab.jsonl [--workers 4] [--start 0]
        [--repo oxi=/path/to/oxi-gui] [--repo thr=/path/to/Thrifty] [--note-path oxi=/path/shown/to/the/model]
        [--template FILE] [--arms-dir DIR] [--gt-dir DIR] [--env-file FILE]
  python3 -I ab_real.py --arms V6R --tasks T1 --dry          # print the request body (no network, no key)
Repo defaults: oxi = an oxi-gui checkout next to this Thrifty checkout, thr = this Thrifty checkout; --note-path
defaults to the --repo path. Key: GLM_API_KEY from the environment or --env-file (never printed). Base URL:
$GREPY_EVAL_BASE (default: the GLM coding endpoint). Then: python3 -I gate.py results/ab.jsonl
"""
import argparse, copy, json, os, random, re, subprocess, sys, threading, time, urllib.error, urllib.request
from concurrent.futures import ThreadPoolExecutor, as_completed

HERE = os.path.dirname(os.path.abspath(__file__))
THRIFTY_ROOT = os.path.dirname(os.path.dirname(os.path.dirname(HERE)))   # tools/grepy-eval/exact_shaping -> repo root
TEMPLATE = os.path.join(os.path.dirname(HERE), "first_call", "request_template.json")
ARMS_DIR = os.path.join(HERE, "arms")
GT_DIR = os.path.join(HERE, "gt")
ENV_FILE = os.path.expanduser("~/Library/Application Support/mini-swe-agent/.env")
BASE = os.environ.get("GREPY_EVAL_BASE", "https://open.bigmodel.cn/api/coding/paas/v4")
CWD_PLACEHOLDER = "__CWD__"
CAPTURED_MSG = "¿qué hace load_unified?"
DEFAULT_REPOS = {"oxi": os.path.join(os.path.dirname(THRIFTY_ROOT), "oxi-gui"), "thr": THRIFTY_ROOT}
REPOS = {  # key -> (path the TUI would put in the harness note, checkout the call is executed in); see configure()
    k: (os.path.realpath(v), os.path.realpath(v)) for k, v in DEFAULT_REPOS.items()}

def load_spans(path):
    out = []
    for l in open(path):
        l = l.strip()
        if l:
            f, rng = l.rsplit(":", 1); s, _, e = rng.partition("-"); out.append((f, int(s), int(e or s)))
    return out

TASKS = {  # gt file names are resolved under --gt-dir
    "T1": ("oxi", "List every call to run_tool whose second argument is a string literal.", "gt_t1.txt"),
    "T2": ("oxi", "Find all functions that return Result<_, String> (any Ok type, error type String).", "gt_t2_spans.txt"),
    "T4": ("thr", "Find all public functions that return an error union (return type starting with !).", "gt_t4_spans.txt"),
    "T5": ("oxi", "Find every place where the result of .lock() is immediately .unwrap()-ed.", "gt_t5.txt"),
    "T6": ("oxi", "Find every .unwrap() call that sits inside a loop body (for, while or loop).", "gt_t6_spans.txt"),
    "T7": ("oxi", "Find every ToolResult struct literal that sets is_error: true.", "gt_t7_spans.txt"),
    "T8": ("oxi", "Find every .clone() call made inside a closure that is passed to .map(...).", "gt_t8_spans.txt"),
    # controls: first-call mode only (ideal in the 4th field)
    "K1": ("oxi", "Show me the function run_tool in src/agent/tools/mod.rs and who calls it.", None, "graph"),
    "K2": ("thr", "Where does the code decide whether a shell command needs the user's approval before it runs?", None, "concept"),
    "K3": ("oxi", "¿quién llama a refresh_openai_codex_token?", None, "graph"),
    "K4": ("oxi", "¿en qué partes se lee la variable de entorno OXI_BROWSER_BINARY?", None, "exact"),
    "K5": ("oxi", "¿dónde se reintenta la petición cuando el proveedor responde que se excedió el límite de uso?", None, "concept"),
}

R_DESC3 = ("\nCode a formatter may wrap over several lines: exact with multiline:true and \\s* between tokens. Put the whole condition in the "
           "regex (e.g. foo\\(\\s*[^,()]+,\\s*\" for calls whose 2nd argument is a string) so the matches are the answer: outputs over 16 KB are cut."
           " With multiline:true each match prints as one line (path:line: the matched text) and context is ignored.")
MULTILINE_PROP = {"type": "boolean", "description": "exact only: the regex may span lines (rg -U)."}

def load_key(env_file=ENV_FILE):
    if os.environ.get("GLM_API_KEY"):
        return os.environ["GLM_API_KEY"]
    try:
        fh = open(env_file, encoding="utf-8")
    except OSError:
        raise SystemExit(f"GLM_API_KEY not in environment and env file not readable: {env_file}")
    with fh:
        for raw in fh:
            line = raw.strip()
            if line.startswith("export "):
                line = line[7:].strip()
            if line.startswith("GLM_API_KEY="):
                v = line.split("=", 1)[1].strip()
                return v[1:-1] if len(v) >= 2 and v[0] == v[-1] and v[0] in "'\"" else v
    raise SystemExit("GLM_API_KEY not found")


def configure(repo_items, note_items, gt_dir, arms_dir):
    """--repo / --note-path / --gt-dir / --arms-dir -> module globals used by the request builder and the scorer."""
    global GT_DIR, ARMS_DIR
    GT_DIR, ARMS_DIR = gt_dir, arms_dir
    exec_ = {k: v[1] for k, v in REPOS.items()}
    note = {}
    for items, dst in ((repo_items, exec_), (note_items, note)):
        for it in items or []:
            if "=" not in it:
                raise SystemExit(f"want NAME=PATH, got {it!r}")
            k, v = it.split("=", 1)
            dst[k] = os.path.abspath(os.path.expanduser(v))
    for k, v in exec_.items():
        REPOS[k] = (note.get(k, v), v)

def build_body(template, arm, task):
    repo_key, text = TASKS[task][0], TASKS[task][1]
    body = copy.deepcopy(template)
    user = body["messages"][1]
    assert user["content"].endswith(CAPTURED_MSG), "template user message changed"
    note = user["content"][: -len(CAPTURED_MSG)]
    assert CWD_PLACEHOLDER in note, "template note has no " + CWD_PLACEHOLDER
    note = note.replace(CWD_PLACEHOLDER, REPOS[repo_key][0])
    user["content"] = note + text
    fn = next(t for t in body["tools"] if t["function"]["name"] == "Grepy")["function"]
    if arm.startswith("V5"):  # audit-model-guidance v5_final applied exactly like grepy_eval.build_body
        v = json.load(open(os.path.join(ARMS_DIR, "v5_final.json"), encoding="utf-8"))
        fn["description"] = v["description"]
        props = fn["parameters"]["properties"]
        for k, t in (v.get("param_descriptions") or {}).items():
            props.setdefault(k, {"type": "string"})["description"] = t
        for k, t in (v.get("param_enums") or {}).items():
            props[k]["enum"] = t
        if v.get("require_mode") and "mode" not in fn["parameters"]["required"]:
            fn["parameters"]["required"].append("mode")
    if arm == "V6R":
        shipped = json.load(open(os.path.join(ARMS_DIR, "grepy_tool_v6r.json"), encoding="utf-8"))
        for i, t in enumerate(body["tools"]):
            if t["function"]["name"] == "Grepy":
                body["tools"][i] = shipped
        return body
    if arm == "V6F":  # la definición de Grepy que manda el binario construido (v6d final), tal cual
        shipped = json.load(open(os.path.join(ARMS_DIR, "grepy_tool_v6f.json"), encoding="utf-8"))
        for i, t in enumerate(body["tools"]):
            if t["function"]["name"] == "Grepy":
                body["tools"][i] = shipped
        return body
    if arm in ("R3", "R3T", "V5R3"):
        d = R_DESC3 if arm != "R3T" else R_DESC3.replace("outputs over 16 KB are cut", "outputs over 10,000 characters are cut")
        fn["description"] += d
        fn["parameters"]["properties"]["multiline"] = dict(MULTILINE_PROP)
    return body

def post_stream(body, key, timeout=240):
    data = json.dumps(body, ensure_ascii=False).encode("utf-8")
    req = urllib.request.Request(BASE + "/chat/completions", data=data, method="POST", headers={
        "Authorization": "Bearer " + key, "Content-Type": "application/json", "Accept": "text/event-stream"})
    t0 = time.time()
    content, reasoning, calls, usage, finish = [], [], {}, None, None
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        for raw in resp:
            line = raw.decode("utf-8", "replace").strip()
            if not line.startswith("data:"):
                continue
            payload = line[5:].strip()
            if payload == "[DONE]":
                break
            try:
                chunk = json.loads(payload)
            except Exception:
                continue
            if chunk.get("usage"):
                usage = chunk["usage"]
            for ch in chunk.get("choices") or []:
                d = ch.get("delta") or {}
                if d.get("content"):
                    content.append(d["content"])
                if d.get("reasoning_content"):
                    reasoning.append(d["reasoning_content"])
                for tc in d.get("tool_calls") or []:
                    slot = calls.setdefault(tc.get("index", 0), {"id": None, "name": "", "arguments": ""})
                    if tc.get("id"):
                        slot["id"] = tc["id"]
                    f = tc.get("function") or {}
                    slot["name"] += f.get("name") or ""
                    slot["arguments"] += f.get("arguments") or ""
                if ch.get("finish_reason"):
                    finish = ch["finish_reason"]
    return {"latency_s": round(time.time() - t0, 2), "content": "".join(content)[:400], "reasoning_chars": len("".join(reasoning)),
            "tool_calls": [calls[i] for i in sorted(calls)], "usage": usage, "finish_reason": finish}

def call_model(body, key):
    delay, last = 3.0, None
    for attempt in range(6):
        try:
            return post_stream(body, key), attempt
        except urllib.error.HTTPError as e:
            last = f"HTTP {e.code}: {e.read()[:200].decode('utf-8', 'replace')}"
            if e.code not in (429, 500, 502, 503, 504):
                break
        except Exception as e:
            last = f"{type(e).__name__}: {e}"
        time.sleep(delay + random.random()); delay = min(delay * 2, 40)
    return {"error": last}, -1

# ---------------------------------------------------------------- grepy.zig port (parser + buildCommand), 1:1
MODES = ("exact", "filename", "concept", "graph", "auto")
OPS = ("callers", "callees", "impact", "explore", "node", "affected")

def q(s):
    return "'" + s.replace("'", "'\\''") + "'"

def looks_like_exact(s):
    words = len([w for w in re.split(r"[ \t\n]+", s) if w])
    if words >= 3:
        return False
    if any(ch in "\\^$.*+?()[]{}|" for ch in s):
        return True
    return " " not in s

def parse_args(a):
    """grepyArgsFrom: returns dict or None (FormatError, nothing runs)."""
    if not isinstance(a, dict):
        return None
    query = a.get("query") if isinstance(a.get("query"), str) else ""
    if not query:
        return None
    m = a.get("mode")
    if m is None or m == "" or m == "null":
        mode = "auto"
    elif isinstance(m, str):
        if m not in MODES:
            return None
        mode = m
    else:
        return None
    g = a.get("graph_op")
    op = g if isinstance(g, str) and g in OPS else None
    sv = lambda k: a.get(k) if isinstance(a.get(k), str) and a.get(k) else None
    bv = lambda k: a.get(k) is True
    nv = lambda k: a.get(k) if type(a.get(k)) is int and a.get(k) >= 0 else None  # numField: JSON integers only
    r = {"query": query, "mode": mode, "graph_op": op, "path": sv("path"), "include": sv("include"), "file_type": sv("file_type"),
         "ignore_case": bv("ignore_case"), "word": bv("word"), "fixed": bv("fixed"), "count": bv("count"), "files": bv("files"),
         "only_match": bv("only_match"), "context": nv("context"), "limit": nv("limit"), "multiline": bv("multiline")}
    if mode == "auto":
        r["resolved"] = "graph" if op else ("exact" if looks_like_exact(query) else "concept")
    else:
        r["resolved"] = mode
    return r

def build_command(p, multiline=False, json_out=False):
    """grepy.zig buildCommand for exact (+ optional -U / --json for the arms)."""
    assert p["resolved"] == "exact"
    plain = not (p["count"] or p["files"] or p["only_match"])
    c = "rg"
    if plain and not json_out:
        c += " -n"
    c += " --hidden --max-columns=4096"
    if not (p["path"] or "").startswith("node_modules/"):
        c += " --glob='!node_modules/**'"
    c += " --glob='!.git/**'"
    if multiline:
        c += " -U"
    if json_out:
        c += " --json"
    if p["count"] and not json_out:
        c += " -c"
    if p["files"] and not json_out:
        c += " -l"
    if p["only_match"] and not json_out:
        c += " -o"
    if p["ignore_case"]:
        c += " -i"
    if p["word"]:
        c += " -w"
    if p["fixed"]:
        c += " -F"
    if p["context"] is not None and not json_out:
        c += f" -C {p['context']}"
    if p["file_type"]:
        c += " -t " + q(p["file_type"])
    if p["include"]:
        c += " --glob=" + q(p["include"])
    c += " -- " + q(p["query"])
    if p["path"]:
        c += " " + q(p["path"])
    if p["limit"] is not None and not json_out:
        c = "set -o pipefail; " + c + f" | head -n {p['limit']}"
    return c

def run_shell(cmd, cwd, timeout=30):
    """LocalEnvironment: /bin/bash -c, stdin /dev/null, stderr merged, killed after 30 s."""
    t0 = time.time()
    try:
        pr = subprocess.run(["/bin/bash", "-c", cmd], cwd=cwd, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                            stderr=subprocess.STDOUT, timeout=timeout, env=dict(os.environ, DO_NOT_TRACK="1"))
        return pr.returncode, pr.stdout.decode("utf-8", "replace"), "", round(time.time() - t0, 2)
    except subprocess.TimeoutExpired as e:
        out = (e.output or b"").decode("utf-8", "replace")
        return -1, out, f"Command timed out after {timeout} seconds", round(time.time() - t0, 2)

def map_path(p, task):
    """The model sees the real path in the note; execute in the clone."""
    real, clone = REPOS[TASKS[task][0]]
    if p and p.startswith(real):
        return clone + p[len(real):]
    return p

# ---------------------------------------------------------------- shaping
def squeeze(t):
    return re.sub(r"\s+", " ", t).strip()

def project_json(text, clone, limit=None, maxc=200):
    """rg --json -> one line per match: path:line: <squeezed lines.text, <= maxc chars>."""
    lines = []
    for l in text.splitlines():
        if not l.startswith("{"):
            continue
        try:
            o = json.loads(l)
        except Exception:
            continue
        if o.get("type") != "match":
            continue
        d = o["data"]
        path = d["path"].get("text", "")
        t = d["lines"].get("text", "") if isinstance(d.get("lines"), dict) else ""
        lines.append(f"{path.removeprefix('./')}:{d['line_number']}: " + squeeze(t)[:maxc])
    if limit is not None:
        lines = lines[:limit]
    return "\n".join(lines) + ("\n" if lines else "")

MATCH_LINE = re.compile(r"^(?:\./)?([^:\n]+?):(\d+):")
CTX_LINE = re.compile(r"^(?:\./)?[^:\n]+?-\d+-")

def budget_cut(text, budget=9000, line_kind="match"):
    """Part-2 proposal: whole lines only; context lines go first; footer says what was cut and where.
    line_kind: match (path:line:text), count (path:N), files (path)."""
    if len(text) <= budget:
        return text, None
    lines = text.splitlines()
    if line_kind != "match":
        kept, size = [], 0
        for l in lines:
            if size + len(l) + 1 > budget - 200:
                break
            kept.append(l); size += len(l) + 1
        return "\n".join(kept) + f"\n[harness: showing {len(kept)} of {len(lines)} lines. Narrow with path/include.]\n", "cut"
    match_lines = [l for l in lines if MATCH_LINE.match(l)]
    dropped_ctx = len(lines) - len(match_lines)
    note_ctx = f" Context lines dropped ({dropped_ctx}) to fit." if dropped_ctx else ""
    body = "\n".join(match_lines) + "\n"
    if len(body) <= budget:
        return body + f"[harness: output was {len(text)} chars.{note_ctx}]\n", "ctx"
    kept, size = [], 0
    reserve = 900
    for l in match_lines:
        if size + len(l) + 1 > budget - reserve:
            break
        kept.append(l); size += len(l) + 1
    rest = match_lines[len(kept):]
    per = {}
    for l in rest:
        f = MATCH_LINE.match(l).group(1)
        per[f] = per.get(f, 0) + 1
    files = sorted(per.items(), key=lambda kv: -kv[1])
    listing, used = [], 0
    for f, n in files:
        s = f"{f} ({n})"
        if used + len(s) + 2 > reserve - 250:
            listing.append(f"... {len(files) - len(listing)} more files")
            break
        listing.append(s); used += len(s) + 2
    footer = (f"[harness: showing {len(kept)} of {len(match_lines)} matching lines.{note_ctx} Not shown: {len(rest)} in {len(files)} files: "
              + ", ".join(listing) + ". Narrow with path/include, or count:true for per-file counts.]\n")
    return "\n".join(kept) + "\n" + footer, "cut"

# ---------------------------------------------------------------- observation exactly as the user's config renders it
WARNING = ("<warning>\nThe output of your last command was too long.\nPlease try a different command that produces less output.\n"
           "If you're looking at a file you can try use head, tail or sed to view a smaller number of lines selectively.\n"
           "If you're using grep or find and it produced too much output, you can use a more selective search pattern.\n"
           "If you really need to see something from the full command's output, you can redirect output to a file and then search in that file.\n"
           "</warning>")

def render_observation(out, rc, exc=""):
    """~/Library/Application Support/mini-swe-agent/mini.yaml model.observation_template (code points, like template.zig)."""
    s = ""
    if exc:
        s += f"<exception>{exc}</exception>\n"
    s += f"<returncode>{rc}</returncode>\n"
    if len(out) < 10000:
        s += f"<output>\n{out}</output>"
    else:
        s += (WARNING + f"<output_head>\n{out[:5000]}\n</output_head>\n<elided_chars>\n{len(out) - 10000} characters elided\n"
              f"</elided_chars>\n<output_tail>\n{out[-5000:]}\n</output_tail>")
    return text_cap(s)

def text_cap(s, budget=16000, head=6000):
    """text_cap.zig capHeadTail on the rendered message (bytes, line-aligned)."""
    b = s.encode("utf-8")
    if len(b) <= budget:
        return s
    def head_end(t, bud):
        end = min(len(t), bud)
        while end > 0 and end < len(t) and (t[end] & 0xC0) == 0x80:
            end -= 1
        if len(t) > bud:
            st = end - min(end, bud // 4)
            nl = t.rfind(b"\n", st, end)
            if nl >= 0:
                end = nl
        return end
    def tail_start(t, bud):
        st = len(t) - min(len(t), bud)
        while st < len(t) and (t[st] & 0xC0) == 0x80:
            st += 1
        if st < len(t):
            se = min(len(t), st + bud // 4)
            nl = t.find(b"\n", st, se)
            if nl >= 0:
                st = nl + 1
        return st
    he = head_end(b, min(head, budget // 2))
    ts = tail_start(b, min(budget - he, budget // 2))
    return (b[:he] + f"\n... [output truncated: {ts - he} bytes elided, total {len(b)} bytes] ...\n".encode() + b[ts:]).decode("utf-8", "replace")

# ---------------------------------------------------------------- display + score
EXT = r"(?:rs|zig|ts|tsx|mts|cts|js|mjs|vue)"
LOC = re.compile(r"^(?:\./)?([^:\n<>]+?\." + EXT + r"):(\d+):", re.M)
ANYLOC = re.compile(r"([\w./-]+\." + EXT + r"):(\d+)")

def graph_command(p):
    """grepy.zig buildCommand, graph branch (today: --file and --limit for every op)."""
    c = "codegraph " + (p["graph_op"] or "impact")
    if p["path"]:
        c += " --file " + q(p["path"])
    if p["limit"] is not None:
        c += f" --limit {p['limit']}"
    if p["query"].startswith("-"):
        c += " --"
    return c + " " + q(p["query"])

def display_graph(p, task):
    clone = REPOS[TASKS[task][0]][1]
    if not os.path.isdir(os.path.join(clone, ".codegraph")):
        return {"cmd": None, "rc": None, "raw_chars": 0, "shown_chars": 0, "secs": 0, "budget": None, "shown": "", "skipped": "no index in mirror"}
    p = dict(p); p["path"] = map_path(p["path"], task)
    cmd = graph_command(p)
    env_cmd = "CODEGRAPH_NO_DAEMON=1 DO_NOT_TRACK=1 " + cmd
    rc, out, exc, dt = run_shell(env_cmd, clone)
    shown = render_observation(out, rc, exc)
    return {"cmd": cmd.replace(clone, "<clone>"), "rc": rc, "raw_chars": len(out), "shown_chars": len(shown), "secs": dt, "budget": None, "shown": shown}

def display(p, task, variant):
    """-> dict(cmd, rc, raw_len, shown(str), kind)."""
    clone = REPOS[TASKS[task][0]][1]
    p = dict(p)
    p["path"] = map_path(p["path"], task)
    ml = bool(p.get("multiline"))
    shaped = variant in ("shaped", "budget") and ml and not (p["count"] or p["files"])
    if shaped:
        cmd = build_command(p, multiline=True, json_out=True)
        rc, so, exc, dt = run_shell(cmd, clone)
        out = project_json(so, clone, p["limit"])
        if not out and rc not in (0, 1):  # surface rg errors (stderr merged into the JSON stream)
            out = "\n".join(l for l in so.splitlines() if not l.startswith("{")) + "\n"
    else:
        cmd = build_command(p, multiline=(ml and variant in ("plain", "shaped", "budget")))
        rc, out, exc, dt = run_shell(cmd, clone)
    raw_len = len(out)
    note = None
    if variant == "budget":
        kind = "count" if (p["count"] and not shaped) else ("files" if (p["files"] and not shaped) else "match")
        out, note = budget_cut(out, line_kind=kind)
    shown = render_observation(out, rc, exc)
    return {"cmd": cmd.replace(clone, "<clone>"), "rc": rc, "raw_chars": raw_len, "shown_chars": len(shown), "secs": dt,
            "budget": note, "shown": shown}

def norm_locs(text, task, rx=None):
    real, clone = REPOS[TASKS[task][0]]
    locs = set()
    for m in (rx or LOC).finditer(text):
        f = m.group(1)
        for pre in (clone + "/", real + "/"):
            if f.startswith(pre):
                f = f[len(pre):]
        locs.add((f.removeprefix("./"), int(m.group(2))))
    return locs

def score(gt, locs):
    hit = sum(1 for (f, s, e) in gt if any(ff == f and s - 1 <= ll <= e + 1 for (ff, ll) in locs))
    good = sum(1 for (ff, ll) in locs if any(ff == f and s - 1 <= ll <= e + 1 for (f, s, e) in gt))
    return round(hit / len(gt), 4), (round(good / len(locs), 4) if locs else None)

VARIANTS = ("asis", "plain", "shaped", "budget")
ARMS = ("C", "R3", "R3T", "V5", "V5R3", "V6R", "V6F")

def evaluate(rec, task):
    gt_path = os.path.join(GT_DIR, TASKS[task][2]) if TASKS[task][2] else None
    gt = load_spans(gt_path) if gt_path else None
    calls = []
    for c in rec.get("tool_calls", [])[:6]:
        try:
            a = json.loads(c.get("arguments") or "{}")
        except Exception:
            a = {"_raw": (c.get("arguments") or "")[:300]}
        e = {"tool": c.get("name"), "args": a}
        if c.get("name") == "Grepy":
            p = parse_args(a)
            e["parsed"] = None if p is None else {k: v for k, v in p.items() if v not in (None, False)}
            e["mode"] = p["resolved"] if p else "invalid"
            e["graph_op"] = (p["graph_op"] or ("impact" if p["resolved"] == "graph" else None)) if p else None
        calls.append(e)
    rec["calls"] = calls
    gcalls = [c for c in calls if c["tool"] == "Grepy"]
    rec["first_tool"] = calls[0]["tool"] if calls else "none"
    rec["first_mode"] = gcalls[0]["mode"] if gcalls else (calls[0]["tool"] if calls else "none")
    rec["first_op"] = gcalls[0].get("graph_op") if gcalls else None
    rec["uses_multiline"] = any(isinstance(c["args"], dict) and c["args"].get("multiline") is True for c in gcalls)
    if gt is None:
        return rec
    rec["scores"] = {}
    graph_cache = {}
    for v in VARIANTS:
        locs, raw, shown, rcs, notes = set(), 0, 0, [], []
        for c in gcalls:
            p = None if c["parsed"] is None else parse_args(c["args"])
            if not p or p["resolved"] not in ("exact", "graph"):
                continue
            if p["resolved"] == "graph":
                d = graph_cache.setdefault(id(c), display_graph(p, rec["task"]))
                locs |= norm_locs(d["shown"], rec["task"], ANYLOC)
            else:
                d = display(p, rec["task"], v)
                locs |= norm_locs(d["shown"], rec["task"])
            raw += d["raw_chars"]; shown += d["shown_chars"]; rcs.append(d["rc"]); notes.append(d["budget"])
            if v in ("asis", "shaped"):
                c.setdefault("cmd", {})[v] = d["cmd"]
                c.setdefault("rc", {})[v] = d["rc"]
                c.setdefault("raw_chars", {})[v] = d["raw_chars"]
                c.setdefault("secs", {})[v] = d["secs"]
        r, pr = score(gt, locs)
        rec["scores"][v] = {"recall": r, "precision": pr, "raw_chars": raw, "shown_chars": shown, "rcs": rcs, "budget": notes, "n_locs": len(locs)}
    return rec

def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--arms", default="C,R3", help="comma-separated: " + ",".join(ARMS))
    ap.add_argument("--tasks", default="T1,T2,T4,T5", help="comma-separated: " + ",".join(TASKS))
    ap.add_argument("--samples", type=int, default=5)
    ap.add_argument("--start", type=int, default=0, help="first sample index (a second replicate uses --start 5)")
    ap.add_argument("--out", help="results jsonl (appended); required unless --dry")
    ap.add_argument("--workers", type=int, default=4, help="parallel requests (capped at 4)")
    ap.add_argument("--template", default=TEMPLATE, help="captured request (default: %(default)s)")
    ap.add_argument("--arms-dir", default=ARMS_DIR, help="V5/V6R/V6F definitions (default: %(default)s)")
    ap.add_argument("--gt-dir", default=GT_DIR, help="ground-truth spans (default: %(default)s)")
    ap.add_argument("--repo", action="append", default=[], metavar="NAME=PATH", help="checkout to execute in (oxi, thr)")
    ap.add_argument("--note-path", action="append", default=[], metavar="NAME=PATH",
                    help="working directory shown to the model (default: the --repo path)")
    ap.add_argument("--env-file", default=ENV_FILE, help="KEY=value file with GLM_API_KEY (default: %(default)s)")
    ap.add_argument("--dry", action="store_true", help="print the request body of the first arm/task and exit")
    a = ap.parse_args()
    configure(a.repo, a.note_path, a.gt_dir, a.arms_dir)
    template = json.load(open(a.template, encoding="utf-8"))
    arms, tasks = a.arms.split(","), a.tasks.split(",")
    for arm in arms:
        if arm not in ARMS:
            raise SystemExit(f"unknown arm {arm} (have: {', '.join(ARMS)})")
    for t in tasks:
        if t not in TASKS:
            raise SystemExit(f"unknown task {t} (have: {', '.join(TASKS)})")
    if a.dry:
        print(json.dumps(build_body(template, arms[0], tasks[0]), ensure_ascii=False, indent=1)); return
    if not a.out:
        raise SystemExit("a real run needs --out")
    os.makedirs(os.path.dirname(os.path.abspath(a.out)), exist_ok=True)
    key = load_key(a.env_file)
    jobs = [(arm, t, s) for t in tasks for arm in arms for s in range(a.start, a.start + a.samples)]
    random.Random(11).shuffle(jobs)
    lock = threading.Lock()

    def job(arm, task, s):
        body = build_body(template, arm, task)
        res, retries = call_model(body, key)
        rec = {"arm": arm, "task": task, "sample": s, "retries": retries, "ts": time.time()}
        if "error" in res:
            rec["error"] = res["error"]
        else:
            rec.update(res)
            rec = evaluate(rec, task)
            for c in rec.get("calls", []):
                c.pop("shown", None)
        with lock:
            with open(a.out, "a", encoding="utf-8") as fh:
                fh.write(json.dumps(rec, ensure_ascii=False) + "\n")
        return rec

    t0 = time.time()
    with ThreadPoolExecutor(max_workers=min(a.workers, 4)) as ex:
        futs = [ex.submit(job, *j) for j in jobs]
        for i, fu in enumerate(as_completed(futs), 1):
            r = fu.result()
            if "error" in r:
                print(f"[{i}/{len(jobs)}] {r['task']} {r['arm']} s{r['sample']} ERROR {r['error'][:120]}", flush=True); continue
            sc = r.get("scores", {})
            fmt = " ".join(f"{v}={sc[v]['recall']:.2f}/{sc[v]['precision'] if sc[v]['precision'] is not None else '-'}" for v in VARIANTS if v in sc)
            q0 = next((json.dumps(c["args"].get("query"), ensure_ascii=False)[:70] for c in r["calls"] if c["tool"] == "Grepy" and isinstance(c["args"], dict)), None)
            print(f"[{i}/{len(jobs)}] {r['task']} {r['arm']} s{r['sample']} first={r['first_mode']}/{r.get('first_op')} n={len(r['calls'])} ml={int(r['uses_multiline'])} pt={(r.get('usage') or {}).get('prompt_tokens')} {fmt} q={q0}", flush=True)
    print(f"done {len(jobs)} jobs in {time.time() - t0:.0f}s -> {a.out}", flush=True)

if __name__ == "__main__":
    main()
