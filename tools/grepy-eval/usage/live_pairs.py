#!/usr/bin/env python3
"""Paired live sessions, arm A vs arm B (PLAN_CONCEPT_SEMBLE phase 4; stdlib, python3 -I, no network).

usage: live_pairs.py <out_A> <home_A> <out_B> <home_B> [--label-a HEAD] [--label-b NEW] [--json out.json]

<out_X>  the out_dir given to drive_real.py (runs.jsonl + sessions/sessions.db)
<home_X> the isolated HOME of that arm (its ~/.thrifty/cache/grepy/usage.jsonl)

Per task and per arm, from sessions.db: requests (assistant messages), estimated prompt characters (sum over
requests of every prior message body; the system prompt is the same constant in both arms), tool-output characters,
answer length, wall time (runs.jsonl). From usage.jsonl: Grepy calls by mode, exact misses, misses answered by the
concept fallback, hints, concept calls whose next action opened a shown file. Sums and per-task medians of the
B/A ratio; nothing leaves the machine.
"""
import collections
import json
import os
import re
import sqlite3
import sys


def runs(out_dir):
    with open(os.path.join(out_dir, "runs.jsonl"), encoding="utf-8") as fh:
        return [json.loads(l) for l in fh if l.strip()]


def usage_rows(home):
    p = os.path.join(home, ".thrifty", "cache", "grepy", "usage.jsonl")
    if not os.path.exists(p):
        return []
    with open(p, encoding="utf-8") as fh:
        return [json.loads(l) for l in fh if l.strip()]


def session_stats(db, sid):
    con = sqlite3.connect("file:%s?mode=ro" % db, uri=True)
    msgs = [(r[0], r[1]) for r in con.execute("select role, body from messages where session_id=? order by seq", (sid,))]
    con.close()
    st = collections.Counter()
    prior = 0
    actions = []
    obs = {}
    for role, body in msgs:
        if role == "assistant":
            st["requests"] += 1
            st["prompt_chars_est"] += prior
            b = json.loads(body)
            tcs = b.get("tool_calls") or []
            if not tcs and b.get("content"):
                st["answer_chars"] = len(b["content"])
            step = []
            for tc in tcs:
                fn = tc.get("function") or {}
                try:
                    args = json.loads(fn.get("arguments") or "{}")
                except Exception:
                    args = {}
                step.append({"id": tc.get("id"), "name": fn.get("name"), "args": args})
            actions.append(step)
        elif role == "tool":
            b = json.loads(body)
            content = b.get("content") or ""
            st["tool_chars"] += len(content)
            obs[b.get("tool_call_id")] = content
        prior += len(body)
    # next action after a concept result opens a file it listed
    for i, step in enumerate(actions):
        nxt = actions[i + 1] if i + 1 < len(actions) else []
        for a in step:
            if a["name"] != "Grepy" or a["args"].get("mode") != "concept":
                continue
            shown = set(re.findall(r"^([\w./-]+\.\w+)", obs.get(a["id"], ""), re.M))
            st["concept_calls_db"] += 1
            if any(any(f in json.dumps(b["args"]) for f in shown) for b in nxt):
                st["concept_next_opens_shown"] += 1
            if a["args"].get("mode") == "exact" and a["args"].get("query"):
                pass
    return st


def arm_stats(out_dir, home):
    db = os.path.join(out_dir, "sessions", "sessions.db")
    us = usage_rows(home)
    per = {}
    for r in runs(out_dir):
        sid = r.get("session")
        st = session_stats(db, sid) if sid else collections.Counter()
        st["wall_s"] = r.get("elapsed_s", 0)
        st["status"] = r.get("status")
        rows = [u for u in us if u.get("session") == sid and u.get("mode") in ("exact", "concept", "graph", "filename")]
        for u in rows:
            st["grepy_" + u["mode"]] += 1
            kinds = u.get("kinds") or []
            if u["mode"] == "exact" and (u.get("rc") != 0 or u.get("chars_out", 0) == 0):
                st["exact_miss"] += 1
            if "concept_after_miss" in kinds:
                st["miss_answered_by_concept"] += 1
            for k in kinds:
                if k.startswith("hint_"):
                    st["hints"] += 1
        per[r["id"]] = st
    return per


KEYS = ["requests", "prompt_chars_est", "tool_chars", "answer_chars", "wall_s", "grepy_exact", "grepy_concept", "grepy_graph",
        "grepy_filename", "exact_miss", "miss_answered_by_concept", "hints", "concept_calls_db", "concept_next_opens_shown"]


def main():
    argv = [x for x in sys.argv[1:] if not x.startswith("--")]
    if len(argv) < 4:
        print(__doc__)
        sys.exit(2)
    la = sys.argv[sys.argv.index("--label-a") + 1] if "--label-a" in sys.argv else "A"
    lb = sys.argv[sys.argv.index("--label-b") + 1] if "--label-b" in sys.argv else "B"
    A = arm_stats(argv[0], argv[1])
    B = arm_stats(argv[2], argv[3])
    ids = [i for i in A if i in B]
    print(f"paired tasks: {len(ids)} ({', '.join(ids)})")
    print(f"{'metric':28} {la:>12} {lb:>12} {'B/A':>7} {'median ratio':>13} {'B<A':>5}")
    out = {"tasks": ids, "sums": {}, "per_task": {}}
    for k in KEYS:
        sa = sum(A[i].get(k, 0) for i in ids)
        sb = sum(B[i].get(k, 0) for i in ids)
        ratios = [B[i].get(k, 0) / A[i][k] for i in ids if A[i].get(k, 0)]
        ratios.sort()
        med = ratios[len(ratios) // 2] if ratios else float("nan")
        fewer = sum(1 for i in ids if B[i].get(k, 0) < A[i].get(k, 0))
        out["sums"][k] = {la: sa, lb: sb}
        print(f"{k:28} {sa:>12} {sb:>12} {(sb / sa if sa else float('nan')):>7.2f} {med:>13.2f} {fewer:>5}")
    print()
    print(f"{'task':22} {'req A/B':>9} {'prompt A/B (k chars)':>22} {'concept A/B':>12} {'miss A/B':>9} {'answered':>9} {'status':>12}")
    for i in ids:
        a, b = A[i], B[i]
        out["per_task"][i] = {la: dict(a), lb: dict(b)}
        print(f"{i:22} {a['requests']:>4}/{b['requests']:<4} {a['prompt_chars_est'] // 1000:>10}/{b['prompt_chars_est'] // 1000:<10} "
              f"{a.get('grepy_concept', 0):>5}/{b.get('grepy_concept', 0):<5} {a.get('exact_miss', 0):>4}/{b.get('exact_miss', 0):<4} "
              f"{b.get('miss_answered_by_concept', 0):>9} {a['status']}/{b['status']}")
    if "--json" in sys.argv:
        with open(sys.argv[sys.argv.index("--json") + 1], "w", encoding="utf-8") as fh:
            json.dump(out, fh, indent=1)


if __name__ == "__main__":
    main()
