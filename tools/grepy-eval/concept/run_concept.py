#!/usr/bin/env python3
"""Tool-agnostic concept-retrieval benchmark (Dataset A) + exact-search sanity (Dataset C).

usage (python3 -I run_concept.py ...):
  concept  --adapter zg --corpus oxi-gui [--corpus-dir DIR] [--dataset FILE] [--tag T] [--out FILE] [-v]
  exact    --adapter rg --corpus thrifty [--corpus-dir DIR] [--out FILE]
  check-gt --corpus thrifty [--corpus-dir DIR] [--dataset FILE]   # stale ground truth? (sha1)
  table    [results/*.json ...]  (alias: report)                    # markdown tables of saved runs
  compare  results/A.json results/B.json                            # paired: sign test + bootstrap CI
  rescore  [results/*.json ...]                                     # rescore saved top-10 lists IN PLACE
  list-adapters (alias: adapters)
  howto                                                             # this text

Datasets: datasets/concept_<corpus>.jsonl (Dataset A; concept_thrifty-es.jsonl = the same queries in Spanish, pass it
with --dataset) and datasets/exact_<corpus>.jsonl (Dataset C); --dataset-dir moves them. Corpus dirs: --corpus-dir,
else thrifty = the Thrifty checkout that holds this file and oxi-gui = an oxi-gui checkout next to it; the truth was
built on oxi-gui f5d49ee0 and Thrifty 3551cbd (check-gt says whether a checkout still matches). Results default to
results/ next to this file (plus results/summary.tsv, one line per run, next to --out). Tool state (zg home and model
cache, semble cache/HOME/HF_HOME, raw semble JSON) goes under $GREPY_EVAL_WORK (default: work/ next to this file).
Binaries: zg and rg on PATH; semble = $SEMBLE_BIN or semble on PATH.

Stdlib only.  Adapter contract:

    class MyTool:
        name = "mytool"
        def concept(self, query, corpus_dir, ctx):   # -> (hits, raw_text)
            ...
        def exact(self, query, corpus_dir, ctx):     # optional, Dataset C -> (hits, raw_text)
            ...
    ADAPTERS["mytool"] = MyTool()

  hits     ranked list of {"file": <path relative to corpus_dir>, "start_line": int,
           "end_line": int}  (1-based, inclusive; a whole-file hit uses 1..10**9)
  raw_text exactly what the LLM would read (bytes and tokens are measured on it)
  ctx      {"corpus": name, "lang": rust|zig|ts, "rg_type": rust|zig|ts, "k": 10}
  Raise an exception on failure (counted in `failures`, the query scores 0).
  Run every external command through run() (stdin=/dev/null: rg/zg read stdin when it is
  a pipe and no path is given -> they hang under a harness).

Scoring (Dataset A): a hit matches a gold span when the file is equal and the line ranges
overlap; tR@k/tMRR additionally require a "tight" hit (span <= max(100, 3x gold span)) so a tool
that returns whole impl blocks or files does not get the same credit as one that returns the
function.  rank = first matching hit within the top k=10 (every returned chunk counts as a
rank, as the LLM reads them in order).  R@1/5/10 and MRR@10 over all queries; fileR@k =
the same with file equality only; multi_cover@10 = mean fraction of a multi-file query's
targets found in the top 10.  Latency is wall time of the whole adapter call (process
start included: that is what Thrifty pays per call).  tokens ~= bytes/4.
"""
import argparse, glob, hashlib, json, os, re, resource, shlex, shutil, statistics, subprocess, sys, time

HERE = os.path.dirname(os.path.abspath(__file__))
THRIFTY_ROOT = os.path.dirname(os.path.dirname(os.path.dirname(HERE)))   # tools/grepy-eval/concept -> repo root
BENCH = os.path.join(HERE, "datasets")            # --dataset-dir overrides it
RESULTS = os.path.join(HERE, "results")
WORK = os.environ.get("GREPY_EVAL_WORK") or os.path.join(HERE, "work")
DEFAULT_DIRS = {
    "oxi-gui": os.path.join(os.path.dirname(THRIFTY_ROOT), "oxi-gui"),
    "thrifty": THRIFTY_ROOT,
}
LANG = {"oxi-gui": "rust", "thrifty": "zig"}
TIMEOUT_S = 120
K = 10


def run(cmd, cwd, env=None, timeout=TIMEOUT_S):
    """Run an argv (no shell) with stdin=/dev/null; returns (rc, stdout, stderr, seconds)."""
    t0 = time.perf_counter()
    try:
        p = subprocess.run(cmd, cwd=cwd, capture_output=True, text=True, timeout=timeout,
                           stdin=subprocess.DEVNULL, env={**os.environ, **(env or {})}, errors="replace")
        return p.returncode, p.stdout, p.stderr, time.perf_counter() - t0
    except subprocess.TimeoutExpired as e:
        out = e.stdout.decode(errors="replace") if isinstance(e.stdout, bytes) else (e.stdout or "")
        return -9, out, "timeout", time.perf_counter() - t0


# ---------------------------------------------------------------------------------- adapters
# All zg state (runtime dir + model cache) lives under the work dir: never the user's
# ~/.zvec-grep, never a shared daemon.  Workspace indexes stay in <root>/.zvec-grep.
ZG_ENV = {"ZVEC_GREP_HOME": os.path.join(WORK, "zvec-home"),
          "ZVEC_GREP_MODEL_CACHE": os.path.join(WORK, "zg-model-cache"),
          "DO_NOT_TRACK": "1", "NO_COLOR": "1"}
# zg agent-markdown hit header: '#3 [group] matchedBy=fts+vector src/a/b.rs:10-42'
ZG_HIT = re.compile(r"^#(\d+)(?: \[[^\]]*\])? matchedBy=(\S+) (.+?)(?::(\d+)(?:-(\d+))?)?$")


def parse_zg(text):
    hits = []
    for line in text.splitlines():
        m = ZG_HIT.match(line)
        if not m:
            continue
        s = int(m.group(4)) if m.group(4) else 1
        e = int(m.group(5)) if m.group(5) else (s if m.group(4) else 10**9)
        hits.append({"file": m.group(3), "start_line": s, "end_line": e, "matched_by": m.group(2)})
    return hits


class Zg:
    """zg (@zvec/zvec-grep) query.  mode/limit/extra are CLI flags; code_type adds -t <lang>."""
    def __init__(self, name, extra=(), limit=K, mode=("--mode", "direct", "--refresh", "off"),
                 code_type=False, route=None, env=None):
        self.name, self.extra, self.limit, self.mode = name, list(extra), limit, list(mode)
        self.code_type, self.route, self.env = code_type, route, {**ZG_ENV, **(env or {})}

    def argv(self, query, ctx):
        cmd = ["zg", "query", *self.mode]
        if self.limit:
            cmd += ["--limit", str(self.limit)]
        cmd += self.extra
        if self.code_type:
            cmd += ["-t", ctx["rg_type"]]
        if self.route:                       # --vector <q> / --fts <q>
            return cmd + [self.route, query]
        return cmd + (["--", query] if query.startswith("-") else [query])

    def concept(self, query, corpus_dir, ctx):
        rc, out, err, _ = run(self.argv(query, ctx), corpus_dir, self.env)
        if rc != 0:
            raise RuntimeError(f"rc={rc}: {err.strip()[:300]}")
        return parse_zg(out), out

    def concept_batch(self, queries, corpus_dir, ctx):
        """All queries as query groups of ONE zg process (the index is opened once).  zg keeps each
        group's own rank (verified identical to single calls on thrifty)."""
        cmd = ["zg", "query", *self.mode, "--limit", str(self.limit or K), *self.extra]
        if self.code_type:
            cmd += ["-t", ctx["rg_type"]]
        for q in queries:
            cmd += [self.route or "--hybrid", q]
        rc, out, err, dt = run(cmd, corpus_dir, self.env, timeout=60 + 30 * len(queries))
        if rc != 0:
            raise RuntimeError(f"rc={rc}: {err.strip()[:300]}")
        groups, cur = [[] for _ in queries], None
        for line in out.splitlines(keepends=True):
            m = re.match(r"^Q(\d+) \[[^\]]*\]: ", line)
            if m:
                cur = int(m.group(1)) - 1
            if cur is not None:
                groups[cur].append(line)
        res = []
        for g in groups:
            raw = "".join(g)
            res.append((parse_zg(raw), raw))
        return res, dt

    def exact(self, query, corpus_dir, ctx):  # zg's managed ripgrep route (`zg query --rg`)
        flags = (["-F"] if ctx.get("fixed") else []) + (["-i"] if ctx.get("ignore_case") else [])
        rc, out, err, _ = run(["zg", "query", "--rg", "-n", "--hidden", *flags, "-e", query], corpus_dir, ZG_ENV)
        if rc not in (0, 1):
            raise RuntimeError(f"rc={rc}: {err.strip()[:300]}")
        return parse_zg_rg(out), out


def parse_zg_rg(text):
    """`zg query --rg` agent output: an unindented file line, then indented match lines
    '  <line>:\t<text>' or '  <a>-<b> [heading ...] <line>:\t<text>'."""
    hits, cur = [], None
    for line in text.splitlines():
        if line.strip() and not line.startswith((" ", "\t")):
            cur = line.strip()
            continue
        m = re.search(r"(?:^|\s)(\d+):\t", line)
        if m and cur:
            hits.append({"file": cur, "start_line": int(m.group(1)), "end_line": int(m.group(1))})
    return hits


def parse_rg_like(text):
    """'path:line:content' (rg -n) or zg --rg agent blocks ('path' header + 'N:\\tline')."""
    hits, cur = [], None
    for line in text.splitlines():
        m = re.match(r"^(.+?):(\d+):", line)
        if m and not line.startswith(("#", " ")):
            hits.append({"file": m.group(1), "start_line": int(m.group(2)), "end_line": int(m.group(2))})
            continue
        m = re.match(r"^#\d+.* (\S+?):(\d+)(?:-(\d+))?$", line)
        if m:
            cur = m.group(1); continue
        m = re.match(r"^(\d+):\t", line)
        if m and cur:
            hits.append({"file": cur, "start_line": int(m.group(1)), "end_line": int(m.group(1))})
    return hits


class Rg:
    """Dataset C reference: Thrifty's exact-mode argv (grepy.buildCommand .exact, 3551cbd) plus the
    index-dir exclusions used to build the ground truth."""
    name = "rg"

    def exact(self, query, corpus_dir, ctx):
        cmd = ["rg", "-n", "--hidden", "--max-columns=4096", "--glob=!node_modules/**", "--glob=!.git/**",
               "--glob=!.zvec-grep/**", "--glob=!.codegraph/**"]
        cmd += (["-F"] if ctx.get("fixed") else []) + (["-i"] if ctx.get("ignore_case") else [])
        rc, out, err, _ = run(cmd + ["--", query], corpus_dir)
        if rc not in (0, 1):
            raise RuntimeError(f"rc={rc}: {err.strip()[:300]}")
        return parse_rg_like(out), out


class RgConcept:
    """Floor for Dataset A: what the model gets if it greps the query's content words (OR regex)."""
    name = "rg-words"
    STOP = set("a an and are as at be by can do does for from get go how i in into is it its of on or our "
               "so that the their them then this to was we what when where which who why will with you "
               "code app tool there".split())

    def concept(self, query, corpus_dir, ctx):
        words = [w for w in re.findall(r"[a-zA-Z]{4,}", query.lower()) if w not in self.STOP]
        if not words:
            return [], ""
        cmd = ["rg", "-c", "-i", "-t", ctx["rg_type"], "--glob=!.zvec-grep/**", "--glob=!.codegraph/**",
               "--", "|".join(sorted(set(words)))]
        rc, out, err, _ = run(cmd, corpus_dir)
        if rc not in (0, 1):
            raise RuntimeError(f"rc={rc}: {err.strip()[:300]}")
        rows = [(int(c), f) for f, c in (l.rsplit(":", 1) for l in out.splitlines())]
        rows.sort(reverse=True)
        hits = [{"file": f, "start_line": 1, "end_line": 10**9} for _, f in rows[:K]]
        return hits, "\n".join(f"{f}:{c}" for c, f in rows[:K])


class Cmd:
    """Generic adapter, no code needed: --cmd 'tool search --top {k} {q}' (argv split with shlex;
    {q} {k} {lang} {root} are substituted per argv item, so {q} stays ONE argument) plus optional
    --cmd-env 'K=V,K2=V2'.  Output parsing, per line: JSON objects with file|path|filename and
    start_line|line|start|line_start (+ end_line|end|line_end) are hits; otherwise the first
    'path:start[-end]' token in the line is a hit (zg/ck/colgrep-style text)."""
    name = "cmd"
    TXT = re.compile(r"(?:^|\s)((?:[\w.@+-]+/)*[\w.@+-]+\.[A-Za-z0-9]+):(\d+)(?:[-:](\d+))?")

    def __init__(self):
        self.template, self.env = None, {}

    def concept(self, query, corpus_dir, ctx):
        if not self.template:
            raise RuntimeError("adapter cmd needs --cmd")
        sub = {"q": query, "k": str(ctx["k"]), "lang": ctx["lang"], "root": corpus_dir}
        argv = [x.format(**sub) for x in shlex.split(self.template)]
        rc, out, err, _ = run(argv, corpus_dir, self.env)
        if rc not in (0, 1):
            raise RuntimeError(f"rc={rc}: {err.strip()[:300]}")
        return self.parse(out)[:ctx["k"]], out

    def parse(self, text):
        hits = []
        for line in text.splitlines():
            line = line.strip()
            if line.startswith("{"):
                try:
                    o = json.loads(line)
                except ValueError:
                    o = None
                if isinstance(o, dict):
                    f = o.get("file") or o.get("path") or o.get("filename")
                    s = o.get("start_line") or o.get("line") or o.get("start") or o.get("line_start")
                    e = o.get("end_line") or o.get("end") or o.get("line_end") or s
                    if isinstance(f, str) and s:
                        hits.append({"file": f, "start_line": int(s), "end_line": int(e)})
                    continue
            m = self.TXT.search(line)
            if m:
                s = int(m.group(2))
                hits.append({"file": m.group(1), "start_line": s, "end_line": int(m.group(3) or s)})
        return hits


class Semble:
    """semble 0.7.1 (MinishLab, MIT): tree-sitter chunks + potion-code-16M-v2 + BM25 + code-aware rerank.
    `semble search <q> <root> -k 10 --format text --max-snippet-lines 0` prints 'path:a-b' per hit (paths
    relative to root).  The first search of a root builds the index (kept under SEMBLE_CACHE_LOCATION, here
    $VC_SEMBLE_CACHE or <work>/semble/cache, keyed by root path; mtime-incremental on every later search), so
    run one warm-up query per corpus (index build is heavy) before measuring.  Binary: $SEMBLE_BIN (default:
    semble on PATH).  Offline: HF_HOME ($SEMBLE_HF_HOME or <work>/semble/hf) must hold a copy of the 32 MB
    model (HF_HUB_OFFLINE=1)."""
    name = "semble"
    BIN = os.environ.get("SEMBLE_BIN") or shutil.which("semble") or "semble"
    T = os.path.join(WORK, "semble")
    ENV = {"SEMBLE_CACHE_LOCATION": os.environ.get("VC_SEMBLE_CACHE", os.path.join(T, "cache")),
           "HF_HOME": os.environ.get("SEMBLE_HF_HOME", os.path.join(T, "hf")),
           "HOME": os.path.join(T, "home"), "HF_HUB_OFFLINE": os.environ.get("SEMBLE_HF_OFFLINE", "1"),
           "HF_HUB_DISABLE_TELEMETRY": "1",
           "DO_NOT_TRACK": "1", "PYTHONDONTWRITEBYTECODE": "1", "TOKENIZERS_PARALLELISM": "false"}
    # PLAN_CONCEPT_SEMBLE 3.1: another Model2Vec model (e.g. a multilingual one for Spanish queries).
    # Pass SEMBLE_MODEL_NAME=<hf id or local path>; its index goes to its own cache dir so the
    # potion-code-16M results stay comparable. SEMBLE_HF_OFFLINE=0 allows the first download.
    if os.environ.get("SEMBLE_MODEL_NAME"):
        ENV["SEMBLE_MODEL_NAME"] = os.environ["SEMBLE_MODEL_NAME"]
        if "VC_SEMBLE_CACHE" not in os.environ:
            ENV["SEMBLE_CACHE_LOCATION"] = os.path.join(T, "cache-" + re.sub(r"[^A-Za-z0-9._-]+", "_", os.environ["SEMBLE_MODEL_NAME"]))

    def __init__(self, name="semble", snippet_lines=0):
        self.name, self.snip = name, snippet_lines

    def concept(self, query, corpus_dir, ctx):
        rc, out, err, _ = run([self.BIN, "search", query, corpus_dir, "-k", str(ctx["k"]), "--format", "text",
                               "--max-snippet-lines", str(self.snip)], corpus_dir, self.ENV)
        if rc != 0:
            raise RuntimeError(f"rc={rc}: {err.strip()[:300]}")
        hits = []
        for line in out.splitlines():
            m = re.match(r"^(\S.*?):(\d+)-(\d+)$", line)
            if m:
                f = m.group(1)
                if f.startswith(corpus_dir.rstrip("/") + "/"):
                    f = f[len(corpus_dir.rstrip("/")) + 1:]
                hits.append({"file": f, "start_line": int(m.group(2)), "end_line": int(m.group(3))})
        return hits[:ctx["k"]], out


ADAPTERS = {
    "cmd": Cmd(),
    # candidate (see class docstring): no snippets (what an agent would call first) / 2 lines per hit
    "semble": Semble(),
    "semble-2l": Semble("semble-2l", snippet_lines=2),
    # the benchmark's reference zg call: direct, no refresh, 10 results, default preview (none)
    "zg": Zg("zg"),
    "zg-short": Zg("zg-short", extra=["--preview", "short"]),
    # exactly what Thrifty runs today (grepy.zig .concept): `zg query '<q>'` -> auto mode,
    # zg default limit 7, preview none.
    "zg-thrifty": Zg("zg-thrifty", limit=None, mode=()),
    # what the model gets when it passes file_type (Thrifty maps it to -t)
    "zg-code": Zg("zg-code", code_type=True),
    # language-agnostic alternative to zg-code: drop docs and data files, keep every code type
    "zg-nodocs": Zg("zg-nodocs", extra=["-T", "markdown", "-T", "yaml", "-T", "json", "-T", "toml", "-T", "css",
                                        "-T", "txt", "-T", "html", "-T", "lock"]),
    # only function symbols (Rust/TS/... structure-aware languages; Zig has no symbols in zg 0.2.2)
    "zg-fn": Zg("zg-fn", extra=["--symbol-type", "function"]),
    # a PRIVATE zg server (ZVEC_GREP_HOME under the work dir, non-default port 18999; start it with
    # `zg server run --listen 127.0.0.1:18999` under the same ZVEC_GREP_HOME / ZVEC_GREP_MODEL_CACHE as ZG_ENV,
    # and kill it after): per-query latency without the
    # per-process model/index load.  Never point this at the user's default server.
    "zg-server": Zg("zg-server", mode=("--mode", "server", "--refresh", "off"),
                    env={"ZVEC_GREP_SERVER_URL": "http://127.0.0.1:18999/mcp"}),
    # one route only, to separate zg's semantic and lexical halves
    "zg-vector": Zg("zg-vector", route="--vector"),
    "zg-fts": Zg("zg-fts", route="--fts"),
    # for indexes built with a GGUF model (local/qwen3-embedding-0.6b, local/embeddinggemma-300m):
    # the query embedding runs on the Apple GPU like the index build did
    "zg-metal": Zg("zg-metal", extra=["--device", "metal"]),
    "rg": Rg(),
    "rg-words": RgConcept(),
}


# ------------------------------------------------------------------ versus-concept adapters
RAW_DIR = os.environ.get("VC_RAW_DIR", os.path.join(WORK, "raw"))


def header_aware_pick(results, out_k=K):
    """Strategy a1: group semble's ranked chunks by file (file order = first appearance), and per file keep
    the best chunk that does NOT start at line 1 (semble's first chunk is the imports/header); keep the
    line-1 chunk only when the file has no other chunk in the list."""
    order, by = [], {}
    for r in results:
        f = r["file_path"]
        if f not in by:
            by[f] = []
            order.append(f)
        by[f].append(r)
    hits = []
    for f in order:
        rs = by[f]
        nh = [r for r in rs if r["start_line"] > 1]
        pick = nh[0] if nh else rs[0]
        hits.append({"file": f, "start_line": pick["start_line"], "end_line": pick["end_line"]})
        if len(hits) >= out_k:
            break
    return hits


class SembleK(Semble):
    """semble -k <k_fetch> --format json --max-snippet-lines 10, then header-aware per-file dedupe (a1).
    The raw JSON of every call is kept under VC_RAW_DIR/<corpus>/<sha1(query)[:16]>.json so the other
    strategies (a2, b-rg, b-zg, c) are scored offline from the SAME call.  raw_text = what Thrifty would print
    for a1 ('path:start-end' per file)."""
    def __init__(self, name, k_fetch=30):
        super().__init__(name, snippet_lines=10)
        self.k_fetch = k_fetch

    def concept(self, query, corpus_dir, ctx):
        rc, out, err, dt = run([self.BIN, "search", query, corpus_dir, "-k", str(self.k_fetch), "--format", "json",
                                "--max-snippet-lines", "10"], corpus_dir, self.ENV)
        if rc != 0:
            raise RuntimeError(f"rc={rc}: {err.strip()[:300]}")
        d = json.loads(out) if out.strip() else {}
        res = d.get("results", [])
        root = corpus_dir.rstrip("/") + "/"
        for r in res:
            if r["file_path"].startswith(root):
                r["file_path"] = r["file_path"][len(root):]
        od = os.path.join(RAW_DIR, ctx["corpus"] + ctx.get("raw_tag", ""))
        os.makedirs(od, exist_ok=True)
        with open(os.path.join(od, hashlib.sha1(query.encode()).hexdigest()[:16] + ".json"), "w") as f:
            json.dump({"query": query, "k": self.k_fetch, "seconds": dt, "results": res}, f)
        hits = header_aware_pick(res)
        text = "".join(f"{h['file']}:{h['start_line']}-{h['end_line']}\n\n" for h in hits)
        return hits, text


ADAPTERS["semble-k30"] = SembleK("semble-k30", 30)
ADAPTERS["semble-k20"] = SembleK("semble-k20", 20)


# ---------------------------------------------------------------------------------- scoring
def norm(f):
    return f[2:] if f.startswith("./") else f


def _ranges(h):
    return h.get("ranges") or [(h["start_line"], h["end_line"])]


def overlaps(h, t):
    return norm(h["file"]) == t["file"] and any(s <= t["end_line"] and e >= t["start_line"] for s, e in _ranges(h))


def tight(h, t):
    """A useful hit, not a whole impl/file: span <= max(100 lines, 3x the gold span).  Multi-range hit: the
    overlapping range must be tight."""
    lim = max(100, 3 * (t["end_line"] - t["start_line"] + 1))
    return any((e - s + 1) <= lim for s, e in _ranges(h) if s <= t["end_line"] and e >= t["start_line"])


def score_query(rec, hits, k=K):
    gold = rec["targets"] + rec.get("alternates", [])
    rank = file_rank = tight_rank = None
    found = set()
    for i, h in enumerate(hits[:k], 1):
        for j, t in enumerate(gold):
            if norm(h["file"]) == t["file"]:
                file_rank = file_rank or i
                if overlaps(h, t):
                    rank = rank or i
                    found.add(j)
                    if tight(h, t):
                        tight_rank = tight_rank or i
    cover = len({j for j in found if j < len(rec["targets"])}) / len(rec["targets"])
    return rank, file_rank, cover, tight_rank


def pct(xs, p):
    if not xs:
        return None
    xs = sorted(xs)
    return xs[min(len(xs) - 1, int(round(p / 100 * (len(xs) - 1))))]


def summarize(rows):
    ok = [r for r in rows if not r.get("error")]
    n = len(rows)

    def rec_at(k, key="rank"):
        return sum(1 for r in ok if r.get(key) and r[key] <= k) / n if n else 0

    lat = [r["seconds"] for r in ok if r["seconds"] is not None]
    by = [r["bytes"] for r in ok]
    multi = [r for r in rows if r["kind"] == "multi"]
    return {
        "queries": n, "failures": n - len(ok),
        "R@1": rec_at(1), "R@5": rec_at(5), "R@10": rec_at(10),
        "MRR": sum(1 / r["rank"] for r in ok if r["rank"]) / n if n else 0,
        "fileR@1": rec_at(1, "file_rank"), "fileR@5": rec_at(5, "file_rank"), "fileR@10": rec_at(10, "file_rank"),
        "fileMRR": sum(1 / r["file_rank"] for r in ok if r["file_rank"]) / n if n else 0,
        "tR@1": rec_at(1, "tight_rank"), "tR@10": rec_at(10, "tight_rank"),
        "tMRR": sum(1 / r["tight_rank"] for r in ok if r.get("tight_rank")) / n if n else 0,
        "multi_cover@10": (sum(r["cover"] for r in multi) / len(multi)) if multi else None,
        "lat_p50_s": pct(lat, 50), "lat_p95_s": pct(lat, 95),
        "cpu_p50_s": pct([r["cpu_s"] for r in ok if r.get("cpu_s") is not None], 50),
        "bytes_mean": statistics.mean(by) if by else None, "bytes_p50": pct(by, 50), "bytes_p95": pct(by, 95),
        "tokens_mean": statistics.mean(by) / 4 if by else None,
        "hits_mean": statistics.mean(r["n_hits"] for r in ok) if ok else None,
    }


def load(path):
    return [json.loads(l) for l in open(path) if l.strip()]


def ctx_for(corpus, **kw):
    return {"corpus": corpus, "lang": LANG[corpus], "rg_type": LANG[corpus], "k": K, **kw}


def append_tsv(kind, adapter, corpus, tag, s, results_dir=RESULTS):
    p = os.path.join(results_dir, "summary.tsv")
    cols = ["R@1", "R@5", "R@10", "MRR", "fileR@10", "multi_cover@10", "lat_p50_s", "lat_p95_s", "bytes_mean",
            "tokens_mean", "failures", "queries"]
    new = not os.path.exists(p)
    with open(p, "a") as f:
        if new:
            f.write("\t".join(["when", "kind", "adapter", "corpus", "tag", *cols]) + "\n")
        vals = [("" if s.get(c) is None else (f"{s[c]:.3f}" if isinstance(s[c], float) else str(s[c]))) for c in cols]
        f.write("\t".join([time.strftime("%H:%M:%S"), kind, adapter, corpus, tag, *vals]) + "\n")


def cmd_concept(a):
    ad = ADAPTERS[a.adapter]
    cdir = corpus_dir(a)
    data = load(a.dataset or os.path.join(a.dataset_dir, f"concept_{a.corpus}.jsonl"))
    if a.kind:
        data = [r for r in data if r["kind"] == a.kind]
    if a.sample:                                   # N queries evenly spaced (latency probes)
        step = max(1, len(data) // a.sample)
        data = data[::step][:a.sample]
    ctx = ctx_for(a.corpus, raw_tag=os.environ.get("VC_RAW_TAG", ""))
    if a.warmup and not a.batch:
        try:
            ad.concept("warm up query", cdir, ctx)
        except Exception:  # noqa: BLE001
            pass
    rows = []
    batch = None
    def child_cpu():
        ru = resource.getrusage(resource.RUSAGE_CHILDREN)
        return ru.ru_utime + ru.ru_stime
    if a.batch:
        res, dt = ad.concept_batch([r["query"] for r in data], cdir, ctx)
        batch = {r["id"]: x for r, x in zip(data, res)}
        print(f"batch: {len(data)} queries in one call, {dt:.1f}s", file=sys.stderr)
    for rec in data:
        t0, c0 = time.perf_counter(), child_cpu()
        try:
            if batch is not None:
                hits, raw = batch[rec["id"]]
            else:
                hits, raw = ad.concept(rec["query"], cdir, ctx)
            dt = (time.perf_counter() - t0) if batch is None else None   # batch: per-query latency unknown
            rank, frank, cover, trank = score_query(rec, hits)
            rows.append({"id": rec["id"], "kind": rec["kind"], "rank": rank, "file_rank": frank, "cover": cover,
                         "tight_rank": trank,
                         "seconds": dt, "cpu_s": (child_cpu() - c0) if batch is None else None,
                         "bytes": len(raw.encode()), "n_hits": len(hits),
                         "top": [f"{h['file']}:" + ",".join(f"{s}-{e}" for s, e in _ranges(h)) for h in hits[:K]]})
        except Exception as e:  # noqa: BLE001
            rows.append({"id": rec["id"], "kind": rec["kind"], "rank": None, "file_rank": None, "cover": 0,
                         "tight_rank": None, "seconds": time.perf_counter() - t0, "bytes": 0, "n_hits": 0, "error": str(e)[:300]})
        if a.verbose:
            r = rows[-1]
            print(f"{r['id']}\trank={r['rank']}\tfile={r['file_rank']}\t{r['seconds'] or 0:.2f}s\t{r['bytes']}B"
                  + (f"\tERR {r['error']}" if r.get("error") else ""), file=sys.stderr)
    s = summarize(rows)
    tag = a.tag + ("-batch" if a.batch else "") + (f"-sample{a.sample}" if a.sample else "")
    out = a.out or os.path.join(RESULTS, f"concept_{a.adapter}_{a.corpus}{tag}.json")
    os.makedirs(os.path.dirname(os.path.abspath(out)), exist_ok=True)
    json.dump({"adapter": a.adapter, "corpus": a.corpus, "corpus_dir": cdir, "tag": tag, "summary": s,
               "summary_single": summarize([r for r in rows if r["kind"] == "single"]),
               "summary_multi": summarize([r for r in rows if r["kind"] == "multi"]),
               "rows": rows, "when": time.strftime("%Y-%m-%dT%H:%M:%S")}, open(out, "w"), indent=1)
    append_tsv("concept", a.adapter, a.corpus, tag, s, os.path.dirname(os.path.abspath(out)))
    print(json.dumps({"adapter": a.adapter, "corpus": a.corpus, "tag": tag,
                      **{k: (round(v, 3) if isinstance(v, float) else v) for k, v in s.items()}}))


def cmd_exact(a):
    ad = ADAPTERS[a.adapter]
    cdir = corpus_dir(a)   # ground truth was built on oxi-gui f5d49ee0 / Thrifty 3551cbd
    rows = []
    for rec in load(os.path.join(a.dataset_dir, f"exact_{a.corpus}.jsonl")):
        t0 = time.perf_counter()
        try:
            hits, raw = ad.exact(rec["query"], cdir, ctx_for(a.corpus, fixed=rec["fixed"],
                                                               ignore_case=rec["ignore_case"]))
            got = {(norm(h["file"]), h["start_line"]) for h in hits}
            want = {(f, l) for f, l in rec["hits"]}
            rows.append({"id": rec["id"], "query": rec["query"], "expected": len(want), "got": len(got),
                         "recall": len(got & want) / len(want) if want else (1.0 if not got else 0.0),
                         "extra": len(got - want), "exact_match": got == want,
                         "seconds": round(time.perf_counter() - t0, 3), "bytes": len(raw.encode())})
        except Exception as e:  # noqa: BLE001
            rows.append({"id": rec["id"], "query": rec["query"], "error": str(e)[:300], "exact_match": False})
    out = a.out or os.path.join(RESULTS, f"exact_{a.adapter}_{a.corpus}{a.tag}.json")
    os.makedirs(os.path.dirname(os.path.abspath(out)), exist_ok=True)
    json.dump({"adapter": a.adapter, "corpus": a.corpus, "rows": rows}, open(out, "w"), indent=1)
    ok = sum(r["exact_match"] for r in rows)
    print(f"{a.adapter} {a.corpus}: {ok}/{len(rows)} queries return exactly the rg ground truth")
    for r in rows:
        print(json.dumps(r))


def cmd_check_gt(a):
    cdir = corpus_dir(a)
    stale = 0
    for rec in load(a.dataset or os.path.join(a.dataset_dir, f"concept_{a.corpus}.jsonl")):
        for t in rec["targets"] + rec.get("alternates", []):
            p = os.path.join(cdir, t["file"])
            h = hashlib.sha1(open(p, "rb").read()).hexdigest() if os.path.exists(p) else None
            if h != t["sha1"]:
                stale += 1
                print("STALE", rec["id"], t["file"])
    print(f"{a.corpus} ({cdir}): {stale} stale targets")
    sys.exit(1 if stale else 0)


def cmd_table(a):
    files = a.files or sorted(glob.glob(os.path.join(RESULTS, "concept_*.json")))
    cols = ["R@1", "R@5", "R@10", "MRR", "tR@10", "tMRR", "fileR@10", "multi_cover@10", "lat_p50_s", "lat_p95_s",
            "cpu_p50_s", "bytes_mean", "tokens_mean", "failures"]
    print("| corpus | adapter | tag | n | " + " | ".join(cols) + " |")
    print("|" + "---|" * (len(cols) + 4))
    for p in files:
        d = json.load(open(p))
        s = d["summary"]
        vals = [("" if s.get(c) is None else (f"{s[c]:.2f}" if isinstance(s[c], float) else str(s[c]))) for c in cols]
        print(f"| {d['corpus']} | {d['adapter']} | {d.get('tag', '')} | {s['queries']} | " + " | ".join(vals) + " |")


def cmd_rescore(a):
    """Recompute every saved run's metrics from its stored top-10 lists (after a scoring change or
    a dataset fix: no tool is re-run).  Rows with an error stay failures."""
    files = a.files or sorted(glob.glob(os.path.join(RESULTS, "concept_*.json")))
    for p in files:
        d = json.load(open(p))
        ds = {r["id"]: r for r in load(a.dataset or os.path.join(a.dataset_dir, f"concept_{d['corpus']}.jsonl"))}
        for r in d["rows"]:
            if r.get("error") or r["id"] not in ds:
                continue
            hits = []
            for t in r["top"]:
                f, rg = t.rsplit(":", 1)
                a_, b_ = rg.split("-")
                hits.append({"file": f, "start_line": int(a_), "end_line": int(b_)})
            r["rank"], r["file_rank"], r["cover"], r["tight_rank"] = score_query(ds[r["id"]], hits)
        d["summary"] = summarize(d["rows"])
        d["summary_single"] = summarize([r for r in d["rows"] if r["kind"] == "single"])
        d["summary_multi"] = summarize([r for r in d["rows"] if r["kind"] == "multi"])
        json.dump(d, open(p, "w"), indent=1)
        print("rescored", os.path.basename(p))


def cmd_compare(a):
    """Paired comparison of two runs on the same queries: discordant R@10 pairs with an exact
    two-sided sign test, and paired-bootstrap 95% CIs of the R@10 and MRR differences (B - A)."""
    import math, random
    A, B = (json.load(open(p)) for p in a.files[:2])
    ra = {r["id"]: r for r in A["rows"]}
    rb = {r["id"]: r for r in B["rows"]}
    ids = [i for i in ra if i in rb]
    hit = lambda r: 1 if r["rank"] and r["rank"] <= K else 0
    rr = lambda r: 1 / r["rank"] if r["rank"] else 0.0
    only_a = sum(1 for i in ids if hit(ra[i]) and not hit(rb[i]))
    only_b = sum(1 for i in ids if hit(rb[i]) and not hit(ra[i]))
    n = only_a + only_b
    p = min(1.0, 2 * sum(math.comb(n, k) for k in range(0, min(only_a, only_b) + 1)) / 2 ** n) if n else 1.0
    rnd = random.Random(1)
    dr, dm = [], []
    for _ in range(5000):
        smp = [rnd.choice(ids) for _ in ids]
        dr.append(sum(hit(rb[i]) - hit(ra[i]) for i in smp) / len(smp))
        dm.append(sum(rr(rb[i]) - rr(ra[i]) for i in smp) / len(smp))
    ci = lambda xs: (sorted(xs)[int(0.025 * len(xs))], sorted(xs)[int(0.975 * len(xs)) - 1])
    d_r = sum(hit(rb[i]) - hit(ra[i]) for i in ids) / len(ids)
    d_m = sum(rr(rb[i]) - rr(ra[i]) for i in ids) / len(ids)
    print(f"A={A['adapter']}{A.get('tag', '')} B={B['adapter']}{B.get('tag', '')} corpus={A['corpus']} n={len(ids)}")
    print(f"R@10 hit only A: {only_a}  only B: {only_b}  sign-test p={p:.3f}")
    print(f"dR@10 (B-A) = {d_r:+.3f}  95% CI [{ci(dr)[0]:+.3f}, {ci(dr)[1]:+.3f}]")
    print(f"dMRR  (B-A) = {d_m:+.3f}  95% CI [{ci(dm)[0]:+.3f}, {ci(dm)[1]:+.3f}]")


def corpus_dir(a):
    if a.corpus not in LANG:
        raise SystemExit(f"unknown corpus {a.corpus!r} (have: {', '.join(LANG)})")
    d = a.corpus_dir or DEFAULT_DIRS.get(a.corpus)
    d = os.path.abspath(os.path.expanduser(d))
    if not os.path.isdir(d):
        raise SystemExit(f"corpus dir not found: {d} (pass --corpus-dir)")
    return d


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0], formatter_class=argparse.RawDescriptionHelpFormatter,
                                 epilog="run `run_concept.py howto` for the adapter contract and the scoring rules")
    ap.add_argument("cmd", choices=["concept", "exact", "check-gt", "table", "report", "compare", "rescore",
                                    "list-adapters", "adapters", "howto"])
    ap.add_argument("files", nargs="*")
    ap.add_argument("--adapter", default="zg")
    ap.add_argument("--corpus", default="thrifty")
    ap.add_argument("--corpus-dir")
    ap.add_argument("--dataset-dir", default=BENCH, help="where concept_<corpus>.jsonl / exact_<corpus>.jsonl live")
    ap.add_argument("--dataset", help="alternative Dataset A file (same schema), e.g. datasets/concept_thrifty-es.jsonl")
    ap.add_argument("--kind", choices=["single", "multi"])
    ap.add_argument("--out")
    ap.add_argument("--tag", default="")
    ap.add_argument("--warmup", action="store_true")
    ap.add_argument("--batch", action="store_true", help="one adapter call for all queries (quality only)")
    ap.add_argument("--sample", type=int, default=0, help="only N evenly spaced queries")
    ap.add_argument("-v", "--verbose", action="store_true")
    ap.add_argument("--cmd", dest="cmd_template", help="adapter cmd: argv template with {q} {k} {lang} {root}")
    ap.add_argument("--cmd-env", default="", help="adapter cmd: K=V,K2=V2 extra environment")
    a = ap.parse_args()
    if a.cmd_template:
        ADAPTERS["cmd"].template = a.cmd_template
        ADAPTERS["cmd"].env = dict(kv.split("=", 1) for kv in a.cmd_env.split(",") if kv)
    if a.cmd in ("list-adapters", "adapters"):
        print("\n".join(f"{k}\t{type(v).__name__}" for k, v in ADAPTERS.items()))
    elif a.cmd == "howto":
        print(__doc__)
    else:
        if a.cmd == "concept" and a.adapter not in ADAPTERS:
            raise SystemExit(f"unknown adapter {a.adapter!r} (adapters: {', '.join(ADAPTERS)})")
        {"concept": cmd_concept, "exact": cmd_exact, "check-gt": cmd_check_gt, "table": cmd_table, "report": cmd_table,
         "compare": cmd_compare, "rescore": cmd_rescore}[a.cmd](a)


if __name__ == "__main__":
    main()
