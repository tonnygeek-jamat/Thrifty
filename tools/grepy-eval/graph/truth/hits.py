#!/usr/bin/env python3
"""Print every `rg -n -w <name>` hit with a proposed enclosing function, for manual classification.
usage: hits.py <corpus_dir> <rust|ts|zig> <name> [extra rg args...]"""
import os, subprocess, sys, json
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from spans import spans, enclosing
root, lang, name = sys.argv[1], sys.argv[2], sys.argv[3]
extra = sys.argv[4:]
glob = {'rust': ['-t', 'rust'], 'zig': ['-g', '*.zig'], 'ts': ['-g', '*.ts', '-g', '*.tsx', '-g', '*.vue', '-g', '*.js', '-g', '*.mjs']}[lang]
r = subprocess.run(['rg', '-n', '-w', '--no-heading', '--with-filename'] + glob + extra + ['--', name, '.'], cwd=root, capture_output=True, text=True, stdin=subprocess.DEVNULL).stdout
cache = {}
for i, l in enumerate(r.splitlines()):
    f, ln, code = l.split(':', 2); f = f[2:] if f.startswith('./') else f
    ln = int(ln)
    if f not in cache:
        cache[f] = spans(open(os.path.join(root, f), errors='replace').read(), lang)
    enc = enclosing(cache[f], ln)
    e = f"{enc[0]['qual']}@{enc[0]['start']}-{enc[0]['end']}" if enc else '<module>'
    print(f"[{i}] {f}:{ln} | {e} | {code.strip()[:150]}")
