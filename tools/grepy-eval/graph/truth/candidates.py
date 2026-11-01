#!/usr/bin/env python3
"""List candidate symbols: definitions per name + word-hit counts (rg -w). Light, read-only.
usage: candidates.py <corpus_dir> <lang: rust|ts|zig> [min_hits] [max_hits]"""
import os, re, subprocess, sys, collections, json
root, lang = sys.argv[1], sys.argv[2]
lo = int(sys.argv[3]) if len(sys.argv) > 3 else 3
hi = int(sys.argv[4]) if len(sys.argv) > 4 else 17
if lang == 'rust':
    glob = ['-t', 'rust']; pat = r'^\s*(?:pub(?:\([^)]*\))?\s+)?(?:const\s+)?(?:async\s+)?(?:unsafe\s+)?(?:extern\s+"[^"]*"\s+)?fn\s+([A-Za-z_][A-Za-z0-9_]*)'
elif lang == 'zig':
    glob = ['-g', '*.zig']; pat = r'^\s*(?:pub\s+)?(?:inline\s+)?(?:export\s+)?fn\s+([A-Za-z_][A-Za-z0-9_]*)'
else:
    glob = ['-t', 'ts', '-g', '*.tsx', '-g', '*.ts', '-g', '*.vue']
    pat = r'^\s*(?:export\s+)?(?:default\s+)?(?:async\s+)?function\s*\*?\s*([A-Za-z_$][A-Za-z0-9_$]*)|^\s*(?:export\s+)?const\s+([A-Za-z_$][A-Za-z0-9_$]*)\s*=\s*(?:async\s*)?(?:\([^)]*\)|[A-Za-z_$][A-Za-z0-9_$]*)\s*(?::[^=]+)?=>|^\s*(?:public\s+|private\s+|protected\s+|static\s+|async\s+|readonly\s+)*([A-Za-z_$][A-Za-z0-9_$]*)\s*\([^)]*\)\s*(?::\s*[^{]+)?\{\s*$'
files = subprocess.run(['rg', '--files'] + glob, cwd=root, capture_output=True, text=True).stdout.split()
defs = collections.defaultdict(list)
rx = re.compile(pat)
kw = {'if','for','while','switch','catch','return','function','constructor','else','do','with','try'}
for f in files:
    try:
        lines = open(os.path.join(root, f), errors='replace').read().split('\n')
    except Exception:
        continue
    for i, l in enumerate(lines, 1):
        m = rx.match(l)
        if m:
            n = next(g for g in m.groups() if g)
            if n in kw: continue
            defs[n].append(f'{f}:{i}')
names = [n for n in defs if len(n) >= 5]
out = []
for n in names:
    r = subprocess.run(['rg', '-c', '-w'] + glob + ['--', n, '.'], cwd=root, capture_output=True, text=True, stdin=subprocess.DEVNULL).stdout
    hits = sum(int(x.rsplit(':', 1)[1]) for x in r.split() if ':' in x)
    calls = hits - len(defs[n])
    if lo <= calls <= hi:
        out.append((n, len(defs[n]), calls, defs[n][:3]))
for n, nd, c, d in sorted(out, key=lambda t: (-t[1], t[2])):
    print(f'{n}\tdefs={nd}\thits-defs={c}\t{" ".join(d)}')
