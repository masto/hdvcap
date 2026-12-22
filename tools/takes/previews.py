#!/usr/bin/env python3
"""Make browser-playable previews and thumbnail sheets of every captured file in a catalog.

One pass over each original writes, under the catalog folder:
  previews/T001/T001_s01.mp4         H.264/AAC, 540p (DV 480p), deinterlaced, on the original's timeline
  thumbs/T001/T001_s01/0001.jpg ...  sheets of 10x10 thumbnails, at 1 s, 3 s, 5 s ... of the original
  previews/T001/T001_s01.json        what was made; written last, so a file with one is done

Resumable: files already done are skipped. Never writes to the library.
"""
import argparse
import json
import os
import shutil
import subprocess
import sys
import threading
import time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

DV_FRAME = 120000
THUMB_EVERY, THUMB_H, COLS, ROWS = 2, 90, 10, 10
THUMB_FIRST = THUMB_EVERY / 2      # s; fps=...:round=near takes the frame in the middle of each interval (measured)


def dv_frames_fixed(src, out):
    """Copy a DV file to `out`, giving each frame whose header or VAUX source pack is damaged the
    previous good frame's. ffmpeg stops reading a DV file at the first such frame; the picture
    data is left alone and the decoder conceals the damage as usual."""
    good, fixed = None, 0
    with open(src, "rb") as f:
        while len(b := f.read(DV_FRAME)) == DV_FRAME:
            if b[0] >> 5 == 0 and not b[3] & 0x80 and b[448] == 0x60:
                good = b[:6], b[448:453]
            elif good:
                b = bytearray(b)
                b[:6], b[448:453] = good
                fixed += 1
            try:
                out.write(b)
            except BrokenPipeError:
                break
    try:
        out.close()
    except BrokenPipeError:
        pass
    return fixed


def ffmpeg_args(entry, src, mp4, thumb_dir, threads):
    """The preview's timestamps equal the catalog's times: 0 is the file's first video timestamp."""
    fmt, zero = entry["format"], entry["streamStart"]
    parity = "bff" if fmt == "dv" else "auto"   # NTSC DV is bottom field first
    size = lambda h: f"scale='trunc({h}*dar/2)*2':{h},setsar=1"
    graph = (f"[0:v:0]setpts=PTS-{zero}/TB,bwdif=mode=send_frame:parity={parity},split=2[a][b];"
             f"[a]{size(r'min(ih\,540)')}[v];"
             f"[b]fps={1 / THUMB_EVERY}:round=near,{size(THUMB_H)},tile={COLS}x{ROWS}[t]")
    # -copyts: by default ffmpeg closes up any timestamp jump over 10 s in a transport stream,
    # which would shift the preview against the catalog's timeline after a long dropout. It also
    # stops ffmpeg lining the file up on whichever stream starts first (often the audio).
    inp = ["-f", "dv", "-i", "pipe:0"] if fmt == "dv" else ["-copyts", "-i", str(src)]
    return ["ffmpeg", "-nostdin", "-v", "error", "-y", *inp, "-filter_complex", graph,
            "-map", "[v]", "-map", "0:a:0?", "-af", f"asetpts=PTS-{zero}/TB,aresample=async=1:first_pts=0",
            "-c:v", "libx264", "-preset", "faster", "-crf", "28", "-threads", str(threads),
            "-c:a", "aac", "-b:a", "96k", "-ac", "2", "-movflags", "+faststart", str(mp4),
            "-map", "[t]", "-fps_mode", "passthrough", "-q:v", "4", str(thumb_dir / "%04d.jpg")]


def probe(mp4):
    out = subprocess.run(["ffprobe", "-v", "error", "-select_streams", "v:0", "-show_entries",
                          "stream=start_time,width,height:format=duration", "-of", "json", str(mp4)],
                         capture_output=True, text=True, check=True).stdout
    j = json.loads(out)
    s = j["streams"][0]
    return float(s.get("start_time") or 0), float(j["format"]["duration"]), s["width"], s["height"]


def make(entry, library, catalog, threads):
    rel = Path(entry["file"])
    src = library / rel
    mp4 = catalog / "previews" / rel.with_suffix(".mp4")
    meta = mp4.with_suffix(".json")
    thumbs = catalog / "thumbs" / rel.with_suffix("")
    if meta.exists():
        return None
    mp4.parent.mkdir(parents=True, exist_ok=True)
    part, tparts = mp4.with_suffix(".part.mp4"), thumbs.with_name(thumbs.name + ".part")
    shutil.rmtree(tparts, ignore_errors=True)
    tparts.mkdir(parents=True)
    t0 = time.time()
    log = open(mp4.with_suffix(".log"), "w")
    args = ffmpeg_args(entry, src, part, tparts, threads)
    dv = entry["format"] == "dv"
    p = subprocess.Popen(args, stdin=subprocess.PIPE if dv else subprocess.DEVNULL, stderr=log)
    fixed = [0]
    if dv:
        feeder = threading.Thread(target=lambda: fixed.__setitem__(0, dv_frames_fixed(src, p.stdin)))
        feeder.start()
        feeder.join()
    if p.wait() != 0:
        return f"{rel}: ffmpeg failed, see {mp4.with_suffix('.log')}"
    start, length, w, h = probe(part)
    sheets = len(list(tparts.glob("*.jpg")))
    shutil.rmtree(thumbs, ignore_errors=True)
    os.replace(tparts, thumbs)
    os.replace(part, mp4)
    info = dict(file=entry["file"], preview=str(mp4.relative_to(catalog)), width=w, height=h,
                videoStart=0.0, firstFrame=round(start, 3), length=round(length, 3), sourceLength=entry["length"],
                thumbs=dict(dir=str(thumbs.relative_to(catalog)), first=THUMB_FIRST, every=THUMB_EVERY, cols=COLS, rows=ROWS,
                            height=THUMB_H, width=round(THUMB_H * w / h / 2) * 2, sheets=sheets),
                dvFramesPatched=fixed[0] if dv else None, seconds=round(time.time() - t0, 1))
    tmp = meta.with_suffix(".json.tmp")
    tmp.write_text(json.dumps(info, indent=1) + "\n")
    os.replace(tmp, meta)
    short = entry["length"] - length
    return f"{rel}: done in {info['seconds']:.0f}s" + (f"; WARNING preview is {short:.0f}s short" if short > 3 else "")


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("catalog", type=Path, help="the folder takes.py wrote")
    ap.add_argument("--library", type=Path, help="default: the library recorded in catalog.json")
    ap.add_argument("--only", nargs="*", default=[], help="tape IDs to do, e.g. T042 T099")
    ap.add_argument("-j", "--jobs", type=int, default=4)
    a = ap.parse_args()
    cat = json.loads((a.catalog / "catalog.json").read_text())
    library = (a.library or Path(cat["library"])).resolve()
    files = [f for f in cat["files"] if not a.only or f["tape"] in a.only]
    if not (library / files[0]["file"]).exists():
        sys.exit(f"originals not found under {library}; pass --library")
    threads = max(2, (os.cpu_count() or 8) // a.jobs)
    failed = 0
    with ThreadPoolExecutor(a.jobs) as pool:
        for i, msg in enumerate(pool.map(lambda f: make(f, library, a.catalog.resolve(), threads), files), 1):
            if msg:
                print(f"[{i}/{len(files)}] {msg}", flush=True)
                failed += "failed" in msg
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()
