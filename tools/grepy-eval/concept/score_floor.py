#!/usr/bin/env python3
"""Score floor for concept (PLAN_CONCEPT_SEMBLE 1.5, measure only; stdlib, python3 -I).

semble returns a relative `score` per hit (0.008-0.018 on this machine). Does any floor separate queries that HAVE
an answer in the corpus (datasets/concept_<corpus>.jsonl) from queries that do NOT (datasets/negative_<corpus>.jsonl,
behaviours this code base does not implement)? If a floor reaches >= 0.9 precision on "nothing matches" with
little loss on positives, the output could say so; if not, the idea is dropped.

usage:
  python3 -I score_floor.py run  --corpus thrifty [--corpus-dir DIR] [--out results/score_floor_thrifty.json]
  python3 -I score_floor.py report results/score_floor_thrifty.json

Binaries: semble = $SEMBLE_BIN or ~/.thrifty/tools/bin/semble. Cache: the Thrifty cache under ~/.thrifty/cache/grepy
(SEMBLE_CACHE_LOCATION, HF_HOME, HF_HUB_OFFLINE=1) unless GREPY_EVAL_WORK is set, so the run reuses the index the TUI
already built. Nothing leaves the machine.
"""
import json
import os
import statistics
import subprocess
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))
THRIFTY_ROOT = os.path.dirname(os.path.dirname(os.path.dirname(HERE)))
BENCH = os.path.join(HERE, "datasets")
RESULTS = os.path.join(HERE, "results")
DEFAULT_DIRS = {"oxi-gui": os.path.join(os.path.dirname(THRIFTY_ROOT), "oxi-gui"), "thrifty": THRIFTY_ROOT}


def semble_env():
    env = dict(os.environ)
    work = os.environ.get("GREPY_EVAL_WORK")
    base = work if work else os.path.expanduser("~/.thrifty/cache/grepy")
    env.setdefault("SEMBLE_CACHE_LOCATION", os.path.join(base, "semble"))
    env.setdefault("HF_HOME", os.path.join(base, "hf"))
    env.setdefault("HF_HUB_OFFLINE", "1")
    env["HF_HUB_DISABLE_TELEMETRY"] = "1"
    env["TOKENIZERS_PARALLELISM"] = "false"
    return env


def search(query, corpus_dir, k=10):
    binary = os.environ.get("SEMBLE_BIN") or os.path.expanduser("~/.thrifty/tools/bin/semble")
    t0 = time.time()
    p = subprocess.run([binary, "search", "-k", str(k), "--format", "json", "--max-snippet-lines", "0", "--", query, corpus_dir],
                       capture_output=True, text=True, env=semble_env(), stdin=subprocess.DEVNULL, timeout=600)
    if p.returncode != 0:
        raise RuntimeError(p.stderr[-400:])
    out = json.loads(p.stdout[p.stdout.index("{"):])
    return out.get("results") or [], round(time.time() - t0, 2)


def load(path):
    with open(path, encoding="utf-8") as fh:
        return [json.loads(l) for l in fh if l.strip()]


def run(corpus, corpus_dir, out):
    pos = load(os.path.join(BENCH, f"concept_{corpus}.jsonl"))
    neg = load(os.path.join(BENCH, f"negative_{corpus}.jsonl"))
    rows = []
    for label, items in (("positive", pos), ("negative", neg)):
        for it in items:
            hits, lat = search(it["query"], corpus_dir)
            scores = [float(h.get("score") or 0) for h in hits]
            top1 = scores[0] if scores else 0.0
            top10 = scores[-1] if scores else 0.0
            gold = {t["file"] for t in it.get("targets") or []}
            found_rank = next((i + 1 for i, h in enumerate(hits) if h.get("file_path") in gold), None)
            rows.append({"id": it["id"], "label": label, "top1": top1, "top10": top10,
                         "ratio": (top1 / top10) if top10 else None, "gold_rank": found_rank, "latency_s": lat,
                         "n_hits": len(hits)})
            print(f"{label:<8} {it['id']:<14} top1={top1:.4f} ratio={rows[-1]['ratio'] or 0:.2f} rank={found_rank}", flush=True)
    os.makedirs(os.path.dirname(os.path.abspath(out)), exist_ok=True)
    with open(out, "w", encoding="utf-8") as fh:
        json.dump({"corpus": corpus, "ts": time.time(), "rows": rows}, fh, indent=1)
    report(out)


def best_floor(rows, key):
    """Floor on `key` that maximises negatives-below while keeping positives-below as a cost: returns the
    threshold with the highest precision for "nothing matches" among those that catch >= 50% of negatives."""
    pos = sorted(r[key] for r in rows if r["label"] == "positive" and r[key] is not None)
    neg = sorted(r[key] for r in rows if r["label"] == "negative" and r[key] is not None)
    best = None
    for thr in sorted(set(pos + neg)):
        neg_below = sum(1 for v in neg if v <= thr)
        pos_below = sum(1 for v in pos if v <= thr)
        if not neg or neg_below * 2 < len(neg):
            continue
        prec = neg_below / (neg_below + pos_below) if (neg_below + pos_below) else 0
        cand = (prec, neg_below / len(neg), -pos_below / max(len(pos), 1), thr)
        if best is None or cand > best:
            best = cand
    return best


def report(path):
    with open(path, encoding="utf-8") as fh:
        data = json.load(fh)
    rows = data["rows"]
    for label in ("positive", "negative"):
        sub = [r for r in rows if r["label"] == label]
        t1 = [r["top1"] for r in sub]
        rt = [r["ratio"] for r in sub if r["ratio"]]
        print(f"{label}: n={len(sub)} top1 median={statistics.median(t1):.4f} min={min(t1):.4f} max={max(t1):.4f}"
              f" | top1/top10 median={statistics.median(rt):.2f} min={min(rt):.2f} max={max(rt):.2f}")
    pos = [r for r in rows if r["label"] == "positive"]
    print(f"positives with gold in top-10: {sum(1 for r in pos if r['gold_rank'])}/{len(pos)}")
    for key in ("top1", "ratio"):
        b = best_floor(rows, key)
        if b is None:
            print(f"{key}: no floor catches half of the negatives")
            continue
        prec, neg_rec, neg_pos, thr = b
        print(f"{key}: best floor <= {thr:.4f} -> precision on 'nothing matches' {prec:.2f}, catches {neg_rec:.0%} of negatives,"
              f" loses {-neg_pos:.0%} of positives -> {'ADOPT' if prec >= 0.9 and -neg_pos <= 0.1 else 'DROP'}")


def main():
    if len(sys.argv) < 2 or sys.argv[1] not in ("run", "report"):
        print(__doc__)
        sys.exit(2)
    if sys.argv[1] == "report":
        report(sys.argv[2])
        return
    corpus = sys.argv[sys.argv.index("--corpus") + 1] if "--corpus" in sys.argv else "thrifty"
    corpus_dir = sys.argv[sys.argv.index("--corpus-dir") + 1] if "--corpus-dir" in sys.argv else DEFAULT_DIRS[corpus]
    out = sys.argv[sys.argv.index("--out") + 1] if "--out" in sys.argv else os.path.join(RESULTS, f"score_floor_{corpus}.json")
    run(corpus, os.path.realpath(corpus_dir), out)


if __name__ == "__main__":
    main()
