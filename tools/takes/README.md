# takes

Tools for finding out what's on the captured tapes and finding it again later. They build a
**catalog**: a folder holding everything needed to browse, preview and annotate the collection.
The originals are never copied or changed, and the catalog doesn't need them: it can live on a
laptop while the originals sit on an offline disk or a file server. Only the IINA playlists and
"Open original in IINA" need the originals.

```sh
python3 tools/takes/takes.py    /path/to/library     # 1. takes, events, playlists: seconds
python3 tools/takes/previews.py /path/to/catalog     # 2. previews and thumbnails: about 2 h, resumable
python3 tools/takes/browse.py   /path/to/catalog     # 3. browse at http://127.0.0.1:8765/
cd tools/takes && python3 -m unittest                # tests
```

Needs Python 3 and, for previews, `ffmpeg`/`ffprobe` on the PATH. The catalog goes beside the
library unless `takes.py --out DIR` says otherwise.

| In the catalog | Written by | |
|---|---|---|
| `catalog.json` | takes.py | Every source file, take and event, and where the library was |
| `playlists/T001.m3u8` | takes.py | One IINA playlist entry per take, titled `take · event · recording date` |
| `previews/T001/T001_s01.mp4` | previews.py | H.264 540p (DV 480p), deinterlaced, about 330 MB per hour; about 30 GB in all |
| `previews/T001/T001_s01.json` | previews.py | What was made; written last, so a file with one is done |
| `thumbs/T001/T001_s01/0001.jpg` | previews.py | Sheets of 10×10 thumbnails, at 1 s, 3 s, 5 s … |
| `preferred.json` | you | Which capture to use for a tape with recaptures: `{"T061": "recapture-2", "T045": "original"}` |
| `tapes.json` | you | Tape labels, notes and damage, from the Google Sheet (a snapshot) |
| `notes.json` | browse.py | Your notes. Every change is also appended to `notes-log.jsonl`, and the first save of each day copies `notes.json` into `notes-backups/` |

Re-running `takes.py` replaces `catalog.json` and the playlists. Take and event numbers can
change if the rules or the preferred capture change, so everything that must last refers to a
take by source file and byte offset instead: notes are stored under `file@offset` and found again
as the take that holds that offset. Previews and thumbnails belong to source files, not takes, so
they survive a re-run too. After changing `preferred.json`, run `previews.py` again for the new
files.

## Rules

- A **take** starts where the recording clock jumps. A timecode break or data gap across which
  the clock keeps running (within 2 s) is read trouble, not a new take. A stop of 2 s or less is
  not detected.
- A single misread date (under 0.5 s, with the clock resuming afterwards) is ignored.
- Five or more takes of at most 1 s, at most 2 min apart, are one time-lapse take.
- An **event** is a group of takes on one tape with no gap over an hour. Takes are grouped by
  recording date rather than position, because on a tape that was partly recorded over, older
  footage shows through between newer takes. Events don't span tapes.
- Dates are whatever the camera's clock said.

## Timelines

In `catalog.json`, `start` is seconds from the file's first video frame. `streamStart` is that
frame's own timestamp. HDV timestamps keep counting through dropouts, so frame counts or byte
positions would drift by up to a minute; the boundaries are converted with the stream's own
timestamps.

- **Playlists** add `streamStart`, because mpv seeks by raw timestamps. HDV entries also begin
  0.35 s early: the player can only start at a keyframe and would otherwise skip the first half
  second, so expect a glimpse of the previous take.
- **Previews** are shifted by `streamStart` so their timestamps equal catalog times (checked in
  ffmpeg and in Chrome to within a frame). HDV is read with `-copyts`, because ffmpeg otherwise
  closes up any timestamp jump over 10 s (T003 has one of 21 s) and lines the file up on the audio.
- **DV:** ffmpeg stops reading a DV file at the first frame whose header or VAUX source pack is
  damaged, and most of these tapes have some (T045 has 2,604). `previews.py` streams DV through a
  filter that gives such frames the previous good frame's header. The picture data is untouched
  and ffmpeg conceals the damage as usual.

## Playlists

Entries are mpv `edl://` URLs, so they only play in IINA and other mpv-based players, and hold
absolute paths: re-run `takes.py` if the library moves. mpv's `%length%` path quoting must not be
used, because IINA 1.5.2 crashes on it. To play a tape straight through, turn on IINA's setting to
play the next item automatically.

## Browsing

`browse.py` serves the catalog on 127.0.0.1 only. Pick a tape, then work through its events: give
each a title, notes and `#tags`, and mark it done; takes can have a note and a star. Search covers
tape labels, titles, notes, dates (`2005-08`) and IDs; "Next untitled event" jumps to the next
event without a title. Long takes have an overview with a frame every 20 s. The scrubber under
the video spans the whole recording, with each take as a segment; hovering shows the frame, take
and clock time at that point. Keys: j/k next and
previous take, J/K next and previous tape (in the list's order), space play, ←/→ 5 s (shift 30 s), t event title, n take note, s star, d done,
/ search.

"Play through" keeps playing into the next take, like the tape; turned off, playback stops at
the end of each take. "Open original in IINA" plays the full-quality original from the current
take on, when the library is reachable (`--library` if it has moved).

There is no scene detection. On these tapes, every cut is already a take boundary. ffmpeg's
detector found 38 of 43 boundaries on two test tapes but almost nothing inside long takes, which
are single continuous shots, so the overview grid is more use.
