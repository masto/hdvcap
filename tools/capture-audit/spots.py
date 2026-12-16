#!/usr/bin/env python3
"""Turn scan output (out/*.json, *.npz, *.decode_lines.json) into located defect 'spots' per file.
Writes spots.json: {file: {...metrics, 'spots': [...]}}"""
import json, glob, os, bisect
import numpy as np

L = os.environ.get('HDVCAP_LIBRARY', '/Volumes/HDV-Capture/library')
FPS = 30000 / 1001
HERE = os.path.dirname(os.path.abspath(__file__))

def tc2f(tc):
    if not tc or tc.count(':') != 3: return None
    h, m, s, f = map(int, tc.split(':')); return ((h * 60 + m) * 60 + s) * 30 + f
def f2tc(n):
    n = int(round(n)); f = n % 30; s = n // 30
    return '%02d:%02d:%02d:%02d' % (s // 3600, s // 60 % 60, s % 60, f)
def hms(sec):
    sec = int(sec); return '%d:%02d:%02d' % (sec // 3600, sec // 60 % 60, sec % 60)

def tc_mapper(tid, seg):
    """byte offset -> approximate tape timecode, using runs and checkpoints of this segment."""
    pts = []  # (offset, tcframes)
    for r in seg['runs']:
        a, b = tc2f(r['startTimecode']), tc2f(r['endTimecode'])
        if a is not None: pts.append((r['startOffset'], a, 'run'))
        if b is not None: pts.append((r['endOffset'], b, 'runend'))
    # checkpoints of this segment: between segment_start(file) and segment_end(file)
    inseg = False
    for line in open(f'{L}/{tid}/events.jsonl'):
        e = json.loads(line)
        if e['event'] == 'segment_start':
            inseg = e.get('file') == seg['file']
        elif e['event'] == 'segment_end' and e.get('file') == seg['file']:
            inseg = False
        elif inseg and e['event'] == 'checkpoint':
            f = tc2f(e.get('timecode'))
            if f is not None: pts.append((e['bytes'], f, 'cp'))
    pts.sort()
    offs = [p[0] for p in pts]
    bounds = sorted([r['startOffset'] for r in seg['runs'][1:]] + [g['offset'] for g in seg['gaps']]
                    + [0, seg['bytes']])
    def m(off):
        if not pts: return None
        i = bisect.bisect_right(offs, off) - 1
        if i < 0: return f2tc(pts[0][1])
        o, f, _ = pts[i]
        # extrapolate at ~bytes/frame of segment for <=30 s; good to ~1 s
        bpf = seg['bytes'] / max(seg.get('videoFrames', 1), 1)
        return f2tc(f + (off - o) / bpf)
    def near_boundary(off, slack):
        i = bisect.bisect_left(bounds, off - slack)
        return i < len(bounds) and bounds[i] <= off + slack
    return m, near_boundary

def clusters(idx, gap):
    """group sorted frame indices into [start,end] clusters where neighbours are <= gap apart."""
    out = []
    for i in idx:
        if out and i - out[-1][1] <= gap: out[-1][1] = i
        else: out.append([i, i])
    return out

res = {}
for jf in sorted(glob.glob(HERE + '/out/*.json')):
    if jf.endswith('.decode_lines.json'): continue
    r = json.load(open(jf))
    name = r['name']; tid = name[:4]
    t = json.load(open(f'{L}/{tid}/tape.json'))
    seg = next(s for s in t['segments'] if s['file'] == name)
    z = np.load(jf[:-5] + '.npz')
    lines = json.load(open(jf[:-5] + '.decode_lines.json'))
    tcm, near_b = tc_mapper(tid, seg)
    d = r.get('decode', {})
    info = {'file': name, 'tape': tid, 'format': r['format'], 'size': r['size'],
            'decoded_frames': d.get('frames'), 'logged_frames': seg.get('videoFrames'),
            'ffprobe_duration': float(r['ffprobe'].get('format', {}).get('duration', 'nan') or 'nan'),
            'ffprobe_ok': bool(r['ffprobe'].get('streams')), 'ffmpeg_rc': r.get('ffmpeg_rc'),
            'decode_msgs': d.get('nlines'), 'decode_cats': d.get('cats', [])[:12], 'spots': []}
    info['content_seconds'] = (d.get('frames') or 0) / FPS
    if r['format'] == 'hdv':
        ts = r['ts']; info['ts'] = {k: ts[k] for k in ('sync_loss', 'junk_bytes', 'tei', 'cc_errors', 'video_pes', 'tail_bytes')}
        vpes = z['vpes_off']
        # corrupt frames according to the decoder
        bad = [(fr, tt, msg) for fr, tt, msg in lines if 'corrupt decoded frame' in msg or '[error]' in msg]
        frames = sorted(set(fr for fr, _, _ in bad))
        info['corrupt_frames'] = len(set(fr for fr, _, m in bad if 'corrupt decoded frame' in m))
        for a, b in clusters(frames, 45):
            msgs = [m for fr, _, m in bad if a <= fr <= b]
            ncor = len(set(fr for fr, _, m in bad if a <= fr <= b and 'corrupt decoded frame' in m))
            off = int(vpes[min(a, len(vpes) - 1)]) if len(vpes) else 0
            offe = int(vpes[min(b, len(vpes) - 1)]) if len(vpes) else 0
            ccn = int(((z['cc_off'] >= off - 2_000_000) & (z['cc_off'] <= offe + 2_000_000)).sum())
            info['spots'].append({'kind': 'decode', 'frame_start': a, 'frame_end': b,
                                  'file_time': hms(a / FPS), 'seconds': (b - a + 1) / FPS,
                                  'tc': tcm(off), 'offset': off, 'boundary': near_b(off, 6_000_000),
                                  'corrupt_frames': ncor, 'msgs': len(msgs), 'cc_near': ccn,
                                  'audio': sum('mp2' in m or 'Header missing' in m for m in msgs)})
        # cc errors not covered by any decode spot (e.g. only audio/aux damaged)
    else:
        dv = r['dv']; info['dv'] = dv
        sta = z['sta'].astype(np.int32); aerr = z['aerr'].astype(np.int32); bad = z['bad']
        n = len(sta)
        info['sta_frac_mean'] = float(sta.sum() / max(n * 1350, 1))
        heavy = sta > 135  # >10% of video blocks flagged by the deck
        info['frames_heavy'] = int(heavy.sum())
        info['frames_any'] = int((sta > 0).sum())
        info['frames_audio_err'] = int((aerr > 0).sum())
        # per-band (DIF sequence) analysis: one dead head = every other sequence bad
        sel = np.nonzero(sta > 0)[0]
        for a, b in clusters(np.nonzero(sta > 13)[0].tolist(), 15):  # >1% of blocks
            w = sta[a:b + 1]
            info['spots'].append({'kind': 'dv_sta', 'frame_start': a, 'frame_end': b, 'file_time': hms(a / FPS),
                                  'seconds': (b - a + 1) / FPS, 'tc': tcm(a * 120000), 'offset': a * 120000,
                                  'boundary': near_b(a * 120000, 3 * 120000),
                                  'mean_block_frac': float(w.mean() / 1350), 'max_block_frac': float(w.max() / 1350),
                                  'frames_heavy': int((w > 135).sum()),
                                  'audio_err_frames': int((aerr[a:b + 1] > 0).sum())})
        info['repeated_frames'] = int(dv['frames_repeated'])
        info['bad_struct_frames'] = int((bad > 0).sum())
    res[name] = info

json.dump(res, open(HERE + '/spots.json', 'w'), indent=1, default=float)
for k, v in res.items():
    sp = v['spots']
    nb = [s for s in sp if not s['boundary']]
    extra = ''
    if v['format'] == 'dv':
        extra = 'sta_mean %.4f heavy %d any %d aerr %d rep %d struct %d' % (v['sta_frac_mean'], v['frames_heavy'], v['frames_any'], v['frames_audio_err'], v['repeated_frames'], v['bad_struct_frames'])
    else:
        extra = 'corrupt %d ts %s' % (v['corrupt_frames'], v['ts'])
    print(k, 'frames', v['decoded_frames'], '/', v['logged_frames'], 'probe %.0f' % v['ffprobe_duration'], 'spots', len(sp), 'mid', len(nb), extra)
