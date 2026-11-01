#!/usr/bin/env python3
"""Real multi-step sessions: the built mini-tui with the user's REAL model config
(zai/glm-5.3-flash), driven through a PTY on scratch clones, isolated HOME and
sessions dir. One prompt per session; waits until the turn ends (last message in
sessions.db is an assistant reply without tool calls, stable for 4 s) or a timeout.

usage: drive_real.py <bin> <home> <cfg_dir> <tasks.json> <out_dir> [timeout_s]
tasks.json: [{"id": "...", "cwd": "...", "prompt": "..."}]
Never prints keys. Writes out_dir/<id>/screen.txt and out_dir/runs.jsonl.
"""
import json, os, pty, select, sqlite3, sys, time

binp, home, cfg_dir, tasks_path, out_dir = sys.argv[1:6]
timeout_s = float(sys.argv[6]) if len(sys.argv) > 6 else 480
tasks = json.load(open(tasks_path))
os.makedirs(out_dir, exist_ok=True)
sess_dir = os.path.join(out_dir, "sessions")


def turn_done(db_path, since_ms):
    if not os.path.exists(db_path):
        return False, None
    try:
        con = sqlite3.connect("file:%s?mode=ro" % db_path, uri=True, timeout=1)
        row = con.execute("select id from sessions where created_at_ms >= ? order by created_at_ms desc limit 1", (since_ms,)).fetchone()
        if not row:
            con.close(); return False, None
        sid = row[0]
        last = con.execute("select role, body from messages where session_id=? order by seq desc limit 1", (sid,)).fetchone()
        con.close()
    except sqlite3.Error:
        return False, None
    if not last or last[0] != "assistant":
        return False, sid
    body = json.loads(last[1])
    tcs = body.get("tool_calls") or []
    return (len(tcs) == 0 and bool(body.get("content"))), sid


for task in tasks:
    tdir = os.path.join(out_dir, task["id"])
    os.makedirs(tdir, exist_ok=True)
    env = {
        "PATH": os.environ["PATH"], "TMPDIR": "/tmp", "HOME": home, "TERM": "xterm-256color",
        "MSWEA_CONFIG_DIR": cfg_dir, "MSWEA_GLOBAL_CONFIG_DIR": cfg_dir, "MSWEA_SILENT_STARTUP": "1",
        "MSWEA_CONFIGURED": "true", "THRIFTY_SESSIONS_DIR": sess_dir, "LANG": "en_US.UTF-8",
    }
    t0 = time.time()
    since_ms = int(t0 * 1000) - 1000
    pid, fd = pty.fork()
    if pid == 0:
        os.chdir(task["cwd"])
        os.execve(binp, [binp, "--yolo", task["prompt"]], env)
    buf = b""
    answered = False
    done_at = None
    sid = None
    status = "timeout"
    while time.time() - t0 < timeout_s:
        r, _, _ = select.select([fd], [], [], 0.5)
        if r:
            try:
                chunk = os.read(fd, 65536)
            except OSError:
                status = "exited"; break
            if not chunk:
                status = "exited"; break
            buf += chunk
        if not answered and b"\x1b[6n" in buf:
            os.write(fd, b"\x1b[1;1R"); answered = True
        ok, sid = turn_done(os.path.join(sess_dir, "sessions.db"), since_ms)
        if ok:
            done_at = done_at or time.time()
            if time.time() - done_at >= 4:
                status = "done"; break
        else:
            done_at = None
    elapsed = time.time() - t0
    try:
        os.kill(pid, 15)
    except Exception:
        pass
    time.sleep(1.5)
    try:
        while True:
            r, _, _ = select.select([fd], [], [], 0.2)
            if not r: break
            chunk = os.read(fd, 65536)
            if not chunk: break
            buf += chunk
    except OSError:
        pass
    try:
        os.waitpid(pid, 0)
    except Exception:
        pass
    open(os.path.join(tdir, "screen.txt"), "wb").write(buf)
    rec = {"id": task["id"], "cwd": task["cwd"], "session": sid, "status": status, "elapsed_s": round(elapsed, 1)}
    with open(os.path.join(out_dir, "runs.jsonl"), "a") as f:
        f.write(json.dumps(rec) + "\n")
    print(json.dumps(rec), flush=True)
