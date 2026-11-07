#!/usr/bin/env python3
"""Grepy in real multi-step sessions: join the local usage log with sessions.db
and measure what the model does after each Grepy result. No network.

usage: analyze.py <usage.jsonl> <sessions.db> [--json out.json]
       analyze.py --selftest      (synthetic data, no network, no files)

usage.jsonl: ~/.thrifty/cache/grepy/usage.jsonl (one line per Grepy call,
written by the TUI; MSWEA_GREPY_USAGE_LOG=0 turns it off).
sessions.db: ~/.thrifty/sessions/sessions.db (or THRIFTY_SESSIONS_DIR).
"""
import collections
import json
import re
import sqlite3
import sys


def actions_of(body):
    out = []
    for tc in body.get("tool_calls") or []:
        fn = tc.get("function") or {}
        try:
            args = json.loads(fn.get("arguments") or "{}")
        except Exception:
            args = {}
        out.append({"id": tc.get("id"), "name": fn.get("name"), "args": args})
    return out


def classify(a):
    if a["name"] == "Grepy":
        g = a["args"]
        m = g.get("mode") or ("graph" if g.get("graph_op") else "auto")
        return "grepy:" + m + ((":" + g["graph_op"]) if m == "graph" and g.get("graph_op") else "")
    cmd = (a["args"].get("command") or "").strip()
    if re.search(r"\bsed -n\b|\bcat\b|\bhead\b|\btail\b|\bnl\b", cmd) and not re.search(r"sed -i|>|tee ", cmd):
        return "bash:read"
    if re.search(r"sed -i|python3|perl -pi|cat >|tee |>", cmd):
        return "bash:write"
    if re.search(r"\b(rg|grep|ag|find)\b", cmd):
        return "bash:search"
    return "bash:other"


def analyze(usage, con):
    by_call = {(u["session"], u["call_id"]): u for u in usage}
    stats = collections.Counter()
    mode_counts = collections.Counter()
    kind_counts = collections.Counter()
    engine_counts = collections.Counter()
    after = collections.defaultdict(collections.Counter)
    radius = collections.Counter()
    concept = collections.Counter()
    per_session = []
    # PLAN_CONCEPT 2.4: each orientation block in a user turn, and whether the
    # model later read or cited one of its files (any later tool-call argument,
    # or the final answer, names it).
    orient = collections.Counter()
    sessions = [r[0] for r in con.execute("select id from sessions order by created_at_ms")]
    for sid in sessions:
        msgs = [(r[0], json.loads(r[1])) for r in con.execute(
            "select role, body from messages where session_id=? order by seq", (sid,))]
        steps = [actions_of(b) for role, b in msgs if role == "assistant"]
        obs = {b.get("tool_call_id"): (b.get("content") or "") for role, b in msgs if role == "tool"}
        later_text = []
        for role, b in reversed(msgs):
            if role == "user":
                c = b.get("content")
                text = c if isinstance(c, str) else "".join(p.get("text", "") for p in (c or []) if isinstance(p, dict))
                if "already searched this request" in text:
                    note = text.split("</harness_note>", 1)[0]
                    block = note.split("already searched this request", 1)[1]
                    files = set(re.findall(r"^([\w./-]+\.\w+):\d+", block, re.M))
                    orient["blocks"] += 1
                    hay = "\n".join(later_text)
                    orient["used_later" if files and any(f in hay for f in files) else "not_used"] += 1
                later_text = []
            elif role == "assistant":
                later_text.append(json.dumps(b.get("tool_calls") or []) + "\n" + (b.get("content") or ""))
        n_grepy = 0
        for i, st in enumerate(steps):
            nxt = steps[i + 1] if i + 1 < len(steps) else []
            nxt_cls = [classify(a) for a in nxt] or ["final_answer"]
            for a in st:
                stats["actions"] += 1
                o = obs.get(a["id"], "")
                if a["name"] == "bash":
                    if classify(a) == "bash:search":
                        stats["bash_search"] += 1
                    if "<edit_radius>" in o:
                        radius["shown"] += 1
                        block = o.split("<edit_radius>", 1)[1]
                        files = {f.strip() for f, _ in re.findall(r"\n([^\n:]+): ([^\n]+)", block) if "/" in f or "." in f}
                        touched = any(f in json.dumps(b["args"]) for st2 in steps[i + 1:] for b in st2 for f in files)
                        radius["followed_by_edit_of_listed_file" if touched else "not_followed"] += 1
                    continue
                if a["name"] != "Grepy":
                    continue
                n_grepy += 1
                mode_counts[classify(a)] += 1
                if a["args"].get("mode") == "concept":
                    shown = set(re.findall(r"^([\w./-]+\.\w+)", o, re.M))
                    used = any(any(f in json.dumps(b["args"]) for f in shown) for b in nxt)
                    concept["calls"] += 1
                    concept["next_uses_a_shown_file" if used else "next_other"] += 1
                u = by_call.get((sid, a["id"]))
                if not u:
                    stats["grepy_without_usage_row"] += 1
                    continue
                engine_counts[u["mode"] + "/" + (u.get("engine") or "-")] += 1
                for k in (u.get("kinds") or ["plain"]):
                    kind_counts[k] += 1
                    for c in nxt_cls:
                        after[k][c] += 1
                stats["chars_out_total"] += u.get("chars_out", 0)
        per_session.append({"session": sid, "steps": len(steps), "actions": sum(len(s) for s in steps), "grepy": n_grepy})
    # Grepy en la lectura (2026-11-01): una fila `read` por lectura pura con
    # bash (sed -n, head, tail, cat, nl -ba, awk NR): lo que devolvió el shell,
    # lo que vio el modelo y qué hizo el arnés (dedupe, cut, map).
    reads = collections.Counter()
    read_kinds = collections.Counter()
    read_ops = collections.Counter()
    for u in usage:
        if u.get("mode") != "read":
            continue
        reads["rows"] += 1
        reads["chars_raw"] += u.get("chars_raw", 0)
        reads["chars_out"] += u.get("chars_out", 0)
        read_ops[u.get("op") or "-"] += 1
        for k in (u.get("kinds") or ["plain"]):
            read_kinds[k] += 1
    maps_requested = sum(1 for u in usage if u.get("mode") == "graph" and u.get("op") == "map")
    # PLAN_CONCEPT_SEMBLE 0.2/0.4 (2026-11-06): the shape and language of each
    # query (never its text), the hints and the concept-after-miss fallback,
    # and the exact misses, so the success criteria of §4 can be read here.
    # Orientation rows (PLAN_CONCEPT 2.4) are harness-run, not model calls:
    # they are counted apart.
    orientation = [u for u in usage if u.get("mode") == "concept" and u.get("op") == "orientation"]
    searches = [u for u in usage if u.get("mode") in ("exact", "concept", "graph", "filename") and u.get("op") != "orientation"]
    shapes = collections.Counter((u.get("mode"), u.get("shape") or "-") for u in searches)
    langs = collections.Counter((u.get("mode"), u.get("lang") or "-") for u in searches)
    n_search = len(searches)
    n_concept = sum(1 for u in searches if u.get("mode") == "concept")
    exact_rows = [u for u in searches if u.get("mode") == "exact"]
    misses = [u for u in exact_rows if u.get("rc") != 0 or u.get("chars_out", 0) == 0]
    miss_with_concept = sum(1 for u in exact_rows if "concept_after_miss" in (u.get("kinds") or []))
    hints = collections.Counter(k for u in exact_rows for k in (u.get("kinds") or []) if k.startswith("hint_"))
    hint_sessions = {u["session"] for u in exact_rows if any(k.startswith("hint_") for k in (u.get("kinds") or []))}
    # PLAN_CONCEPT 2.3-2.6: concept run by the harness, without a model
    # decision, and how many search steps the model saw concept output in.
    harness_kinds = ("concept_after_miss", "concept_after_chain", "concept_after_flood")
    harness = collections.Counter(k for u in exact_rows for k in (u.get("kinds") or []) if k in harness_kinds)
    for u in orientation:
        ks = u.get("kinds") or []
        harness["orientation_" + ("block" if "block" in ks else "note" if "note" in ks else "none")] += 1
    exact_with_concept = sum(1 for u in exact_rows if any(k in harness_kinds for k in (u.get("kinds") or [])))
    touched = n_concept + exact_with_concept
    guessing = sum(1 for u in exact_rows if u.get("shape") in ("ident_alternation", "word_guess"))
    hint_next = after.get("hint_concept_names", {})
    hint_total = sum(hint_next.values())
    pct = lambda a, b: round(100.0 * a / b, 1) if b else None
    concept_plan = {
        "searches": n_search,
        "concept_share_pct": pct(n_concept, n_search),
        "concept_by_model": n_concept,
        "concept_by_harness": dict(harness),
        "search_steps_with_concept_output_pct": pct(touched, n_search),
        "orientation_turns": len(orientation),
        "orientation_turns_with_files": harness.get("orientation_block", 0),
        "orientation_blocks_in_transcripts": orient.get("blocks", 0),
        "orientation_file_used_later_pct": pct(orient.get("used_later", 0), orient.get("blocks", 0)),
        "exact_guessing_names": guessing,
        "hint_to_concept_next_step_pct": pct(hint_next.get("grepy:concept", 0), hint_total),
        "exact_misses": len(misses),
        "exact_misses_answered_by_concept": miss_with_concept,
        "hints": dict(hints),
        "sessions_with_a_hint": len(hint_sessions),
        "query_shapes": {m + "/" + s: n for (m, s), n in sorted(shapes.items())},
        "query_langs": {m + "/" + l: n for (m, l), n in sorted(langs.items())},
        "concept_spanish": sum(1 for u in searches if u.get("mode") == "concept" and u.get("lang") == "es"),
    }
    return {
        "reads": dict(reads),
        "read_ops": dict(read_ops),
        "read_kinds": dict(read_kinds),
        "file_maps_requested": maps_requested,
        "sessions": len(sessions),
        "per_session": per_session,
        "totals": dict(stats),
        "grepy_calls_by_mode": dict(mode_counts),
        "engines": dict(engine_counts),
        "postprocess_kinds": dict(kind_counts),
        "next_action_after_kind": {k: dict(v) for k, v in after.items()},
        "concept_ranges": dict(concept),
        "concept_plan": concept_plan,
        "edit_radius": dict(radius),
    }


SCHEMA = """CREATE TABLE sessions(id TEXT PRIMARY KEY, created_at_ms INTEGER NOT NULL);
CREATE TABLE messages(session_id TEXT, seq INTEGER, role TEXT, body TEXT);"""


def selftest():
    con = sqlite3.connect(":memory:")
    con.executescript(SCHEMA)
    con.execute("insert into sessions values ('s1', 1)")
    msgs = [
        ("user", {"role": "user", "content": "<harness_note>\n[Grepy: concept (by meaning) already searched this request; best files first.]\na.ts:3-9 (chunk 1-12)\n    3: x\nb.ts:1-1\nStart from these.\n</harness_note>\n\nq"}),
        ("assistant", {"role": "assistant", "tool_calls": [{"id": "c1", "function": {"name": "Grepy", "arguments": json.dumps({"query": "x", "mode": "exact"})}}]}),
        ("tool", {"role": "tool", "tool_call_id": "c1", "content": "a.ts:1:x"}),
        ("assistant", {"role": "assistant", "tool_calls": [{"id": "c2", "function": {"name": "bash", "arguments": json.dumps({"command": "sed -n '1,9p' a.ts"})}}]}),
        ("tool", {"role": "tool", "tool_call_id": "c2", "content": "x"}),
        ("assistant", {"role": "assistant", "content": "done"}),
    ]
    for i, (role, body) in enumerate(msgs):
        con.execute("insert into messages values ('s1', ?, ?, ?)", (i, role, json.dumps(body)))
    usage = [{"session": "s1", "call_id": "c1", "mode": "exact", "op": "", "engine": "rg", "rc": 0,
              "chars_raw": 8, "chars_out": 8, "kinds": ["cut"], "shape": "identifier", "lang": "?"}]
    usage.append({"session": "s1", "call_id": "c2", "mode": "read", "op": "sed", "engine": "", "rc": 0,
                  "chars_raw": 900, "chars_out": 120, "kinds": ["dedupe"]})
    # Rows without a matching transcript call still count for the concept plan.
    usage.append({"session": "s1", "call_id": "zz", "mode": "exact", "op": "", "engine": "rg", "rc": 1,
                  "chars_raw": 0, "chars_out": 300, "kinds": ["concept_after_miss", "hint_concept_names"],
                  "shape": "ident_alternation", "lang": "?"})
    usage.append({"session": "s1", "call_id": "zy", "mode": "concept", "op": "", "engine": "semble", "rc": 0,
                  "chars_raw": 2000, "chars_out": 500, "kinds": [], "shape": "phrase", "lang": "es"})
    # Harness-run concept (2.4-2.6): an orientation with files, one without,
    # and an exact flood answered by concept.
    usage.append({"session": "s1", "call_id": "orientation", "mode": "concept", "op": "orientation", "engine": "semble", "rc": 0,
                  "chars_raw": 0, "chars_out": 700, "kinds": ["concept_orientation", "block"]})
    usage.append({"session": "s1", "call_id": "orientation", "mode": "concept", "op": "orientation", "engine": "semble", "rc": 1,
                  "chars_raw": 0, "chars_out": 0, "kinds": ["concept_orientation", "none"]})
    usage.append({"session": "s1", "call_id": "zx", "mode": "exact", "op": "", "engine": "rg", "rc": 0,
                  "chars_raw": 90000, "chars_out": 9800, "kinds": ["cut", "concept_after_flood"], "shape": "phrase", "lang": "en"})
    r = analyze(usage, con)
    assert r["reads"] == {"rows": 1, "chars_raw": 900, "chars_out": 120}, r
    assert r["read_kinds"] == {"dedupe": 1}, r
    assert r["sessions"] == 1, r
    assert r["grepy_calls_by_mode"] == {"grepy:exact": 1}, r
    assert r["engines"] == {"exact/rg": 1}, r
    assert r["next_action_after_kind"]["cut"] == {"bash:read": 1}, r
    cp = r["concept_plan"]
    assert cp["searches"] == 4 and cp["concept_share_pct"] == 25.0, cp
    assert cp["concept_by_model"] == 1, cp
    assert cp["concept_by_harness"] == {"concept_after_miss": 1, "concept_after_flood": 1, "orientation_block": 1, "orientation_none": 1}, cp
    assert cp["search_steps_with_concept_output_pct"] == 75.0, cp
    assert cp["orientation_turns"] == 2 and cp["orientation_turns_with_files"] == 1, cp
    assert cp["orientation_blocks_in_transcripts"] == 1 and cp["orientation_file_used_later_pct"] == 100.0, cp
    assert cp["exact_guessing_names"] == 1, cp
    assert cp["exact_misses"] == 1 and cp["exact_misses_answered_by_concept"] == 1, cp
    assert cp["hints"] == {"hint_concept_names": 1} and cp["sessions_with_a_hint"] == 1, cp
    assert cp["query_shapes"] == {"concept/phrase": 1, "exact/ident_alternation": 1, "exact/identifier": 1, "exact/phrase": 1}, cp
    assert cp["concept_spanish"] == 1, cp
    print(json.dumps({"selftest": "ok"}))


if __name__ == "__main__":
    if "--selftest" in sys.argv:
        selftest()
        sys.exit(0)
    if len(sys.argv) < 3:
        print(__doc__)
        sys.exit(2)
    usage = [json.loads(line) for line in open(sys.argv[1]) if line.strip()]
    con = sqlite3.connect("file:%s?mode=ro" % sys.argv[2], uri=True)
    report = analyze(usage, con)
    print(json.dumps(report, indent=1, ensure_ascii=False))
    if "--json" in sys.argv:
        json.dump(report, open(sys.argv[sys.argv.index("--json") + 1], "w"), indent=1, ensure_ascii=False)
