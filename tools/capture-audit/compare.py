#!/usr/bin/env python3
"""Compare the passes over one tape: the original capture and each recapture-N.

usage: compare.py <tape ID>...        e.g. compare.py T060 T124

Passes are matched on tape timecode, not file position, so a pass that starts or drops out
at a different point still lines up.

DV: frames are matched on timecode (with the frame count since the last readable timecode,
and the occurrence number, for repeated or unreadable timecode). For each pass it reports
damaged frames (any video block flagged unreadable by the deck) and heavily damaged frames
(more than 10% of blocks). It also reports what taking the best pass for each frame would
leave. The flagged frames at the very end of a file, which have no timecode, are the blank
tail of the tape and are not counted.

HDV: the deck sends nothing it cannot read, so passes are compared by which seconds of
timecode (paired with recording date, since timecode can repeat) each one contains, and by
where the continuity errors fall.

Needs only the library (HDVCAP_LIBRARY, default /Volumes/HDV-Capture/library) and clang++;
tcmap is built from tcmap.cpp and hdvcap's dvmeta.cpp on first use. Maps are cached in
out/maps/.
"""
import os, re, subprocess, sys
from collections import defaultdict

HERE = os.path.dirname(os.path.abspath(__file__))
LIB = os.environ.get('HDVCAP_LIBRARY', '/Volumes/HDV-Capture/library')
FPS = 30000 / 1001
HEAVY = 135          # blocks: 10% of an NTSC frame's 1350 video blocks
FULL = 1350
TCMAP = os.path.join(HERE, 'tcmap')
MAPS = os.path.join(HERE, 'out', 'maps')


def build_tcmap():
    src = os.path.join(HERE, '..', '..', 'Sources', 'CAVC')
    if os.path.exists(TCMAP) and os.path.getmtime(TCMAP) >= os.path.getmtime(os.path.join(HERE, 'tcmap.cpp')):
        return
    subprocess.run(['clang++', '-std=c++14', '-O2', '-w', '-I' + src, os.path.join(HERE, 'tcmap.cpp'),
                    os.path.join(src, 'dvmeta.cpp'), '-o', TCMAP], check=True)


def passes(tid):
    """[(label, dir)] for the original and each recapture, in order."""
    d = os.path.join(LIB, tid)
    out = [('original', d)]
    rc = sorted((int(m.group(1)), n) for n in os.listdir(d) if (m := re.fullmatch(r'recapture-(\d+)', n)))
    return out + [(n, os.path.join(d, n)) for _, n in rc]


def media(d):
    return sorted(f for f in os.listdir(d) if re.fullmatch(r'T\d+_s\d+\.(dv|m2t)', f))


def tcmap(tid, label, d, f):
    os.makedirs(MAPS, exist_ok=True)
    cache = os.path.join(MAPS, f'{tid}.{label}.{f}.txt')
    path = os.path.join(d, f)
    if not os.path.exists(cache) or os.path.getmtime(cache) < os.path.getmtime(path):
        with open(cache + '.tmp', 'w') as out:
            subprocess.run([TCMAP, 'dv' if f.endswith('.dv') else 'hdv', path], stdout=out, check=True)
        os.replace(cache + '.tmp', cache)
    return [line.split() for line in open(cache)]


def secs(n): return f'{n / FPS:.1f} s'
def hms(s): return '%02d:%02d:%02d' % (s // 3600, s // 60 % 60, s % 60)


# ---------- DV ----------

def dv_frames(rows):
    """{key: blocks}, keys in tape order. Drops the blank tail (trailing full-flagged frames without TC)."""
    while rows and rows[-1][0] == '-' and int(rows[-1][1]) == FULL:
        rows = rows[:-1]
    frames, order, seen = {}, [], defaultdict(int)
    last, since = None, 0
    for tc, blocks, _, _ in rows:
        if tc != '-': last, since = tc, 0
        else: since += 1
        k0 = (last, since); seen[k0] += 1
        k = (k0, seen[k0])
        frames[k] = int(blocks); order.append(k)
    return frames, order


def stretches(keys, order, gap=30, min_frames=3):
    pos = {k: i for i, k in enumerate(order)}
    out = []
    for i in sorted(pos[k] for k in keys if k in pos):
        if out and i - out[-1][1] <= gap: out[-1][1] = i; out[-1][2] += 1
        else: out.append([i, i, 1])
    return [(order[a][0][0] or '??', order[b][0][0] or '??', n) for a, b, n in out if n >= min_frames]


def compare_dv(maps):
    data = {label: dv_frames(rows) for label, rows in maps.items()}
    width = max(map(len, data))
    for label, (fr, _) in data.items():
        dmg = sum(1 for v in fr.values() if v); heavy = sum(1 for v in fr.values() if v > HEAVY)
        print(f'  {label:{width}}  {len(fr):6} frames  damaged {dmg:5} ({secs(dmg)})  heavily {heavy:5} ({secs(heavy)})')
    if len(data) < 2:
        return
    allkeys = set().union(*(fr.keys() for fr, _ in data.values()))
    best = {k: min(fr.get(k, 10**9) for fr, _ in data.values()) for k in allkeys}
    heavy = [k for k, v in best.items() if v > HEAVY]
    print(f'  {"best of all":{width}}  {len(best):6} frames  heavily damaged {len(heavy)} ({secs(len(heavy))})'
          + '  (frames whose timecode could not be matched across passes count as they are)')
    order = data['original'][1]
    for a, b, n in stretches(heavy, order)[:40]:
        print(f'    still bad in every pass: {a} .. {b}  ({n} frames)')
    base = data['original'][0]
    for label, (fr, _) in list(data.items())[1:]:
        common = base.keys() & fr.keys()
        fixed = sum(1 for k in common if base[k] > HEAVY and fr[k] <= HEAVY)
        worse = sum(1 for k in common if fr[k] > HEAVY and base[k] <= HEAVY)
        print(f'  {label} vs original: {len(common)} frames matched; heavy damage fixed on {fixed}, new on {worse}; '
              f'{len(base.keys() - fr.keys())} original frames not found in it')


# ---------- HDV ----------

def tcsec(tc):
    h, m, s, _ = map(int, tc.split(':')); return h * 3600 + m * 60 + s


def hdv_info(rows):
    cover = {(tcsec(tc), date[:16]) for _, _, _, tc, date in rows if tc != '-'}
    spots, prev, lasttc, lastoff = [], 0, None, -10**12
    for off, _, cc, tc, _ in rows:
        off, cc = int(off), int(cc)
        if tc != '-': lasttc = tc
        if cc > prev:
            if off - lastoff < 6_000_000: spots[-1][1] += cc - prev
            else: spots.append([lasttc, cc - prev])
            lastoff = off
        prev = cc
    pictures = int(rows[-1][1]) if rows else 0
    return cover, spots, pictures


def ranges(seconds):
    out = []
    for s in sorted(seconds):
        if out and s - out[-1][1] <= 1: out[-1][1] = s
        else: out.append([s, s])
    return ', '.join(hms(a) + (f'-{hms(b)}' if b > a else '') for a, b in out[:20]) + (' …' if len(out) > 20 else '')


def compare_hdv(maps):
    info = {label: hdv_info(rows) for label, rows in maps.items()}
    width = max(map(len, info))
    union = set().union(*(c for c, _, _ in info.values()))
    for label, (cover, spots, pics) in info.items():
        missing = {s for s, _ in union - cover}
        print(f'  {label:{width}}  {pics:6} pictures ({secs(pics)})  {len(cover)} timecode-seconds'
              f'  CC-error spots {len(spots)}' + (f'\n    lacks: {ranges(missing)}' if missing else ''))
        print('    CC errors at: ' + ', '.join(f'{tc}:{n}' for tc, n in spots[:20]) + (' …' if len(spots) > 20 else ''))
    print(f'  {"all passes":{width}}  {len(union)} timecode-seconds; a pass with all of them needs no stitching')


def main():
    if len(sys.argv) < 2:
        sys.exit(__doc__)
    build_tcmap()
    for tid in sys.argv[1:]:
        ps = passes(tid)
        print(f'== {tid}: ' + ', '.join(label for label, _ in ps))
        files = sorted(set().union(*(media(d) for _, d in ps)))
        for f in files:
            maps = {label: tcmap(tid, label, d, f) for label, d in ps if f in media(d)}
            print(f' {f}' + ('' if len(maps) == len(ps) else f'  (only in {", ".join(maps)})'))
            (compare_dv if f.endswith('.dv') else compare_hdv)(maps)


if __name__ == '__main__':
    main()
