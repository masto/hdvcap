# hdvcap

Bulk capture of HDV (and DV) tapes from a Sony HVR-M10 over FireWire, in the tape's
original format, with a log of everything found on each tape.

Requires **macOS 15 Sequoia or earlier**: Apple removed FireWire in macOS 26.

## Build

```sh
swift build -c release
cp .build/release/hdvcap /usr/local/bin/    # optional
```

Needs Xcode (tested with Xcode 26.3 on Apple Silicon).

## One-time setup on a new Mac

```sh
hdvcap config --library /Volumes/Tapes/hdv --ntfy-topic <your-topic>
hdvcap doctor
hdvcap notify-test
```

- The terminal app needs **Camera** permission (System Settings > Privacy & Security > Camera).
- If `doctor` says another process holds the deck, quit Final Cut / iMovie / QuickTime /
  video-call apps and run `sudo killall AVCAssistant`.
- On the deck: `VCR HDV/DV` = `AUTO`, `i.LINK CONV` = `OFF`.

## Capturing

```sh
hdvcap run
```

For each tape it tells you the next ID (T001, T002, …) to write on the cassette, waits for
you to insert it, then rewinds, captures everything recorded on the tape, rewinds again and
sends a phone notification. The M10 ignores remote eject, so you press EJECT and swap.
Stop the session with Ctrl-C.

Other commands: `status`, `doctor`, `cleaned` (reset the head-cleaning counter), `eject`,
`config`, `notify-test`. `hdvcap help` lists the options.

The cleaning reminder comes after 25 hours of head time (`hdvcap config --cleaning-hours <n>`).
On the first 131-tape library, every tape that read badly came at 36–50 hours since the last
cleaning.

`tools/capture-audit/` checks a finished library for damage after the fact (see its README).

## What ends up in the library

```
library.json              next tape ID, head-hours counters
hdvcap.log                session log
T001/
  T001_s01.m2t            raw MPEG-2 transport stream (HDV) or .dv (DV), one per segment
  tape.json               summary: segments, timecode runs, scenes, error bursts, gaps
  events.jsonl            journal of everything that happened, one JSON object per line
  capture.log             the same story in plain text
  attempt-1/              files from an earlier, interrupted attempt (if any)
```

A new **segment** starts when the tape's format changes, and after each blank stretch that
was skipped by fast-forward (see below). Inside a segment, `tape.json`
lists each **timecode run** (a stretch of continuous timecode, with byte offsets and
recording dates), each **scene** (recording date jumps while timecode continues), each
**error burst** and each **gap** (no data, then data again).

## When things go wrong

| Situation | What happens |
|---|---|
| Crash, kill, power cut | The partial file stays playable. The next `hdvcap run` reports the interrupted tape and, if it is still in the deck, offers to capture it again; old files move to `attempt-N/`. |
| Stream errors, dropouts | Logged with position; capture continues. On DV this includes blocks the deck flagged as unreadable off the tape (`dvDamagedFrames`, and `dvBadBlocksByHead` split by head, in `tape.json`). |
| Tape reading badly | A high-priority notification suggests stopping to clean the heads. It fires when more than 10% of DV frames are damaged in 5 of the last 12 ten-second stretches, or when HDV data drops out 5 times in a minute. Capture continues either way. |
| Blank stretches | Short ones are played through and logged as gaps. After 60 s of blank (no data and no timecode) the tool fast-forwards while watching the deck's timecode. If the tape runs out, the tape is complete. If a recording turns up, it rewinds into the blank just before it and captures on into a new segment. Each search is listed under `blankSearches` in `tape.json`. Change the threshold with `hdvcap config --blank-search <seconds>`; `0` plays every tape to its physical end. |
| Deck stops by itself | The tool tries to resume, then checks whether the tape is really at its end. If not, the tape is marked incomplete. |
| STOP or PAUSE pressed on the deck | Play resumes; the spot is logged. |
| Rewind, fast-forward or scan pressed on the deck | The tool stops the deck and captures the tape again from the start (up to three attempts). |
| Deck goes into record | Stopped immediately; session ends with an urgent notification. |
| Deck unplugged, disk full, write error | Session ends with an urgent notification; files so far are kept. |

## Not done yet

- DV and mixed DV/HDV tapes work when a blank stretch separates the formats (tested on a
  prepared tape). A format change with no gap is untested and may lose a second or two at
  the boundary; the position is logged.
- In one test run the DV segments received no data; it did not happen again in four more
  runs. If the deck reads timecode while no data arrives, the receiver is now restarted and
  the event is logged (`receiver_stalled`); that recovery has not been seen working on hardware.
- Re-capturing logged bad sections.
- Not yet seen on hardware: the deck stopping mid-tape on its own,
  a deck that goes into record, and an unplugged deck.

## Credits

- `Sources/CAVC/avs/` is Apple's AVCVideoServices sample code (Apple sample-code licence,
  see `Sources/CAVC/avs/NOTICE.md`), as vendored by [tapecap](https://github.com/xingrz/tapecap).
- `Sources/CAVC/dvmeta.*` is from tapecap (MIT, `Sources/CAVC/LICENSE-tapecap`), extended
  here for the M10's metadata layout.
