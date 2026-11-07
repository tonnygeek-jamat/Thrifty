#!/usr/bin/env python3
"""Next-decision eval for the Grepy tool description (stdlib only, run with python3 -I).

first_call/eval.py scores the model's FIRST response. concept's moment is the 2nd-5th call: after an exact that
returned nothing, or after two guesses at a name's spelling (PLAN_CONCEPT_SEMBLE.md 0.3). This harness replays the
same captured TUI request (first_call/request_template.json) with the arm's Grepy tool, the user message AND a
history of prior tool calls with their results, and classifies the model's next response with the same classifier.

A scenario carries `history`: a list of {"tool": "Grepy"|"bash", "args": {...}, "result": "<observation text>"}.
Each step becomes an assistant message with one tool_call plus the matching tool message, in order. Three
families (scenarios/*.json, oxi-gui and Thrifty only, no work-repo text):
  * miss:    exact returned nothing (<returncode>1</returncode>) for a behaviour question -> ideal concept
  * guess:   two consecutive exact alternations of identifiers with overlapping tokens, both empty -> ideal concept
  * control: exact hit; the model should read (bash sed/cat or graph node), or answer, not search again

Records have the same shape as first_call's, so first_call/analyze.py reports them (`set` = next_miss / next_guess /
next_control, `family` per scenario).

Usage:
  python3 -I eval.py --arms v6r,v8a --samples 6 --tag n1 [--provider glm|deepseek] [--only M1,G2]
  python3 -I eval.py --arms v6r --dry            # print one request body per arm (no network, no key)
  python3 -I eval.py --selftest                  # history -> messages, classifier on canned answers (no network)
"""
import argparse
import copy
import json
import os
import random
import sys
import threading
import time
from concurrent.futures import ThreadPoolExecutor, as_completed

HERE = os.path.dirname(os.path.abspath(__file__))
FIRST_CALL = os.path.join(os.path.dirname(HERE), "first_call")
sys.path.insert(0, FIRST_CALL)
import eval as fc  # noqa: E402  (first_call/eval.py: template, arms, routing, classifier, transport)

SCENARIO_DIR = os.path.join(HERE, "scenarios")
RESULTS = os.path.join(HERE, "results")
DEFAULT_SCENARIOS = "next_miss.json,next_guess.json,next_control.json"


def history_messages(history):
    """Prior tool calls and their observations as OpenAI-style messages (one call per assistant turn)."""
    out = []
    for i, step in enumerate(history):
        call_id = f"call_h{i + 1}"
        out.append({"role": "assistant", "content": None, "tool_calls": [{
            "id": call_id, "type": "function",
            "function": {"name": step["tool"], "arguments": json.dumps(step["args"], ensure_ascii=False)}}]})
        out.append({"role": "tool", "tool_call_id": call_id, "content": step["result"]})
    return out


def build_body(template, scenario, repos, variant, model):
    body = fc.build_body(template, scenario, repos, variant, model)
    body["messages"].extend(history_messages(scenario.get("history") or []))
    return body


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
            s["set"] = sc.get("set") or os.path.splitext(os.path.basename(p))[0]
            if not s.get("history"):
                raise SystemExit(f"scenario {s['id']} has no history (use first_call for first decisions)")
            out.append(s)
    return out


def selftest():
    hist = [{"tool": "Grepy", "args": {"query": "a|b", "mode": "exact"}, "result": "<returncode>1</returncode>\n<output>\n</output>"}]
    msgs = history_messages(hist)
    assert [m["role"] for m in msgs] == ["assistant", "tool"], msgs
    assert msgs[0]["tool_calls"][0]["id"] == msgs[1]["tool_call_id"]
    assert json.loads(msgs[0]["tool_calls"][0]["function"]["arguments"]) == {"query": "a|b", "mode": "exact"}
    # The classifier is first_call's: a concept call, a read, a graph node, no call.
    assert fc.classify_call({"name": "Grepy", "arguments": json.dumps({"query": "retry with backoff", "mode": "concept"})})[0] == "concept"
    assert fc.classify_call({"name": "bash", "arguments": json.dumps({"command": "sed -n 200,260p src/a.rs"})})[0] == "bash:read"
    assert fc.classify_call({"name": "Grepy", "arguments": json.dumps({"query": "redact_json", "mode": "graph", "graph_op": "node"})})[0] == "node"
    assert fc.matches("bash:read", "bash") and not fc.matches("exact", "concept")
    # Every shipped scenario file loads, has a history and sane ideal/lenient labels.
    scen = load_scenarios(DEFAULT_SCENARIOS.split(","))
    assert len(scen) >= 24, len(scen)
    for s in scen:
        assert s["ideal"] in {"concept", "exact", "bash", "node", "none", "map", "callers", "impact"}, s
        assert s["ideal"] in s["lenient"], s
        assert s["repo"] in ("oxi", "thrifty"), s
        for h in s["history"]:
            assert h["tool"] in ("Grepy", "bash") and isinstance(h["result"], str), h
    with open(fc.TEMPLATE, encoding="utf-8") as fh:
        template = json.load(fh)
    with open(fc.VARIANTS, encoding="utf-8") as fh:
        variants = json.load(fh)
    body = build_body(template, scen[0], fc.parse_repos([]), variants["v6r"], "m")
    assert body["messages"][-1]["role"] == "tool" and body["messages"][-2]["role"] == "assistant"
    print(f"ok: {len(scen)} scenarios, {sum(len(s['history']) for s in scen)} history steps")


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--arms", default="", help="comma-separated arm names from --variants")
    ap.add_argument("--scenarios", default=DEFAULT_SCENARIOS, help="comma-separated scenario json files")
    ap.add_argument("--samples", type=int, default=6)
    ap.add_argument("--concurrency", type=int, default=4, help="parallel requests (capped at 4)")
    ap.add_argument("--only", default="", help="comma-separated scenario ids")
    ap.add_argument("--tag", default="", help="run tag, stored in every record; default --out is results/<tag>.jsonl")
    ap.add_argument("--out", default="", help="results jsonl (appended)")
    ap.add_argument("--provider", default="glm", choices=sorted(fc.PROVIDERS))
    ap.add_argument("--max-calls", type=int, default=0, help="refuse to start if the job count is above this")
    ap.add_argument("--template", default=fc.TEMPLATE)
    ap.add_argument("--variants", default=fc.VARIANTS)
    ap.add_argument("--repo", action="append", default=[], metavar="NAME=PATH")
    ap.add_argument("--env-file", default=fc.ENV_FILE)
    ap.add_argument("--dry", action="store_true", help="print one request body per arm and exit (no network)")
    ap.add_argument("--selftest", action="store_true", help="check the history plumbing and the scenario files (no network)")
    a = ap.parse_args()
    if a.selftest:
        selftest()
        return
    a.concurrency = min(a.concurrency, 4)
    prov = fc.PROVIDERS[a.provider]
    with open(a.template, encoding="utf-8") as fh:
        template = json.load(fh)
    with open(a.variants, encoding="utf-8") as fh:
        variants = json.load(fh)
    arms = [x for x in a.arms.split(",") if x]
    if not arms:
        raise SystemExit("no arms (use --arms)")
    for arm in arms:
        if arm not in variants:
            raise SystemExit(f"unknown arm {arm} (have: {', '.join(variants)})")
    repos = fc.parse_repos(a.repo)
    scen = load_scenarios(a.scenarios.split(","))
    if a.only:
        keep = set(a.only.split(","))
        scen = [s for s in scen if s["id"] in keep]
    if not scen:
        raise SystemExit("no scenarios left")
    if a.dry:
        for arm in arms:
            print(json.dumps(build_body(template, scen[0], repos, variants[arm], prov["model"]), ensure_ascii=False, indent=1))
        return
    jobs = [(arm, s, k) for arm in arms for s in scen for k in range(a.samples)]
    if a.max_calls and len(jobs) > a.max_calls:
        raise SystemExit(f"{len(jobs)} jobs > --max-calls {a.max_calls}")
    if not (a.out or a.tag):
        raise SystemExit("a real run needs --tag or --out")
    tag = a.tag or os.path.splitext(os.path.basename(a.out))[0]
    out_path = a.out or os.path.join(RESULTS, f"{tag}.jsonl")
    for s in scen:
        if s["repo"] not in repos:
            raise SystemExit(f"scenario {s['id']}: no path for repo {s['repo']!r} (use --repo NAME=PATH)")
    key = fc.load_key(a.provider, a.env_file)
    os.makedirs(os.path.dirname(os.path.abspath(out_path)), exist_ok=True)
    lock = threading.Lock()
    random.Random(11).shuffle(jobs)

    def job(arm, s, k):
        body = build_body(template, s, repos, variants[arm], prov["model"])
        res, retries = fc.run_one(prov["base"], body, key)
        rec = {"arm": arm, "provider": a.provider, "model": prov["model"], "tag": tag, "set": s["set"], "id": s["id"],
               "sample": k, "repo": s["repo"], "ideal": s["ideal"], "lenient": s["lenient"], "family": s.get("family"),
               "msg": s["msg"], "history_len": len(s["history"]), "retries": retries, "ts": time.time()}
        if "error" in res:
            rec["error"] = res["error"]
        else:
            rec.update(res)
            labels = [fc.classify_call(c) for c in res["tool_calls"]]
            rec["raw_calls"] = [{"name": c.get("name"), "arguments": (c.get("arguments") or "")[:800]} for c in res["tool_calls"]]
            rec["labels"] = [lb for lb, _ in labels]
            rec["details"] = [d for _, d in labels]
            rec["first"] = labels[0][0] if labels else "none"
            rec["strict"] = fc.matches(rec["first"], s["ideal"])
            rec["lenient_ok"] = any(fc.matches(rec["first"], w) for w in s["lenient"])
            rec["any_call_ideal"] = (rec["first"] == "none" and s["ideal"] == "none") or any(
                fc.matches(lb, s["ideal"]) for lb in rec["labels"])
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
