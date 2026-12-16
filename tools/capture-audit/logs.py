#!/usr/bin/env python3
"""Per-tape analysis of hdvcap's own logs (tape.json + events.jsonl). Writes logs.json."""
import json, glob, os, re, sys
from datetime import datetime

L = os.environ.get('HDVCAP_LIBRARY', '/Volumes/HDV-Capture/library')
FPS = 30000 / 1001

def tc2f(tc):
    if not tc or tc.count(':') != 3: return None
    h, m, s, f = map(int, tc.split(':'))
    return ((h * 60 + m) * 60 + s) * 30 + f  # NDF-style count, good enough for deltas

def ts(s): return datetime.fromisoformat(s)

out = {}
for d in sorted(glob.glob(L + '/T*')):
    tid = os.path.basename(d)
    t = json.load(open(d + '/tape.json'))
    ev = [json.loads(l) for l in open(d + '/events.jsonl')]
    r = {'id': tid, 'status': t['status'], 'note': t.get('note'), 'attempt': t['attempt'],
         'unexpectedStops': t.get('unexpectedStops', 0), 'blankSearches': t.get('blankSearches', []),
         'segments': [], 'events': {}}
    for e in ev:
        r['events'][e['event']] = r['events'].get(e['event'], 0) + 1
    r['library_log'] = [(e['at'], e['text'].strip()) for e in ev if e['event'] == 'library_log']
    r['rare'] = [e for e in ev if e['event'] in ('receiver_stalled', 'segment_dropped', 'device_message',
                                                  'format_change', 'resumed_after_stop')]
    r['start'] = t['startedAt']; r['finish'] = t.get('finishedAt')
    for s in t['segments']:
        fn = d + '/' + s['file']
        seg = {'file': s['file'], 'format': s['format'], 'bytes': s['bytes'],
               'disk_bytes': os.path.getsize(fn) if os.path.exists(fn) else None,
               'frames': s.get('videoFrames', 0), 'captureSeconds': s['captureSeconds'],
               'endedBecause': s['endedBecause'], 'cc': s['continuityErrors'], 'sync': s['syncErrors'],
               'dvc': s['dvCorruptFrames'], 'dvd': s['dvDroppedFrames'],
               'runs': len(s['runs']), 'scenes': len(s.get('scenes', []))}
        seg['content_seconds'] = seg['frames'] / FPS
        if s['format'] == 'dv' and seg['frames']:
            seg['bytes_per_frame'] = s['bytes'] / seg['frames']
        elif seg['frames']:
            seg['bytes_per_frame'] = s['bytes'] / seg['frames']
        runs = s['runs']
        # boundaries (offsets where a new run started, not the first)
        bounds = [x['startOffset'] for x in runs[1:]]
        # timecode jumps
        jumps = []
        for a, b in zip(runs, runs[1:]):
            fa, fb = tc2f(a['endTimecode']), tc2f(b['startTimecode'])
            jumps.append({'from': a['endTimecode'], 'to': b['startTimecode'], 'reason': b['reason'],
                          'frames': (fb - fa) if fa is not None and fb is not None else None,
                          'offset': b['startOffset'], 'recBefore': a.get('endRecDate'), 'recAfter': b.get('startRecDate')})
        seg['jumps'] = jumps
        # gaps
        seg['gaps'] = s['gaps']
        # bursts: at boundary (within 3 MB of a run boundary) vs mid-recording
        bb = []
        for e in s['errorBursts']:
            near = any(e['offset'] - 4_000_000 <= o <= e['offsetEnd'] + 4_000_000 for o in bounds)
            bb.append(dict(e, at_boundary=near))
        seg['bursts'] = bb
        seg['recdates'] = [runs[0].get('startRecDate'), runs[-1].get('endRecDate')] if runs else []
        seg['first_tc'] = runs[0]['startTimecode'] if runs else None
        seg['last_tc'] = runs[-1]['endTimecode'] if runs else None
        r['segments'].append(seg)
    # checkpoint data-rate analysis
    cps = [e for e in ev if e['event'] == 'checkpoint']
    seg_starts = [ts(e['at']) for e in ev if e['event'] == 'segment_start']
    slow, stuck = [], []
    for a, b in zip(cps, cps[1:]):
        dt = (ts(b['at']) - ts(a['at'])).total_seconds()
        if dt <= 0 or dt > 45: continue
        if b['bytes'] < a['bytes']: continue  # new segment
        rate = (b['bytes'] - a['bytes']) / dt
        fa, fb = tc2f(a.get('timecode')), tc2f(b.get('timecode'))
        dtc = (fb - fa) / 30 if fa is not None and fb is not None else None
        rec = {'at': b['at'], 'tc': b.get('timecode'), 'rate': rate, 'dtc': dtc, 'dt': dt,
               'errs': b.get('errors', 0) - a.get('errors', 0)}
        if 0 < rate < 2.4e6:   # HDV ~3.27 MB/s, DV ~3.6 MB/s; well below = partial data
            slow.append(rec)
        if dtc is not None and abs(dtc) < 1 and rate > 0:
            stuck.append(rec)
    r['slow_intervals'] = slow
    r['stuck_tc_intervals'] = stuck
    out[tid] = r

json.dump(out, open(os.path.join(os.path.dirname(__file__), 'logs.json'), 'w'), indent=1)

# quick console summary of the interesting bits
for tid, r in out.items():
    msgs = []
    for s in r['segments']:
        mid = [b for b in s['bursts'] if not b['at_boundary']]
        if mid: msgs.append(f"{s['file']}: {len(mid)} mid-recording bursts ({sum(b['count'] for b in mid)} errs)")
        big = [j for j in s['jumps'] if j['frames'] is not None and j['reason'] == 'timecode-jump' and not (0 < j['frames'] <= 75)]
        if big: msgs.append(f"{s['file']}: odd tc jumps " + ', '.join(f"{j['from']}->{j['to']}({j['frames']})" for j in big[:6]))
        gl = [g for g in s['gaps']]
        if gl: msgs.append(f"{s['file']}: {len(gl)} gaps, {sum(g['seconds'] for g in gl):.1f}s")
        if s['disk_bytes'] != s['bytes']: msgs.append(f"{s['file']}: SIZE MISMATCH log {s['bytes']} disk {s['disk_bytes']}")
        if s['format'] == 'dv' and s['frames'] and abs(s['bytes_per_frame'] - 120000) > 1: msgs.append(f"{s['file']}: dv bytes/frame {s['bytes_per_frame']}")
    if r['slow_intervals']: msgs.append(f"{len(r['slow_intervals'])} slow checkpoint intervals")
    if r['stuck_tc_intervals']: msgs.append(f"{len(r['stuck_tc_intervals'])} stuck-tc intervals")
    if msgs: print(tid, ' | '.join(msgs))
