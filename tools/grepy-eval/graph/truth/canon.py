import json, sys
def canon(p):
    out = []
    for l in open(p):
        r = json.loads(l)
        for k in ('excluded_hits', 'ignore_units', 'truth'):
            if isinstance(r.get(k), list):
                r[k] = sorted(r[k], key=lambda x: json.dumps(x, sort_keys=True))
        out.append(json.dumps(r, sort_keys=True))
    return out
a, b = canon(sys.argv[1]), canon(sys.argv[2])
print('identical (order-insensitive)' if a == b else f'DIFFER: {sum(1 for x, y in zip(a, b) if x != y)} rows, len {len(a)} vs {len(b)}')
