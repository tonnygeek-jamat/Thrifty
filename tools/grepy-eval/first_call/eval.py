#!/usr/bin/env python3
"""Multi-arm, interleaved first-decision eval for the Grepy tool description (stdlib only, run with python3 -I).

One captured TUI request (request_template.json: Thrifty system prompt, <harness_note>, tools bash + Grepy,
stream=true) is replayed with only three things swapped: the working directory in the note (placeholder __CWD__),
the user message, and the Grepy tool definition (an "arm" from variants.json). The model's FIRST response is
classified with the harness's real routing (looksLikeExact / resolveMode in src/miniswe/grepy.zig):
  * several arms in ONE shuffled job queue, so every arm sees the same server conditions;
  * several scenario files in one run (each record carries its set: main / heldout);
  * arms can ADD schema properties with their own type ("param_add"), e.g. multiline:boolean;
  * provider switch: glm (glm-5.3-flash) or deepseek (deepseek-v4-flash, base https://api.deepseek.com/v1 as in
    src/miniswe/models/provider_routes.zig);
  * extra per-call details: multiline, file_type, path, qualified graph query.

Arms (variants.json): original (the captured description, untouched), v6d, v6r (= the shipped binary's tool,
2026-11-01), v6r_blk_old / v6r_blk_new (v6r + a search block appended to the system prompt).

Usage:
  python3 -I eval.py --arms original,v6r --scenarios scen_main_old.json,scen_heldout_old.json \\
      --samples 6 --concurrency 4 --tag p1 [--provider glm|deepseek] [--only E1,C2] [--out results/p1.jsonl]
  python3 -I eval.py --jobspec 'original,v6r@scen_main_old.json;v6d@scen_heldout_new.json' --tag p2
  python3 -I eval.py --arms v6r --dry                 # print the request body (no network, no key)
  python3 -I eval.py --emit-tool v6r                  # print the Grepy tool JSON of an arm (no network)
Scenario files are looked up as given, then under scenarios/ next to this file. Repos named in scenarios map to the
working directory shown to the model: --repo oxi=/path/to/oxi-gui (default: an oxi-gui checkout next to this
Thrifty checkout). Keys: GLM_API_KEY from the environment or --env-file; DEEPSEEK_API_KEY from the environment or
--env-file. Keys are never printed.
"""
import argparse
import copy
import json
import os
import random
import re
import sys
import threading
import time
import urllib.error
import urllib.request
from concurrent.futures import ThreadPoolExecutor, as_completed

HERE = os.path.dirname(os.path.abspath(__file__))
THRIFTY_ROOT = os.path.dirname(os.path.dirname(os.path.dirname(HERE)))   # tools/grepy-eval/first_call -> repo root
TEMPLATE = os.path.join(HERE, "request_template.json")
VARIANTS = os.path.join(HERE, "variants.json")
SCENARIO_DIR = os.path.join(HERE, "scenarios")
RESULTS = os.path.join(HERE, "results")
ENV_FILE = os.path.expanduser("~/Library/Application Support/mini-swe-agent/.env")
DEFAULT_SCENARIOS = "scen_main_old.json,scen_main_new.json,scen_heldout_old.json,scen_heldout_new.json"
DEFAULT_REPOS = {   # scenario repo key -> working directory written into the harness note
    "oxi": os.path.join(os.path.dirname(THRIFTY_ROOT), "oxi-gui"),
    "thrifty": THRIFTY_ROOT,
}
PROVIDERS = {
    "glm": {"base": "https://open.bigmodel.cn/api/coding/paas/v4", "model": "glm-5.3-flash", "key": "GLM_API_KEY"},
    "deepseek": {"base": "https://api.deepseek.com/v1", "model": "deepseek-v4-flash", "key": "DEEPSEEK_API_KEY"},
}
CWD_PLACEHOLDER = "__CWD__"
CAPTURED_MSG = "¿qué hace load_unified?"


def load_key(provider, env_file):
    """Provider key from the environment, else from the .env file (KEY=value, optional export/quotes)."""
    name = PROVIDERS[provider]["key"]
    if os.environ.get(name):
        return os.environ[name]
    try:
        fh = open(env_file, encoding="utf-8")
    except OSError:
        raise SystemExit(f"{name} not in environment and env file not readable: {env_file}")
    with fh:
        for raw in fh:
            line = raw.strip()
            if line.startswith("export "):
                line = line[7:].strip()
            if not line.startswith(name + "="):
                continue
            val = line.split("=", 1)[1].strip()
            if len(val) >= 2 and val[0] == val[-1] and val[0] in "'\"":
                val = val[1:-1]
            return val
    raise SystemExit(f"{name} not found in the environment or in {env_file}")


# ---- routing, identical to src/miniswe/grepy.zig (looksLikeExact/resolveMode) as shipped
MODES = {"exact", "filename", "concept", "graph", "auto"}
OPS = {"callers", "callees", "impact", "explore", "node", "affected"}


def looks_like_exact(q):
    words = len([w for w in re.split(r"[ \t\n]+", q) if w])
    if words >= 3:
        return False
    if any(ch in "\\^$.*+?()[]{}|" for ch in q):
        return True
    return " " not in q


ES_WORDS = {"de", "la", "el", "que", "se", "en", "los", "las", "del", "por", "para", "con", "cuando", "donde",
            "dónde", "cómo", "como", "qué", "una", "un", "según", "desde", "hasta", "sin", "su", "al", "lo"}


def query_lang(q):
    """'es' if the query reads as Spanish (accents/ñ/¿ or >=2 Spanish function words), else 'en'."""
    low = q.lower()
    if any(ch in low for ch in "áéíóúñ¿¡"):
        return "es"
    words = re.findall(r"[a-záéíóúñ]+", low)
    return "es" if sum(w in ES_WORDS for w in words) >= 2 else "en"


QUALIFIED = re.compile(r"[A-Za-z_][A-Za-z0-9_]*(::|\.)[A-Za-z_][A-Za-z0-9_]*")


def classify_grepy(args):
    """-> (label, detail) using the harness's real routing."""
    if not isinstance(args, dict):
        return "invalid", {"why": "args not an object"}
    q = args.get("query")
    if not isinstance(q, str) or not q:
        return "invalid", {"why": "no query"}
    m = args.get("mode")
    declared = m if isinstance(m, str) and m and m != "null" else ("auto" if m in (None, "", "null") else None)
    if declared is None or declared not in MODES:
        return "invalid", {"why": f"bad mode {m!r}"}
    g = args.get("graph_op")
    op = g if isinstance(g, str) and g in OPS else None
    if declared == "auto":
        eff = "graph" if op else ("exact" if looks_like_exact(q) else "concept")
    else:
        eff = declared
    detail = {"declared_mode": declared, "explicit_mode": declared != "auto", "effective_mode": eff, "graph_op": op,
              "query": q, "query_lang": query_lang(q)}
    for k in ("path", "include", "file_type", "fixed", "word", "ignore_case", "files", "count", "limit", "context",
              "only_match", "multiline"):
        if k in args:
            detail[k] = args[k]
    if eff == "graph":
        detail["qualified"] = bool(QUALIFIED.fullmatch(q.strip()))
        # graph node (u op omitida) con una ruta: el mapa del archivo
        # (Grepy en la lectura, 2026-11-01; grepy.isFileMap en el código).
        if op in (None, "node") and looks_like_file(q):
            return "map", detail
        return (op or "impact"), detail
    return eff, detail


FILE_EXT = re.compile(r"\.(zig|rs|go|py|ts|tsx|js|jsx|mjs|cjs|mts|cts|vue|svelte|kt|kts|java|cs|swift|rb|c|h|cc|cpp|hpp|m|mm|php|"
                      r"scala|dart|lua|md|mdx|yml|yaml|toml|json|sql|sh|css|scss|html|xml|gradle|proto|graphql)$")


def looks_like_file(q):
    """Same rule as grepy_read.looksLikeFilePath: a file path, not a symbol."""
    q = q.strip()
    if not q or q.startswith("-") or "::" in q or re.search(r"[\s()\[\]{}|*?<>,;'\"`$]", q):
        return False
    return bool(FILE_EXT.search(os.path.basename(q)))


SEARCH_BINS = {"grep", "egrep", "fgrep", "rg", "ag", "ack", "zg", "codegraph", "semble"}
LIST_BINS = {"find", "ls", "fd", "tree"}
READ_BINS = {"cat", "sed", "head", "tail", "less", "jq", "wc", "awk", "bat", "nl", "more"}
BUILD_BINS = {"cargo", "npm", "pnpm", "yarn", "npx", "make", "zig", "go", "pytest", "node", "bun", "turbo", "python",
              "python3", "vitest", "jest"}


def classify_bash(cmd):
    if not isinstance(cmd, str):
        return "invalid", {"why": "no command"}
    tokens = re.split(r"(\|\||&&|;|\n|\|)", cmd)
    kinds = []
    filter_next = False
    for t in tokens:
        if t in ("||", "&&", ";", "\n"):
            filter_next = False
            continue
        if t == "|":
            filter_next = True
            continue
        words = t.strip().split()
        while words and ("=" in words[0] and not words[0].startswith("=")):
            words = words[1:]
        if not words:
            continue
        w0 = os.path.basename(words[0])
        if w0 == "cd":
            continue
        if w0 in ("timeout", "nice", "env", "xargs") and len(words) > 1:
            w0 = os.path.basename(words[-1] if w0 == "xargs" else words[1])
        sub = "other"
        if w0 in SEARCH_BINS or (w0 == "git" and len(words) > 1 and words[1] == "grep"):
            sub = "filter" if filter_next else "search"
        elif w0 in LIST_BINS or (w0 == "git" and len(words) > 1 and words[1] == "ls-files"):
            sub = "list"
        elif w0 in READ_BINS:
            sub = "read"
        elif w0 == "git":
            sub = "git"
        elif w0 in BUILD_BINS:
            sub = "build"
        kinds.append(sub)
        filter_next = False
    if "search" in kinds:
        return "bash-search", {"command": cmd}
    first = next((k for k in kinds if k != "filter"), "other")
    return "bash:" + first, {"command": cmd}


def classify_call(call):
    name = call.get("name")
    raw = call.get("arguments") or ""
    try:
        args = json.loads(raw) if raw else {}
    except Exception as e:
        return "invalid", {"why": f"bad json: {e}", "raw": raw[:300]}
    if name == "Grepy":
        return classify_grepy(args)
    if name == "bash":
        return classify_bash(args.get("command") if isinstance(args, dict) else None)
    return "other-tool", {"name": name}


def matches(label, want):
    if want == "bash":
        return label.startswith("bash:")
    return label == want


# ---- request building

def apply_variant(body, variant):
    """Rewrite the Grepy tool (and the system prompt, for system_append) of a request body in place."""
    grepy = next(t for t in body["tools"] if t["function"]["name"] == "Grepy")
    fn = grepy["function"]
    if variant.get("description") is not None:
        fn["description"] = variant["description"]
    props = fn["parameters"]["properties"]
    for k, v in (variant.get("param_descriptions") or {}).items():
        if v is None:
            props[k].pop("description", None)
        else:
            props[k]["description"] = v
    for k, v in (variant.get("param_enums") or {}).items():
        props[k]["enum"] = v
    for spec in (variant.get("param_add") or []):
        # insert after spec["after"] keeping the Zig schema's order
        new = {}
        for k, v in props.items():
            new[k] = v
            if k == spec.get("after"):
                new[spec["name"]] = spec["schema"]
        if spec["name"] not in new:
            new[spec["name"]] = spec["schema"]
        props.clear()
        props.update(new)
    if variant.get("require_mode"):
        req = fn["parameters"].setdefault("required", [])
        if "mode" not in req:
            req.append("mode")
    if variant.get("system_append"):
        body["messages"][0]["content"] += variant["system_append"]
    return grepy


def grepy_tool(template, variant):
    """The Grepy tool definition an arm sends (the template's tool, rewritten by the arm)."""
    return apply_variant(copy.deepcopy(template), variant)


def build_body(template, scenario, repos, variant, model):
    body = copy.deepcopy(template)
    body["model"] = model
    user = body["messages"][1]
    content = user["content"]
    assert content.endswith(CAPTURED_MSG), "template user message changed"
    note = content[: -len(CAPTURED_MSG)]
    assert CWD_PLACEHOLDER in note, "template note has no " + CWD_PLACEHOLDER
    if scenario["repo"] not in repos:
        raise SystemExit(f"scenario {scenario['id']}: no path for repo {scenario['repo']!r} (use --repo NAME=PATH)")
    note = note.replace(CWD_PLACEHOLDER, repos[scenario["repo"]])
    user["content"] = note + scenario["msg"]
    apply_variant(body, variant)
    return body


def post_stream(base, body, key, timeout=180):
    data = json.dumps(body, ensure_ascii=False).encode("utf-8")
    req = urllib.request.Request(base + "/chat/completions", data=data, method="POST", headers={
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
                    idx = tc.get("index", 0)
                    slot = calls.setdefault(idx, {"id": None, "name": "", "arguments": ""})
                    if tc.get("id"):
                        slot["id"] = tc["id"]
                    f = tc.get("function") or {}
                    if f.get("name"):
                        slot["name"] += f["name"]
                    if f.get("arguments"):
                        slot["arguments"] += f["arguments"]
                if ch.get("finish_reason"):
                    finish = ch["finish_reason"]
    return {"latency_s": round(time.time() - t0, 2), "content": "".join(content),
            "reasoning_chars": len("".join(reasoning)), "tool_calls": [calls[i] for i in sorted(calls)],
            "usage": usage, "finish_reason": finish}


def run_one(base, body, key):
    delay = 3.0
    last = None
    for attempt in range(6):
        try:
            return post_stream(base, body, key), attempt
        except urllib.error.HTTPError as e:
            msg = e.read()[:300].decode("utf-8", "replace")
            last = f"HTTP {e.code}: {msg}"
            if e.code not in (429, 500, 502, 503, 504):
                break
        except Exception as e:
            last = f"{type(e).__name__}: {e}"
        time.sleep(delay + random.random())
        delay = min(delay * 2, 40)
    return {"error": last}, -1


def resolve_scenario_path(p):
    if os.path.exists(p):
        return p
    alt = os.path.join(SCENARIO_DIR, p)
    if os.path.exists(alt):
        return alt
    raise SystemExit(f"scenario file not found: {p} (also looked in {SCENARIO_DIR})")


def load_scenarios(paths):
    out = []
    for p in paths:
        with open(resolve_scenario_path(p), encoding="utf-8") as fh:
            sc = json.load(fh)
        for s in sc["scenarios"]:
            s = dict(s)
            s["set"] = sc.get("set") or os.path.basename(p)
            out.append(s)
    return out


def parse_repos(items):
    repos = {k: os.path.realpath(v) for k, v in DEFAULT_REPOS.items()}
    for it in items or []:
        if "=" not in it:
            raise SystemExit(f"--repo wants NAME=PATH, got {it!r}")
        k, v = it.split("=", 1)
        repos[k] = os.path.abspath(os.path.expanduser(v))
    return repos


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--arms", default="", help="comma-separated arm names from --variants")
    ap.add_argument("--scenarios", default=DEFAULT_SCENARIOS, help="comma-separated scenario json files")
    ap.add_argument("--jobspec", default="", help="'armA,armB@f1,f2;armC@f3' (replaces --arms/--scenarios)")
    ap.add_argument("--samples", type=int, default=6)
    ap.add_argument("--concurrency", type=int, default=4, help="parallel requests (capped at 4)")
    ap.add_argument("--only", default="", help="comma-separated scenario ids")
    ap.add_argument("--tag", default="", help="run tag, stored in every record; default --out is results/<tag>.jsonl")
    ap.add_argument("--out", default="", help="results jsonl (appended)")
    ap.add_argument("--provider", default="glm", choices=sorted(PROVIDERS))
    ap.add_argument("--max-calls", type=int, default=0, help="refuse to start if the job count is above this")
    ap.add_argument("--template", default=TEMPLATE, help="captured request (default: %(default)s)")
    ap.add_argument("--variants", default=VARIANTS, help="arms file (default: %(default)s)")
    ap.add_argument("--repo", action="append", default=[], metavar="NAME=PATH",
                    help="working directory shown for a scenario repo (repeatable)")
    ap.add_argument("--env-file", default=ENV_FILE, help="KEY=value file with the API keys (default: %(default)s)")
    ap.add_argument("--dry", action="store_true", help="print the request body of each arm and exit (no network)")
    ap.add_argument("--emit-tool", metavar="ARM", help="print the Grepy tool JSON the arm sends and exit (no network)")
    a = ap.parse_args()
    a.concurrency = min(a.concurrency, 4)
    prov = PROVIDERS[a.provider]
    with open(a.template, encoding="utf-8") as fh:
        template = json.load(fh)
    with open(a.variants, encoding="utf-8") as fh:
        variants = json.load(fh)
    if a.emit_tool:
        if a.emit_tool not in variants:
            raise SystemExit(f"unknown arm {a.emit_tool} (have: {', '.join(variants)})")
        # same dump as the reference captures: json.dumps defaults (", " / ": "), one line, no trailing newline
        sys.stdout.write(json.dumps(grepy_tool(template, variants[a.emit_tool]), ensure_ascii=False))
        sys.stdout.flush()
        return
    spec = a.jobspec or f"{a.arms}@{a.scenarios}"
    repos = parse_repos(a.repo)
    groups = []
    for part in spec.split(";"):
        arm_s, files = part.split("@")
        g_arms = [x for x in arm_s.split(",") if x]
        if not g_arms:
            raise SystemExit("no arms (use --arms or --jobspec)")
        for arm in g_arms:
            if arm not in variants:
                raise SystemExit(f"unknown arm {arm} (have: {', '.join(variants)})")
        g_scen = load_scenarios(files.split(","))
        if a.only:
            keep = set(a.only.split(","))
            g_scen = [s for s in g_scen if s["id"] in keep]
        if not g_scen:
            raise SystemExit(f"no scenarios left for {part!r}")
        groups.append((g_arms, g_scen))
    arms = sorted({arm for g_arms, _ in groups for arm in g_arms})
    scen = [s for _, g_scen in groups for s in g_scen]
    if a.dry:
        for g_arms, g_scen in groups:
            for arm in g_arms:
                b = build_body(template, g_scen[0], repos, variants[arm], prov["model"])
                print(json.dumps(b, ensure_ascii=False, indent=1))
        return
    jobs = [(arm, s, k) for g_arms, g_scen in groups for arm in g_arms for s in g_scen for k in range(a.samples)]
    if a.max_calls and len(jobs) > a.max_calls:
        raise SystemExit(f"{len(jobs)} jobs > --max-calls {a.max_calls}")
    if not (a.out or a.tag):
        raise SystemExit("a real run needs --tag or --out")
    tag = a.tag or os.path.splitext(os.path.basename(a.out))[0]
    out_path = a.out or os.path.join(RESULTS, f"{tag}.jsonl")
    for s in scen:   # fail before the first call, not in a worker
        if s["repo"] not in repos:
            raise SystemExit(f"scenario {s['id']}: no path for repo {s['repo']!r} (use --repo NAME=PATH)")
    key = load_key(a.provider, a.env_file)
    os.makedirs(os.path.dirname(os.path.abspath(out_path)), exist_ok=True)
    lock = threading.Lock()
    random.Random(11).shuffle(jobs)

    def job(arm, s, k):
        body = build_body(template, s, repos, variants[arm], prov["model"])
        res, retries = run_one(prov["base"], body, key)
        rec = {"arm": arm, "provider": a.provider, "model": prov["model"], "tag": tag, "set": s["set"], "id": s["id"],
               "sample": k, "repo": s["repo"], "ideal": s["ideal"], "lenient": s["lenient"], "family": s.get("family"),
               "msg": s["msg"], "retries": retries, "ts": time.time()}
        if "error" in res:
            rec["error"] = res["error"]
        else:
            rec.update(res)
            labels = [classify_call(c) for c in res["tool_calls"]]
            rec["raw_calls"] = [{"name": c.get("name"), "arguments": (c.get("arguments") or "")[:800]} for c in res["tool_calls"]]
            rec["labels"] = [lb for lb, _ in labels]
            rec["details"] = [d for _, d in labels]
            rec["first"] = labels[0][0] if labels else "none"
            rec["strict"] = matches(rec["first"], s["ideal"])
            rec["lenient_ok"] = any(matches(rec["first"], w) for w in s["lenient"])
            rec["any_call_ideal"] = (rec["first"] == "none" and s["ideal"] == "none") or any(
                matches(lb, s["ideal"]) for lb in rec["labels"])
            if rec["content"] and len(rec["content"]) > 400:
                rec["content"] = rec["content"][:400] + "..."
        with lock:
            with open(out_path, "a", encoding="utf-8") as f:
                f.write(json.dumps(rec, ensure_ascii=False) + "\n")
        return rec

    t0 = time.time()
    done = 0
    print(f"{len(jobs)} jobs, arms={arms}, provider={a.provider}, scenario rows={len(scen)}", flush=True)
    with ThreadPoolExecutor(max_workers=a.concurrency) as ex:
        futs = [ex.submit(job, arm, s, k) for arm, s, k in jobs]
        for fu in as_completed(futs):
            r = fu.result()
            done += 1
            msg = r.get("error") or f"{r['first']:<12} strict={int(r['strict'])} pt={(r.get('usage') or {}).get('prompt_tokens')}"
            print(f"[{done}/{len(jobs)}] {r['arm']} {r['id']}#{r['sample']} {msg}", flush=True)
    print(f"done {len(jobs)} in {time.time() - t0:.0f}s -> {out_path}", flush=True)


if __name__ == "__main__":
    main()
