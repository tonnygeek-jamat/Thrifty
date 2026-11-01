#!/usr/bin/env python3
"""Build Dataset B (graph ground truth) as JSONL from hand-classified specs (specs_<corpus>.py).

For every callers query the builder enumerates EVERY `rg -n -w <name>` hit in the corpus and classifies it:
  definition (line == a definition of the name), import/re-export, comment, self-recursive call (ignored),
  explicit exclusions from the spec (other same-name symbol, string, type position, ...), and calls.
The spec author decides by reading the code; the builder only applies those decisions and records them, so
every excluded hit is listed with its reason in the JSONL (auditable).
usage: python3 -I build_truth.py [--specs-dir DIR] [--out-dir DIR] [--corpus-dir NAME=PATH ...] <corpus> [<corpus> ...]
  corpus: a name with a specs_<corpus>.py in --specs-dir (here: oxi-gui, thrifty)
  --specs-dir   default: this directory
  --out-dir     default: ../datasets (graph_<corpus>.jsonl is overwritten)
  --corpus-dir  default: thrifty = the Thrifty checkout that holds this file, oxi-gui = an oxi-gui checkout next to it.
                Use a checkout of the commit the spec was written for (oxi-gui f5d49ee0 + overlay, Thrifty 3551cbd):
                the spec's line numbers and exclusions refer to it.
Needs rg on PATH.
"""
import argparse, importlib.util, json, os, re, subprocess, sys
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
from spans import spans, enclosing
THRIFTY_ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.dirname(HERE))))   # tools/grepy-eval/graph/truth
DEFAULT_CORPUS_DIRS = {'thrifty': THRIFTY_ROOT, 'oxi-gui': os.path.join(os.path.dirname(THRIFTY_ROOT), 'oxi-gui')}
SPECS_DIR = HERE
OUT_DIR = os.path.join(os.path.dirname(HERE), 'datasets')
GLOBS = {'rust': ['-t', 'rust'], 'zig': ['-g', '*.zig'],
         'ts': ['-g', '*.ts', '-g', '*.tsx', '-g', '*.vue', '-g', '*.js', '-g', '*.mjs', '-g', '*.cjs', '-g', '*.jsx']}
IMPORT_RX = {
    'rust': re.compile(r'^\s*(?:pub(?:\([^)]*\))?\s+)?use\s'),
    'ts': re.compile(r'^\s*(?:import\s|export\s+(?:type\s+)?\{|export\s+\*|\}\s*from\s|[A-Za-z_$][\w$]*,?\s*$)'),
    'zig': re.compile(r'^\s*(?:pub\s+)?const\s+\w+\s*=\s*(?:@import|[\w.]+;)'),
}
COMMENT_RX = re.compile(r'^\s*(?://|/\*|\*|#)')
STRING_RX = re.compile(r"'(?:[^'\\]|\\.)*'|\"(?:[^\"\\]|\\.)*\"|`(?:[^`\\]|\\.)*`")
DQ_STRING_RX = re.compile(r"\"(?:[^\"\\]|\\.)*\"")

def load_spec(corpus, specs_dir=SPECS_DIR):
    p = os.path.join(specs_dir, f'specs_{corpus}.py')
    sp = importlib.util.spec_from_file_location(f'specs_{corpus}', p)
    m = importlib.util.module_from_spec(sp); sp.loader.exec_module(m)
    return m

def rg_hits(root, lang, name, extra=()):
    r = subprocess.run(['rg', '-n', '-w', '--no-heading', '--with-filename'] + GLOBS[lang] + list(extra) + ['--', name, '.'],
                       cwd=root, capture_output=True, text=True, stdin=subprocess.DEVNULL).stdout
    out = []
    for l in r.splitlines():
        f, ln, code = l.split(':', 2); f = f[2:] if f.startswith('./') else f
        out.append((f, int(ln), code))
    return out

_span_cache = {}
def file_spans(root, f, lang):
    k = (root, f)
    if k not in _span_cache:
        _span_cache[k] = spans(open(os.path.join(root, f), errors='replace').read(), lang)
    return _span_cache[k]

def unit_of(root, f, ln, lang, override=None):
    if override:
        name, st, en = override
        return {'file': f, 'enclosing': name.split('::')[-1], 'enclosing_qual': name, 'enc_start': st, 'enc_end': en}
    enc = enclosing(file_spans(root, f, lang), ln)
    if not enc:
        return {'file': f, 'enclosing': '<module>', 'enclosing_qual': '<module>', 'enc_start': 1, 'enc_end': 10**9}
    e = enc[0]
    return {'file': f, 'enclosing': e['name'], 'enclosing_qual': e['qual'], 'enc_start': e['start'], 'enc_end': e['end'],
            'chain': [x['name'] for x in enc]}

def build_callers(root, lang, q, all_defs):
    name = q['symbol']
    hits = rg_hits(root, lang, name, q.get('rg_extra', ()))
    except_ = q.get('except', {})          # 'file:line' -> reason  (manual exclusions)
    only = q.get('only')                   # optional explicit list of 'file:line' calls
    enc_override = q.get('enclosing_override', {})   # 'file:line' -> (qual, start, end)
    defs = set(all_defs)                   # 'file:line' of every definition of this name (all same-name symbols)
    self_span = None
    units, excluded, ignored = {}, [], []
    me = unit_of(root, q['file'], q['line'], lang)
    for f, ln, code in hits:
        key = f'{f}:{ln}'
        c = code.strip()
        reason = None
        if key in defs or (f == q['file'] and ln == q['line']):
            reason = 'definition'
        elif key in except_:
            reason = except_[key]
        elif key in q.get('ignore', {}):
            u = unit_of(root, f, ln, lang, enc_override.get(key))
            ignored.append(dict(u, line=ln, reason=q['ignore'][key]))
            continue
        elif only is not None and key not in only:
            reason = 'not-a-call-of-this-symbol (spec only-list)'
        elif COMMENT_RX.match(c):
            reason = 'comment'
        elif IMPORT_RX[lang].match(c) and not q.get('no_auto_import', False):
            reason = 'import/re-export'
        elif not re.search(r'(?<![\w$])' + re.escape(name) + r'(?![\w$])', (STRING_RX if lang == 'ts' else DQ_STRING_RX).sub('""', c)):
            reason = 'string literal (name only inside quotes)'
        if reason is None:
            u = unit_of(root, f, ln, lang, enc_override.get(key))
            if u['file'] == q['file'] and u['enc_start'] == me['enc_start'] and u['enclosing'] == me['enclosing'] and me['enclosing'] != '<module>':
                ignored.append(dict(u, line=ln, reason='self-recursive call'))
                continue
            else:
                if key in q.get('alts', {}):
                    u['chain'] = list(u.get('chain', [u['enclosing']])) + list(q['alts'][key])
                k2 = (u['file'], u['enclosing_qual'], u['enc_start'])
                if k2 not in units:
                    units[k2] = dict(u, call_lines=[])
                units[k2]['call_lines'].append(ln)
                continue
        excluded.append({'file': f, 'line': ln, 'reason': reason, 'code': c[:160]})
    if only is not None:
        missing = [k for k in only if not any(f'{f}:{ln}' == k for f, ln, _ in hits)]
        if missing:
            raise SystemExit(f'{q["id"]}: only-list entries are not rg hits: {missing}')
    return sorted(units.values(), key=lambda u: (u['file'], u['enc_start'])), excluded, ignored, len(hits)

def main():
    ap = argparse.ArgumentParser(description='Build graph_<corpus>.jsonl from specs_<corpus>.py')
    ap.add_argument('corpora', nargs='+')
    ap.add_argument('--specs-dir', default=SPECS_DIR)
    ap.add_argument('--out-dir', default=OUT_DIR)
    ap.add_argument('--corpus-dir', action='append', default=[], metavar='NAME=PATH')
    a = ap.parse_args()
    dirs = dict(DEFAULT_CORPUS_DIRS)
    for it in a.corpus_dir:
        if '=' not in it:
            raise SystemExit(f'--corpus-dir wants NAME=PATH, got {it!r}')
        k, v = it.split('=', 1)
        dirs[k] = os.path.abspath(os.path.expanduser(v))
    for corpus in a.corpora:
        m = load_spec(corpus, a.specs_dir)
        if corpus not in dirs:
            raise SystemExit(f'no directory for corpus {corpus!r}: pass --corpus-dir {corpus}=PATH')
        root = dirs[corpus]
        commit = subprocess.run(['git', '-C', root, 'rev-parse', 'HEAD'], capture_output=True, text=True).stdout.strip()
        rows = []
        for q in m.QUERIES:
            row = {'id': q['id'], 'corpus': corpus, 'lang': m.LANG, 'commit': commit, 'worktree_overlay': m.OVERLAY,
                   'op': q['op'], 'symbol': q['symbol'], 'qualified': q.get('qualified', q['symbol']),
                   'file_hint': q['file'], 'def_line': q['line'], 'kind': q.get('kind', 'function'),
                   'category': q.get('category', ''), 'collision': q.get('collision', False),
                   'collides_with': q.get('collides_with', []), 'note': q.get('note', '')}
            if q['op'] in ('callers', 'impact'):
                units, excl, ign, nh = build_callers(root, m.LANG, q, q.get('defs', []))
                row['truth'] = units
                row['ignore_units'] = ign
                row['excluded_hits'] = excl
                row['rg_hits'] = nh
                row['call_sites'] = sum(len(u['call_lines']) for u in units)
            elif q['op'] == 'callees':
                row['truth'] = [{'file': t[0], 'line': t[1], 'enclosing': t[2].split('::')[-1], 'enclosing_qual': t[2]}
                                for t in q['callees']]
                row['excluded_calls'] = q.get('excluded_calls', [])
                if q.get('ignore'):   # callees `ignore` = [file, line, name] neither required nor penalized (added 2026-11-01)
                    row['ignore'] = [list(t) for t in q['ignore']]
            rows.append(row)
        os.makedirs(a.out_dir, exist_ok=True)
        out = os.path.join(a.out_dir, f'graph_{corpus}.jsonl')
        with open(out, 'w') as fh:
            for r in rows:
                fh.write(json.dumps(r, ensure_ascii=False) + '\n')
        print(f'{corpus}: {len(rows)} queries -> {out}')
        for r in rows:
            if r['op'] in ('callers', 'impact'):
                print(f"  {r['id']}: {len(r['truth'])} units / {r['call_sites']} call sites; excluded {len(r['excluded_hits'])} of {r['rg_hits']} hits")
                for u in r['truth']:
                    print(f"      + {u['file']}:{u['call_lines']} in {u['enclosing_qual']} [{u['enc_start']}-{u['enc_end']}]")
                for e in r['ignore_units']:
                    print(f"      ~ {e['file']}:{e['line']} ignored: {e['reason']} ({e['enclosing_qual']})")
                for e in r['excluded_hits']:
                    print(f"      - {e['file']}:{e['line']} {e['reason']} | {e['code'][:90]}")
            else:
                print(f"  {r['id']}: {len(r['truth'])} callees")

if __name__ == '__main__':
    main()
