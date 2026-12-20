"""Colour benchmark for Luma's grading engine on real landscape photos.

Each reference photo is degraded with a typical capture problem, run through the engine's
measure + 33^3 cube exactly as the app does, and scored with CIEDE2000 against the reference.
"identity" (no degradation) measures how much a good photo gets changed.
"""
import ctypes, glob, os, sys, json
import numpy as np, cv2

SET = os.environ.get('LUMA_SET', 'set')
LABELS = {
    'warm_light': 's005 s008 s011 s018 s036 s040 s044 s048 s079 s097 s101 s123 k149'.split(),
    'warm_matter': 's000 s002 s003 s006 s014 s016 s025 s081 s085 s105'.split(),
    'night': 's050 s056 s063 s068'.split(),
    'snow': 's001 s004 s028 s030 s043 s045 s092 s110 s112 s115 s117 s122'.split(),
    'haze': 's031 s044 s057 s072 s088 s124'.split(),
}

def lin(v):  # sRGB 0..1 -> linear
    return np.where(v <= 0.04045, v / 12.92, ((v + 0.055) / 1.055) ** 2.4)
def enc(l):
    l = np.clip(l, 0, 1)
    return np.where(l <= 0.0031308, 12.92 * l, 1.055 * l ** (1 / 2.4) - 0.055)

def lab(rgb8):
    x = lin(rgb8.astype(np.float32) / 255)
    M = np.array([[0.4124, 0.3576, 0.1805], [0.2126, 0.7152, 0.0722], [0.0193, 0.1192, 0.9505]], np.float32)
    xyz = x @ M.T / np.array([0.95047, 1.0, 1.08883], np.float32)
    f = np.where(xyz > 0.008856, np.cbrt(xyz), 7.787 * xyz + 16 / 116)
    L = 116 * f[..., 1] - 16
    return np.stack([L, 500 * (f[..., 0] - f[..., 1]), 200 * (f[..., 1] - f[..., 2])], -1)

def de2000(l1, l2):
    L1, a1, b1 = l1[..., 0], l1[..., 1], l1[..., 2]
    L2, a2, b2 = l2[..., 0], l2[..., 1], l2[..., 2]
    C1, C2 = np.hypot(a1, b1), np.hypot(a2, b2)
    Cb = (C1 + C2) / 2
    G = 0.5 * (1 - np.sqrt(Cb ** 7 / (Cb ** 7 + 25 ** 7)))
    a1p, a2p = (1 + G) * a1, (1 + G) * a2
    C1p, C2p = np.hypot(a1p, b1), np.hypot(a2p, b2)
    h1p, h2p = np.degrees(np.arctan2(b1, a1p)) % 360, np.degrees(np.arctan2(b2, a2p)) % 360
    dLp, dCp = L2 - L1, C2p - C1p
    dh = h2p - h1p
    dh = np.where(C1p * C2p == 0, 0, np.where(dh > 180, dh - 360, np.where(dh < -180, dh + 360, dh)))
    dHp = 2 * np.sqrt(C1p * C2p) * np.sin(np.radians(dh / 2))
    Lbp, Cbp = (L1 + L2) / 2, (C1p + C2p) / 2
    hs = h1p + h2p
    hbp = np.where(C1p * C2p == 0, hs, np.where(np.abs(h1p - h2p) > 180, np.where(hs < 360, (hs + 360) / 2, (hs - 360) / 2), hs / 2))
    T = 1 - 0.17 * np.cos(np.radians(hbp - 30)) + 0.24 * np.cos(np.radians(2 * hbp)) + 0.32 * np.cos(np.radians(3 * hbp + 6)) - 0.20 * np.cos(np.radians(4 * hbp - 63))
    dth = 30 * np.exp(-(((hbp - 275) / 25) ** 2))
    Rc = 2 * np.sqrt(Cbp ** 7 / (Cbp ** 7 + 25 ** 7))
    Sl = 1 + 0.015 * (Lbp - 50) ** 2 / np.sqrt(20 + (Lbp - 50) ** 2)
    Sc, Sh = 1 + 0.045 * Cbp, 1 + 0.015 * Cbp * T
    Rt = -np.sin(np.radians(2 * dth)) * Rc
    return np.sqrt((dLp / Sl) ** 2 + (dCp / Sc) ** 2 + (dHp / Sh) ** 2 + Rt * (dCp / Sc) * (dHp / Sh))

def degrade(rgb8, kind):
    v = rgb8.astype(np.float32) / 255
    l = lin(v)
    if kind == 'identity': return rgb8
    if kind == 'warm': l = l * [1.13, 1.0, 0.86]
    elif kind == 'cool': l = l * [0.88, 1.0, 1.14]
    elif kind == 'green': l = l * [0.95, 1.07, 0.95]
    elif kind == 'magenta': l = l * [1.04, 0.92, 1.04]
    elif kind == 'under': l = l * 2 ** -0.7
    elif kind == 'over': l = l * 2 ** 0.5
    elif kind == 'flat':
        out = 0.10 + 0.80 * v + 0.0 * v
        out = out * [0.98, 1.0, 1.03]
        return (np.clip(out, 0, 1) * 255 + 0.5).astype(np.uint8)
    return (enc(l) * 255 + 0.5).astype(np.uint8)

KINDS = ['identity', 'warm', 'cool', 'green', 'magenta', 'under', 'over', 'flat']

class Engine:
    def __init__(self, path):
        self.lib = ctypes.CDLL(path)
        self.size = self.lib.light_size()
    zero = []
    def run(self, rgb8, style):
        h, w = rgb8.shape[:2]
        mw = 384; mh = max(4, round(h * mw / w))
        small = cv2.resize(rgb8, (mw, mh), interpolation=cv2.INTER_AREA)
        rgba = np.dstack([small, np.full((mh, mw), 255, np.uint8)]).copy()
        meter = ctypes.create_string_buffer(self.size)
        self.lib.bench_measure(rgba.ctypes.data, mw, mh, meter)
        raw = bytearray(meter.raw)
        for idx in self.zero: raw[idx * 4:idx * 4 + 4] = b'\0\0\0\0'
        meter = ctypes.create_string_buffer(bytes(raw), self.size)
        full = np.dstack([rgb8, np.full((h, w), 255, np.uint8)]).copy()
        out = np.empty_like(full)
        self.lib.bench_apply(full.ctypes.data, h * w, meter, style, out.ctypes.data)
        floats = np.frombuffer(meter.raw[:64], np.float32)
        return out[..., :3], floats

def load(limit=512):
    imgs = {}
    for f in sorted(glob.glob(SET + '/*.png')):
        im = cv2.cvtColor(cv2.imread(f), cv2.COLOR_BGR2RGB)
        s = limit / max(im.shape[:2])
        if s < 1: im = cv2.resize(im, (round(im.shape[1] * s), round(im.shape[0] * s)), interpolation=cv2.INTER_AREA)
        imgs[os.path.basename(f)[:-4]] = im
    return imgs

def style_v04(name):
    # What 0.4's Director picks for these outdoor scenes: night -> neon, otherwise landscape -> tide.
    return 3 if name in LABELS['night'] else 2

def evaluate(engines, imgs, kinds=KINDS):
    rows = {e: {k: [] for k in kinds} for e in engines}
    for name, ref in imgs.items():
        ref_lab = lab(ref)
        for k in kinds:
            d = degrade(ref, k)
            for e, (eng, style) in engines.items():
                s = style(name) if callable(style) else style
                out = d if eng is None else eng.run(d, s)[0]
                rows[e][k].append((name, float(de2000(ref_lab, lab(out)).mean())))
    return rows

def summary(rows):
    report = {}
    for e, kinds in rows.items():
        r = {k: round(float(np.mean([v for _, v in vals])), 2) for k, vals in kinds.items()}
        degr = [k for k in kinds if k != 'identity']
        r['degraded_mean'] = round(float(np.mean([r[k] for k in degr])), 2)
        for cat, names in LABELS.items():
            vals = [v for n, v in kinds['identity'] if n in names]
            if vals: r['identity_' + cat] = round(float(np.mean(vals)), 2)
        report[e] = r
    return report

if __name__ == '__main__':
    fast = '--fast' in sys.argv
    args = [a for a in sys.argv[1:] if not a.startswith('--')]
    imgs = load(320 if fast else 512)
    if fast:
        rep = summary(evaluate({'new': (Engine(args[0]), 0)}, imgs))
        print(json.dumps(rep['new'], ensure_ascii=False)); sys.exit()
    engines = {
        'do_nothing': (None, 0),
        'v0.4_scene_look': (Engine('./light_v04.so'), style_v04),
        'v0.4_tone_only': (Engine('./light_v04.so'), 0),
    }
    if args:
        engines['new'] = (Engine(args[0]), 0)
    rows = evaluate(engines, imgs)
    rep = summary(rows)
    # Also split by the tuning halves: even-indexed names were used for the search, odd ones not.
    names = sorted(imgs)
    for half, label in [(0, 'search_half'), (1, 'held_out_half')]:
        keep = set(names[half::2])
        sub = {e: {k: [(n, v) for n, v in vals if n in keep] for k, vals in kinds.items()} for e, kinds in rows.items()}
        for e, r in summary(sub).items():
            rep[e][label] = {'identity': r['identity'], 'degraded_mean': r['degraded_mean']}
    print(json.dumps(rep, indent=1, ensure_ascii=False))
    json.dump(rep, open('./report.json', 'w'), ensure_ascii=False, indent=1)
