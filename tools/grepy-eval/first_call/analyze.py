#!/usr/bin/env python3
"""Compare arms of first_call/eval.py results (stdlib only, run with python3 -I). No API calls.

usage:
  python3 -I analyze.py RESULTS.jsonl [MORE.jsonl ...] --arms CANDIDATE,REF[,REF...] [--set heldout|main|all]
  python3 -I analyze.py RESULTS.jsonl --arm 'v6r (now)=v6r' --arm 'v6d (older run)=v6d@old.jsonl' [--set all]

Each --arms item (comma-separated) or --arm value (repeatable, may contain commas) is one of
  ARM                  rows whose arm == ARM in the positional results files
  LABEL=ARM            the same, shown as LABEL
  LABEL=ARM@F1+F2      rows whose arm == ARM in F1 and F2 only (e.g. a historical run of the same arm)
--arms items come before --arm values; the first one is the candidate; every other item is compared against it on the scenarios both have.
Rows with an API error are skipped; --set keeps one scenario set (default heldout, as decisions are taken there).

Output: per arm n / strict / lenient / median prompt tokens (equal-weight mean of per-scenario means);
candidate - ref strict difference with a 95% bootstrap CI (10,000 resamples of scenarios, seed 7), scenarios
better/worse and a two-sided exact sign test; per-family and per-scenario strict tables.
"""
import argparse
import collections
import json
import math
import random


def load(paths, arm, want_set):
    out = []
    for p in paths:
        with open(p, encoding="utf-8") as fh:
            for line in fh:
                if not line.strip():
                    continue
                r = json.loads(line)
                if want_set != "all" and r.get("set") != want_set:
                    continue
                if "error" in r or r.get("arm") != arm:
                    continue
                out.append(r)
    return out


def per_scen(rows, key="strict"):
    d = collections.defaultdict(list)
    for r in rows:
        d[r["id"]].append(1.0 if r.get(key) else 0.0)
    return {k: sum(v) / len(v) for k, v in d.items()}


def fam(rows):
    return {r["id"]: (r.get("family") or "?") for r in rows}


def sign_p(a, b, ids):
    wins = sum(1 for i in ids if a[i] > b[i])
    loss = sum(1 for i in ids if a[i] < b[i])
    n = wins + loss
    if n == 0:
        return wins, loss, 1.0
    k = min(wins, loss)
    p = sum(math.comb(n, j) for j in range(0, k + 1)) / 2 ** n * 2
    return wins, loss, min(1.0, p)


def boot(a, b, ids, it=10000):
    rnd = random.Random(7)
    diffs = []
    for _ in range(it):
        s = [rnd.choice(ids) for _ in ids]
        diffs.append(sum(a[i] - b[i] for i in s) / len(s))
    diffs.sort()
    return diffs[int(0.025 * it)], diffs[int(0.975 * it)]


def parse_arm(item, default_files):
    label, eq, rest = item.partition("=")
    if not eq:
        rest = item
    arm, _, files = rest.partition("@")
    label = label if eq else arm
    paths = files.split("+") if files else list(default_files)
    if not paths:
        raise SystemExit(f"arm {item!r}: no results files (give positional files or LABEL=ARM@FILE)")
    return label, arm, paths


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0], formatter_class=argparse.RawDescriptionHelpFormatter,
                                 epilog=__doc__.split("\n", 2)[2])
    ap.add_argument("results", nargs="*", help="results jsonl files written by eval.py")
    ap.add_argument("--arms", default="", help="CANDIDATE,REF,... (see below)")
    ap.add_argument("--arm", action="append", default=[], help="one arm spec, repeatable (see below)")
    ap.add_argument("--set", default="heldout", help="scenario set to keep: heldout, main or all (default: heldout)")
    a = ap.parse_args()
    specs = [parse_arm(x, a.results) for x in a.arms.split(",") + a.arm if x]
    if not specs:
        raise SystemExit("give at least one arm with --arms or --arm")
    arms = collections.OrderedDict()
    for label, arm, paths in specs:
        if label in arms:
            raise SystemExit(f"duplicate arm label {label!r}")
        arms[label] = load(paths, arm, a.set)
    cand = specs[0][0]
    if not arms[cand]:
        raise SystemExit(f"candidate {cand!r}: no rows (set={a.set})")
    ids = sorted({r["id"] for r in arms[cand]})
    fams = fam(arms[cand])
    ps = {k: per_scen(v) for k, v in arms.items()}
    pl = {k: per_scen(v, "lenient_ok") for k, v in arms.items()}
    print(f"{a.set} scenarios: {len(ids)}  ({', '.join(ids)})")
    print(f"{'arm':28} {'n':>4} {'strict':>7} {'lenient':>8} {'median pt':>9}")
    for k, v in arms.items():
        common = [i for i in ids if i in ps[k]]
        pts = sorted((r.get("usage") or {}).get("prompt_tokens") or 0 for r in v)
        med = pts[len(pts) // 2] if pts else 0
        if not common:
            print(f"{k:28} {len(v):>4} {'-':>7} {'-':>8} {med:>9}  (scen 0)")
            continue
        print(f"{k:28} {len(v):>4} {sum(ps[k][i] for i in common) / len(common):>7.3f} "
              f"{sum(pl[k][i] for i in common) / len(common):>8.3f} {med:>9}  (scen {len(common)})")
    print()
    for ref in list(arms)[1:]:
        common = [i for i in ids if i in ps[ref]]
        if not common:
            print(f"{cand} - {ref:26}: no common scenarios")
            continue
        w, l, p = sign_p(ps[cand], ps[ref], common)
        lo, hi = boot(ps[cand], ps[ref], common)
        d = sum(ps[cand][i] - ps[ref][i] for i in common) / len(common)
        print(f"{cand} - {ref:26}: {d:+.3f} [{lo:+.3f}, {hi:+.3f}]  scen better/worse {w}/{l}  sign p={p:.3f}")
    print()
    byf = collections.defaultdict(list)
    for i in ids:
        byf[fams[i]].append(i)
    print(f"{'family':10} {'scen':>4} " + " ".join(f"{k[:14]:>15}" for k in arms))
    for f, fi in sorted(byf.items()):
        print(f"{f:10} {len(fi):>4} " + " ".join(
            f"{(sum(ps[k][i] for i in fi if i in ps[k]) / max(1, len([i for i in fi if i in ps[k]]))):>15.3f}" for k in arms))
    print()
    print("per scenario (strict): id family ideal | " + " | ".join(k.split()[0] for k in arms))
    ideal = {r["id"]: r["ideal"] for r in arms[cand]}
    for i in ids:
        print(f"{i:5} {fams[i]:9} {str(ideal[i])[:22]:22} | " + " | ".join(f"{ps[k].get(i, float('nan')):.2f}" for k in arms))


if __name__ == "__main__":
    main()
