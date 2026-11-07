#!/usr/bin/env python3
"""Offline rerank prototypes over cached semble-k30 raw results (work/raw/<corpus>_<lang>/).
Strategies (no gold used in ranking):
  base    : semble order (first appearance per file)
  lang    : non-dominant-language files moved to the end (dominant = ext with >=60% of git files)
  lex     : RRF(semble rank, lexical rank) where lexical = stems of the query found in path+content
  rg      : RRF(semble rank, rg rank) where rg rank = files ranked by #distinct stems matched across the repo (rg -l per stem)
  lang+lex, lang+rg, lang+lex+rg
usage: rerank_proto.py <dataset.jsonl> <raw_dir> [corpus_dir]
"""
import json, glob, os, re, sys, subprocess, collections, math

STOP = set("""a an the of to in on for by with and or is are was were be been being this that these those it its as at from into
how what where which who why when does do did done can could should would will make makes made use used uses using get gets set sets
file files code tool tools function method class type returns return value values string number list all any one two new old
does the there their them then than also only just like via per each every some such not no yes if else while loop
que como donde cual cuales quien por para con sin sobre del las los una uno unos unas el la en y o es son fue ser esta este estos estas
se su sus al lo le les mi tu nos ya muy mas pero cuando desde hasta entre hay hace hacer hecho""".split())

def stems(q):
    toks = re.findall(r"[A-Za-z_][A-Za-z0-9_]{2,}", q)
    out = []
    for t in toks:
        # split camelCase / snake into words too
        parts = re.sub(r"([a-z0-9])([A-Z])", r"\1 \2", t).replace("_", " ").lower().split()
        for p in [t.lower()] + parts:
            if len(p) >= 3 and p not in STOP and p not in out:
                out.append(p)
    return out

def dominant_ext(corpus_dir):
    files = subprocess.run(["git", "ls-files"], cwd=corpus_dir, capture_output=True, text=True).stdout.split()
    c = collections.Counter(os.path.splitext(f)[1] for f in files if os.path.splitext(f)[1])
    ext, n = c.most_common(1)[0]
    return ext if n >= 0.6 * sum(c.values()) else None

def rg_rank(st, corpus_dir, cache):
    key = tuple(st)
    if key in cache: return cache[key]
    score = collections.Counter()
    for s in st:
        p = subprocess.run(["rg", "-l", "-i", "--fixed-strings", "-g", "!tools/**", s], cwd=corpus_dir, capture_output=True, text=True)
        for f in p.stdout.split():
            score[f] += 1
    # tie-break by nothing (stable); rank by distinct stems desc
    ranked = [f for f, _ in sorted(score.items(), key=lambda kv: -kv[1])]
    cache[key] = (ranked, score)
    return cache[key]

def rrf(*rankings, k=60, weights=None):
    sc = collections.Counter()
    for i, r in enumerate(rankings):
        w = (weights or [1]*len(rankings))[i]
        for pos, f in enumerate(r, 1):
            sc[f] += w / (k + pos)
    return [f for f, _ in sc.most_common()]

def main():
    ds, raw_dir = sys.argv[1], sys.argv[2]
    corpus = sys.argv[3] if len(sys.argv) > 3 else os.path.abspath(os.path.join(os.path.dirname(__file__), "../../.."))
    gt = [json.loads(l) for l in open(ds) if l.strip()]
    raw = {}
    for f in glob.glob(os.path.join(raw_dir, "*.json")):
        d = json.load(open(f)); raw[d["query"]] = d
    dom = dominant_ext(corpus)
    cache = {}
    strategies = ["base", "lang", "lex", "rg", "lang+lex", "lang+rg", "lang+lex+rg", "lang+lex+rg(sem2)"]
    hits = {s: collections.Counter() for s in strategies}
    n = 0
    for rec in gt:
        d = raw.get(rec["query"]);
        if not d: continue
        n += 1
        gold = {t["file"] for t in rec["targets"] + rec.get("alternates", [])}
        files, content = [], {}
        for r in d["results"]:
            f = r["file_path"]
            if f not in files: files.append(f); content[f] = r.get("content", "")
            else: content[f] += "\n" + r.get("content", "")
        st = stems(rec["query"])
        def lex_rank(fl):
            def sc(f):
                hay = (f + "\n" + content.get(f, "")).lower()
                return sum(1 for s in st if s in hay)
            return [f for f, _ in sorted(((f, sc(f)) for f in fl), key=lambda kv: -kv[1])]
        def lang(fl):
            if not dom: return fl
            return [f for f in fl if f.endswith(dom)] + [f for f in fl if not f.endswith(dom)]
        rgr, rgscore = rg_rank(st, corpus, cache)
        rg_in = [f for f in rgr if f in content] + [f for f in rgr if f not in content][:10]
        out = {
            "base": files,
            "lang": lang(files),
            "lex": rrf(files, lex_rank(files)),
            "rg": rrf(files, rg_in),
            "lang+lex": lang(rrf(files, lex_rank(files))),
            "lang+rg": lang(rrf(files, rg_in)),
            "lang+lex+rg": lang(rrf(files, lex_rank(files), rg_in)),
            "lang+lex+rg(sem2)": lang(rrf(files, lex_rank(files), rg_in, weights=[2,1,1])),
        }
        for s, fl in out.items():
            for K in (1, 5, 10):
                if any(f in gold for f in fl[:K]): hits[s][K] += 1
    print(f"n={n} dominant_ext={dom}")
    print(f"{'strategy':22s} fileR@1  fileR@5  fileR@10")
    for s in strategies:
        print(f"{s:22s} {hits[s][1]/n:7.3f}  {hits[s][5]/n:7.3f}  {hits[s][10]/n:8.3f}")

if __name__ == "__main__":
    main()
