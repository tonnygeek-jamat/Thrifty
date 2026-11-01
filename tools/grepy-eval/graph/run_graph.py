#!/usr/bin/env python3
"""Tool-agnostic GRAPH benchmark for Grepy: callers / callees / impact (+ node output size).

Dataset B: datasets/graph_<corpus>.jsonl (built by truth/build_truth.py from truth/specs_<corpus>.py; every
`rg -w` hit of every name was classified by reading the code; excluded hits are listed with reasons).
`howto` prints the dataset schema, the scoring rules and how to add an adapter for a new tool.

Usage (python3 stdlib only; run with -I):
  python3 -I run_graph.py run --tool codegraph --corpus oxi-gui [--corpus-dir DIR] [--dataset FILE]
                          [--ops callers,callees,impact,node] [--variants hinted,bare,qualified] [--repeat 3]
                          [--ids SUBSTR,...] [--timeout S] [--out results/<tool>_<corpus>.json]
  python3 -I run_graph.py report results/a.json [results/b.json ...]      # markdown tables, one block per file
  python3 -I run_graph.py compare results/a.json results/b.json            # per-query side-by-side F1
  python3 -I run_graph.py adapters                                         # list adapters
  python3 -I run_graph.py howto                                            # how to add an adapter

Corpus dirs: --corpus-dir, else thrifty = the Thrifty checkout that holds this file and oxi-gui = an oxi-gui checkout
next to it. The truth was built on oxi-gui f5d49ee0 (+ working-tree overlay) and Thrifty 3551cbd: run on a checkout of
those commits (every row carries `commit`). Tool state (caches, isolated HOME) goes under $GREPY_EVAL_WORK
(default: work/ next to this file).

Variants (how the query is phrased; the same truth scores all of them):
  hinted    query = bare name, file_hint = definition file   (Grepy: {"graph_op":..,"query":"name","path":"file"})
  bare      query = bare name, no file                       (Grepy: {"graph_op":..,"query":"name"})  <- typical model call
  qualified query = "Type::name" / "Type.name" / "module::name" (last two segments of the dataset's `qualified`), no file;
            only for rows whose qualified name has a qualifier.
"""
import glob, importlib.util, json, math, os, re, shlex, statistics, subprocess, sys, time

HERE = os.path.dirname(os.path.abspath(__file__))
THRIFTY_ROOT = os.path.dirname(os.path.dirname(os.path.dirname(HERE)))   # tools/grepy-eval/graph -> repo root
DATASETS = os.path.join(HERE, 'datasets')
RESULTS = os.path.join(HERE, 'results')
DEFAULT_CORPUS_DIRS = {'thrifty': THRIFTY_ROOT, 'oxi-gui': os.path.join(os.path.dirname(THRIFTY_ROOT), 'oxi-gui')}
NON_CALL_RELS = {'imports', 'import', 'exports', 'type', 'contains', 'extends', 'implements', 'references', 'type_of'}
NODE_LIKE_FILE = ('file', 'module', 'component')


class Item(dict):
    """One predicted caller (callers/impact) or callee (callees).
    file: path relative to the corpus root (absolute paths under the root are relativized);
    line: the predicted symbol's definition line (or the call line); name: its name ("A::b", "A.b", "b" all match "b");
    kind: function/method/file/module/...; rel: calls/imports/references/... (optional); lines: call lines (optional,
    diagnostics only)."""
    def __init__(self, file, line=None, name=None, kind=None, rel=None, lines=None):
        super().__init__(file=file, line=line, name=name, kind=kind, rel=rel, lines=lines or [])


class Answer(dict):
    def __init__(self, items=None, model_text='', latency_s=None, cmd='', ok=True, error='', ambiguous=None, extra=None):
        super().__init__(items=items or [], model_text=model_text, latency_s=latency_s, cmd=cmd, ok=ok, error=error,
                         ambiguous=ambiguous, extra=extra or {})


class Run:
    def __init__(self, out, err, rc, secs):
        self.out, self.err, self.rc, self.secs = out, err, rc, secs


class Ctx:
    def __init__(self, corpus_dir, env, timeout=120, corpus=None):
        self.corpus_dir, self.env, self.timeout, self.corpus = corpus_dir, env, timeout, corpus

    def run(self, cmd, timeout=None):
        """Run a shell command string with /bin/sh -c (as Thrifty does) in the corpus dir; never raises."""
        t0 = time.perf_counter()
        try:
            p = subprocess.run(['/bin/sh', '-c', cmd], cwd=self.corpus_dir, env=self.env, capture_output=True,
                               stdin=subprocess.DEVNULL, timeout=timeout or self.timeout)
            out, err, rc = p.stdout.decode('utf-8', 'replace'), p.stderr.decode('utf-8', 'replace'), p.returncode
        except subprocess.TimeoutExpired as e:
            out = (e.stdout or b'').decode('utf-8', 'replace'); err = 'TIMEOUT'; rc = -9
        return Run(out, err, rc, time.perf_counter() - t0)


class Adapter:
    """Subclass and implement the ops the tool supports; unimplemented ops are reported as 'unsupported'."""
    name = None
    extra_env = {}

    def version(self, ctx):
        return '?'

    def callers(self, q, ctx):
        raise NotImplementedError

    def callees(self, q, ctx):
        raise NotImplementedError

    def impact(self, q, ctx):
        raise NotImplementedError

    def node(self, q, ctx):
        raise NotImplementedError


# ---------------------------------------------------------------------------------------------------------------
# codegraph adapter: the same invocation Grepy uses (src/miniswe/grepy.zig buildCommand .graph):
#   codegraph <op> [--file '<path>'] [--limit N] [--] '<query>'   (env: user env + DO_NOT_TRACK=1)
# The model-facing text is that command; the --json variant of the same command is parsed for scoring.
# impact: scored on `--depth 1 --json` (what edit_radius runs); the model-facing text of Grepy `graph impact` has no
# --depth (codegraph default 2), so model_text/latency are measured on that one and the depth-1 text size is in extra.
class Codegraph(Adapter):
    name = 'codegraph'
    extra_env = {'DO_NOT_TRACK': '1'}

    def version(self, ctx):
        return ctx.run('codegraph --version').out.strip()

    @staticmethod
    def _q(s):
        return shlex.quote(s)

    def _cmd(self, op, q, extra='', json_=False):
        c = f'codegraph {op}'
        if q.get('file_hint'):
            c += ' --file ' + self._q(q['file_hint'])
        if extra:
            c += ' ' + extra
        if json_:
            c += ' --json'
        if q['query'].startswith('-'):
            c += ' --'
        return c + ' ' + self._q(q['query'])

    @staticmethod
    def _parse(r):
        if r.rc != 0 or r.err == 'TIMEOUT':
            return None, (r.err.strip() or r.out.strip())[:200] or f'rc={r.rc}'
        try:
            return json.loads(r.out), ''
        except Exception:
            if 'not found' in r.out[:300]:
                return None, 'symbol not found: ' + r.out.strip()[:120]
            return None, 'unparsable JSON: ' + r.out.strip()[:160]

    @staticmethod
    def _items(d, key):
        items = []
        defs = d.get('definitions')
        groups = defs if defs else [d]
        for g in groups:
            lines_of = {}
            for e in g.get('edges') or []:
                other = e.get('source') if key == 'callers' else e.get('target')
                if e.get('line') is not None:
                    lines_of.setdefault(other, []).append(e.get('line'))
            for c in g.get(key) or []:
                rels = c.get('relationships') or []
                items.append(Item(c.get('filePath'), c.get('startLine'), c.get('name'), c.get('kind'),
                                  'calls' if 'calls' in rels else (rels[0] if rels else None), lines_of.get(c.get('id'))))
        return items

    @staticmethod
    def _impact_items(d):
        items = []
        for x in d.get('definitions') or [d]:
            roots = set(x.get('roots') or [])
            rel_of, lines_of = {}, {}
            for e in x.get('edges') or []:
                rel_of.setdefault(e.get('source'), set()).add(e.get('kind'))
                if e.get('line') is not None:
                    lines_of.setdefault(e.get('source'), []).append(e.get('line'))
            for n in x.get('affected') or []:
                if n.get('id') in roots:
                    continue
                rels = rel_of.get(n.get('id'), set())
                rel = 'calls' if 'calls' in rels else (sorted(rels)[0] if rels else None)
                items.append(Item(n.get('filePath'), n.get('startLine'), n.get('name'), n.get('kind'), rel, lines_of.get(n.get('id'))))
        return items

    def _answer(self, op, q, ctx, key, text_extra='', json_extra=''):
        text_cmd = self._cmd(op, q, text_extra)
        rt = ctx.run(text_cmd)
        rj = ctx.run(self._cmd(op, q, json_extra, json_=True))
        d, err = self._parse(rj)
        if d is None:
            return Answer(model_text=rt.out + rt.err, latency_s=rt.secs, cmd=text_cmd, ok=False, error=err,
                          extra={'parse_secs': rj.secs, 'text_rc': rt.rc})
        items = self._impact_items(d) if key == 'affected' else self._items(d, key)
        targets = d.get('targets') or []
        amb = bool(d.get('ambiguous')) or len(targets) > 1
        ok = rt.rc == 0 and bool(targets)
        err = '' if ok else (rt.err.strip()[:200] or ('symbol not found' if not targets else f'rc={rt.rc}'))
        return Answer(items=items, model_text=rt.out, latency_s=rt.secs, cmd=text_cmd, ok=ok, error=err, ambiguous=amb,
                      extra={'parse_secs': rj.secs, 'targets': len(targets), 'filteredOut': d.get('filteredOut'),
                             'truncated': any(x.get('truncated') for x in d.get('definitions') or []), 'text_rc': rt.rc})

    def callers(self, q, ctx):
        return self._answer('callers', q, ctx, 'callers')

    def callees(self, q, ctx):
        return self._answer('callees', q, ctx, 'callees')

    def impact(self, q, ctx):
        a = self._answer('impact', q, ctx, 'affected', text_extra='', json_extra='--depth 1')
        r1 = ctx.run(self._cmd('impact', q, '--depth 1'))   # edit_radius-like depth-1 text size
        a['extra']['text_depth1_bytes'] = len(r1.out.encode())
        a['extra']['text_depth1_secs'] = r1.secs
        return a

    def node(self, q, ctx):
        cmd = self._cmd('node', q)
        r = ctx.run(cmd)
        ok = r.rc == 0 and bool(r.out.strip()) and 'not found' not in r.out[:200].lower()
        return Answer(model_text=r.out, latency_s=r.secs, cmd=cmd, ok=ok, error='' if ok else (r.err.strip() or r.out.strip())[:200])


ADAPTERS = {Codegraph.name: Codegraph}


_PLUGINS_LOADED = []


def _load_plugin_adapters():
    """Every adapters_*.py next to this file is imported with Adapter/Answer/Item/Run injected; each Adapter subclass
    with a `name` is registered."""
    if _PLUGINS_LOADED:
        return
    _PLUGINS_LOADED.append(True)
    for p in sorted(glob.glob(os.path.join(HERE, 'adapters_*.py'))):
        spec = importlib.util.spec_from_file_location(os.path.basename(p)[:-3], p)
        m = importlib.util.module_from_spec(spec)
        m.__dict__.update(Adapter=Adapter, Answer=Answer, Item=Item, Run=Run)
        spec.loader.exec_module(m)
        for v in vars(m).values():
            if isinstance(v, type) and issubclass(v, Adapter) and v is not Adapter and getattr(v, 'name', None):
                ADAPTERS[v.name] = v


# ---------------------------------------------------------------------------------------------------------------
def last_seg(n):
    if not n:
        return ''
    n = re.sub(r'\(.*$', '', str(n))
    return re.split(r'::|\.|#|/', n)[-1].strip()


def qualified_query(r):
    """'theme::catalog::parse_hex_color' -> 'catalog::parse_hex_color'; 'A.b' -> 'A.b'; None if no usable qualifier."""
    qn = r.get('qualified') or ''
    if not qn or qn == r['symbol'] or ' ' in qn or '/' in qn:
        return None
    sep = '::' if '::' in qn else '.'
    parts = qn.split(sep)
    if len(parts) < 2 or parts[-1] != r['symbol']:
        return None
    return sep.join(parts[-2:])


def norm_file(f, root):
    if not f:
        return f
    f = str(f)
    if os.path.isabs(f):
        try:
            f = os.path.relpath(f, root)
        except ValueError:
            pass
    return f[2:] if f.startswith('./') else f


def is_self(it, q, root):
    return norm_file(it['file'], root) == q['file_hint_true'] and last_seg(it.get('name')) == q['symbol']


def unit_match(it, u, root):
    f = norm_file(it['file'], root)
    if f != u['file']:
        return False
    names = {u['enclosing']} | set(u.get('chain') or []) | {last_seg(u.get('enclosing_qual'))}
    nm = last_seg(it.get('name'))
    ln = it.get('line')
    if u['enclosing'] == '<module>':
        base = os.path.basename(u['file'])
        stem = base.split('.')[0]
        if (it.get('kind') in NODE_LIKE_FILE) or nm in ('<module>', base, stem) or nm in names - {'<module>'}:
            return True
        return ln is not None and any(abs(ln - c) <= 1 for c in u.get('call_lines', []))
    if nm and nm in names:
        return True
    return ln is not None and u['enc_start'] - 1 <= ln <= u['enc_end'] + 1


def _fp_record(it):
    return {k: it.get(k) for k in ('file', 'line', 'name', 'kind', 'rel')}


def score_units(items, q, root):
    truth = q['truth']
    ign = q.get('ignore_units') or []
    matched = [False] * len(truth)
    tp = fp = dup = dropped = fp_noncall = 0
    fps = []
    for it in items:
        if is_self(it, q, root) or any(unit_match(it, u, root) for u in ign):
            dropped += 1
            continue
        hit = [i for i, u in enumerate(truth) if unit_match(it, u, root)]
        if hit:
            free = [i for i in hit if not matched[i]]
            if free:
                matched[free[0]] = True; tp += 1
            else:
                dup += 1
        else:
            fp += 1
            fp_noncall += 1 if ((it.get('rel') in NON_CALL_RELS) or it.get('kind') in NODE_LIKE_FILE) else 0
            fps.append(_fp_record(it))
    fn_units = [{'file': u['file'], 'enclosing': u['enclosing_qual'], 'call_lines': u.get('call_lines')} for u, m in zip(truth, matched) if not m]
    return dict(tp=tp, fp=fp, fn=len(fn_units), dup=dup, dropped=dropped, fp_noncall=fp_noncall, fp_items=fps, fn_items=fn_units)


def score_callees(items, q, root):
    truth = q['truth']
    ign = [{'file': t[0], 'enclosing_qual': t[2]} for t in (q.get('ignore') or [])]
    matched = [False] * len(truth)
    tp = fp = dup = dropped = fp_noncall = 0
    fps = []

    def m(it, t):
        if last_seg(it.get('name')) != last_seg(t['enclosing_qual']):
            return False
        f = norm_file(it.get('file'), root)
        return (not f) or f == t['file']

    for it in items:
        if last_seg(it.get('name')) == q['symbol'] and norm_file(it.get('file'), root) == q['file_hint_true']:
            dropped += 1; continue   # self-recursion
        if any(m(it, t) for t in ign):
            dropped += 1; continue
        hit = [i for i, t in enumerate(truth) if m(it, t)]
        if hit:
            free = [i for i in hit if not matched[i]]
            if free:
                matched[free[0]] = True; tp += 1
            else:
                dup += 1
        else:
            fp += 1
            nc = (it.get('rel') in NON_CALL_RELS) or it.get('kind') not in (None, 'function', 'method', 'constructor', 'component')
            fp_noncall += 1 if nc else 0
            fps.append(_fp_record(it))
    fn_items = [t['enclosing_qual'] + ' @ ' + t['file'] for t, mm in zip(truth, matched) if not mm]
    return dict(tp=tp, fp=fp, fn=len(fn_items), dup=dup, dropped=dropped, fp_noncall=fp_noncall, fp_items=fps, fn_items=fn_items)


def prf(tp, fp, fn):
    p = tp / (tp + fp) if tp + fp else (None if fn else 1.0)
    r = tp / (tp + fn) if tp + fn else 1.0
    f1 = (2 * p * r / (p + r)) if p and r else 0.0
    return p, r, f1


def pct(xs, p):
    xs = sorted(x for x in xs if x is not None)
    if not xs:
        return None
    k = (len(xs) - 1) * p / 100.0
    lo, hi = math.floor(k), math.ceil(k)
    return xs[lo] + (xs[hi] - xs[lo]) * (k - lo)


def load_dataset(corpus, path=None):
    with open(path or os.path.join(DATASETS, f'graph_{corpus}.jsonl')) as fh:
        return [json.loads(l) for l in fh if l.strip()]


def default_corpus_dir(corpus):
    if corpus not in DEFAULT_CORPUS_DIRS:
        raise SystemExit(f'no default directory for corpus {corpus!r}: pass --corpus-dir')
    return DEFAULT_CORPUS_DIRS[corpus]


def _variants(r, wanted):
    out = []
    if 'hinted' in wanted:
        out.append(('hinted', r['symbol'], r['file_hint']))
    if 'bare' in wanted:
        out.append(('bare', r['symbol'], None))
    if 'qualified' in wanted:
        qq = qualified_query(r)
        if qq:
            out.append(('qualified', qq, None))
    return out


def run(args):
    _load_plugin_adapters()
    ad = ADAPTERS[args.tool]()
    corpus_dir = os.path.abspath(os.path.expanduser(args.corpus_dir or default_corpus_dir(args.corpus)))
    if not os.path.isdir(corpus_dir):
        raise SystemExit(f'corpus dir not found: {corpus_dir} (pass --corpus-dir)')
    env = dict(os.environ); env.update(ad.extra_env)
    ctx = Ctx(corpus_dir, env, timeout=args.timeout, corpus=args.corpus)
    rows = load_dataset(args.corpus, args.dataset)
    ops = args.ops.split(',')
    wanted = args.variants.split(',')
    if args.ids:
        keys = args.ids.split(',')
        rows = [r for r in rows if any(k in r['id'] for k in keys)]
    out = args.out or os.path.join(RESULTS, f'{ad.name}_{args.corpus}.json')
    os.makedirs(os.path.dirname(os.path.abspath(out)), exist_ok=True)
    partial = open(out + '.partial.jsonl', 'w')   # one line per query, flushed: survives a crash
    res = {'tool': ad.name, 'version': ad.version(ctx), 'corpus': args.corpus, 'corpus_dir': corpus_dir,
           'commit': rows[0]['commit'] if rows else None, 'started': time.strftime('%Y-%m-%d %H:%M:%S'),
           'loadavg_start': os.getloadavg(), 'repeat': args.repeat, 'variants': wanted, 'queries': [], 'node': []}
    for r in rows:
        if r['op'] not in ops:
            continue
        for vname, query, hint in _variants(r, wanted):
            q = dict(r, query=query, file_hint=hint, file_hint_true=r['file_hint'], variant=vname)
            fn = getattr(ad, r['op'])
            lat = []
            try:
                a = fn(q, ctx)
                lat.append(a['latency_s'])
                for _ in range(max(0, args.repeat - 1)):
                    lat.append(fn(q, ctx)['latency_s'])
            except NotImplementedError:
                row = {'id': r['id'], 'op': r['op'], 'variant': vname, 'unsupported': True}
                res['queries'].append(row); partial.write(json.dumps(row) + '\n'); partial.flush(); continue
            except Exception as e:  # adapter bug -> failure
                a = Answer(ok=False, error=f'adapter exception: {e!r}'[:200])
            sc = score_units(a['items'], q, corpus_dir) if r['op'] in ('callers', 'impact') else score_callees(a['items'], q, corpus_dir)
            p, rc, f1 = prf(sc['tp'], sc['fp'], sc['fn'])
            pc, _, _ = prf(sc['tp'], sc['fp'] - sc['fp_noncall'], sc['fn'])
            mb = len((a['model_text'] or '').encode())
            row = {'id': r['id'], 'op': r['op'], 'variant': vname, 'query': query, 'collision': r.get('collision', False),
                   'category': r.get('category'), 'truth_n': len(r['truth']), 'n_items': len(a['items']),
                   **{k: sc[k] for k in ('tp', 'fp', 'fn', 'dup', 'dropped', 'fp_noncall')},
                   'precision': p, 'precision_calls_only': pc, 'recall': rc, 'f1': f1, 'ok': a['ok'], 'error': a['error'],
                   'ambiguous': a['ambiguous'], 'latency_s': lat, 'model_bytes': mb, 'model_tokens': math.ceil(mb / 4),
                   'cmd': a['cmd'], 'extra': a['extra'], 'fp_items': sc['fp_items'], 'fn_items': sc['fn_items']}
            res['queries'].append(row); partial.write(json.dumps(row) + '\n'); partial.flush()
            print(f"{r['id']:<62} {vname:<9} P={'-' if p is None else f'{p:.2f}'} R={rc:.2f} F1={f1:.2f} tp={sc['tp']} fp={sc['fp']}({sc['fp_noncall']} nc) "
                  f"fn={sc['fn']} {mb}B {statistics.median(lat) if lat else 0:.2f}s{'' if a['ok'] else ' FAIL: ' + a['error'][:70]}", flush=True)
    if 'node' in ops:
        seen = set()
        for r in rows:
            for vname, query, hint in _variants(r, [v for v in wanted if v in ('hinted', 'bare')]):
                key = (query, hint, r['file_hint'])
                if key in seen:
                    continue
                seen.add(key)
                q = dict(r, query=query, file_hint=hint, file_hint_true=r['file_hint'], variant=vname)
                try:
                    a = ad.node(q, ctx)
                except NotImplementedError:
                    break
                txt = a['model_text'] or ''
                mb = len(txt.encode())
                has_def = (r['symbol'] in txt) and (f"{r['file_hint']}:{r['def_line']}" in txt or re.search(rf'^\s*{r["def_line"]}\t', txt, re.M) is not None
                                                    # cbm get_code_snippet prints 'file_path: <abs path>' + 'start_line: N'
                                                    or (re.search(rf'^file_path: .*{re.escape(r["file_hint"])}\s*$', txt, re.M) is not None
                                                        and re.search(rf'^start_line: {r["def_line"]}\s*$', txt, re.M) is not None))
                row = {'id': r['id'], 'symbol': r['symbol'], 'file': r['file_hint'], 'variant': vname, 'ok': a['ok'], 'error': a['error'],
                       'bytes': mb, 'tokens': math.ceil(mb / 4), 'lines': txt.count('\n'), 'latency_s': a['latency_s'], 'cmd': a['cmd'],
                       'shows_this_definition': bool(has_def), 'collision': r.get('collision', False)}
                res['node'].append(row); partial.write(json.dumps(dict(row, kind='node')) + '\n'); partial.flush()
                print(f"node {vname:<7} {r['symbol']:<32} {r['file_hint'][-45:]:<45} {mb}B {a['latency_s']:.2f}s "
                      f"{'ok' if a['ok'] else 'FAIL ' + a['error'][:60]} def={'y' if has_def else 'n'}", flush=True)
    res['loadavg_end'] = os.getloadavg()
    res['finished'] = time.strftime('%Y-%m-%d %H:%M:%S')
    with open(out, 'w') as fh:
        json.dump(res, fh, indent=1)
    partial.close()
    print('wrote', out)


def summarize(res):
    by = {}
    for q in res['queries']:
        if q.get('unsupported'):
            d = by.setdefault((q['op'], q['variant']), {'unsupported': 0})
            if isinstance(d, dict):
                d['unsupported'] += 1
            continue
        by.setdefault((q['op'], q['variant']), [])
        if isinstance(by[(q['op'], q['variant'])], list):
            by[(q['op'], q['variant'])].append(q)
    out = {}
    for k, qs in by.items():
        if isinstance(qs, dict):
            out[k] = qs; continue
        tp = sum(q['tp'] for q in qs); fp = sum(q['fp'] for q in qs); fn = sum(q['fn'] for q in qs); fpn = sum(q['fp_noncall'] for q in qs)
        p, r, f1 = prf(tp, fp, fn)
        pc, _, f1c = prf(tp, fp - fpn, fn)
        lats = [statistics.median(q['latency_s']) for q in qs if q['latency_s']]
        out[k] = dict(n=len(qs), tp=tp, fp=fp, fn=fn, fp_noncall=fpn, P=p, R=r, F1=f1, P_calls=pc, F1_calls=f1c,
                      macroF1=statistics.mean(q['f1'] for q in qs), lat_p50=pct(lats, 50), lat_p95=pct(lats, 95),
                      bytes_p50=pct([q['model_bytes'] for q in qs], 50), bytes_p95=pct([q['model_bytes'] for q in qs], 95),
                      tok_mean=statistics.mean(q['model_tokens'] for q in qs), failures=sum(1 for q in qs if not q['ok']),
                      zero_recall=sum(1 for q in qs if q['recall'] == 0), ambiguous=sum(1 for q in qs if q.get('ambiguous')),
                      perfect=sum(1 for q in qs if q['f1'] >= 0.999))
    return out


def fmt(x, d=2):
    return '-' if x is None else (f'{x:.{d}f}' if isinstance(x, float) else str(x))


def report(paths):
    for p in paths:
        res = json.load(open(p))
        s = summarize(res)
        print(f"\n### {res['tool']} {res['version']} on {res['corpus']} (commit {str(res['commit'])[:8]}; {res['started']} -> {res['finished']}; "
              f"loadavg start {res['loadavg_start'][0]:.1f}; repeat={res['repeat']})\n")
        print('| op | variant | n | TP | FP (non-call) | FN | P | P calls-only | R | F1 | macro F1 | F1=1 | R=0 | lat p50 s | lat p95 s | bytes p50 | bytes p95 | tok mean | fail | ambiguous |')
        print('|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|')
        order = {'hinted': 0, 'bare': 1, 'qualified': 2}
        for (op, var), v in sorted(s.items(), key=lambda kv: (kv[0][0], order.get(kv[0][1], 9))):
            if 'n' not in v:
                print(f'| {op} | {var} | unsupported x{v["unsupported"]} |' + ' |' * 17); continue
            print(f"| {op} | {var} | {v['n']} | {v['tp']} | {v['fp']} ({v['fp_noncall']}) | {v['fn']} | {fmt(v['P'])} | {fmt(v['P_calls'])} | {fmt(v['R'])} | "
                  f"{fmt(v['F1'])} | {fmt(v['macroF1'])} | {v['perfect']} | {v['zero_recall']} | {fmt(v['lat_p50'])} | {fmt(v['lat_p95'])} | {fmt(v['bytes_p50'], 0)} | "
                  f"{fmt(v['bytes_p95'], 0)} | {fmt(v['tok_mean'], 0)} | {v['failures']} | {v['ambiguous']} |")
        col = {}
        for q in res['queries']:
            if q.get('collision') and not q.get('unsupported'):
                col.setdefault((q['id']), {})[q['variant']] = q
        if col:
            hb = [v for v in col.values() if 'bare' in v and 'hinted' in v]
            need = sum(1 for v in hb if v['bare']['f1'] < v['hinted']['f1'] - 1e-9)
            amb = sum(1 for v in hb if v['bare'].get('ambiguous'))
            qv = [v for v in col.values() if 'qualified' in v and 'hinted' in v and v['hinted']['f1'] > 0]
            qok = sum(1 for v in qv if v['qualified']['f1'] >= v['hinted']['f1'] - 1e-9)
            print(f"\nsame-name collisions: {len(col)} queries; bare (no path) F1 < hinted F1 in {need} of {len(hb)}; tool flagged the "
                  f"ambiguity in the bare answer in {amb} of {len(hb)}; qualified query (Type::name) as good as hinted in {qok} of {len(qv)} (rows with hinted F1 > 0)")
        if res.get('node'):
            for var in ('hinted', 'bare'):
                ns = [n for n in res['node'] if n['variant'] == var]
                if not ns:
                    continue
                nb = [n['bytes'] for n in ns]
                print(f"node ({var}): {len(ns)} symbols, ok {sum(1 for n in ns if n['ok'])}, shows this definition {sum(1 for n in ns if n['shows_this_definition'])}, "
                      f"bytes p50 {fmt(pct(nb, 50), 0)} p95 {fmt(pct(nb, 95), 0)} max {max(nb)}, tokens mean {statistics.mean(n['tokens'] for n in ns):.0f}, "
                      f"latency p50 {fmt(pct([n['latency_s'] for n in ns], 50))} s")


def compare(paths):
    rs = [json.load(open(p)) for p in paths]
    keys = []
    for r in rs:
        for q in r['queries']:
            k = (q['id'], q['variant'])
            if k not in keys:
                keys.append(k)
    print('| query | variant | ' + ' | '.join(f"{r['tool']} F1 (tp/fp/fn)" for r in rs) + ' |')
    print('|---|---|' + '---|' * len(rs))
    for k in keys:
        cells = []
        for r in rs:
            q = next((x for x in r['queries'] if (x['id'], x['variant']) == k), None)
            cells.append('-' if q is None else ('unsupported' if q.get('unsupported') else f"{q['f1']:.2f} ({q['tp']}/{q['fp']}/{q['fn']}){'' if q['ok'] else ' FAIL'}"))
        print(f'| {k[0]} | {k[1]} | ' + ' | '.join(cells) + ' |')


HOWTO = """Grepy graph benchmark (Dataset B) -- run_graph.py

Tool-agnostic benchmark for the `graph` side of Grepy: callers, callees, impact (depth 1) and the size of node (what
the model reads to understand one function). The truth was built by hand (every `rg -n -w <name>` hit classified by
reading the code), so any tool is scored against the same sets.

FILES
  datasets/graph_<corpus>.jsonl   the dataset, one query per line (schema below)
  truth/specs_<corpus>.py         the hand classification: symbol, definition, manual exclusions with reasons
  truth/build_truth.py            rebuilds datasets/graph_<corpus>.jsonl from the spec + `rg -w` on the corpus
  truth/spans.py                  approximate function spans (Rust/Zig brace tracking, TS/Vue) for the enclosing fn
  truth/hits.py, candidates.py    print every `rg -w` hit of a name / list names worth adding
  truth/canon.py a.jsonl b.jsonl  order-insensitive comparison of two dataset builds
  adapters_<tool>.py              plugin adapters (codegraph itself lives in run_graph.py)
  fixtures/                       a small results file: `report` / `compare` run offline on it

DATASET ROW
  id, corpus, lang (rust|ts|zig), commit, worktree_overlay, op (callers|callees|impact), symbol (bare name),
  qualified (e.g. OxiApp::finish_assistant_stream), file_hint (definition file, relative), def_line, kind, category,
  collision (another symbol has the same name), collides_with, note.
  callers/impact: truth = caller units {file, enclosing, enclosing_qual, enc_start, enc_end, chain, call_lines} (one per
    enclosing function; file-scope calls get enclosing "<module>"; impact = the same depth-1 units);
    ignore_units (neither required nor penalized), excluded_hits (every other rg hit with its reason), rg_hits, call_sites.
  callees: truth = {file, line, enclosing, enclosing_qual} project-internal callees; excluded_calls (std/external, not
    in the truth: a tool that lists them pays FP); ignore = [file, line, name] neither required nor penalized.

VARIANTS (how the query is phrased; the same truth scores all of them)
  hinted     bare name + path = definition file   {"graph_op":"callers","query":"name","path":"file"}
  bare       bare name, no path                   {"graph_op":"callers","query":"name"}   <- the usual model call
  qualified  last two segments of `qualified` (Type::name, Type.name, module::name), no path; only rows with a qualifier

SCORING
  callers/impact: an item matches a truth unit when the file is equal and either its name (last segment of A::b / A.b /
  b) equals the unit's enclosing name (or a name in chain), or its line lies inside the unit's span +-1. <module> units
  need a file/module/component node of that file, a file-like name, or a call line +-1. Each unit counts once (more hits
  are dup); the queried symbol itself and ignore_units matches are dropped; unmatched items are FP (non-call relations
  and file nodes also counted in fp_noncall -> "P calls-only"); unmatched units are FN.
  callees: last name segment equal and file equal (or no file given). Self-recursion and ignore entries are dropped.
  Per query P / R / F1 (P is - when the tool returned nothing and something was expected). Per op and variant: micro
  P/R/F1, macro F1, F1=1 and R=0 counts, latency p50/p95 of the model-facing call, model-facing bytes and tokens
  (bytes/4), failures, ambiguous answers. node: bytes/tokens/lines, latency, whether it shows this definition.

LIMITATIONS
  Truth candidates are the `rg -w <name>` hits, so a call that never spells the name (aliased import) would be missing;
  text search (rg-exact) has recall 1.00 by construction: compare tools on precision, bytes and F1. The bare variant
  scores the union of everything the tool returned. Latency is a fresh process per query: record the load
  (loadavg_start in every results file).

HOW TO ADD AN ADAPTER
  1. Index first, outside the runner (the runner never builds or refreshes an index). Build it on a copy of the corpus
     at the dataset's commit (truth paths are relative to the corpus root, so any copy works with --corpus-dir), with
     DO_NOT_TRACK=1 and any daemon/home dir under $GREPY_EVAL_WORK. Keep the index command and its time/RSS.
  2. Create adapters_<tool>.py next to run_graph.py. It is imported automatically with Adapter, Answer, Item and Run
     injected (no import needed); every Adapter subclass with a `name` is registered (`run_graph.py adapters`).

       import json, shlex

       class FooAdapter(Adapter):
           name = 'foo'                                   # --tool foo
           extra_env = {'DO_NOT_TRACK': '1'}              # merged into os.environ for every command

           def version(self, ctx):
               return ctx.run('foo --version').out.strip()

           def callers(self, q, ctx):
               # q['query']      what the model would send (bare name, or 'Type::name' in the qualified variant)
               # q['file_hint']  definition file (relative) in the hinted variant, None otherwise
               # also q['symbol'], q['qualified'], q['kind'], q['def_line'], q['variant'], q['file_hint_true']
               path = f" --file {shlex.quote(q['file_hint'])}" if q['file_hint'] else ''
               text_cmd = f"foo callers{path} {shlex.quote(q['query'])}"   # what Grepy would run, the model reads
               rt = ctx.run(text_cmd)                                       # Run(out, err, rc, secs); cwd = corpus
               rj = ctx.run(text_cmd + ' --json')                           # parseable twin, if the tool has one
               if rj.rc != 0:
                   return Answer(model_text=rt.out + rt.err, latency_s=rt.secs, cmd=text_cmd, ok=False,
                                 error=rj.err[:200])
               d = json.loads(rj.out)
               items = [Item(c['file'], c.get('line'), c.get('name'), c.get('kind'), c.get('rel')) for c in d['callers']]
               return Answer(items=items, model_text=rt.out, latency_s=rt.secs, cmd=text_cmd, ok=(rt.rc == 0),
                             ambiguous=len(d.get('definitions', [])) > 1, extra={'parse_secs': rj.secs})

           def callees(self, q, ctx): ...   # same shape; items = the callees (their definition file/line/name)
           def impact(self, q, ctx): ...    # depth-1 dependents; items = affected symbols (drop the root)
           def node(self, q, ctx): ...      # optional: Answer(model_text=<what the model reads>, latency_s, cmd, ok)

     Answer rules: items = one Item(file, line, name, kind, rel) per predicted caller/callee (file relative to the
     corpus root; absolute paths under the root are relativized); do not filter the tool's answer to help it.
     model_text = the exact model-facing text (bytes/tokens are measured on it). latency_s = wall time of the
     model-facing command (cold start included; add a second adapter for a daemon mode). ok=False + error on tool
     error, timeout, symbol not found or empty index; ambiguous=True when the tool said there are several definitions.
     Ops the tool cannot do: leave them unimplemented (reported as unsupported, not as failures).
  3. Run and compare:
       python3 -I run_graph.py run --tool foo --corpus oxi-gui --corpus-dir /path/to/oxi-gui-copy
       python3 -I run_graph.py report results/codegraph_oxi-gui.json results/foo_oxi-gui.json
       python3 -I run_graph.py compare results/codegraph_oxi-gui.json results/foo_oxi-gui.json
  Worked example: adapters_rg.py (--tool rg-exact, run it with --variants bare).

CODEGRAPH ADAPTER (built in)
  Same invocation as Grepy (src/miniswe/grepy.zig buildCommand, graph branch): codegraph <op> [--file '<path>']
  [--limit N] [--] '<query>', plus --json of the same command for parsing. impact is scored on --depth 1 --json (what
  edit_radius runs); model_text is Grepy's `graph impact` text (codegraph default depth 2); the depth-1 text size is
  extra.text_depth1_bytes. A symbol codegraph does not know prints `Symbol "x" not found` (rc 0): reported as a failure.
"""


def main():
    import argparse
    ap = argparse.ArgumentParser(description=__doc__.split('\n')[0])
    sub = ap.add_subparsers(dest='cmd')
    r = sub.add_parser('run')
    r.add_argument('--tool', required=True); r.add_argument('--corpus', required=True); r.add_argument('--corpus-dir')
    r.add_argument('--dataset', help='dataset jsonl (default: datasets/graph_<corpus>.jsonl)')
    r.add_argument('--ops', default='callers,callees,impact,node'); r.add_argument('--repeat', type=int, default=3)
    r.add_argument('--variants', default='hinted,bare,qualified')
    r.add_argument('--ids'); r.add_argument('--out'); r.add_argument('--timeout', type=int, default=120)
    rp = sub.add_parser('report'); rp.add_argument('paths', nargs='+')
    cp = sub.add_parser('compare'); cp.add_argument('paths', nargs='+')
    sub.add_parser('adapters'); sub.add_parser('howto')
    a = ap.parse_args()
    if a.cmd == 'run':
        _load_plugin_adapters()
        if a.tool not in ADAPTERS:
            raise SystemExit(f"unknown tool {a.tool!r} (adapters: {', '.join(sorted(ADAPTERS))})")
        run(a)
    elif a.cmd == 'report':
        report(a.paths)
    elif a.cmd == 'compare':
        compare(a.paths)
    elif a.cmd == 'adapters':
        _load_plugin_adapters(); print('\n'.join(sorted(ADAPTERS)))
    elif a.cmd == 'howto':
        readme = os.path.join(HERE, 'README.md')
        print(open(readme).read() if os.path.exists(readme) else HOWTO)
    else:
        ap.print_help()


if __name__ == '__main__':
    main()
