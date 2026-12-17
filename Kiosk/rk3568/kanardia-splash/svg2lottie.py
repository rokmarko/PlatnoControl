#!/usr/bin/env python3
"""Build a Lottie JSON from the Kanardia logo SVG, reproducing its CSS animation.

Usage: python3 svg2lottie.py logo.svg out.json
Shapes come from the SVG (transforms already applied); timings are those of the CSS.
Transparent background. Coordinates = SVG user units of the final viewBox.
"""
import json, sys
from svgelements import SVG, Path, Move, Close, Line, CubicBezier, QuadraticBezier, Arc

FR = 60                      # frames per second
DUR = 4.0                    # composition length (s): intro ~3.2 s + hold
W, H = 529, 151

EASE        = (0.25, 0.1, 0.25, 1.0)      # CSS 'ease'
EASE_OUT    = (0.0, 0.0, 0.58, 1.0)
WING        = (0.2, 0.8, 0.2, 1.0)
LETTER      = (0.2, 0.9, 0.3, 1.2)

def f(t):                                   # seconds -> frames
    return round(t * FR, 3)

def rgb(c):
    return [c.red / 255, c.green / 255, c.blue / 255, 1]

def subpaths(path):
    """Yield (vertices, in_tangents, out_tangents, closed) for each subpath."""
    cur = None
    for seg in path.segments():
        if isinstance(seg, Move):
            if cur: yield cur
            p = (seg.end.x, seg.end.y)
            cur = dict(v=[p], i=[(0, 0)], o=[(0, 0)], closed=False)
        elif isinstance(seg, Close):
            if cur:
                cur['closed'] = True
                # drop duplicated end vertex, fold its in-tangent into the first
                if len(cur['v']) > 1 and abs(cur['v'][-1][0] - cur['v'][0][0]) < 1e-6 \
                        and abs(cur['v'][-1][1] - cur['v'][0][1]) < 1e-6:
                    cur['i'][0] = cur['i'][-1]
                    for k in 'vio': cur[k].pop()
                yield cur
                cur = None
        elif isinstance(seg, Line):
            cur['v'].append((seg.end.x, seg.end.y)); cur['i'].append((0, 0)); cur['o'].append((0, 0))
        elif isinstance(seg, CubicBezier):
            s = cur['v'][-1]
            cur['o'][-1] = (seg.control1.x - s[0], seg.control1.y - s[1])
            e = (seg.end.x, seg.end.y)
            cur['v'].append(e)
            cur['i'].append((seg.control2.x - e[0], seg.control2.y - e[1]))
            cur['o'].append((0, 0))
        elif isinstance(seg, (QuadraticBezier, Arc)):
            for c in seg.as_cubic_curves():
                s = cur['v'][-1]
                cur['o'][-1] = (c.control1.x - s[0], c.control1.y - s[1])
                e = (c.end.x, c.end.y)
                cur['v'].append(e)
                cur['i'].append((c.control2.x - e[0], c.control2.y - e[1]))
                cur['o'].append((0, 0))
    if cur: yield cur

def kf_value(t, val, ease=None):
    k = {"t": f(t), "s": val}
    if ease:
        k["o"] = {"x": [ease[0]], "y": [ease[1]]}
        k["i"] = {"x": [ease[2]], "y": [ease[3]]}
    return k

def anim(t0, t1, v0, v1, ease):
    """Two keyframes with easing; value constant outside [t0,t1]."""
    return {"a": 1, "k": [kf_value(t0, v0, ease), kf_value(t1, v1)]}

def vec_anim(t0, t1, v0, v1, ease):
    return anim(t0, t1, v0, v1, ease)

def layer(ind, name, path, fill, ks):
    items = []
    for sp in subpaths(path):
        items.append({"ty": "sh", "nm": "p", "ks": {"a": 0, "k": {
            "c": sp['closed'],
            "v": [list(p) for p in sp['v']],
            "i": [list(p) for p in sp['i']],
            "o": [list(p) for p in sp['o']]}}})
    items.append({"ty": "fl", "nm": "fill", "c": {"a": 0, "k": rgb(fill)},
                  "o": {"a": 0, "k": 100}, "r": 1})
    items.append({"ty": "tr", "p": {"a": 0, "k": [0, 0]}, "a": {"a": 0, "k": [0, 0]},
                  "s": {"a": 0, "k": [100, 100]}, "r": {"a": 0, "k": 0},
                  "o": {"a": 0, "k": 100}, "sk": {"a": 0, "k": 0}, "sa": {"a": 0, "k": 0}})
    return {"ddd": 0, "ind": ind, "ty": 4, "nm": name, "sr": 1, "ks": ks, "ao": 0,
            "shapes": [{"ty": "gr", "nm": name, "it": items}],
            "ip": 0, "op": f(DUR), "st": 0, "bm": 0}

def ks(pivot, pos, scale, opacity):
    return {"o": opacity, "r": {"a": 0, "k": 0}, "p": pos, "a": {"a": 0, "k": [pivot[0], pivot[1], 0]},
            "s": scale}

def static(v):
    return {"a": 0, "k": v}

def main(src, out):
    svg = SVG.parse(src, reify=True)
    paths = [e for e in svg.elements() if isinstance(e, Path) and e.id]
    by_id = {p.id: p for p in paths}

    # --- scale factors: CSS translate() is in the element's local space (x1.3333, y flipped)
    S = 1.3333
    layers = []                      # top-most first

    def pivot_of(p, where='center'):
        x0, y0, x1, y1 = p.bbox()
        if where == 'center': return ((x0 + x1) / 2, (y0 + y1) / 2)
        return ((x0 + x1) / 2, y0)   # visual top (CSS 'center bottom' in the flipped group)

    ids_wordmark = ['path29','path33','path37','path41','path45','path49','path53','path57']
    tag_ids = [p.id for p in paths
               if p.id not in ids_wordmark + ['path13','path17','path21','path25']]

    # tagline (drawn last = top)
    for n, pid in enumerate(tag_ids, start=1):
        p = by_id[pid]; d = 1.9 + n * 0.04
        pv = pivot_of(p)
        op = float(getattr(p, 'opacity', None) or 0.95349) * 100
        layers.append(layer(0, f"tag{n}", p, p.fill,
            ks(pv, static([pv[0], pv[1], 0]), static([100, 100, 100]),
               anim(d, d + 0.5, [0], [95.349], EASE_OUT))))

    # letters
    for i, pid in enumerate(ids_wordmark):
        p = by_id[pid]; d = 0.9 + i * 0.09
        pv = pivot_of(p, 'top')
        layers.append(layer(0, f"letter{i}", p, p.fill,
            ks(pv,
               anim(d, d + 0.6, [pv[0], pv[1] + 14 * S, 0], [pv[0], pv[1], 0], LETTER),
               anim(d, d + 0.6, [90, 90, 100], [100, 100, 100], LETTER),
               anim(d, d + 0.6, [0], [100], LETTER))))

    # shading bits under the wings
    for pid in ('path21', 'path13'):
        p = by_id[pid]; pv = pivot_of(p)
        layers.append(layer(0, pid, p, p.fill,
            ks(pv, static([pv[0], pv[1], 0]), static([100, 100, 100]),
               anim(1.0, 1.5, [0], [100], EASE_OUT))))

    # wings: orange, then red on top
    for pid, d, dx, dy in (('path17', 0.35, 40 * S, -12 * S), ('path25', 0.15, -40 * S, 12 * S)):
        pass
    p = by_id['path17']; pv = pivot_of(p)
    layers.append(layer(0, "wing-orange", p, p.fill,
        ks(pv, anim(0.35, 1.25, [pv[0] + 40 * S, pv[1] - 12 * S, 0], [pv[0], pv[1], 0], WING),
           static([100, 100, 100]), anim(0.35, 1.25, [0], [100], WING))))
    p = by_id['path25']; pv = pivot_of(p)
    layers.append(layer(0, "wing-red", p, p.fill,
        ks(pv, anim(0.15, 1.05, [pv[0] - 40 * S, pv[1] + 12 * S, 0], [pv[0], pv[1], 0], WING),
           static([100, 100, 100]), anim(0.15, 1.05, [0], [100], WING))))

    for k, l in enumerate(layers, start=1):
        l["ind"] = k

    doc = {"v": "5.7.0", "fr": FR, "ip": 0, "op": f(DUR), "w": W, "h": H,
           "nm": "Kanardia logo", "ddd": 0, "assets": [], "layers": layers}
    json.dump(doc, open(out, "w"), separators=(',', ':'))
    print(f"{out}: {len(layers)} layers, {len(json.dumps(doc, separators=(',', ':')))/1024:.1f} KB")

if __name__ == "__main__":
    main(sys.argv[1], sys.argv[2])
