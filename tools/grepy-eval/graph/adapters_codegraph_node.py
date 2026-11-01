# `codegraph node` scored as a callers / callees answer: Grepy describes `graph node` as "the function's code plus its
# caller/callee trail in ONE call". This adapter runs exactly that command (`codegraph node [--file f] '<q>'`), parses
# the trail lines
#   **Calls →** name (file:line) [annotation], name (file:line), ...
#   **Called by ←** name (file:line), ...
# and scores them against the same truth; model_text is the whole node output (source included), so bytes/tokens show
# the price of getting the relations this way. impact is not a node feature (unsupported).
import re, shlex

_ENTRY = re.compile(r'([^,(]+?)\s*\(([^():]+):(\d+)\)(?:\s*\[[^\]]*\])?')


class CodegraphNode(Adapter):
    name = 'codegraph-node'
    extra_env = {'DO_NOT_TRACK': '1'}

    def version(self, ctx):
        return ctx.run('codegraph --version').out.strip()

    def _run(self, q, ctx, marker):
        cmd = 'codegraph node'
        if q.get('file_hint'):
            cmd += ' --file ' + shlex.quote(q['file_hint'])
        if q['query'].startswith('-'):
            cmd += ' --'
        cmd += ' ' + shlex.quote(q['query'])
        r = ctx.run(cmd)
        if r.rc != 0 or 'not found in the codebase' in r.out[:300]:
            return Answer(model_text=r.out + r.err, latency_s=r.secs, cmd=cmd, ok=False,
                          error=(r.err.strip() or r.out.strip())[:200])
        items = []
        for line in r.out.splitlines():
            if line.startswith(marker):
                for m in _ENTRY.finditer(line[len(marker):]):
                    nm = m.group(1).strip().lstrip(',').strip()
                    f, ln = m.group(2).strip(), int(m.group(3))
                    # file-level entries are printed as "<basename> (<path>:1)": mark them as file nodes
                    kind = 'file' if (ln == 1 and nm == f.rsplit('/', 1)[-1]) else None
                    items.append(Item(f, ln, nm, kind, 'calls'))
        amb = bool(re.search(r'^\*\*\d+ definitions named', r.out, re.M))
        return Answer(items=items, model_text=r.out, latency_s=r.secs, cmd=cmd, ok=True, ambiguous=amb)

    def callers(self, q, ctx):
        return self._run(q, ctx, '**Called by ←**')

    def callees(self, q, ctx):
        return self._run(q, ctx, '**Calls →**')
