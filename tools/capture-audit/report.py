#!/usr/bin/env python3
"""Combine logs.json (hdvcap's own logs) + spots.json (scan) + manual notes into a per-tape
classification. Writes findings.json and prints a compact table for review.
The final prose report is written by hand from findings.json."""
import json, os
HERE = os.path.dirname(os.path.abspath(__file__))
FPS = 30000 / 1001
LOGS = json.load(open(HERE + '/logs.json'))
SP = json.load(open(HERE + '/spots.json'))

def hms(s):
    s = int(s); return '%d:%02d:%02d' % (s // 3600, s // 60 % 60, s % 60)

rows = {}
for tid, lg in LOGS.items():
    f = {'tape': tid, 'status': lg['status'], 'files': [], 'findings': []}
    def add(sev, text): f['findings'].append((sev, text))
    for seg in lg['segments']:
        sp = SP.get(seg['file'])
        fi = {'file': seg['file'], 'format': seg['format'], 'bytes': seg['bytes'],
              'content': seg['content_seconds'], 'capture': seg['captureSeconds']}
        if sp is None:
            fi['scanned'] = False
            f['files'].append(fi); continue
        fi.update(decoded=sp['decoded_frames'], logged=seg['frames'], probe=sp['ffprobe_duration'])
        if sp['decoded_frames'] != seg['frames']:
            add('major' if abs((sp['decoded_frames'] or 0) - seg['frames']) > 30 else 'minor',
                f"{seg['file']}: decoder found {sp['decoded_frames']} frames, log says {seg['frames']}")
        if seg['disk_bytes'] != seg['bytes']:
            add('major', f"{seg['file']}: size on disk {seg['disk_bytes']} != logged {seg['bytes']}")
        if not sp['ffprobe_ok'] and seg['bytes']:
            add('major', f"{seg['file']}: ffprobe could not read streams")
        if sp['ffmpeg_rc'] not in (0, None):
            add('major', f"{seg['file']}: ffmpeg exited {sp['ffmpeg_rc']}")
        spots = sp['spots']
        if seg['format'] == 'hdv':
            ts = sp['ts']
            if ts['sync_loss'] or ts['tei'] or ts['tail_bytes']:
                add('minor', f"{seg['file']}: TS sync losses {ts['sync_loss']}, TEI {ts['tei']}, trailing bytes {ts['tail_bytes']}")
            mid = [s for s in spots if not s['boundary']]
            bnd = [s for s in spots if s['boundary']]
            fi.update(spots=len(spots), mid=len(mid), mid_frames=sum(s['corrupt_frames'] for s in mid),
                      bnd=len(bnd), corrupt=sp['corrupt_frames'])
        else:
            dv = sp['dv']
            fi.update(sta_mean=sp['sta_frac_mean'], heavy=sp['frames_heavy'], any=sp['frames_any'],
                      aerr=sp['frames_audio_err'], rep=sp['repeated_frames'], struct=sp['bad_struct_frames'],
                      spots=len(spots), long_spots=len([s for s in spots if s['seconds'] >= 2]),
                      partial=dv['partial_tail_bytes'], dsf=dv['dsf'])
        f['files'].append(fi)
    rows[tid] = f

json.dump(rows, open(HERE + '/findings.json', 'w'), indent=1)
for tid, f in rows.items():
    for fi in f['files']:
        if not fi.get('scanned', True):
            print(tid, fi['file'], 'NOT SCANNED'); continue
        if fi['format'] == 'hdv':
            print(f"{tid} {fi['file'][5:]:8} hdv content {hms(fi['content'])} corrupt {fi['corrupt']:5} spots {fi['spots']:4} mid {fi['mid']:4} midfr {fi['mid_frames']:5} bnd {fi['bnd']:3}")
        else:
            print(f"{tid} {fi['file'][5:]:8} dv  content {hms(fi['content'])} sta {fi['sta_mean']:.4f} any {fi['any']:6} heavy {fi['heavy']:6} aerr {fi['aerr']:6} rep {fi['rep']:5} struct {fi['struct']:4} spots {fi['spots']:4} long {fi['long_spots']:3} dsf {fi['dsf']}")
    for sev, t in f['findings']:
        print('   ', sev.upper(), t)
