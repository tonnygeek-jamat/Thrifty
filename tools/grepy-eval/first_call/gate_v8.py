#!/usr/bin/env python3
"""Gate for a Grepy description change (PLAN_CONCEPT_SEMBLE 2.1; stdlib, python3 -I). No API calls.

usage: python3 -I gate_v8.py --ref v6r --cands v8a,v8b,v8c RESULTS.jsonl [MORE.jsonl ...]
       python3 -I gate_v8.py --selftest

Pools first_call and next_call results (same record shape). For every candidate against the reference:
  * concept family: per-scenario strict means, two-sided exact sign test over the scenarios both arms have, and the
    bootstrap CI of the mean difference (as first_call/analyze.py);
  * every other family (graph, literal, read, read-control, control, history): a two-proportion z-score over all
    samples, candidate minus reference.
Adopt only if the concept family goes UP with sign p < 0.05 and every other family stays within |z| <= 1.0
(the literal regression of v5 came from exactly this kind of move). Prompt tokens: median per arm.
"""
import argparse
import collections
import json
import math
import random
import sys

GATE_P = 0.05
GATE_Z = 1.0


def load(paths):
    rows = []
    for p in paths:
        with open(p, encoding="utf-8") as fh:
            for line in fh:
                if line.strip():
                    r = json.loads(line)
                    if "error" not in r:
                        rows.append(r)
    return rows


def per_scen(rows):
    d = collections.defaultdict(list)
    for r in rows:
        d[r["id"]].append(1.0 if r.get("strict") else 0.0)
    return {k: sum(v) / len(v) for k, v in d.items()}


def sign_p(a, b, ids):
    wins = sum(1 for i in ids if a[i] > b[i])
    loss = sum(1 for i in ids if a[i] < b[i])
    n = wins + loss
    if n == 0:
        return wins, loss, 1.0
    k = min(wins, loss)
    return wins, loss, min(1.0, sum(math.comb(n, j) for j in range(0, k + 1)) / 2 ** n * 2)


def boot(a, b, ids, it=10000):
    rnd = random.Random(7)
    diffs = []
    for _ in range(it):
        s = [rnd.choice(ids) for _ in ids]
        diffs.append(sum(a[i] - b[i] for i in s) / len(s))
    diffs.sort()
    return diffs[int(0.025 * it)], diffs[int(0.975 * it)]


def two_prop_z(k1, n1, k2, n2):
    if n1 == 0 or n2 == 0:
        return 0.0
    p = (k1 + k2) / (n1 + n2)
    se = math.sqrt(p * (1 - p) * (1 / n1 + 1 / n2)) if 0 < p < 1 else 0.0
    return (k1 / n1 - k2 / n2) / se if se else 0.0


def family_of(r):
    f = r.get("family") or "?"
    return "concept" if f == "concept" else f


def gate(rows, ref, cand):
    rr = [r for r in rows if r["arm"] == ref]
    cr = [r for r in rows if r["arm"] == cand]
    out = {"cand": cand, "ref": ref, "n_ref": len(rr), "n_cand": len(cr), "families": {}}
    # concept: scenario-level sign test (first_call concept scenarios + next_call miss/guess)
    c_ref = per_scen([r for r in rr if family_of(r) == "concept"])
    c_cand = per_scen([r for r in cr if family_of(r) == "concept"])
    ids = sorted(set(c_ref) & set(c_cand))
    if ids:
        w, l, p = sign_p(c_cand, c_ref, ids)
        lo, hi = boot(c_cand, c_ref, ids)
        d = sum(c_cand[i] - c_ref[i] for i in ids) / len(ids)
        out["concept"] = {"scenarios": len(ids), "ref": round(sum(c_ref[i] for i in ids) / len(ids), 3),
                          "cand": round(sum(c_cand[i] for i in ids) / len(ids), 3), "diff": round(d, 3),
                          "ci95": [round(lo, 3), round(hi, 3)], "better": w, "worse": l, "sign_p": round(p, 4)}
    else:
        out["concept"] = None
    fams = sorted({family_of(r) for r in rr + cr} - {"concept"})
    worst_z = 0.0
    for f in fams:
        a = [r for r in cr if family_of(r) == f]
        b = [r for r in rr if family_of(r) == f]
        k1, k2 = sum(1 for r in a if r.get("strict")), sum(1 for r in b if r.get("strict"))
        z = two_prop_z(k1, len(a), k2, len(b))
        out["families"][f] = {"cand": f"{k1}/{len(a)}", "ref": f"{k2}/{len(b)}", "z": round(z, 2)}
        worst_z = max(worst_z, abs(z))
    pts = sorted((r.get("usage") or {}).get("prompt_tokens") or 0 for r in cr)
    ptr = sorted((r.get("usage") or {}).get("prompt_tokens") or 0 for r in rr)
    out["prompt_tokens_median"] = {"cand": pts[len(pts) // 2] if pts else 0, "ref": ptr[len(ptr) // 2] if ptr else 0}
    c = out["concept"]
    out["adopt"] = bool(c and c["diff"] > 0 and c["sign_p"] < GATE_P and worst_z <= GATE_Z)
    out["worst_other_z"] = round(worst_z, 2)
    return out


def report(rows, ref, cands):
    for cand in cands:
        g = gate(rows, ref, cand)
        c = g["concept"]
        print(f"== {cand} vs {ref}  (rows {g['n_cand']} / {g['n_ref']}; median prompt tokens {g['prompt_tokens_median']['cand']} / {g['prompt_tokens_median']['ref']})")
        if c:
            print(f"   concept: {c['ref']:.3f} -> {c['cand']:.3f}  diff {c['diff']:+.3f} CI95 [{c['ci95'][0]:+.3f}, {c['ci95'][1]:+.3f}]"
                  f"  scen better/worse {c['better']}/{c['worse']}  sign p={c['sign_p']:.4f}  (scenarios {c['scenarios']})")
        else:
            print("   concept: no common scenarios")
        for f, v in sorted(g["families"].items()):
            flag = "" if abs(v["z"]) <= GATE_Z else "  <-- |z| > 1"
            print(f"   {f:13} cand {v['cand']:>8}  ref {v['ref']:>8}  z={v['z']:+.2f}{flag}")
        print(f"   -> {'ADOPT' if g['adopt'] else 'REJECT'}  (worst other |z| {g['worst_other_z']})")
    return [gate(rows, ref, c) for c in cands]


def selftest():
    rnd = random.Random(3)
    rows = []
    for arm, pc in (("v6r", 0.5), ("v8x", 0.9), ("v8bad", 0.9)):
        for sid in range(12):
            for k in range(6):
                rows.append({"arm": arm, "id": f"C{sid}", "family": "concept", "strict": rnd.random() < pc, "usage": {"prompt_tokens": 100}})
            for k in range(6):
                lit = 0.8 if arm != "v8bad" else 0.4
                rows.append({"arm": arm, "id": f"L{sid}", "family": "literal", "strict": rnd.random() < lit, "usage": {"prompt_tokens": 100}})
    good = gate(rows, "v6r", "v8x")
    bad = gate(rows, "v6r", "v8bad")
    assert good["adopt"] and good["concept"]["sign_p"] < GATE_P, good
    assert not bad["adopt"] and abs(bad["families"]["literal"]["z"]) > GATE_Z, bad
    assert two_prop_z(5, 10, 5, 10) == 0.0
    print("ok")


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("results", nargs="*")
    ap.add_argument("--ref", default="v6r")
    ap.add_argument("--cands", default="v8a,v8b,v8c")
    ap.add_argument("--selftest", action="store_true")
    ap.add_argument("--json", default="", help="write the gate verdicts here")
    a = ap.parse_args()
    if a.selftest:
        selftest()
        return
    if not a.results:
        raise SystemExit("give results files")
    rows = load(a.results)
    verdicts = report(rows, a.ref, [c for c in a.cands.split(",") if c])
    if a.json:
        with open(a.json, "w", encoding="utf-8") as fh:
            json.dump(verdicts, fh, indent=1)


if __name__ == "__main__":
    main()
