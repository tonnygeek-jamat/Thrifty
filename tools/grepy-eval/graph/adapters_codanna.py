# codanna 0.17.1 adapter for run_graph.py (speed/recall reference). Adapter/Answer/Item/Run are injected.
#
# Name resolution (codanna's bare `retrieve callers <name>` answers "Ambiguous: found N symbol(s)" when the name is
# not unique, so a harness must resolve to symbol_id first):
#   step 1  `codanna retrieve symbol <name> --json`            -> candidates (id, file_path, module_path, class_name)
#           hinted: file_path == path; qualified 'Type::name': scope class_name == Type, else module_path/file path has a
#           'Type' component; bare: all candidates (union, cap 8, flagged ambiguous when > 1).
#   step 2  `codanna retrieve callers|calls symbol_id:N`       (model-facing text) + the same with --json (parsed)
#           impact: `codanna mcp analyze_impact symbol_id:N max_depth:1` (+ --json)
# latency_s = step 1 + the model-facing text call(s); the --json twins are only for scoring (extra.parse_secs).
# codanna's JSON ranges are 0-based (text shows start_line+1): items use start_line + 1.
# Env (all optional): CODANNA_BIN (default: codanna on PATH); CODANNA_HOME = HOME given to codanna (default:
# $GREPY_EVAL_WORK/codanna-home; GREPY_EVAL_WORK defaults to work/ next to this file). Index once, outside the runner,
# in a copy of the corpus: `codanna init` (semantic_search disabled in .codanna/settings.toml), `codanna index .`.
import json, os, re, shlex, shutil

WORK = os.environ.get('GREPY_EVAL_WORK') or os.path.join(os.path.dirname(os.path.abspath(__file__)), 'work')
CD_BIN = os.environ.get('CODANNA_BIN') or shutil.which('codanna') or 'codanna'
CD_HOME = os.environ.get('CODANNA_HOME') or os.path.join(WORK, 'codanna-home')
UNION_CAP = 8


def _split(query):
    parts = [p for p in re.split(r'::|\.', query) if p]
    return parts[-1], parts[:-1]


def _syms(d):
    out = []
    for x in (d or {}).get('data') or []:
        s = x.get('symbol') if isinstance(x, dict) and 'symbol' in x else x
        if isinstance(s, dict):
            out.append(s)
    return out


def _class_name(s):
    sc = s.get('scope_context') or {}
    if isinstance(sc, dict):
        for v in sc.values():
            if isinstance(v, dict) and v.get('class_name'):
                return v['class_name']
    return None


class Codanna(Adapter):
    name = 'codanna'
    extra_env = {'HOME': CD_HOME, 'DO_NOT_TRACK': '1', 'NO_COLOR': '1'}

    def version(self, ctx):
        return ctx.run(shlex.quote(CD_BIN) + ' --version').out.strip()

    def _resolve(self, q, ctx):
        name, quals = _split(q['query'])
        cmd = f'{shlex.quote(CD_BIN)} retrieve symbol {shlex.quote(name)} --json'
        r = ctx.run(cmd)
        try:
            cands = [s for s in _syms(json.loads(r.out)) if s.get('name') == name]
        except Exception:
            cands = []
        how = 'unique'
        if q.get('file_hint'):
            hit = [s for s in cands if s.get('file_path') == q['file_hint']]
            chosen, how = (hit[:1], 'file') if hit else (cands[:UNION_CAP], 'file-miss-union')
        elif quals:
            Q = quals[-1]
            hit = [s for s in cands if _class_name(s) == Q]
            if len(hit) != 1:
                hit = [s for s in cands if Q in re.split(r'::|/|\.', (s.get('module_path') or '') + '/' + (s.get('file_path') or ''))]
            chosen, how = (hit, 'qualifier') if len(hit) == 1 else ((hit or cands)[:UNION_CAP], 'union')
        else:
            chosen = cands[:UNION_CAP]
            how = 'unique' if len(cands) == 1 else 'union'
        return chosen, len(chosen) > 1, how, cmd, r

    def _op(self, q, ctx, kind):
        chosen, amb, how, rcmd, rr = self._resolve(q, ctx)
        if not chosen:
            return Answer(model_text=rr.out[:2000] + rr.err[:500], latency_s=rr.secs, cmd=rcmd, ok=False,
                          error='symbol not found (codanna retrieve symbol)', extra={'resolve_secs': rr.secs})
        texts, items, lat, parse_secs, cmds = [], [], rr.secs, 0.0, [rcmd]
        for s in chosen:
            sid = f"symbol_id:{s['id']}"
            if kind == 'impact':
                base = f'{shlex.quote(CD_BIN)} mcp analyze_impact {sid} max_depth:1'
            else:
                base = f"{shlex.quote(CD_BIN)} retrieve {'callers' if kind == 'callers' else 'calls'} {sid}"
            rt = ctx.run(base)
            rj = ctx.run(base + ' --json')
            lat += rt.secs
            parse_secs += rj.secs
            cmds.append(base)
            texts.append(rt.out)
            try:
                for t in _syms(json.loads(rj.out)):
                    if t.get('id') == s['id']:
                        continue
                    ln = ((t.get('range') or {}).get('start_line'))
                    items.append(Item(t.get('file_path'), (ln + 1) if isinstance(ln, int) else None, t.get('name'),
                                      (t.get('kind') or '').lower() or None, 'calls'))
            except Exception:
                pass
        return Answer(items=items, model_text='\n'.join(texts), latency_s=lat, cmd=' ; '.join(cmds), ok=True,
                      ambiguous=amb, extra={'resolve_secs': round(rr.secs, 3), 'resolve_how': how, 'n_defs': len(chosen),
                                            'parse_secs': round(parse_secs, 3)})

    def callers(self, q, ctx):
        return self._op(q, ctx, 'callers')

    def callees(self, q, ctx):
        return self._op(q, ctx, 'callees')

    def impact(self, q, ctx):
        return self._op(q, ctx, 'impact')
