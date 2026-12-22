# takes

Splits a captured library into takes and events, and writes one IINA playlist per tape. The
video files are never copied or changed: each playlist entry points at a stretch of the original.

```sh
python3 tools/takes/takes.py /path/to/library              # writes ../catalog beside the library
python3 tools/takes/takes.py /path/to/library --out DIR
cd tools/takes && python3 -m unittest
```

It needs only Python 3 and takes seconds: the boundaries come from `tape.json`, and only a few MB
of video per HDV boundary is read, for its timestamp.

| Output | |
|---|---|
| `playlists/T001.m3u8` | One entry per take, titled `take · event · recording date` |
| `catalog.json` | Every take and event |
| `preferred.json` | Yours to edit; read, never written. Which capture to use for a tape with recaptures: `{"T061": "recapture-2", "T045": "original"}` |

In `catalog.json`, `start` counts from the beginning of the file. `streamStart` is the first video
timestamp in the file; the playlists need the sum, because mpv seeks by raw timestamps there. HDV entries
also begin 0.35 s early, since the player can only start at a keyframe and would otherwise skip the
first half second. Expect a glimpse of the previous take.

Re-running replaces the playlists and `catalog.json`. Take and event numbers can change if the
rules or the preferred capture change, so anything that refers to a take for good (notes, say)
should store `file` and `offset`, not the ID.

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

## Playlists

Entries are mpv `edl://` URLs, so they only play in IINA and other mpv-based players, and hold
absolute paths: re-run the tool if the library moves. mpv's `%length%` path quoting must not be
used, because IINA 1.5.2 crashes on it. To play a tape straight through, turn on IINA's setting to
play the next item automatically.
