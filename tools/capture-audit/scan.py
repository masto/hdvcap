#!/usr/bin/env python3
"""One read of a capture file: packet/DIF-level scan + piped full ffmpeg decode.

usage: scan.py <media file> <outdir>
Writes <outdir>/<name>.json and <outdir>/<name>.npz. Never writes next to the input.
"""
import json, os, re, subprocess, sys, threading, time, zlib
from collections import Counter, defaultdict
import numpy as np

src, outdir = sys.argv[1], sys.argv[2]
name = os.path.basename(src)
fmt = 'dv' if name.endswith('.dv') else 'hdv'
size = os.path.getsize(src)
res = {'file': src, 'name': name, 'format': fmt, 'size': size, 'started': time.time()}

# ---------- ffprobe ----------
p = subprocess.run(['ffprobe', '-v', 'error', '-show_format', '-show_streams', '-of', 'json', src],
                   capture_output=True, text=True)
try:
    res['ffprobe'] = json.loads(p.stdout) if p.stdout.strip() else {}
except Exception:
    res['ffprobe'] = {}
res['ffprobe_stderr'] = p.stderr[-4000:]

# ---------- ffmpeg decode (fed from our reader) ----------
ff = None
dec = {'lines': [], 'cats': Counter(), 'per_sec': defaultdict(int), 'frame': 0, 'out_time': 0.0,
       'nlines': 0, 'tail': []}
if size > 0:
    cmd = ['ffmpeg', '-hide_banner', '-nostats', '-loglevel', 'level+warning',
           '-progress', 'pipe:2', '-stats_period', '0.02',
           '-f', 'mpegts' if fmt == 'hdv' else 'dv', '-i', 'pipe:0',
           '-map', '0:v:0', '-map', '0:a?', '-fps_mode', 'passthrough', '-f', 'null', '-']
    ff = subprocess.Popen(cmd, stdin=subprocess.PIPE, stderr=subprocess.PIPE, stdout=subprocess.DEVNULL)
    numre = re.compile(r'0x[0-9a-fA-F]+|-?\d+(\.\d+)?')

    def rd():
        for raw in ff.stderr:
            line = raw.decode('utf-8', 'replace').rstrip('\n')
            m = re.match(r'\s*Last message repeated (\d+) times', line)
            if m:
                n = int(m.group(1))
                if dec.get('lastcat'):
                    dec['cats'][dec['lastcat']] += n
                    dec['per_sec'][int(dec['frame'] / 29.97)] += n
                    dec['nlines'] += n
                continue
            if re.match(r'^[a-z_0-9]+=', line):
                k, _, v = line.partition('=')
                if k == 'frame':
                    try: dec['frame'] = int(v)
                    except: pass
                elif k == 'out_time_us':
                    try: dec['out_time'] = int(v) / 1e6
                    except: pass
                continue
            if not line.strip():
                continue
            dec['nlines'] += 1
            cat = numre.sub('#', line)
            dec['lastcat'] = cat
            dec['cats'][cat] += 1
            dec['per_sec'][int(dec['frame'] / 29.97)] += 1
            if len(dec['lines']) < (400000 if fmt == 'hdv' else 5000):
                dec['lines'].append((dec['frame'], round(dec['out_time'], 2), line[:300]))
            dec['tail'] = (dec['tail'] + [line[:300]])[-20:]
    th = threading.Thread(target=rd, daemon=True); th.start()

def feed(b):
    if ff is not None:
        try: ff.stdin.write(b)
        except BrokenPipeError: res['ffmpeg_broken_pipe'] = True

# ---------- scanners ----------
CH = 188 * 65536 if fmt == 'hdv' else 120000 * 96
if fmt == 'hdv':
    st = {'pkts': 0, 'sync_loss': [], 'tei': [], 'cc_err': [], 'pid_count': Counter(),
          'last_cc': {}, 'pusi': defaultdict(list), 'junk_bytes': 0, 'disc': 0}
else:
    st = {'frames': 0, 'bad_struct': [], 'sta': [], 'aerr': [], 'vhash': [], 'dsf': Counter(),
          'partial_tail': 0}
    # per-sequence block layout: 0 hdr, 1-2 subcode, 3-5 vaux, then 9x(1 audio + 15 video)
    exp_sct = np.zeros(150, np.uint8)
    exp_sct[1:3] = 1; exp_sct[3:6] = 2
    for b in range(6, 150):
        exp_sct[b] = 3 if (b - 6) % 16 == 0 else 4
    vid_idx = np.where(exp_sct == 4)[0]
    aud_idx = np.where(exp_sct == 3)[0]
    rng = np.random.default_rng(1)

def scan_ts(buf, base):
    """buf length multiple of 188, starting at a presumed sync."""
    a = np.frombuffer(buf, np.uint8).reshape(-1, 188)
    ok = a[:, 0] == 0x47
    if not ok.all():
        first = int(np.argmin(ok))
        return first  # caller resyncs from packet index `first`
    n = len(a)
    b1, b2, b3 = a[:, 1].astype(np.int32), a[:, 2].astype(np.int32), a[:, 3].astype(np.int32)
    pid = ((b1 & 0x1F) << 8) | b2
    tei = (b1 >> 7) & 1
    pusi = (b1 >> 6) & 1
    afc = (b3 >> 4) & 3
    cc = b3 & 0xF
    disc = ((afc & 2) > 0) & (a[:, 4] > 0) & ((a[:, 5] & 0x80) > 0)
    st['disc'] += int(disc.sum())
    for i in np.nonzero(tei)[0][:5000]:
        st['tei'].append(base + int(i) * 188)
    up, cnt = np.unique(pid, return_counts=True)
    for u, c in zip(up, cnt):
        u = int(u); st['pid_count'][u] += int(c)
        if u == 0x1FFF: continue
        sel = np.nonzero((pid == u) & ((afc & 1) == 1))[0]
        if len(sel) == 0: continue
        ccs = cc[sel]
        prev = st['last_cc'].get(u)
        if prev is not None:
            ccs_full = np.concatenate([[prev], ccs]); idx = np.concatenate([[-1], sel])
        else:
            ccs_full = ccs; idx = sel
        d = (ccs_full[1:] - ccs_full[:-1]) & 15
        bad = (d != 1) & (d != 0) & (~disc[idx[1:]])
        for j in np.nonzero(bad)[0]:
            if len(st['cc_err']) < 200000:
                st['cc_err'].append((base + int(idx[j + 1]) * 188, u))
        st['last_cc'][u] = int(ccs[-1])
        ps = sel[pusi[sel] == 1]
        if len(ps):
            st['pusi'][u].extend((base + ps.astype(np.int64) * 188).tolist())
    st['pkts'] += n
    return None

def scan_dv(buf, base_frame):
    a = np.frombuffer(buf, np.uint8).reshape(-1, 10, 150, 80)
    n = a.shape[0]
    sct = a[:, :, :, 0] >> 5
    bad = (sct != exp_sct[None, None, :]).sum(axis=(1, 2))
    dsf = a[:, 0, 0, 3] >> 7
    for v, c in zip(*np.unique(dsf, return_counts=True)): st['dsf'][int(v)] += int(c)
    sta = (a[:, :, vid_idx, 3] >> 4)
    sta_bad = (sta != 0).sum(axis=(1, 2))
    # audio error samples: 16-bit 0x8000 (bytes 80 00 at even offsets) in audio payload
    ap = a[:, :, aud_idx, 8:80].reshape(n, -1)
    hi = ap[:, 0::2]; lo = ap[:, 1::2]
    aerr = ((hi == 0x80) & (lo == 0x00)).sum(axis=1)
    # frame hash over video blocks only (subcode carries changing timecode)
    v = np.ascontiguousarray(a[:, :, vid_idx, :]).reshape(n, -1).view(np.uint64)
    if 'w' not in st:
        st['w'] = rng.integers(1, 2**63, v.shape[1], dtype=np.uint64) | np.uint64(1)
    h = (v * st['w'][None, :]).sum(axis=1, dtype=np.uint64)
    st['bad_struct'].append(bad.astype(np.uint16))
    st['sta'].append(sta_bad.astype(np.uint16))
    st['aerr'].append(aerr.astype(np.uint16))
    st['vhash'].append(h)
    st['frames'] += n

t0 = time.time()
with open(src, 'rb', buffering=0) as f:
    pos = 0
    carry = b''
    while True:
        chunk = f.read(CH)
        if not chunk:
            break
        feed(chunk)
        buf = carry + chunk
        if fmt == 'hdv':
            off = 0
            while True:
                usable = (len(buf) - off) // 188 * 188
                if usable < 188 * 3:
                    break
                seg = buf[off:off + usable]
                base = pos - len(carry) + off
                r = scan_ts(seg, base)
                if r is None:
                    off += usable
                    break
                # resync: scan good prefix, then hunt for 3 consecutive syncs
                if r > 0:
                    scan_ts(seg[:r * 188], base)
                k = off + r * 188
                st['sync_loss'].append(pos - len(carry) + k)
                j = k + 1
                while j + 376 < len(buf):
                    if buf[j] == 0x47 and buf[j + 188] == 0x47 and buf[j + 376] == 0x47:
                        break
                    j += 1
                st['junk_bytes'] += j - k
                off = j
                if j + 376 >= len(buf):
                    break
            carry = buf[off:]
        else:
            nfr = len(buf) // 120000
            if nfr:
                scan_dv(buf[:nfr * 120000], st['frames'])
            carry = buf[nfr * 120000:]
        pos += len(chunk)
        if len(carry) > 4 * CH:  # pathological junk; drop it
            carry = carry[-188 * 4:]

if fmt == 'dv':
    st['partial_tail'] = len(carry)
elif len(carry):
    st['tail_bytes'] = len(carry)
res['read_seconds'] = time.time() - t0

if ff is not None:
    try: ff.stdin.close()
    except Exception: pass
    ff.wait(); th.join(timeout=30)
    res['ffmpeg_rc'] = ff.returncode
    res['decode'] = {'frames': dec['frame'], 'out_time': dec['out_time'], 'nlines': dec['nlines'],
                     'cats': dec['cats'].most_common(60), 'per_sec': sorted(dec['per_sec'].items()),
                     'lines_sample': dec['lines'][:3000], 'tail': dec['tail']}
    lines_all = dec['lines']
else:
    lines_all = []

npz = {}
if fmt == 'hdv':
    vpid = max((p for p in st['pid_count'] if p != 0x1FFF), key=lambda p: st['pid_count'][p], default=None)
    res['ts'] = {'packets': st['pkts'], 'pid_count': {hex(k): v for k, v in st['pid_count'].items()},
                 'sync_loss': len(st['sync_loss']), 'sync_loss_offsets': st['sync_loss'][:2000],
                 'junk_bytes': st['junk_bytes'], 'tei': len(st['tei']), 'tei_offsets': st['tei'][:2000],
                 'cc_errors': len(st['cc_err']), 'cc_by_pid': Counter(hex(p) for _, p in st['cc_err']),
                 'discontinuity_flags': st['disc'], 'video_pid': hex(vpid) if vpid is not None else None,
                 'video_pes': len(st['pusi'].get(vpid, [])), 'tail_bytes': st.get('tail_bytes', 0)}
    npz['cc_off'] = np.array([o for o, _ in st['cc_err']], np.int64)
    npz['cc_pid'] = np.array([p for _, p in st['cc_err']], np.int32)
    npz['vpes_off'] = np.array(st['pusi'].get(vpid, []), np.int64)
    npz['tei_off'] = np.array(st['tei'], np.int64)
else:
    cat = lambda k, dt: np.concatenate(st[k]) if st[k] else np.zeros(0, dt)
    bad, sta, aerr, vh = cat('bad_struct', np.uint16), cat('sta', np.uint16), cat('aerr', np.uint16), cat('vhash', np.uint64)
    rep = np.zeros(len(vh), bool)
    if len(vh) > 1: rep[1:] = vh[1:] == vh[:-1]
    res['dv'] = {'frames': st['frames'], 'partial_tail_bytes': st['partial_tail'], 'dsf': dict(st['dsf']),
                 'frames_bad_struct': int((bad > 0).sum()), 'frames_sta_err': int((sta > 0).sum()),
                 'frames_sta_gt10pct': int((sta > 135).sum()), 'frames_sta_gt50pct': int((sta > 675).sum()),
                 'sta_blocks_total': int(sta.sum()), 'frames_audio_err': int((aerr > 0).sum()),
                 'frames_repeated': int(rep.sum())}
    npz.update(bad=bad, sta=sta, aerr=aerr, vhash=vh)
np.savez_compressed(os.path.join(outdir, name + '.npz'), **npz)
res['finished'] = time.time()
with open(os.path.join(outdir, name + '.decode_lines.json'), 'w') as f:
    json.dump(lines_all, f)
with open(os.path.join(outdir, name + '.json.tmp'), 'w') as f:
    json.dump(res, f, indent=1, default=int)
os.replace(os.path.join(outdir, name + '.json.tmp'), os.path.join(outdir, name + '.json'))
print(name, 'done', round(res['finished'] - res['started']), 's', flush=True)
