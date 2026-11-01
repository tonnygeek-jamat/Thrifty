# Reference adapter (also the worked example of the plugin interface): what Grepy `exact` gives the model for a
# callers question. Adapter, Answer, Item are injected by run_graph.py (no imports needed for them).
#
# Model call it emulates: {"mode":"exact","query":"<name>","word":true}  ->  Grepy (3551cbd) runs
#   rg -n --hidden --max-columns=4096 --glob='!node_modules/**' --glob='!.git/**' -w -- '<name>'
# The path hint is ignored on purpose (a model looking for callers searches the whole repo, not the definition file),
# and a qualified query is reduced to its last segment (exact search cannot disambiguate `Type::name`).
# Every output line is one Item(file, line): it matches a truth unit when the line lies inside the caller's span.
# Lines that look like a definition of the name get name=<symbol> so the scorer drops the queried definition itself
# (a model recognizes it); other definitions, imports, comments, strings and same-name symbols stay as FP.
import re, shlex


class RgExact(Adapter):
    name = 'rg-exact'

    def version(self, ctx):
        return ctx.run('rg --version').out.split('\n')[0].strip()

    @staticmethod
    def _name(q):
        return re.split(r'::|\.', q['query'])[-1]

    def callers(self, q, ctx):
        name = self._name(q)
        cmd = ("rg -n --hidden --max-columns=4096 --glob='!node_modules/**' --glob='!.git/**' -w -- "
               + shlex.quote(name))
        r = ctx.run(cmd)
        if r.rc not in (0, 1):
            return Answer(model_text=r.out + r.err, latency_s=r.secs, cmd=cmd, ok=False, error=r.err.strip()[:200])
        n = re.escape(name)
        fn_def = re.compile(r'\bfn\s+' + n + r'\b')                                   # Rust, Zig
        js_def = re.compile(r'\bfunction\s*\*?\s*' + n + r'\b|^\s*(?:export\s+)?(?:const|let|var)\s+' + n + r'\s*(?::[^=]*)?=')
        mods = r'^\s*(?:(?:public|private|protected|static|async|override|readonly|abstract)\s+)*'
        ts_method = re.compile(mods + n + r'\s*(?:<[^>]*>)?\s*\((?:.*\)\s*(?::\s*[^=;]+)?\{|)\s*$')    # `name(..) {` / `name(`
        ts_sig = re.compile(mods + n + r'\s*\(.*\)\s*:\s*[^=;]+;\s*$')                     # interface method signature
        items = []
        for line in r.out.splitlines():
            parts = line.split(':', 2)
            if len(parts) < 3 or not parts[1].isdigit():
                continue
            f, ln, code = parts[0], int(parts[1]), parts[2]
            if f.endswith(('.ts', '.tsx', '.js', '.jsx', '.mjs', '.cjs', '.vue')):
                is_def = bool(js_def.search(code) or ts_method.search(code) or ts_sig.search(code))
            else:
                is_def = bool(fn_def.search(code))
            items.append(Item(f, ln, name if is_def else None, 'definition' if is_def else 'line', 'text'))
        return Answer(items=items, model_text=r.out, latency_s=r.secs, cmd=cmd, ok=True, ambiguous=None,
                      extra={'hit_lines': len(items)})

    # depth-1 "what breaks" with text search = the same rg answer (the caller lines); scored against the impact truth.
    def impact(self, q, ctx):
        return self.callers(q, ctx)
