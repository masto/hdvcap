#!/usr/bin/env python3
"""Split captured tapes into takes and events, and write IINA playlists of them.

Reads tape.json (what hdvcap logged) plus a few timestamps from the video files. Never writes
to the library. See README.md for the rules.
"""
import argparse
import json
import os
import sys
from datetime import datetime
from pathlib import Path

DV_FRAME = 120000                # bytes per NTSC DV frame
FRAME = 1001 / 30000             # seconds
REORDER = 0.2                    # s; MPEG-2 stores frames out of display order, so timestamps can step back a little
HDV_LEAD = 0.35                  # s; without it the player starts at the next keyframe, about 0.5 s into the take
CLOCK_SLACK = 2                  # s; hdvcap itself calls a larger clock step a jump
MISREAD_MAX = 0.5                # s; a shorter take the clock resumes across is a misread date
INTERVAL_TAKE, INTERVAL_GAP, INTERVAL_MIN = 1.0, 120, 5
EVENT_GAP = 3600                 # s


def parse_date(s):
    return datetime.strptime(s, "%Y-%m-%d %H:%M:%S") if s else None


# ---------------------------------------------------------------- offsets to playback time

def video_pts(buf):
    """Every video PES timestamp (seconds) in a chunk of transport stream."""
    sync = next((i for i in range(188)
                 if len(buf) > i + 940 and all(buf[i + 188 * k] == 0x47 for k in range(5))), None)
    if sync is None:
        return
    for i in range(sync, len(buf) - 187, 188):
        if buf[i] != 0x47 or not buf[i + 1] & 0x40 or not buf[i + 3] & 0x10:
            continue
        h = i + 4 + (1 + buf[i + 4] if buf[i + 3] & 0x20 else 0)
        q = buf[h:min(h + 14, i + 188)]
        if len(q) == 14 and q[:3] == b"\0\0\1" and 0xE0 <= q[3] <= 0xEF and q[7] & 0x80:
            yield ((q[9] >> 1 & 7) << 30 | q[10] << 22 | (q[11] >> 1) << 15 | q[12] << 7 | q[13] >> 1) / 90000


class HdvClock:
    """Playback time at a byte offset. Read from the stream: where the capture lost data, the
    timestamps keep counting, so frame counts or bytes would drift by up to a minute."""

    def __init__(self, path, size):
        self.f, self.size = open(path, "rb"), size
        self.zero = self._first(0)
        tail = self._read(max(0, size - 4_000_000))
        self.end = max(video_pts(tail)) - self.zero + FRAME

    def _read(self, offset, n=4_000_000):
        self.f.seek(offset // 188 * 188)
        return self.f.read(n)

    def _first(self, offset):
        t = next(video_pts(self._read(offset)), None)
        if t is None and offset + 4_000_000 >= self.size and offset:
            return self.zero + self.end      # no picture after the last boundary
        if t is None:
            raise ValueError(f"{self.f.name}: no video timestamp near byte {offset}")
        return t

    def at(self, offset):
        return min(max(0.0, self._first(offset) - self.zero), self.end)


class DvClock:
    zero = 0.0

    def __init__(self, path, size):
        self.end = size // DV_FRAME * FRAME

    def at(self, offset):
        return offset // DV_FRAME * FRAME


# ---------------------------------------------------------------- takes

def cuts_of(segment):
    """Logged boundaries in file order: offset, timecode, clock before and after."""
    cuts, prev_end = [], None
    for r in segment["runs"]:
        cuts.append(dict(offset=r["startOffset"], timecode=r.get("startTimecode"),
                         before=prev_end, after=parse_date(r.get("startRecDate"))))
        prev_end = parse_date(r.get("endRecDate")) or prev_end
    for s in segment["scenes"]:
        cuts.append(dict(offset=s["offset"], timecode=s.get("timecode"),
                         before=parse_date(s.get("recDateBefore")), after=parse_date(s.get("recDate"))))
    return sorted(cuts, key=lambda c: c["offset"])


def continuous(before, after, extra=0):
    return bool(before and after) and -CLOCK_SLACK <= (after - before).total_seconds() <= CLOCK_SLACK + extra


def takes_of(segment, clock):
    """Takes of one captured file, from its log. `clock` turns byte offsets into seconds."""
    cuts = cuts_of(segment)
    if not cuts:
        return []
    last_date = parse_date(segment["runs"][-1].get("endRecDate"))
    takes = []
    for i, c in enumerate(cuts):
        nxt = cuts[i + 1] if i + 1 < len(cuts) else None
        takes.append(dict(offset=c["offset"], timecode=c["timecode"], start=clock.at(c["offset"]),
                          date=c["after"], date_end=(nxt["before"] if nxt else last_date) or c["after"],
                          interval=False))
    takes[0]["start"] = 0.0      # nothing before the first readable timecode gets lost
    for a, b in zip(takes, takes[1:]):
        if a["start"] - REORDER <= b["start"] < a["start"]:
            b["start"] = a["start"]
        if b["start"] < a["start"]:
            raise ValueError(f"timestamps run backwards at byte {b['offset']}")
        a["end"] = b["start"]
    takes[-1]["end"] = clock.end
    return merge_interval(merge_breaks(takes))


def merge_breaks(takes):
    """Undo boundaries that are read trouble rather than a stopped camera."""
    out = []
    for i, t in enumerate(takes):
        if out:
            prev, length = out[-1], t["end"] - t["start"]
            nxt = takes[i + 1] if i + 1 < len(takes) else None
            misread = (length < MISREAD_MAX and nxt and t["date"]
                       and continuous(prev["date_end"], nxt["date"], length)
                       and not continuous(prev["date_end"], t["date"]))
            unreadable = t["date"] is None and length < 1
            if misread or unreadable:
                prev["end"] = t["end"]
                continue
            if continuous(prev["date_end"], t["date"]):
                prev["end"], prev["date_end"] = t["end"], t["date_end"] or prev["date_end"]
                continue
        out.append(dict(t))
    return out


def merge_interval(takes):
    """Join a time-lapse (many sub-second takes at short intervals) into one take."""
    out, i = [], 0
    while i < len(takes):
        j = i
        while j < len(takes) and takes[j]["end"] - takes[j]["start"] <= INTERVAL_TAKE and takes[j]["date"] and (
                j == i or 0 <= (takes[j]["date"] - takes[j - 1]["date_end"]).total_seconds() <= INTERVAL_GAP):
            j += 1
        if j - i >= INTERVAL_MIN:
            out.append({**takes[i], "end": takes[j - 1]["end"], "date_end": takes[j - 1]["date_end"], "interval": True})
            i = j
        else:
            out.append(takes[i])
            i += 1
    return out


# ---------------------------------------------------------------- events

def assign_events(takes, gap=EVENT_GAP):
    """Group one tape's takes by clock time, not tape position: on a tape that was partly
    recorded over, older footage shows through between newer takes. Undated takes stay with
    the take before them, or form an event of their own at the start of a tape."""
    groups, latest = [], None
    for t in sorted((t for t in takes if t["date"]), key=lambda t: t["date"]):
        if latest is None or (t["date"] - latest).total_seconds() > gap:
            groups.append([])
            latest = None
        groups[-1].append(t)
        latest = max(filter(None, (latest, t["date"], t["date_end"])))
    group_of = {id(t): n for n, g in enumerate(groups) for t in g}
    current = None
    for t in takes:
        if t["date"]:
            current = group_of[id(t)]
        elif current is None:
            current = len(groups)
            groups.append([])
        group_of[id(t)] = current
    # Number events in the order they first appear on the tape.
    number = {}
    for t in takes:
        t["event"] = number.setdefault(group_of[id(t)], len(number) + 1)


# ---------------------------------------------------------------- catalog and playlists

def pick_source(tape_dir, preferred):
    """The capture to use: the chosen recapture if there is one, else the original."""
    name = preferred.get(tape_dir.name)
    has_recapture = any(tape_dir.glob("recapture-*/tape.json"))
    if has_recapture and name is None:
        print(f"warning: {tape_dir.name} has a recapture but no entry in preferred.json; using the original",
              file=sys.stderr)
    return tape_dir if name in (None, "original") else tape_dir / name


def load_tape(tape_dir, source, library, files):
    takes = []
    for seg in json.loads((source / "tape.json").read_text())["segments"]:
        if not seg["runs"]:
            continue
        path = source / seg["file"]
        clock = (DvClock if seg["format"] == "dv" else HdvClock)(path, path.stat().st_size)
        files.append(dict(file=str(path.relative_to(library)), tape=tape_dir.name, format=seg["format"],
                          bytes=path.stat().st_size, length=round(clock.end, 3), streamStart=round(clock.zero, 3)))
        for t in takes_of(seg, clock):
            t["file"], t["zero"] = str(path.relative_to(library)), clock.zero
            takes.append(t)
    assign_events(takes)
    for n, t in enumerate(takes, 1):
        t["id"], t["event"] = f"{tape_dir.name}-{n:03d}", f"{tape_dir.name}-E{t['event']:02d}"
    return takes


def edl_url(path, start, length):
    # No mpv %length% quoting here: IINA 1.5.2 parses the entry as a URL and crashes on it.
    path = str(path)
    if any(ch in path for ch in ",;%\n?#"):
        raise ValueError(f"path can't be used in a playlist entry: {path}")
    return f"edl://{path},{start:.3f},{length:.3f}"


def playlist(takes, library):
    """mpv seeks in an edl:// source by the stream's own timestamps, which needn't start at 0."""
    lines = ["#EXTM3U"]
    for t in takes:
        when = t["date"].strftime("%a %Y-%m-%d %H:%M:%S") if t["date"] else "no date"
        length = t["end"] - t["start"]
        lead = min(HDV_LEAD, t["start"]) if t["file"].endswith(".m2t") else 0
        title = f"{t['id'][-3:]} · {t['event'][-3:]} · {when}" + (" · time-lapse" if t["interval"] else "")
        lines += [f"#EXTINF:{length:.0f},{title}", edl_url(library / t["file"], t["zero"] + t["start"] - lead, length + lead)]
    return "\n".join(lines) + "\n"


def catalog(by_tape, files, library):
    iso = lambda d: d.isoformat(sep=" ") if d else None
    takes, events = [], {}
    for tape, ts in by_tape.items():
        for t in ts:
            takes.append(dict(id=t["id"], tape=tape, event=t["event"], file=t["file"], offset=t["offset"],
                              start=round(t["start"], 3), streamStart=round(t["zero"], 3), length=round(t["end"] - t["start"], 3),
                              timecode=t["timecode"], date=iso(t["date"]), dateEnd=iso(t["date_end"]),
                              interval=t["interval"]))
            e = events.setdefault(t["event"], dict(id=t["event"], tape=tape, takes=[], length=0.0, dates=[]))
            e["takes"].append(t["id"])
            e["length"] += t["end"] - t["start"]
            e["dates"] += [d for d in (t["date"], t["date_end"]) if d]
    for e in events.values():
        dates = e.pop("dates")
        e.update(length=round(e["length"], 3), date=iso(min(dates, default=None)), dateEnd=iso(max(dates, default=None)))
    return dict(version=1, library=str(library), files=files, takes=takes, events=list(events.values()))


def write(path, text):
    tmp = path.with_name(path.name + ".tmp")
    tmp.write_text(text)
    os.replace(tmp, path)


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("library", type=Path)
    ap.add_argument("--out", type=Path, help="default: a 'catalog' folder beside the library")
    a = ap.parse_args()
    library = a.library.resolve()
    out = (a.out or library.parent / "catalog").resolve()
    if out == library or library in out.parents:
        ap.error("the catalog can't go inside the library")
    pref = out / "preferred.json"
    preferred = json.loads(pref.read_text()) if pref.exists() else {}
    tapes = sorted(p for p in library.glob("T[0-9]*") if (p / "tape.json").exists())
    if not tapes:
        ap.error(f"no tapes in {library}")
    # Everything is computed before anything is written.
    by_tape, files = {}, []
    for d in tapes:
        try:
            by_tape[d.name] = load_tape(d, pick_source(d, preferred), library, files)
        except (ValueError, OSError) as e:
            sys.exit(f"{d.name}: {e}")
    cat = catalog(by_tape, files, library)
    lists = {t: playlist(ts, library) for t, ts in by_tape.items() if ts}
    (out / "playlists").mkdir(parents=True, exist_ok=True)
    for t, text in lists.items():
        write(out / "playlists" / f"{t}.m3u8", text)
    write(out / "catalog.json", json.dumps(cat, indent=1, ensure_ascii=False) + "\n")
    empty = [t for t, ts in by_tape.items() if not ts]
    hours = sum(t["length"] for t in cat["takes"]) / 3600
    print(f"{len(lists)} tapes, {len(cat['events'])} events, {len(cat['takes'])} takes, {hours:.1f} hours -> {out}")
    if empty:
        print("nothing recorded on:", ", ".join(empty))


if __name__ == "__main__":
    main()
