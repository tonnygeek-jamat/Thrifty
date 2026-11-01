#!/usr/bin/env python3
"""Gate for exact multiline + shaping with the real TUI request (stdlib only, run with python3 -I). No API calls.

Pools ab_real.py results (e.g. a first replicate with samples 0-4 and a second with --start 5, samples 5-9).
Cells = (request arm, display): C/asis = the captured request; R3/plain = R3 description + rg -U; R3/shaped = R3 + one
line per match (no -C); R3T = R3 with the cut size stated truthfully (10,000 characters); see ab_real.py for V5/V6R/V6F.
Gate: within-cap recall >= +0.10 vs C/asis, precision not lower, controls unchanged.
Stats: equal-weight mean of per-task means; two-sided stratified permutation p (paired sign-flip for same-arm cells);
95% bootstrap CI (resampling samples within task, 4,000 iterations).
usage: python3 -I gate.py results/ab_main.jsonl [results/ab_rep2.jsonl ...] [--json-out FILE]
           [--cells C:asis,V6R:shaped] [--tests 'C:asis>V6R:shaped,...'] > gate.txt
  --json-out  default: gate.json next to the first input
  --cells     columns of the tables (default: the original C/R3/R3T/V5/V5R3 set)
  --tests     A>B pairs for the gate tests (default: the original set)"""
import argparse, collections, json, math, random, sys

ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
ap.add_argument("results", nargs="+")
ap.add_argument("--json-out")
ap.add_argument("--cells", default="")
ap.add_argument("--tests", default="")
A_ = ap.parse_args()
rows = []
for f in A_.results:
    rows += [json.loads(l) for l in open(f) if l.strip()]
errs = [r for r in rows if "error" in r]
rows = [r for r in rows if "error" not in r]
by = collections.defaultdict(list)
for r in rows:
    by[(r["task"], r["arm"])].append(r)
GROUPS = {"G4 (T1,T2,T4,T5) = research-third-tool gate set": ["T1", "T2", "T4", "T5"],
          "G7 (T1-T8)": ["T1", "T2", "T4", "T5", "T6", "T7", "T8"],
          "G7 minus T1 (description example ~ answer)": ["T2", "T4", "T5", "T6", "T7", "T8"]}
CTRL = ["K1", "K2", "K3", "K4", "K5"]
IDEAL = {"K1": "graph/node", "K2": "concept", "K3": "graph/callers", "K4": "exact", "K5": "concept"}

def vals(task, arm, var, key, samples=None):
    return [r["scores"][var][key] for r in by.get((task, arm), []) if "scores" in r and (samples is None or r["sample"] in samples)]

def mean(xs):
    xs = [x for x in xs if x is not None]
    return sum(xs) / len(xs) if xs else None

def gmean(tasks, arm, var, key, samples=None):
    per = [mean(vals(t, arm, var, key, samples)) for t in tasks]
    per = [p for p in per if p is not None]
    return (sum(per) / len(per)) if per else None

def diff_stats(tasks, A, B, key, iters=4000, seed=11):
    """B - A on the equal-weight task mean. Returns diff, permutation p, bootstrap CI, tasks used."""
    rng = random.Random(seed)
    paired = A[0] == B[0]
    data = []
    for t in tasks:
        if paired:
            d = [r["scores"][B[1]][key] - r["scores"][A[1]][key] for r in by.get((t, A[0]), [])
                 if "scores" in r and r["scores"][A[1]][key] is not None and r["scores"][B[1]][key] is not None]
            if d:
                data.append(d)
        else:
            xa = [x for x in vals(t, A[0], A[1], key) if x is not None]
            xb = [x for x in vals(t, B[0], B[1], key) if x is not None]
            if xa and xb:
                data.append((xa, xb))
    if not data:
        return None
    if paired:
        stat = lambda dd: sum(sum(x) / len(x) for x in dd) / len(dd)
        obs = stat(data)
        ge = sum(1 for _ in range(iters) if abs(stat([[x if rng.random() < 0.5 else -x for x in d] for d in data])) >= abs(obs) - 1e-12)
        boots = sorted(stat([[rng.choice(d) for _ in d] for d in data]) for _ in range(iters))
    else:
        stat = lambda dd: sum(sum(b) / len(b) - sum(a) / len(a) for a, b in dd) / len(dd)
        obs = stat(data)
        ge = 0
        for _ in range(iters):
            d2 = []
            for a, b in data:
                pool = a + b; rng.shuffle(pool); d2.append((pool[:len(a)], pool[len(a):]))
            ge += abs(stat(d2)) >= abs(obs) - 1e-12
        boots = sorted(stat([([rng.choice(a) for _ in a], [rng.choice(b) for _ in b]) for a, b in data]) for _ in range(iters))
    return {"diff": obs, "p": (ge + 1) / (iters + 1), "ci95": [boots[int(0.025 * iters)], boots[int(0.975 * iters)]], "tasks": len(data)}

out = {"rows": len(rows), "api_errors": len(errs), "n_per_cell": {}, "groups": {}, "tests": {}, "controls": {}, "replicates": {}}
ALL_ARMS = ("C", "R3", "R3T", "V5", "V5R3", "V6R", "V6F")
for t in sorted({k[0] for k in by}):
    out["n_per_cell"][t] = {a: len(by[(t, a)]) for a in ALL_ARMS if by.get((t, a))}
print(f"rows {len(rows)}, API errors {len(errs)}; n per (task, arm): " + json.dumps(out["n_per_cell"].get("T1", {})))
CELLS = [("C", "asis"), ("R3", "plain"), ("R3", "shaped"), ("R3T", "plain"), ("R3T", "shaped"), ("C", "budget"), ("R3", "budget"),
         ("V5", "asis"), ("V5R3", "shaped")]
if A_.cells:
    CELLS = [tuple(c.split(":", 1)) for c in A_.cells.split(",") if c]
print("\n## Within-cap recall / precision (equal-weight task means). Columns = request arm + display")
print("| group | " + " | ".join(f"{a} {v}" for a, v in CELLS) + " |"); print("|---|" + "---|" * len(CELLS))
for g, tasks in GROUPS.items():
    cells = []
    for a, v in CELLS:
        R, P = gmean(tasks, a, v, "recall"), gmean(tasks, a, v, "precision")
        out["groups"].setdefault(g, {})[f"{a}:{v}"] = {"recall": R, "precision": P}
        cells.append("-" if R is None else f"{R:.3f} / {P:.2f}")
    print(f"| {g} | " + " | ".join(cells) + " |")
print("\n## Per task, pooled (recall / precision, n)")
print("| task | " + " | ".join(f"{a} {v}" for a, v in CELLS[:5]) + " |"); print("|---|" + "---|" * 5)
for t in GROUPS["G7 (T1-T8)"]:
    cells = []
    for a, v in CELLS[:5]:
        R, P, n = mean(vals(t, a, v, "recall")), mean(vals(t, a, v, "precision")), len(vals(t, a, v, "recall"))
        out.setdefault("tasks", {}).setdefault(t, {})[f"{a}:{v}"] = {"recall": R, "precision": P, "n": n}
        cells.append(f"{('-' if R is None else f'{R:.2f}')} / {('-' if P is None else f'{P:.2f}')} (n{n})")
    print(f"| {t} | " + " | ".join(cells) + " |")
print("\n## Gate tests: B - A, permutation p, 95% bootstrap CI")
TESTS = [(("C", "asis"), ("R3", "shaped")), (("C", "asis"), ("R3", "plain")), (("R3", "plain"), ("R3", "shaped")),
         (("C", "asis"), ("R3T", "shaped")), (("R3", "shaped"), ("R3T", "shaped")), (("R3T", "plain"), ("R3T", "shaped")),
         (("V5", "asis"), ("V5R3", "shaped"))]
if A_.tests:
    TESTS = [tuple(tuple(side.split(":", 1)) for side in t.split(">", 1)) for t in A_.tests.split(",") if t]
for g, tasks in GROUPS.items():
    for A, B in TESTS:
        for key in ("recall", "precision"):
            s = diff_stats(tasks, A, B, key)
            if not s:
                continue
            out["tests"].setdefault(g, {})[f"{A[0]}:{A[1]} -> {B[0]}:{B[1]} {key}"] = s
            print(f"- {g} | {A[0]} {A[1]} -> {B[0]} {B[1]} {key}: {s['diff']:+.3f} (p={s['p']:.4f}, CI {s['ci95'][0]:+.3f}..{s['ci95'][1]:+.3f}, {s['tasks']} tasks)")
print("\n## Replicate check: C asis vs R3 shaped per replicate (samples 0-4 = first replicate, 5-9 = second)")
for g in ("G4 (T1,T2,T4,T5) = research-third-tool gate set", "G7 (T1-T8)"):
    for name, smp in (("rep1", set(range(0, 5))), ("rep2", set(range(5, 10)))):
        tasks = GROUPS[g]
        c = gmean(tasks, "C", "asis", "recall", smp); r = gmean(tasks, "R3", "shaped", "recall", smp); rt = gmean(tasks, "R3T", "shaped", "recall", smp)
        cp = gmean(tasks, "C", "asis", "precision", smp); rp = gmean(tasks, "R3", "shaped", "precision", smp)
        out["replicates"].setdefault(g, {})[name] = {"C_asis_recall": c, "R3_shaped_recall": r, "R3T_shaped_recall": rt, "C_asis_precision": cp, "R3_shaped_precision": rp}
        fmt = lambda x: "-" if x is None else f"{x:.3f}"
        print(f"- {g} {name}: C asis {fmt(c)} / P {fmt(cp)} | R3 shaped {fmt(r)} / P {fmt(rp)} | R3T shaped {fmt(rt)}")
print("\n## Controls: first call, multiline use (pooled)")
CTRL_ARMS = list(dict.fromkeys(a for a, _ in CELLS))
for t in CTRL:
    line = []
    for a in CTRL_ARMS:
        xs = by.get((t, a), [])
        if not xs:
            continue
        modes = collections.Counter(str(r.get("first_mode")) + ("/" + str(r.get("first_op")) if r.get("first_mode") == "graph" else "") for r in xs)
        ideal = sum(1 for r in xs if (str(r.get("first_mode")) + ("/" + str(r.get("first_op")) if r.get("first_mode") == "graph" else "")) == IDEAL[t])
        ml = sum(bool(r.get("uses_multiline")) for r in xs)
        out["controls"].setdefault(t, {})[a] = {"first": dict(modes), "ideal_first": ideal, "n": len(xs), "multiline": ml}
        line.append(f"{a}: ideal {ideal}/{len(xs)} ml {ml} {dict(modes)}")
    if line:
        print(f"- {t} (ideal {IDEAL[t]}): " + " | ".join(line))
def fisher_two_sided(a, b, c, d):
    n = a + b + c + d; r1 = a + b; c1 = a + c
    def pr(x):
        return math.comb(r1, x) * math.comb(n - r1, c1 - x) / math.comb(n, c1)
    p0 = pr(a)
    return sum(pr(x) for x in range(max(0, c1 - (n - r1)), min(r1, c1) + 1) if pr(x) <= p0 + 1e-12)
SUMMARY_ARMS = ("R3", "R3T") if not A_.cells else [a for a in CTRL_ARMS if a != "C"]
for arm in SUMMARY_ARMS:
    if not all(t in out["controls"] and "C" in out["controls"][t] and arm in out["controls"][t] for t in CTRL):
        print(f"- controls ideal first call: C vs {arm}: skipped (no control rows for every K task in both arms)")
        continue
    ci = sum(out["controls"][t]["C"]["ideal_first"] for t in CTRL); cn = sum(out["controls"][t]["C"]["n"] for t in CTRL)
    ri = sum(out["controls"][t][arm]["ideal_first"] for t in CTRL); rn = sum(out["controls"][t][arm]["n"] for t in CTRL)
    ml = sum(out["controls"][t][arm]["multiline"] for t in CTRL)
    p = fisher_two_sided(ci, cn - ci, ri, rn - ri)
    out["controls"].setdefault("summary", {})[arm] = {"C_ideal": [ci, cn], "arm_ideal": [ri, rn], "fisher_p": p, "multiline_in_controls": ml}
    print(f"- controls ideal first call: C {ci}/{cn} vs {arm} {ri}/{rn} (Fisher p={p:.3f}); multiline used in {arm} controls: {ml}/{rn}")
import os
json_out = A_.json_out or os.path.join(os.path.dirname(os.path.abspath(A_.results[0])), "gate.json")
json.dump(out, open(json_out, "w"), indent=1)
print(f"\nwrote {json_out}", file=sys.stderr)
