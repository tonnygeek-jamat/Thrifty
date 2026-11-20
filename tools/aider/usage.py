#!/usr/bin/env python3
"""AIDER usage summary: reads the local usage log the TUI writes and prints how
often each AIDER feature acted. Standard library only; no network. Run it with
python3 -I.

usage: usage.py [--path FILE] [--since WHEN] [--json]

--path   the log (default ~/.thrifty/cache/aider/usage.jsonl; MSWEA_AIDER_USAGE_LOG=0
         turns logging off in the TUI). A rotated FILE.1 is read too, oldest first.
--since  only events at or after WHEN: a Unix timestamp, an ISO date or datetime
         (2026-11-01, 2026-11-01T09:30), or a relative age (30m, 12h, 7d).
--json   print the summary as JSON instead of text.

Each line: {"ts", "session", "feature", ...small fields}. Features: edit_check,
edit_check_resolved, mention_map, map_repeat_avoided, analysis_only_turn,
analysis_only_veto, conventions, analysis_only_write, analysis_only_outside_write.
The log never holds file contents.

analysis_only_write: a command changed project files in an analysis-only turn
with the veto off (the default). It holds the program name and how many project
files changed, never arguments or paths. It only sees writes the TUI's edit
watch can see (the files the command names), so a write to a file the command
does not name is not counted.

analysis_only_outside_write: the same for files outside the project (a scratch
script in /tmp, say). They do not change the project, so they are listed on
their own line and not counted as analysis-only writes. The same directory
reached through another path (a symlink, /tmp vs /private/tmp on macOS) counts
as outside.
"""
import collections
import datetime
import json
import os
import sys

FEATURES = [
    "edit_check",
    "edit_check_resolved",
    "mention_map",
    "map_repeat_avoided",
    "analysis_only_turn",
    "analysis_only_veto",
    "conventions",
    "analysis_only_write",
    "analysis_only_outside_write",
]


def parse_since(text):
    t = text.strip()
    units = {"s": 1, "m": 60, "h": 3600, "d": 86400}
    if t and t[-1] in units and t[:-1].replace(".", "", 1).isdigit():
        return datetime.datetime.now().timestamp() - float(t[:-1]) * units[t[-1]]
    try:
        return float(t)
    except ValueError:
        pass
    try:
        return datetime.datetime.fromisoformat(t).timestamp()
    except ValueError:
        raise SystemExit("--since: use a Unix timestamp, an ISO date/datetime or an age like 12h or 7d")


def read_events(path, since):
    events, bad = [], 0
    for p in (path + ".1", path):
        if not os.path.isfile(p):
            continue
        with open(p, encoding="utf-8", errors="replace") as f:
            for line in f:
                line = line.strip()
                if not line:
                    continue
                try:
                    ev = json.loads(line)
                except ValueError:
                    bad += 1
                    continue
                if not isinstance(ev, dict) or "feature" not in ev:
                    bad += 1
                    continue
                try:
                    ts = float(ev.get("ts") or 0)
                except (TypeError, ValueError):
                    bad += 1
                    continue
                if since is not None and ts < since:
                    continue
                ev["_ts_num"] = ts
                events.append(ev)
    events.sort(key=lambda e: e.get("_ts_num", 0.0))
    return events, bad


def summarize(events):
    by_feature = collections.Counter(e["feature"] for e in events)
    sessions = collections.defaultdict(collections.Counter)
    for e in events:
        sessions[e.get("session") or "?"][e["feature"]] += 1
    checks = [e for e in events if e["feature"] == "edit_check"]
    reported = [e for e in checks if (e.get("new_errors") or 0) > 0 and e.get("noted")]
    capped = [e for e in checks if (e.get("new_errors") or 0) > 0 and not e.get("noted")]
    resolved = [e for e in events if e["feature"] == "edit_check_resolved"]
    by_lang = collections.Counter(e.get("lang") or "?" for e in reported)
    ms = sorted(int(e.get("ms") or 0) for e in checks)
    steps = sorted(int(e.get("steps") or 0) for e in resolved)
    vetoes = [e for e in events if e["feature"] == "analysis_only_veto"]
    veto_cmds = collections.Counter((e.get("cmd") or "").split(" ")[0] for e in vetoes)
    writes = [e for e in events if e["feature"] == "analysis_only_write"]
    write_cmds = collections.Counter((e.get("cmd") or "?").split(" ")[0] for e in writes)
    outside = [e for e in events if e["feature"] == "analysis_only_outside_write"]
    maps = [e for e in events if e["feature"] == "mention_map"]
    repeats = [e for e in events if e["feature"] == "map_repeat_avoided"]

    def median(xs):
        return xs[len(xs) // 2] if xs else 0

    return {
        "events": len(events),
        "sessions": len(sessions),
        "by_feature": {f: by_feature.get(f, 0) for f in FEATURES},
        "per_session": {s: dict(c) for s, c in sessions.items()},
        "edit_check": {
            "checks": len(checks),
            "reported": len(reported),
            "not_noted": len(capped),
            "resolved": len(resolved),
            "resolution_rate": round(len(resolved) / len(reported), 3) if reported else None,
            "by_lang": dict(by_lang),
            "median_ms": median(ms),
            "max_ms": ms[-1] if ms else 0,
            "median_steps_to_fix": median(steps),
        },
        "mention_maps": {
            "attached": len(maps),
            "chars": sum(int(e.get("chars") or 0) for e in maps),
            "repeats_avoided": len(repeats),
            "repeats_by_source": dict(collections.Counter(e.get("source") or "?" for e in repeats)),
        },
        "analysis_only": {
            "turns": by_feature.get("analysis_only_turn", 0),
            "vetoes": len(vetoes),
            "vetoed_programs": dict(veto_cmds),
            "writes": len(writes),
            "files_written": sum(int(e.get("files") or 0) for e in writes),
            "writing_programs": dict(write_cmds),
            "outside_writes": len(outside),
            "outside_files_written": sum(int(e.get("files") or 0) for e in outside),
        },
        "conventions": dict(collections.Counter(e.get("file") or "?" for e in events if e["feature"] == "conventions")),
    }


def print_text(s, path, bad):
    print("AIDER usage: %s" % path)
    print("events: %d in %d sessions%s" % (s["events"], s["sessions"], (" (%d unreadable lines skipped)" % bad) if bad else ""))
    print("")
    print("per feature:")
    width = max(len(f) for f in FEATURES)
    for f in FEATURES:
        print("  %-*s %d" % (width, f, s["by_feature"][f]))
    ec = s["edit_check"]
    print("")
    print("edit_check: %d checks, %d reported, %d not noted (cap or repeat), %d resolved" % (ec["checks"], ec["reported"], ec["not_noted"], ec["resolved"]))
    rate = ec["resolution_rate"]
    print("  resolution rate: %s" % ("n/a" if rate is None else "%.1f%%" % (rate * 100)))
    if ec["by_lang"]:
        print("  reported by language: " + ", ".join("%s %d" % kv for kv in sorted(ec["by_lang"].items())))
    print("  check time: median %d ms, max %d ms; steps to fix: median %d" % (ec["median_ms"], ec["max_ms"], ec["median_steps_to_fix"]))
    mm = s["mention_maps"]
    print("")
    print("mention maps: %d attached (%d chars), %d repeats avoided" % (mm["attached"], mm["chars"], mm["repeats_avoided"]))
    if mm["repeats_by_source"]:
        print("  repeats avoided by source: " + ", ".join("%s %d" % kv for kv in sorted(mm["repeats_by_source"].items())))
    ao = s["analysis_only"]
    print("")
    print("analysis only: %d turns" % ao["turns"])
    print("  vetoes: %d" % ao["vetoes"])
    if ao["vetoed_programs"]:
        print("  vetoed programs: " + ", ".join("%s %d" % kv for kv in sorted(ao["vetoed_programs"].items())))
    nf = ao["files_written"]
    print("  writes in analysis-only turns: %d (%d file%s; only writes the edit watch sees)" % (ao["writes"], nf, "" if nf == 1 else "s"))
    if ao["writing_programs"]:
        print("  writing programs: " + ", ".join("%s %d" % kv for kv in sorted(ao["writing_programs"].items())))
    no = ao["outside_files_written"]
    print("  writes outside the project in analysis-only turns: %d (%d file%s; not counted above)" % (ao["outside_writes"], no, "" if no == 1 else "s"))
    if s["conventions"]:
        print("")
        print("conventions: " + ", ".join("%s %d" % kv for kv in sorted(s["conventions"].items())))
    print("")
    print("per session:")
    for sid, counts in sorted(s["per_session"].items()):
        print("  %s  " % sid + ", ".join("%s %d" % kv for kv in sorted(counts.items())))


def main(argv):
    path = os.path.join(os.path.expanduser("~"), ".thrifty", "cache", "aider", "usage.jsonl")
    since = None
    as_json = False
    i = 0
    while i < len(argv):
        a = argv[i]
        if a in ("-h", "--help"):
            print(__doc__)
            return 0
        if a == "--path" and i + 1 < len(argv):
            path = argv[i + 1]
            i += 2
            continue
        if a == "--since" and i + 1 < len(argv):
            since = parse_since(argv[i + 1])
            i += 2
            continue
        if a == "--json":
            as_json = True
            i += 1
            continue
        print("unknown argument: %s (see --help)" % a, file=sys.stderr)
        return 2
    events, bad = read_events(path, since)
    s = summarize(events)
    if as_json:
        print(json.dumps(s, indent=2, sort_keys=True))
    else:
        print_text(s, path, bad)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
