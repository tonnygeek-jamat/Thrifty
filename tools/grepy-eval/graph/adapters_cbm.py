# codebase-memory-mcp 0.12.1 adapters for run_graph.py (Adapter/Answer/Item/Run are injected by the runner).
#
# Two ways a harness (Grepy) could ask cbm, both one shell command per model call where possible:
#
#   cbm         `cli --quiet trace_path --project P --function-name <name|QN> --direction inbound|outbound --depth 1
#               --include-tests true` (the form documented in results/research-graph.json). trace_path accepts a bare name
#               when it is unique; when it is not, cbm answers rc 0 with {"status":"ambiguous","suggestions":[{qualified_name,
#               file_path}]} and the harness must pick a QN and call again:
#                 hinted    -> the suggestion whose file_path == path            (1 extra call, only on collisions)
#                 qualified -> 'Type::name' / 'mod.name': suggestions whose QN has a '.Type.' segment or whose file path
#                              has a 'Type' component; if none (Zig: methods are stored as <file>.<name>, the struct is not
#                              in the QN) -> the file that defines a node named Type (search_graph, +1 call); else union
#                 bare      -> union: one trace per suggestion (cap 8), flagged ambiguous (like codegraph's bare merge)
#               The model reads the trace text (dotted QNs; no file paths, no lines).
#   cbm-cypher  `cli --quiet query_graph --project P --query "MATCH (c)-[:CALLS]->(f) WHERE f.name = 'n' [AND f.file_path
#               = 'path'] [AND f.qualified_name CONTAINS '.Type.'] RETURN DISTINCT [f.file_path,] c.name, c.file_path,
#               c.start_line ORDER BY ..."` -- always ONE call, no name resolution, file + line in the answer. Qualified
#               queries whose qualifier is not in cbm's QN (Zig struct methods) return 0 rows; the adapter then re-asks
#               without the qualifier (2 calls), flagged ambiguous when several definitions answer.
#
# Scoring needs file/line per item: trace text only has QNs, so the adapter maps QN -> (file, start_line) from cbm's own
# SQLite (read-only, AFTER the timed call; not part of the latency or of model_text).
# impact (depth 1) = the same inbound query as callers (cbm's trace_path --depth 1; the bench truth for impact is the
# depth-1 caller set). node = `get_code_snippet --qualified-name <QN|name> --include-neighbors true` (source + caller
# and callee names in one call).
#
# Env (all optional):
#   CBM_BIN          the binary (default: codebase-memory-mcp on PATH)
#   CBM_CACHE_DIR    cbm's index/cache dir (default: $GREPY_EVAL_WORK/cbm-cache; GREPY_EVAL_WORK defaults to work/
#                    next to this file); the scorer reads <CBM_CACHE_DIR>/<project>.db read-only
#   CBM_HOME         HOME given to cbm (default: $GREPY_EVAL_WORK/cbm-home), so it never touches the user's config
#   CBM_PROJECT      cbm project name to query (default: PROJECTS[corpus] below)
# Index once, outside the runner, with the same env, e.g.
#   HOME=$CBM_HOME CBM_CACHE_DIR=$CBM_CACHE_DIR DO_NOT_TRACK=1 \
#     codebase-memory-mcp cli --quiet index_repository --repo-path /path/to/oxi-gui --name vgoxi --mode full
# UI port set to 29751 and ui/watchers disabled in CBM_CACHE_DIR/_config.db (`cbm config set ...`). One-shot calls
# spawn a temporary daemon; when `daemon start` is running (same CBM_CACHE_DIR) the same commands reuse it -- run the
# adapters twice with --out ..._daemon.json.
import json, os, re, shlex, shutil, sqlite3

WORK = os.environ.get('GREPY_EVAL_WORK') or os.path.join(os.path.dirname(os.path.abspath(__file__)), 'work')
CBM_BIN = os.environ.get('CBM_BIN') or shutil.which('codebase-memory-mcp') or 'codebase-memory-mcp'
CBM_CACHE_DIR = os.environ.get('CBM_CACHE_DIR') or os.path.join(WORK, 'cbm-cache')
CBM_HOME = os.environ.get('CBM_HOME') or os.path.join(WORK, 'cbm-home')
PROJECTS = {'oxi-gui': 'vgoxi', 'thrifty': 'vgthrifty'}
UNION_CAP = 8
_NODEMAPS = {}


def _project(ctx):
    if os.environ.get('CBM_PROJECT'):
        return os.environ['CBM_PROJECT']
    if getattr(ctx, 'corpus', None) in PROJECTS:
        return PROJECTS[ctx.corpus]
    base = os.path.basename(ctx.corpus_dir.rstrip('/'))
    for c, p in PROJECTS.items():
        if base == c or base.startswith(c + '-'):
            return p
    raise RuntimeError('no cbm project for ' + ctx.corpus_dir + ' (set CBM_PROJECT)')


class _NodeMap:
    """Scoring-only lookup QN -> (file, start_line, label, name), from cbm's SQLite (read-only)."""

    def __init__(self, project):
        db = os.path.join(CBM_CACHE_DIR, project + '.db')
        con = sqlite3.connect(f'file:{db}?mode=ro', uri=True)
        self.by_qn = {}
        self.by_prefix_name = {}
        for qn, name, fp, sl, el, label in con.execute(
                "select qualified_name, name, file_path, start_line, end_line, label from nodes where label not in "
                "('Section','Folder','Field','EnvVar','Project','Branch')"):
            rec = (fp, sl, el, label, name)
            self.by_qn[qn] = rec
            self.by_prefix_name.setdefault((qn[:len(qn) - len(name) - 1] if qn.endswith('.' + name) else None, name), rec)
        self.con = con

    def get(self, qn, prefix=None, name=None):
        r = self.by_qn.get(qn)
        if r is None and prefix is not None and name is not None:
            r = self.by_prefix_name.get((prefix, name))
        return r

    def defs_named(self, name):
        return [dict(qualified_name=q, file_path=fp, start_line=sl, end_line=el, label=lb)
                for q, (fp, sl, el, lb, nm) in self.by_qn.items() if nm == name]


def _nodemap(project):
    if project not in _NODEMAPS:
        _NODEMAPS[project] = _NodeMap(project)
    return _NODEMAPS[project]


def _split(query):
    parts = [p for p in re.split(r'::|\.', query) if p]
    return parts[-1], parts[:-1]


def _unquote(s):
    s = s.strip()
    return s[1:-1] if len(s) >= 2 and s[0] == '"' and s[-1] == '"' else s


_ROW_GROUPED = re.compile(r'^  (.+?) (\d+) (true|false)\b')


def parse_trace(text):
    """trace_path tree text -> [(qn, prefix, name, hop, is_test)]. Handles the flat form ('(cols: qn hop test)') and the
    grouped form ('(rows: name hop test; qn = group prefix + "." + name)' with 'prefix:' header lines)."""
    out, prefix, grouped = [], None, False
    for line in text.splitlines():
        if re.match(r'^(callers|callees): \d+', line):
            grouped = '(rows:' in line
            prefix = None
            continue
        if not line.startswith('  '):
            if grouped and line.endswith(':') and not re.match(r'^(function|direction|callers|callees)\b', line):
                p = line[:-1].strip()
                prefix = '' if p == '""' else p
            continue
        m = _ROW_GROUPED.match(line)
        if not m:
            continue
        tok, hop, test = m.group(1), int(m.group(2)), m.group(3) == 'true'
        if grouped:
            name = _unquote(tok)
            qn = name if not prefix else prefix + '.' + name
            out.append((qn, prefix, name, hop, test))
        else:
            qn = _unquote(tok)
            out.append((qn, None, qn.rsplit('.', 1)[-1], hop, test))
    return out


def _ambiguous_suggestions(out):
    s = out.strip()
    if not s.startswith('{'):
        return None
    try:
        d = json.loads(s)
    except Exception:
        return None
    if d.get('status') == 'ambiguous':
        return d.get('suggestions') or []
    return None


def _not_found(out, rc):
    s = out.strip()
    return rc != 0 or (s.startswith('{') and '"error"' in s[:40])


class CbmBase(Adapter):
    extra_env = {'HOME': CBM_HOME, 'CBM_CACHE_DIR': CBM_CACHE_DIR, 'DO_NOT_TRACK': '1',
                 'NO_COLOR': '1'}

    def version(self, ctx):
        return ctx.run(shlex.quote(CBM_BIN) + ' --version').out.strip()

    @staticmethod
    def cli(tool, **flags):
        c = shlex.quote(CBM_BIN) + ' cli --quiet ' + tool
        for k, v in flags.items():
            if v is None:
                continue
            c += ' --' + k.replace('_', '-') + ' ' + shlex.quote(str(v).lower() if isinstance(v, bool) else str(v))
        return c

    # ---- qualified-name resolution (shared) -------------------------------------------------------------------
    def _type_files(self, ctx, proj, typ, runs):
        """files that define a node named `typ` (struct/class/const) -- one search_graph call."""
        cmd = self.cli('search_graph', project=proj, name_pattern=f'^{typ}$', format='json', limit=20)
        r = ctx.run(cmd)
        runs.append(('search_graph', cmd, r))
        files = set()
        try:
            d = json.loads(r.out)
            for g in d.get('groups') or []:
                if g.get('file'):
                    files.add(g['file'])
            for x in d.get('results') or d.get('nodes') or []:
                if x.get('file_path') or x.get('file'):
                    files.add(x.get('file_path') or x.get('file'))
        except Exception:
            for line in r.out.splitlines():
                m = re.match(r'^\s+\S+\s+\S+\s+(\S+)\s+\d+-\d+', line)
                if m:
                    files.add(m.group(1))
        return files

    def _pick(self, ctx, proj, q, sugg, runs):
        """choose QNs among cbm's ambiguity suggestions; returns (qns, ambiguous_flag, how)."""
        name, quals = _split(q['query'])
        if q.get('file_hint'):
            hit = [s['qualified_name'] for s in sugg if s.get('file_path') == q['file_hint']]
            if hit:
                return hit[:1], False, 'file'
            return [s['qualified_name'] for s in sugg][:UNION_CAP], True, 'file-miss-union'
        if quals:
            Q = quals[-1]
            hit = [s['qualified_name'] for s in sugg if ('.' + Q + '.') in ('.' + s['qualified_name'] + '.')
                   or Q in re.split(r'[/.]', s.get('file_path') or '')]
            if len(hit) == 1:
                return hit, False, 'qn-segment'
            files = self._type_files(ctx, proj, Q, runs)
            hit2 = [s['qualified_name'] for s in sugg if s.get('file_path') in files]
            if len(hit2) == 1:
                return hit2, False, 'type-file'
            pool = hit or hit2 or [s['qualified_name'] for s in sugg]
            return pool[:UNION_CAP], len(pool) > 1, 'union'
        return [s['qualified_name'] for s in sugg][:UNION_CAP], True, 'union'


class CbmTrace(CbmBase):
    name = 'cbm'

    def _trace(self, q, ctx, direction):
        proj = _project(ctx)
        name, _quals = _split(q['query'])
        runs = []
        first_cmd = self.cli('trace_path', project=proj, function_name=name, direction=direction, depth=1,
                             include_tests=True)
        r1 = ctx.run(first_cmd)
        runs.append(('trace', first_cmd, r1))
        sugg = _ambiguous_suggestions(r1.out)
        texts, amb, how, qns = [], False, 'unique', []
        if sugg is not None:
            qns, amb, how = self._pick(ctx, proj, q, sugg, runs)
            for qn in qns:
                c = self.cli('trace_path', project=proj, function_name=qn, direction=direction, depth=1, include_tests=True)
                r = ctx.run(c)
                runs.append(('trace', c, r))
                texts.append(r.out)
        else:
            texts.append(r1.out)
        lat = sum(r.secs for _, _, r in runs)
        # cost of resolving the name: the ambiguous first call + any search_graph lookup (0 when the bare name was unique)
        resolve_secs = (r1.secs + sum(r.secs for k, _, r in runs if k == 'search_graph')) if sugg is not None else 0.0
        model_text = '\n'.join(texts) if sugg is not None else r1.out
        if sugg is None and _not_found(r1.out, r1.rc):
            return Answer(model_text=r1.out + r1.err, latency_s=lat, cmd=first_cmd, ok=False,
                          error=(r1.out.strip() or r1.err.strip())[:200], extra={'n_calls': len(runs)})
        nm = _nodemap(proj)
        items, unmapped = [], 0
        for t in texts:
            for qn, prefix, nme, hop, test in parse_trace(t):
                if hop != 1:
                    continue
                rec = nm.get(qn, prefix, nme)
                if rec is None:
                    unmapped += 1
                    items.append(Item(None, None, nme, None, 'calls'))
                    continue
                fp, sl, el, lb, _n = rec
                items.append(Item(fp, sl, nme, lb.lower(), 'calls'))
        cmds = ' ; '.join(c for _, c, _ in runs)
        ok = all(r.rc == 0 for _, _, r in runs)
        return Answer(items=items, model_text=model_text, latency_s=lat, cmd=cmds, ok=ok,
                      error='' if ok else 'rc!=0 in a step', ambiguous=amb,
                      extra={'n_calls': len(runs), 'resolve_how': how, 'resolve_secs': round(resolve_secs, 3),
                             'qns': qns, 'unmapped': unmapped, 'first_call_secs': round(r1.secs, 3)})

    def callers(self, q, ctx):
        return self._trace(q, ctx, 'inbound')

    def callees(self, q, ctx):
        return self._trace(q, ctx, 'outbound')

    def impact(self, q, ctx):
        return self._trace(q, ctx, 'inbound')

    def node(self, q, ctx):
        proj = _project(ctx)
        name, _ = _split(q['query'])
        runs = []
        c1 = self.cli('get_code_snippet', project=proj, qualified_name=name, include_neighbors=True)
        r1 = ctx.run(c1)
        runs.append(r1)
        text, cmd = r1.out, c1
        sugg = _ambiguous_suggestions(r1.out)
        if sugg is not None and q.get('file_hint'):
            hit = [s['qualified_name'] for s in sugg if s.get('file_path') == q['file_hint']]
            if hit:
                c2 = self.cli('get_code_snippet', project=proj, qualified_name=hit[0], include_neighbors=True)
                r2 = ctx.run(c2)
                runs.append(r2)
                text, cmd = r2.out, c1 + ' ; ' + c2
        ok = runs[-1].rc == 0 and 'source:' in text
        a = Answer(model_text=text, latency_s=sum(r.secs for r in runs), cmd=cmd, ok=ok,
                   error='' if ok else text.strip()[:200])
        return a


class CbmCypher(CbmBase):
    name = 'cbm-cypher'

    @staticmethod
    def _lit(s):
        return "'" + s.replace('\\', '\\\\').replace("'", "\\'") + "'"

    def _query(self, q, direction, use_quals=True):
        name, quals = _split(q['query'])
        where = [f'f.name = {self._lit(name)}']
        if q.get('file_hint'):
            where.append(f'f.file_path = {self._lit(q["file_hint"])}')
        if quals and use_quals:
            where.append(f"f.qualified_name CONTAINS {self._lit('.' + quals[-1] + '.')}")
        defcol = '' if q.get('file_hint') else 'f.file_path, '
        pat = '(c)-[:CALLS]->(f)' if direction == 'inbound' else '(f)-[:CALLS]->(c)'
        return (f'MATCH {pat} WHERE {" AND ".join(where)} RETURN DISTINCT {defcol}c.name, c.file_path, c.start_line '
                f'ORDER BY {defcol}c.file_path, c.start_line')

    @staticmethod
    def parse_rows(text):
        """query_graph tree text -> (cols, rows). Expands cbm's '@N+suffix' prefix references (rows_refs table)."""
        rows, cols, refs, in_refs = [], None, {}, False
        for line in text.splitlines():
            m = re.match(r'^rows_refs: \d+\s+\(cols: id prefix\)', line)
            if m:
                in_refs = True
                continue
            m = re.match(r'^rows: \d+\s+\(cols: (.*)\)\s*$', line)
            if m:
                cols, in_refs = m.group(1).split(), False
                continue
            if in_refs and line.startswith('  '):
                mm = re.match(r'^  (\d+) (.*)$', line)
                if mm:
                    refs[mm.group(1)] = _unquote(mm.group(2))
                continue
            if not line.startswith('  '):
                in_refs = False
                continue
            if cols:
                toks = re.findall(r'"(?:[^"\\]|\\.)*"|\S+', line.strip())
                if len(toks) > len(cols):   # an unquoted multi-word value: glue the overflow into the name column
                    k = len(toks) - len(cols)
                    ni = cols.index('c.name') if 'c.name' in cols else 0
                    toks = toks[:ni] + [' '.join(toks[ni:ni + k + 1])] + toks[ni + k + 1:]
                out = []
                for t in toks:
                    t = _unquote(t)
                    mm = re.match(r'^@(\d+)\+(.*)$', t)
                    if mm and mm.group(1) in refs:
                        t = refs[mm.group(1)] + mm.group(2)
                    out.append(t)
                if len(out) == len(cols):
                    rows.append(out)
        return cols, rows

    def _run(self, q, ctx, direction):
        proj = _project(ctx)
        name, quals = _split(q['query'])
        runs = []
        cy = self._query(q, direction)
        cmd = self.cli('query_graph', project=proj, query=cy)
        r = ctx.run(cmd)
        runs.append((cmd, r))
        cols, rows = self.parse_rows(r.out)
        fallback = False
        if quals and not q.get('file_hint') and not rows:
            cy2 = self._query(q, direction, use_quals=False)
            cmd2 = self.cli('query_graph', project=proj, query=cy2)
            r2 = ctx.run(cmd2)
            runs.append((cmd2, r2))
            cols, rows = self.parse_rows(r2.out)
            fallback = True
        text = '\n'.join(rr.out for _, rr in runs)
        lat = sum(rr.secs for _, rr in runs)
        if any(rr.rc != 0 for _, rr in runs) or cols is None:
            return Answer(model_text=text, latency_s=lat, cmd=' ; '.join(c for c, _ in runs), ok=False,
                          error=(runs[-1][1].out.strip() or runs[-1][1].err.strip())[:200], extra={'n_calls': len(runs)})
        items, defs = [], set()
        for row in rows:
            d = dict(zip(cols, row))
            if 'f.file_path' in d:
                defs.add(d['f.file_path'])
            ln = d.get('c.start_line')
            try:
                ln = int(ln)
            except Exception:
                ln = None
            # a File node as caller/callee (module-level call: TS describe/it callbacks, Vue SFC) prints its path as
            # name; mark it kind='file' so the scorer treats it like the trace adapter's File/Module label (v2 fix)
            nm_c = d.get('c.name')
            kind_c = 'file' if (nm_c and nm_c == d.get('c.file_path')) else None
            items.append(Item(d.get('c.file_path') or None, ln, nm_c, kind_c, 'calls'))
        amb = len(defs) > 1
        ok = True
        err = ''
        if not rows:
            # empty answer: distinguish "symbol unknown" from "no callers"
            pass
        return Answer(items=items, model_text=text, latency_s=lat, cmd=' ; '.join(c for c, _ in runs), ok=ok,
                      error=err, ambiguous=amb, extra={'n_calls': len(runs), 'qual_fallback': fallback, 'defs': sorted(defs)})

    def callers(self, q, ctx):
        return self._run(q, ctx, 'inbound')

    def callees(self, q, ctx):
        return self._run(q, ctx, 'outbound')

    def impact(self, q, ctx):
        return self._run(q, ctx, 'inbound')
