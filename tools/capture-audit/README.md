# capture-audit

Checks a finished hdvcap library for damage: what hdvcap logged, what the files hold, and
where a full decode fails. It only reads the library and writes everything here.

| Step | Script | Output |
|---|---|---|
| 1. Scan every file once: TS sync, TEI and continuity per PID (HDV); DIF structure, per-block STA error flags and repeated frames (DV); `ffprobe`; a full `ffmpeg` decode with each error placed at a frame | `runall.sh` → `scan.py` | `out/<file>.json`, `.npz`, `.decode_lines.json` |
| 2. Summarize hdvcap's own logs per tape (`tape.json`, `events.jsonl`) | `logs.py` | `logs.json` |
| 3. Cluster the errors into spots with tape timecode, and mark the ones at recording boundaries | `spots.py` | `spots.json` |
| 4. Classify each tape | `report.py` | `findings.json` and a table on stdout |

The written report is drawn up by hand from `findings.json`.

## Running

```sh
python3 -m venv venv && ./venv/bin/pip install numpy
export HDVCAP_LIBRARY=/Volumes/HDV-Capture/library   # the default
./runall.sh            # hours: reads every byte; resumable, skips files already in out/
./venv/bin/python logs.py
./venv/bin/python spots.py
./venv/bin/python report.py
```

`ffmpeg` and `ffprobe` must be on the PATH. `runall.sh` scans three files at a time. It scans only
the original captures, not `recapture-N/` or `attempt-N/` folders, whose files have the same
names; handling them is still to do.

## Comparing recaptures

```sh
./compare.py T060 T124      # the original against each recapture-N/, matched on timecode
```

For DV it reports damaged and heavily damaged frames per pass, how much damage each recapture
fixed or added, and what taking the best pass for every frame would leave. For HDV it reports
the seconds of timecode each pass lacks and where its continuity errors fall; a pass that has
every second the others have needs no stitching. It needs `clang++`: `tcmap` is built on first
use from `tcmap.cpp` and hdvcap's `Sources/CAVC/dvmeta.cpp`, and its maps are cached in
`out/maps/`.

## Reading the results

- HDV recording boundaries normally show 1–3 corrupt frames, about 5–7 continuity errors and a
  timecode jump. `spots.py` labels these `boundary`; they are not damage.
- DV damage shows up as STA flags. The deck sets these on video blocks it could not read off
  the tape. The FireWire transfer is still fine, so hdvcap's dropped and corrupt counters stay
  at zero. The two heads read alternate DIF sequences, so errors on only even or only odd
  sequences suggest a clogged head; errors on both suggest damaged tape.
- ffmpeg's DV demuxer can stop at a single bad frame and report a short duration, even
  though the rest of the file plays in other players (IINA, for one).
