#!/usr/bin/env python3
"""Approximate function spans per file (Rust / TS / Zig) with brace tracking.
Used ONLY to propose the enclosing function of a hit; every hit is then verified by reading the code."""
import re

RUST_FN = re.compile(r'^\s*(?:#\[[^\]]*\]\s*)*(?:pub(?:\([^)]*\))?\s+)?(?:default\s+)?(?:const\s+)?(?:async\s+)?(?:unsafe\s+)?(?:extern\s+"[^"]*"\s+)?fn\s+([A-Za-z_][A-Za-z0-9_]*)')
RUST_IMPL_START = re.compile(r'^\s*(?:unsafe\s+)?impl\b')

def _rust_impl_name(s):
    if not RUST_IMPL_START.match(s):
        return None
    head = s.split('{', 1)[0].split(' where ', 1)[0]
    head = re.sub(r'^\s*(?:unsafe\s+)?impl', '', head)
    # drop leading generics <...> (balanced)
    head = head.strip()
    if head.startswith('<'):
        d = 0
        for k, ch in enumerate(head):
            if ch == '<': d += 1
            elif ch == '>':
                d -= 1
                if d == 0:
                    head = head[k + 1:]; break
    if ' for ' in head:
        head = head.rsplit(' for ', 1)[1]
    head = re.sub(r'<.*', '', head).strip().lstrip('&').strip()
    m = re.search(r'([A-Za-z0-9_]+)\s*$', head.split('(')[0])
    return m.group(1) if m else None
RUST_TRAIT = re.compile(r'^\s*(?:pub(?:\([^)]*\))?\s+)?(?:unsafe\s+)?trait\s+([A-Za-z0-9_]+)')
RUST_MOD = re.compile(r'^\s*(?:pub(?:\([^)]*\))?\s+)?mod\s+([A-Za-z0-9_]+)\s*\{')
ZIG_FN = re.compile(r'^\s*(?:pub\s+)?(?:inline\s+)?(?:export\s+)?(?:extern\s+(?:"[^"]*"\s+)?)?fn\s+([A-Za-z_@][A-Za-z0-9_"]*)')
ZIG_TEST = re.compile(r'^\s*test\s+(?:"((?:[^"\\]|\\.)*)"|([A-Za-z_][A-Za-z0-9_]*))?\s*\{')
ZIG_CONT = re.compile(r'^\s*(?:pub\s+)?const\s+([A-Za-z_][A-Za-z0-9_]*)\s*=\s*(?:extern\s+|packed\s+)?(?:struct|union|enum)\b')
TS_FUNC = re.compile(r'^\s*(?:export\s+)?(?:default\s+)?(?:declare\s+)?(?:async\s+)?function\s*\*?\s*([A-Za-z_$][A-Za-z0-9_$]*)')
TS_ARROW = re.compile(r'^\s*(?:export\s+)?(?:const|let|var)\s+([A-Za-z_$][A-Za-z0-9_$]*)\s*(?::[^=]*)?=\s*(?:async\s+)?(?:function\b|\(|[A-Za-z_$][A-Za-z0-9_$]*\s*=>|<)')
TS_METHOD = re.compile(r'^\s*(?:(?:public|private|protected|static|async|readonly|override|abstract|get|set)\s+)*([A-Za-z_$][A-Za-z0-9_$]*)\s*(?:<[^>]*>)?\s*\(')
TS_PROP_ARROW = re.compile(r'^\s*(?:(?:public|private|protected|static|readonly)\s+)*([A-Za-z_$][A-Za-z0-9_$]*)\s*(?::[^=]*)?=\s*(?:async\s+)?\(')
TS_OBJ_METHOD = re.compile(r'^\s*([A-Za-z_$][A-Za-z0-9_$]*)\s*:\s*(?:async\s+)?(?:function\b|\([^)]*\)\s*(?::[^=]*)?=>)')
TS_CLASS = re.compile(r'^\s*(?:export\s+)?(?:default\s+)?(?:abstract\s+)?(?:class|interface)\s+([A-Za-z_$][A-Za-z0-9_$]*)')
TS_KW = {'if', 'for', 'while', 'switch', 'catch', 'return', 'function', 'else', 'do', 'with', 'try', 'new', 'await', 'typeof', 'super', 'import', 'export'}

def _strip(line, lang):
    # drop strings and line comments (rough)
    s = re.sub(r'"(?:[^"\\]|\\.)*"', '""', line)
    if lang != 'zig':
        s = re.sub(r"'(?:[^'\\]|\\.)*'", "''", s) if lang == 'ts' else re.sub(r"'(?:[^'\\]|\\.)'", "''", s)
    if lang == 'ts':
        s = re.sub(r'`(?:[^`\\]|\\.)*`', '``', s)
    i = s.find('//')
    if i >= 0:
        s = s[:i]
    return s

def spans(text, lang):
    """Return list of dicts {name, qual, start, end, kind} (1-based inclusive lines)."""
    lines = text.split('\n')
    out = []
    stack = []  # entries: [kind, name, open_depth, start, pending]
    depth = 0
    pending = None  # def seen, waiting for its '{'
    in_block_comment = False
    for i, raw in enumerate(lines, 1):
        line = raw
        if in_block_comment:
            j = line.find('*/')
            if j < 0:
                continue
            line = line[j + 2:]; in_block_comment = False
        while '/*' in line and lang != 'zig':
            j = line.find('/*'); k = line.find('*/', j + 2)
            if k < 0:
                line = line[:j]; in_block_comment = True; break
            line = line[:j] + line[k + 2:]
        s = _strip(line, lang)
        m = None; kind = None; name = None
        if lang == 'rust':
            if (m := RUST_FN.match(s)): kind, name = 'fn', m.group(1)
            elif (m := RUST_TRAIT.match(s)): kind, name = 'trait', m.group(1)
            elif (n_ := _rust_impl_name(s)): kind, name = 'impl', n_
            elif (m := RUST_MOD.match(s)): kind, name = 'mod', m.group(1)
        elif lang == 'zig':
            if (m := ZIG_FN.match(s)): kind, name = 'fn', m.group(1)
            elif (m := ZIG_TEST.match(raw)): kind, name = 'test', 'test "' + (m.group(1) or m.group(2) or '') + '"'
            elif (m := ZIG_CONT.match(s)): kind, name = 'container', m.group(1)
        else:
            if (m := TS_CLASS.match(s)): kind, name = 'class', m.group(1)
            elif (m := TS_FUNC.match(s)): kind, name = 'fn', m.group(1)
            elif (m := TS_ARROW.match(s)) and ('=>' in s or 'function' in s or s.rstrip().endswith('(') or s.rstrip().endswith('=')): kind, name = 'fn', m.group(1)
            elif (m := TS_PROP_ARROW.match(s)) and '=>' in s and stack and stack[-1][0] == 'class': kind, name = 'fn', m.group(1)
            elif (m := TS_OBJ_METHOD.match(s)): kind, name = 'fn', m.group(1)
            elif (m := TS_METHOD.match(s)) and m.group(1) not in TS_KW and s.rstrip().endswith('{') and stack and stack[-1][0] == 'class': kind, name = 'fn', m.group(1)
        if kind:
            pending = [kind, name, None, i]
        nest = 0
        for ch in s:
            if ch in '([':
                nest += 1
            elif ch in ')]':
                nest -= 1
            if ch == '{':
                depth += 1
                if pending is not None:
                    pending[2] = depth
                    stack.append(pending); pending = None
            elif ch == '}':
                if stack and stack[-1][2] == depth:
                    k, n, d, st = stack.pop()
                    quals = [e[1] for e in stack if e[0] in ('impl', 'trait', 'class', 'container', 'fn')]
                    out.append({'name': n, 'qual': '::'.join(quals + [n]), 'start': st, 'end': i, 'kind': k})
                depth -= 1
            elif ch == ';' and nest <= 0 and pending is not None and pending[0] in ('fn',) and lang != 'ts':
                pending = None  # declaration without body (trait method sig, extern)
        if pending is not None and lang == 'ts' and pending[0] == 'fn' and '=>' in s and not s.rstrip().endswith(('{', '(', '=>', ',')) and '{' not in s:
            # expression-bodied arrow on one line
            quals = [e[1] for e in stack if e[0] in ('class', 'fn')]
            out.append({'name': pending[1], 'qual': '::'.join(quals + [pending[1]]), 'start': pending[3], 'end': i, 'kind': 'fn'})
            pending = None
    return out

def enclosing(sp, line):
    """Innermost function-like span containing line, plus the chain of named ancestors (innermost first)."""
    c = [s for s in sp if s['start'] <= line <= s['end'] and s['kind'] in ('fn', 'test')]
    c.sort(key=lambda s: (s['end'] - s['start']))
    return c

# ---------------------------------------------------------------------------
# TypeScript / Vue: indentation-based spans (prettier-formatted code). More robust than brace
# tracking when return types contain object literals ({ a: T }).
TS_CALLISH = re.compile(r'^\s*(?:await|return|this\.|super\.|if\b|for\b|while\b|switch\b|catch\b|new\b|throw\b|yield\b|else\b|do\b|expect\(|describe\(|it\(|test\(|vi\.)')

def _indent(l):
    return len(l) - len(l.lstrip(' \t'))

def ts_spans(text):
    lines = text.split('\n')
    n = len(lines)
    out = []
    classes = []   # (name, indent, start)
    in_block_comment = False
    for i0, raw in enumerate(lines):
        i = i0 + 1
        st = raw.strip()
        if in_block_comment:
            if '*/' in st:
                in_block_comment = False
            continue
        if st.startswith('/*') and '*/' not in st:
            in_block_comment = True; continue
        if not st or st.startswith('//') or st.startswith('*'):
            continue
        ind = _indent(raw)
        while classes and ind <= classes[-1][1] and st.startswith('}'):
            classes.pop()
        s = _strip(raw, 'ts')
        name = None; qual = None
        m = TS_CLASS.match(s)
        if m and ('{' in s or s.rstrip().endswith(('>', ','))):
            classes.append((m.group(1), ind, i))
            continue
        m = TS_FUNC.match(s) or (TS_ARROW.match(s) if ('=>' in s or 'function' in s or s.rstrip().endswith(('(', '=', '<'))) else None) or TS_OBJ_METHOD.match(s)
        if m and m.group(1) not in TS_KW:
            name = m.group(1)
        elif classes and ind == classes[-1][1] + 2 and not TS_CALLISH.match(s):
            m = TS_METHOD.match(s) or (TS_PROP_ARROW.match(s) if '=>' in s else None)
            if m and m.group(1) not in TS_KW:
                name = m.group(1)
        if not name:
            continue
        chain = [c[0] for c in classes]
        qual = '::'.join(chain + [name])
        # end: first later line with indent <= ind that closes ('}' / ')' / ']'), else one-liner
        end = i
        if not (s.rstrip().endswith(';') and '{' not in s):
            for j in range(i0 + 1, n):
                lj = lines[j]; sj = lj.strip()
                if not sj:
                    continue
                ij = _indent(lj)
                if ij < ind or (ij == ind and not sj.startswith(('}', ')', ']'))):
                    end = j  # previous line
                    break
                if ij == ind and sj.startswith(('}', ')', ']')):
                    if _strip(lj, 'ts').rstrip().endswith(('{', '=> (', '(')):
                        continue   # multi-line signature close `): T {` or `} else {`
                    end = j + 1
                    break
            else:
                end = n
        out.append({'name': name, 'qual': qual, 'start': i, 'end': max(end, i), 'kind': 'fn'})
    return out

_spans_brace = spans
def spans(text, lang):  # noqa: F811
    if lang == 'ts':
        return ts_spans(text)
    return _spans_brace(text, lang)
