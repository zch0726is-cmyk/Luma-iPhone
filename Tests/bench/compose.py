"""Landscape composition check against the photographers' own framing."""
import sys, json; sys.path.insert(0,os.path.dirname(os.path.abspath(__file__))); sys.argv=['x']
import bench, params as P, numpy as np
lib = sys.argv_lib if hasattr(sys,'argv_lib') else './light_rec.so'
P.eng = bench.Engine(lib); imgs = bench.load(512)
rows = []
for k, im in imgs.items():
    full = dict(zip(P.names, map(float, P.params(im))))
    if full['hconf'] < .5 or not (.2 < full['horizon'] < .8): continue
    H = im.shape[0]; ch = int(H * .7); yh = full['horizon'] * H
    top = int(np.clip(yh - ch / 2, 0, H - ch))          # centred-horizon "phone" framing
    crop = im[top:top + ch]
    expect = (yh - top) / ch
    c = dict(zip(P.names, map(float, P.params(crop))))
    rows.append(dict(name=k, ref=full['horizon'], expect=expect, got=c['horizon'], conf=c['hconf'],
                     detail=c['skyDetail'], mirror=c['mirror'], golden=c['golden']))
json.dump(rows, open('compose.json', 'w'))
ok = [r for r in rows if r['conf'] >= .5]
err = np.array([abs(r['got'] - r['expect']) for r in ok])
print(f"photos with a clear sky line: {len(rows)}; still detected after re-framing: {len(ok)}; "
      f"median position error {np.median(err):.3f}, within 0.06: {(err < .06).mean():.0%}")
# Photographer's choice: horizon low (more sky) or high (more land); centred ones skipped.
dec = [r for r in ok if abs(r['ref'] - .5) > .08]
truth = np.array([r['ref'] > .5 for r in dec])      # True: horizon low -> sky-heavy
det = np.array([r['detail'] for r in dec])
def auc(s, l): return float(np.mean([(p > s[~l]).mean() + .5 * (p == s[~l]).mean() for p in s[l]]))
print(f"decisive compositions: {len(dec)} (sky-heavy {truth.sum()}, land-heavy {(~truth).sum()}); AUC of sky detail {auc(det, truth):.2f}")
for th in [.3, .4, .5, .6]:
    pred = det > th
    print(f"  threshold {th}: agreement {(pred == truth).mean():.0%}")
