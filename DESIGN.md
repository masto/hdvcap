# hdvcap — design draft

Bulk capture of HDV/DV tapes from a Sony HVR-M10U over FireWire on macOS 15.
Status: original design draft, 2026-12-04. Build steps 1–4 are now implemented; see README.md
for current behaviour. Differences from this draft: the deck rejects remote eject (the operator
presses EJECT); "no cassette" reads `60 7F`; after 60 s of blank tape the tool
fast-forwards watching the deck's timecode (readable during fast-forward and rewind) and either
finishes at the physical end or resumes in a new segment just before the next recording;
`recapture` captures whole tapes into `recapture-N/` folders (section 7); `clean` is not built
(`cleaned` resets the counter).

## 1. What the hardware tests showed

All tests ran on this Mac (arm64, macOS 15.8.1) against the M10U with one HDV tape.

| Question | Result |
|---|---|
| Raw HDV capture | Works. 1440x1080 MPEG-2 at 25 Mbit/s, MP2 audio, two Sony metadata streams. A 35 s capture from the head of the tape decoded with no errors. |
| Play / stop / rewind / fast-forward | All accepted. |
| Transport state | Reported and reliable, including "in transition" while the mechanism moves. |
| Start of tape | Rewind stops by itself; the deck then reports stopped. 30 min of tape rewound in 77 s. |
| End of tape | Play and fast-forward both stop by themselves at the physical end. Full-tape fast-forward took 166 s. |
| Blank tape | The deck keeps playing through it and reports no timecode (FF FF FF FF). It does not stop until the physical end. |
| Timecode | Readable from the deck while playing or stopped on recorded tape. |
| Cassette info | Reported (`32 30` for this MiniDV cassette). The "no cassette" value is untested. |
| Eject | The deck says the command is implemented. Not yet executed. |
| Load, timecode search, state-change notifications | Not implemented by the deck. We poll, and we never use deck-side search. |
| Format detection | Stopped, the deck always claims DV. Once playing it reports correctly: signal mode `1A` and plug format `A0 80` for this HDV tape. Format must be read after play starts. |
| Exclusive access | One process at a time. Apple's `AVCAssistant` daemon takes the deck when a camera app (Final Cut, etc.) runs and must be killed with `sudo killall AVCAssistant`. |
| macOS permission | The launching terminal needs Camera permission. |

Still untested: eject, cassette-out detection, a DV tape, a tape that mixes DV and HDV,
a damaged section, and what the stream looks like across a blank gap between recordings.

## 2. Shape of the program

One command-line tool, `hdvcap`, built with Swift Package Manager.

- **Swift** owns the workflow: tape state machine, journal, logs, notifications, prompts.
- **C++ core** (a small target in the same package) wraps Apple's AVCVideoServices
  for the stream receivers and deck commands, exposed to Swift through a plain C header.
  Apple's code is vendored; `tapecap`'s metadata parser (MIT) is reused for timecode and
  recording date.

Commands:

- `hdvcap run` — the bulk loop: prompt for a tape, capture it, eject, notify, repeat.
- `hdvcap status` — deck state and the library summary.
- `hdvcap recapture T007 …` — another whole pass over tapes already in the library.
- `hdvcap clean` — walk through a cleaning-cassette run and reset the counter.
- `hdvcap doctor` — check deck, permission, `AVCAssistant`, disk space, notification delivery.

## 3. Per-tape sequence

1. **Wait for cassette.** Poll cassette info. Assign the next ID (T001…) and show it large
   so it can be written on the tape. The ID is reserved in the journal before anything moves.
2. **Rewind** to the start; done when the deck reports stopped.
3. **Play and capture.** Start the receiver, send play, read the format from the deck once
   it reports playing, and confirm it against the packets themselves.
4. **Follow the tape** until the deck stops by itself at the physical end. Blank stretches
   do not end the capture. A configurable limit (default 5 minutes of continuous blank
   after at least one recording) fast-forwards to check for later material rather than
   playing an hour of nothing; see open question 2.
5. **Rewind, verify, eject.** Verification is a packet-level scan of the files, not a decode.
6. **Notify** the phone: tape ID, duration captured, error summary, "insert next tape".

## 4. Files

```
library/
  library.json            next tape ID, head-hours counter, cleaning history
  T001/
    T001_s01.m2t          one file per segment (see below)
    T001_s02.dv
    tape.json             summary: segments, formats, timecode runs, dates, errors
    events.jsonl          append-only journal of everything that happened
    capture.log           human-readable log
```

A **segment** is a continuous run of one format. A new segment starts when the format
changes (DV to HDV), after a blank gap, or after the stream is interrupted and restarted.
Timecode jumps inside a continuous stream do not split the file; they are logged with the
byte offset where they occur.

## 5. Timecode and discontinuities

Timecode is recorded as an observation and never used to steer a normal capture.
For each segment the log holds a list of runs: start timecode, end timecode, recording
date/time at each end, byte offsets, and frame count. A jump backwards, a reset to
00:00:00, or a change in recording date starts a new run. That gives a map of every
separate recording on the tape without interpreting any of them.

## 6. Errors and recovery

Principle: keep the tape moving and keep writing; record what went wrong; never abort a
tape for a stream error.

- **Stream errors** (continuity-counter breaks, sync loss, missing packets): counted and
  logged with byte offset, wall time and nearest timecode. Clustered errors become a
  "bad section" entry that `recapture` can use later.
- **Crash, kill, power loss:** data is written straight to the segment file and flushed
  regularly, so what was captured stays playable. The journal records each step, so on
  restart `hdvcap run` sees the unfinished tape and offers: redo the tape from the start
  (default; old files kept under `attempt-1/`), or mark it for later.
- **Operator presses a deck button:** the poll sees a transport state we did not command.
  The capture pauses, a notification goes out, and the tool waits for a choice rather
  than guessing.
- **Wrong tape / tape pulled early:** cassette-out is detected; the partial capture is
  kept and marked incomplete.
- **Deck disappears from the bus:** close the segment cleanly, wait for it to return,
  then treat as an interruption.
- **`AVCAssistant` holding the deck:** detected by name, with the exact command to fix it.
- **Disk space:** checked before each tape (13 GB per hour needed); refuses to start a
  tape that cannot fit.
- The Mac is kept awake for the whole run.

## 7. Recapture

Built as a whole-tape pass. `hdvcap recapture T007 …` captures each tape exactly as `run`
does, into `T007/recapture-N/`, a folder with the same layout as the tape folder. The
original files are never moved or changed; a restart inside a pass archives into that
pass's own `attempt-N/`. The first recording date read is checked against the dates the
original logged, to catch the wrong cassette. Choosing the best parts of several passes is
analysis, outside hdvcap.

Not built: a partial pass over logged bad sections. It would position with fast wind plus
the deck's timecode readout, land early on purpose and capture with generous overlap. On
tapes with repeated timecode, the target would be found by counting from the start of the
tape (run index plus timecode), not by timecode alone.

## 8. Notifications

One small interface with a single `send(title, body, priority)` call. First backend to be
decided (open question 1). Events: tape finished, attention needed, cleaning due, fatal.
A failed notification is logged and never blocks capture.

## 9. Cleaning

`library.json` tracks head-running time since the last cleaning. The reminder threshold is
a setting, 25 hours by default. The first full run used 50 hours, and every tape with read
trouble came at 36–50 hours, so 50 was too late. The related HVR manuals say to clean when
the deck shows its dirty-head warning and to run the cleaning cassette for 10 seconds.

While a tape plays, `ReadTroubleMonitor` warns once per tape when the tape is reading badly:
on DV, from the deck's per-block error flags (STA); on HDV, from repeated data gaps. The
warning goes out as a notification so the operator can stop, clean and recapture.

## 10. Build order

1. C++ core: open deck, commands, status poll, HDV receiver to file. Replaces `tapecap`.
2. Swift state machine for a single tape with journal and logs.
3. Stream analysis: timecode runs, error map, `tape.json`.
4. Loop, notifications, recovery paths, `doctor`.
5. DV receiver and mid-tape format changes.
6. Recapture and cleaning.

Steps 1–4 are the minimum for the weekend if every tape is pure HDV.

## 11. Open questions for Chris

1. **Notification service:** ntfy (free, no account, topic name acts as the password) or
   Pushover (paid app, private), or something you already use?
2. **Long blank stretches:** play through everything in real time (safest, slow on
   part-used tapes), or after 5 minutes of blank fast-forward in steps looking for more
   material (faster, small risk of missing a short isolated clip)?
3. **Are any tapes DV rather than HDV, or mixed?** That decides whether step 5 is needed
   before the weekend.
4. **Where should the library live?** The internal disk has 1.4 TB free, about 105 hours of tape.
5. **Roughly how many tapes?**
