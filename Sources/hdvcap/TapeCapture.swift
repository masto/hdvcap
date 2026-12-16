import CAVC
import Foundation

enum TapeOutcome {
    /// The tape played to its physical end.
    case complete
    /// Capture ended early; what was captured is kept. The session can continue with the next tape.
    case incomplete(String)
    /// The transport was disturbed; the same tape should be captured again from the start.
    case restart(String)
    /// Something is wrong with the deck, disk or operator intent; the session must stop.
    case fatal(String)
}

/// Captures one tape from start to end.
final class TapeCapture {
    private let deck: Deck
    private let library: Library
    private let id: String
    private let dir: URL
    private var record: TapeRecord
    private var journal: Journal!

    // Current segment state
    private var segmentOpen = false
    private var currentFormat: TapeFormat = .hdv
    private var currentSignalMode: UInt8 = 0
    private var playSeconds: Double = 0

    private let pollInterval = 0.25
    /// Testing aid: treat the tape as finished after this many seconds of capture.
    var testLimit: Double?
    /// Testing aid: skip the initial rewind (set HDVCAP_START_HERE=1).
    private let startHere = ProcessInfo.processInfo.environment["HDVCAP_START_HERE"] == "1"
    private var dataStoppedLogged = false
    /// Seconds of blank tape before fast-forwarding to look for more material; 0 = never.
    var blankSearchAfter: Double = 60
    private var blankSearchCount = 0
    private let maxBlankSearches = 40
    /// Called with (title, body) when the tape is reading badly; the session sends it to the phone.
    var onReadTrouble: ((String, String) -> Void)?
    private var readMonitor = ReadTroubleMonitor()
    /// Head hours since cleaning when the capture starts, for the record.
    var headHoursSinceCleaning: Double?
    /// Recapture only: checks the first recording date seen. Returns why the tape looks wrong, or nil.
    var checkRecDate: ((String) -> String?)?
    private var recDateChecked = false
    private var wrongTape: String?

    /// With `recapture`, the files go to the tape's `recapture-N/` folder and the original
    /// capture is left untouched.
    init(deck: Deck, library: Library, id: String, recapture: Int? = nil) {
        self.deck = deck
        self.library = library
        self.id = id
        dir = recapture.map { library.recaptureDir(id, $0) } ?? library.tapeDir(id)
        record = TapeRecord(id: id, status: .inProgress, attempt: 1,
                            deck: "\(deck.vendor) \(deck.name)", startedAt: nowISO())
        record.recapture = recapture
    }

    /// "T060", or "T060 recapture-1".
    var label: String { record.recapture.map { "\(id) recapture-\($0)" } ?? id }

    var finalRecord: TapeRecord { record }
    var headSeconds: Double { playSeconds }

    // MARK: - Top level

    func run() -> TapeOutcome {
        record.attempt = library.archiveAttempt(in: dir)
        record.headHoursSinceCleaning = headHoursSinceCleaning
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            journal = try Journal(dir.appendingPathComponent("events.jsonl"))
            Log.shared.tapeLog = try AppendFile(dir.appendingPathComponent("capture.log"))
        } catch {
            return .fatal("Cannot write to \(dir.path): \(error.localizedDescription)")
        }
        defer { Log.shared.tapeLog = nil }

        library.saveTape(record, in: dir)   // "in-progress" on disk before the tape moves
        journal.record("tape_start", ["tape": id, "attempt": record.attempt, "deck": record.deck,
                                      "recapture": record.recapture ?? 0])
        log("\(label): starting (attempt \(record.attempt)).")

        let outcome = capture()

        // Leave the deck stopped and the files closed whatever happened.
        closeSegment(because: describe(outcome))
        deck.stop()

        switch outcome {
        case .complete:
            record.status = .complete
        case .incomplete(let why), .restart(let why), .fatal(let why):
            record.status = .incomplete
            record.note = why
        }
        record.finishedAt = nowISO()
        library.saveTape(record, in: dir)
        journal.record("tape_end", ["status": record.status.rawValue, "note": record.note ?? "",
                                    "bytes": record.totalBytes, "errors": record.totalErrors])
        log("\(label): \(record.status.rawValue) — \(sizeString(record.totalBytes)) in \(record.segments.count) segment(s), "
            + "\(record.totalErrors) error(s)" + (record.note.map { ". \($0)" } ?? "."))

        if case .complete = outcome { rewindForStorage() }
        return outcome
    }

    private func describe(_ o: TapeOutcome) -> String {
        switch o {
        case .complete: return "end of tape"
        case .incomplete(let w), .restart(let w), .fatal(let w): return w
        }
    }

    private func capture() -> TapeOutcome {
        if startHere {
            log("\(label): TEST MODE: starting from the tape's current position.")
        } else {
            log("\(label): rewinding to the start.")
            switch wind(rewind: true, timeout: 400) {
            case .reachedEnd: break
            case .interrupted: return .fatal("Interrupted during rewind.")
            case .failed(let why): return .incomplete("Rewind failed: \(why)")
            }
        }

        // Find out what the tape holds before the real pass: a stopped deck always claims DV.
        guard let detected = detectFormat() else {
            if interrupted { return .fatal("Interrupted during format detection.") }
            return .incomplete("The deck would not play this tape.")
        }
        log("\(label): tape starts as \(detected.format.rawValue.uppercased()) (\(detected.raw)).")
        journal.record("format_detected", ["format": detected.format.rawValue, "raw": detected.raw])

        if !startHere, case .interrupted = wind(rewind: true, timeout: 120) { return .fatal("Interrupted during rewind.") }

        // Receiver first, then play, so the first frames off the tape are caught.
        do { try openSegment(format: detected.format, signalMode: detected.signalMode) }
        catch { return .fatal("Could not start capture: \(error)") }
        guard deck.play() else { return .incomplete("The deck rejected the play command.") }
        journal.record("play")

        return follow()
    }

    // MARK: - Following the tape

    private func follow() -> TapeOutcome {
        var lastSync = Date()
        var lastCheckpoint = Date()
        var lastStatus = Date.distantPast
        var mismatchPolls = 0
        var noStatePolls = 0
        var blankPolls = 0
        var stalledPolls = 0
        let playStart = Date()
        defer { playSeconds += Date().timeIntervalSince(playStart) }

        while true {
            pause(pollInterval)
            drainEvents()
            let stats = deck.stats()

            if interrupted { return .fatal("Stopped by the operator (Ctrl-C).") }
            if let why = wrongTape { return .incomplete(why) }
            if deck.isGone { return .fatal("The deck disappeared from the FireWire bus.") }
            if stats.write_errno != 0 {
                return .fatal("Writing to disk failed: \(String(cString: strerror(stats.write_errno))).")
            }

            let now = Date()
            if now.timeIntervalSince(lastSync) >= 5 { deck.sync(); lastSync = now }
            if now.timeIntervalSince(lastCheckpoint) >= 30 {
                lastCheckpoint = now
                updateSegmentTotals(stats)
                library.saveTape(record, in: dir)
                journal.record("checkpoint", ["bytes": stats.bytes, "timecode": Timecode(stats.tc)?.description ?? "",
                                              "errors": errorTotal(stats)])
            }
            if now.timeIntervalSince(lastStatus) >= 1 { lastStatus = now; showStatus(stats) }
            if let warning = readMonitor.update(stats, segment: record.segments.count, isDV: currentFormat == .dv, now: now) {
                warnReadTrouble(warning, stats)
            }

            // Say so when the picture runs out; the tape still plays to its physical end.
            if stats.bytes > 0, stats.since_data > 5, !dataStoppedLogged {
                dataStoppedLogged = true
                let last = Timecode(stats.tc)?.description ?? "unknown"
                log("\(label): no data since timecode \(last) (blank or unreadable tape)"
                    + (blankSearchAfter > 0 ? "; will fast-forward to look for more after \(Int(blankSearchAfter)) s."
                                            : "; still playing to the end."))
                journal.record("data_stopped", ["last_timecode": last, "bytes": stats.bytes])
            } else if stats.since_data < 1 {
                dataStoppedLogged = false
            }
            if let limit = testLimit, Date().timeIntervalSince(playStart) >= limit {
                log("\(label): test limit of \(Int(limit)) s reached; treating as end of tape.")
                return .complete
            }

            guard let ts = deck.transportState() else {
                noStatePolls += 1
                if noStatePolls == 40 { log("\(label): the deck has not answered status requests for 10 s.") }
                if noStatePolls >= 240 { return .fatal("The deck stopped answering for 60 s.") }
                continue
            }
            noStatePolls = 0
            guard ts.stable else { continue }

            if ts.isPlayingForward {
                // Long blank stretch: wind ahead instead of playing it. The deck's own timecode
                // readout must be blank too, so a format mismatch is never mistaken for blank tape.
                if blankSearchAfter > 0, blankSearchCount < maxBlankSearches,
                   stats.since_data > blankSearchAfter, deck.timecode() == nil {
                    blankPolls += 1
                    if blankPolls >= 8 {
                        blankPolls = 0
                        switch searchBlank(stats) {
                        case .resumed:
                            mismatchPolls = 0
                            lastSync = Date(); lastCheckpoint = Date()
                            continue
                        case .endOfTape: return .complete
                        case .interrupted: return .fatal("Stopped by the operator (Ctrl-C).")
                        case .disturbed(let why): return .restart(why)
                        case .failed(let why): return .incomplete(why)
                        case .fatal(let why): return .fatal(why)
                        }
                    }
                } else {
                    blankPolls = 0
                }
                // Follow format changes (DV <-> HDV on one tape), but only once the current
                // receiver has gone quiet, so a deck guessing on blank tape cannot cost data.
                if let out = deck.outputFormat(),
                   out.format != currentFormat || (out.format == .dv && out.signalMode != currentSignalMode),
                   stats.since_data > 1.0 {
                    mismatchPolls += 1
                    if mismatchPolls >= 3 {
                        mismatchPolls = 0
                        log("\(label): format changed to \(out.format.rawValue.uppercased()) (\(out.raw)) near "
                            + "\(Timecode(stats.tc)?.description ?? "unknown timecode"); starting a new segment.")
                        journal.record("format_change", ["to": out.format.rawValue, "raw": out.raw,
                                                         "last_timecode": Timecode(stats.tc)?.description ?? ""])
                        closeSegment(because: "format change")
                        do { try openSegment(format: out.format, signalMode: out.signalMode) }
                        catch { return .fatal("Could not restart capture after a format change: \(error)") }
                    }
                } else {
                    mismatchPolls = 0
                    // The deck reads timecode in the format we expect, yet nothing arrives:
                    // the receiver has lost the stream. Start a fresh one.
                    if stats.since_data > 3, let out = deck.outputFormat(), let tc = deck.timecode() {
                        stalledPolls += 1
                        if stalledPolls >= 8 {
                            stalledPolls = 0
                            log("\(label): the deck is playing recorded tape (timecode \(tc)) but no data has arrived for "
                                + "\(Int(stats.since_data)) s; restarting the receiver. A few seconds before \(tc) are missing.")
                            journal.record("receiver_stalled", ["deck_timecode": tc.description, "since_data": stats.since_data,
                                                                "raw": out.raw, "dv_wrong_mode": stats.dv_wrong_mode])
                            record.unexpectedStops += 1
                            if stats.bytes == 0 { _ = endSegmentForSearch() } else { closeSegment(because: "receiver stalled") }
                            do { try openSegment(format: out.format, signalMode: out.signalMode) }
                            catch { return .fatal("Could not restart capture after the receiver stalled: \(error)") }
                        }
                    } else {
                        stalledPolls = 0
                    }
                }
                continue
            }

            // The deck is doing something we did not ask for.
            Log.shared.clearStatus()
            let where_ = Timecode(stats.tc)?.description ?? "no timecode"
            journal.record("transport_unexpected", ["state": ts.description, "last_timecode": where_])

            if ts.isRecording {
                deck.stop()
                return .fatal("THE DECK WENT INTO RECORD at \(where_). It was stopped immediately. "
                              + "Check the tape and set its write-protect tab.")
            }
            if ts.isPaused {
                log("\(label): deck was paused at \(where_); resuming play.")
                record.unexpectedStops += 1
                deck.play()
                pause(2)
                continue
            }
            if ts.isStopped {
                switch resolveStop(lastTimecode: where_) {
                case .resumed: continue
                case .endOfTape: return .complete
                case .stuck(let why): return .incomplete(why)
                case .interrupted: return .fatal("Stopped by the operator (Ctrl-C).")
                }
            }
            // Rewinding, fast-forwarding or shuttling: someone used the deck's buttons.
            log("\(label): the deck is \(ts) — its buttons were used during capture. Stopping it.")
            deck.stop()
            _ = waitForStop(timeout: 30, requireMotion: false)
            return .restart("The tape was moved with the deck's controls at \(where_).")
        }
    }

    // MARK: - Blank-tape search

    private enum SearchResult {
        case resumed, endOfTape, interrupted
        case disturbed(String), failed(String), fatal(String)
    }

    /// Called after a long stretch of blank tape. Fast-forwards while watching the deck's
    /// timecode readout. If the tape runs out, the capture is complete. If timecode shows up,
    /// rewinds into the blank just before it and resumes capture in a new segment.
    private func searchBlank(_ stats: cavc_stats) -> SearchResult {
        Log.shared.clearStatus()
        blankSearchCount += 1
        let lastTimecode = stats.bytes > 0 ? Timecode(stats.tc)?.description : nil
        let blankPlayed = stats.since_data
        let prevFormat = currentFormat, prevMode = currentSignalMode
        log("\(label): \(Int(blankPlayed)) s of blank tape"
            + (lastTimecode.map { " after timecode \($0)" } ?? " from the start of this segment")
            + "; fast-forwarding to look for more recordings.")
        journal.record("blank_search_start", ["last_timecode": lastTimecode ?? "", "blank_played": blankPlayed])

        let afterSegment = endSegmentForSearch()
        var search = BlankSearchRecord(afterSegment: afterSegment, lastTimecode: lastTimecode,
                                       blankPlayedSeconds: blankPlayed, windSeconds: 0, result: "", at: nowISO())
        func finish(_ result: String, found: Timecode? = nil) {
            search.result = result
            search.foundTimecode = found?.description
            record.blankSearches = (record.blankSearches ?? []) + [search]
            library.saveTape(record, in: dir)
            journal.record("blank_search_end", ["result": result, "wind_seconds": search.windSeconds,
                                                "found_timecode": found?.description ?? ""])
        }

        deck.stop()
        _ = waitForStop(timeout: 15, requireMotion: false)
        if interrupted { return .interrupted }
        guard deck.fastForward() else {
            finish("failed")
            return .failed("The deck rejected fast-forward during the blank-tape search; the rest of the tape was not checked.")
        }

        // 1. Wind forward until timecode appears or the tape ends.
        let windStart = Date()
        var sawWinding = false, hits = 0
        var found: Timecode?
        var lastState = Date.distantPast, lastStatus = Date.distantPast
        while found == nil {
            pause(0.04)
            let now = Date(), elapsed = now.timeIntervalSince(windStart)
            if interrupted { deck.stop(); return .interrupted }
            if deck.isGone { return .fatal("The deck disappeared from the FireWire bus.") }
            if let tc = deck.timecode(), sawWinding {
                hits += 1
                if hits >= 2 { found = tc; break }
            } else {
                hits = 0
            }
            if now.timeIntervalSince(lastState) >= 0.25 {
                lastState = now
                if let ts = deck.transportState() {
                    if ts.isWinding { sawWinding = true }
                    else if ts.stable, ts.isStopped, sawWinding || elapsed > 4 {
                        search.windSeconds = elapsed
                        finish("end-of-tape")
                        journal.record("end_of_tape", ["last_timecode": lastTimecode ?? ""])
                        log("\(label): reached the physical end of the tape after \(Int(elapsed)) s of fast-forward; "
                            + "nothing more is recorded on it.")
                        return .endOfTape
                    } else if ts.stable, !ts.isStopped {
                        deck.stop()
                        _ = waitForStop(timeout: 30, requireMotion: false)
                        finish("disturbed")
                        return .disturbed("The deck's controls were used during the blank-tape search (\(ts)).")
                    }
                }
            }
            if elapsed > 400 {
                deck.stop()
                _ = waitForStop(timeout: 15, requireMotion: false)
                finish("failed")
                return .failed("Fast-forward did not reach the end of the tape within 400 s; the rest was not checked.")
            }
            if now.timeIntervalSince(lastStatus) >= 1 {
                lastStatus = now
                Log.shared.status("\(label) blank tape: fast-forwarding to look for more recordings (\(Int(elapsed)) s)")
            }
        }
        Log.shared.clearStatus()
        search.windSeconds = Date().timeIntervalSince(windStart)
        deck.stop()
        _ = waitForStop(timeout: 15, requireMotion: false)
        log("\(label): found a recording (timecode \(found!)) after \(Int(search.windSeconds)) s of fast-forward; "
            + "going back to its start.")

        // 2. We are now a little way into the recording. Ask the deck what format it is.
        var format = (format: prevFormat, signalMode: prevMode)
        var sawTimecode = false
        if deck.play() {
            let start = Date()
            var candidate: (format: TapeFormat, signalMode: UInt8, raw: String)?
            var since = Date()
            while Date().timeIntervalSince(start) < 8 {
                pause(0.1)
                if interrupted { deck.stop(); return .interrupted }
                guard let ts = deck.transportState(), ts.stable, ts.isPlayingForward,
                      deck.timecode() != nil, let out = deck.outputFormat() else { continue }
                sawTimecode = true
                if let c = candidate, c.format == out.format, c.signalMode == out.signalMode {
                    if Date().timeIntervalSince(since) >= 1 { format = (out.format, out.signalMode); break }
                } else {
                    candidate = out
                    since = Date()
                }
            }
            playSeconds += Date().timeIntervalSince(start)
            deck.stop()
            _ = waitForStop(timeout: 15, requireMotion: false)
        }

        // 3. Rewind until the timecode has gone blank again: that is the gap before the recording.
        guard deck.rewind() else {
            finish("failed")
            return .failed("The deck rejected rewind during the blank-tape search.")
        }
        let rewStart = Date()
        let rewLimit = search.windSeconds * 1.5 + 30
        var blankSince: Date?
        var sawMotion = false
        var hitStart = false
        lastState = .distantPast
        while true {
            pause(0.04)
            let now = Date(), elapsed = now.timeIntervalSince(rewStart)
            if interrupted { deck.stop(); return .interrupted }
            if deck.isGone { return .fatal("The deck disappeared from the FireWire bus.") }
            if deck.timecode() != nil {
                sawTimecode = true
                blankSince = nil
            } else if sawTimecode, sawMotion {
                if blankSince == nil { blankSince = now }
                if now.timeIntervalSince(blankSince!) >= 0.5 { break }
            }
            if now.timeIntervalSince(lastState) >= 0.25 {
                lastState = now
                if let ts = deck.transportState() {
                    if ts.isWinding { sawMotion = true }
                    else if ts.stable, ts.isStopped, sawMotion || elapsed > 4 { hitStart = true; break }
                }
            }
            if elapsed > rewLimit { break }
        }
        deck.stop()
        _ = waitForStop(timeout: 15, requireMotion: false)
        if hitStart {
            log("\(label): the rewind ran back to the start of the tape; material already captured will be captured again.")
        }

        // 4. Receiver first, then play, as at the start of the tape.
        do { try openSegment(format: format.format, signalMode: format.signalMode) }
        catch {
            finish("failed")
            return .fatal("Could not restart capture after the blank-tape search: \(error)")
        }
        guard deck.play() else {
            finish("failed")
            return .failed("The deck rejected the play command after the blank-tape search.")
        }
        finish("found-recording", found: found)
        dataStoppedLogged = false
        log("\(label): playing again from the blank just before the recording, as "
            + "\(format.format.rawValue.uppercased()), into \(record.segments.last?.file ?? "a new segment").")
        return .resumed
    }

    /// Closes the current segment ahead of a blank-tape search. A segment that never received
    /// any data (blank leader) is dropped altogether. Returns the file name kept, if any.
    private func endSegmentForSearch() -> String? {
        guard segmentOpen, let seg = record.segments.last else { return record.segments.last?.file }
        let empty = deck.stats().bytes == 0
        closeSegment(because: "blank tape")
        guard empty else { return seg.file }
        try? FileManager.default.removeItem(at: dir.appendingPathComponent(seg.file))
        record.segments.removeLast()
        library.saveTape(record, in: dir)
        journal.record("segment_dropped", ["file": seg.file, "reason": "no data before blank-tape search"])
        return record.segments.last?.file
    }

    private enum StopResolution { case resumed, endOfTape, stuck(String), interrupted }

    /// The deck stopped by itself. Either the tape ran out, or someone pressed stop,
    /// or the deck gave up on a bad stretch. Find out which.
    private func resolveStop(lastTimecode: String) -> StopResolution {
        log("\(label): the deck stopped (last timecode \(lastTimecode)); checking whether this is the end of the tape.")
        // 1. Try to carry on playing.
        if deck.play() {
            let deadline = Date().addingTimeInterval(10)
            var playingSince: Date?
            while Date() < deadline {
                pause(pollInterval)
                if interrupted { return .interrupted }
                drainEvents()
                guard let ts = deck.transportState(), ts.stable else { continue }
                if ts.isPlayingForward {
                    if playingSince == nil { playingSince = Date() }
                    if Date().timeIntervalSince(playingSince!) >= 4 {
                        record.unexpectedStops += 1
                        log("\(label): play resumed, so that was not the end of the tape. "
                            + "A short stretch around \(lastTimecode) may be missing or repeated.")
                        journal.record("resumed_after_stop", ["last_timecode": lastTimecode])
                        return .resumed
                    }
                } else if ts.isStopped, playingSince != nil || Date() > deadline.addingTimeInterval(-6) {
                    break
                }
            }
        }
        // 2. Play will not continue. At the physical end a fast-forward stops again at once.
        guard deck.fastForward() else { return .endOfTape }
        let start = Date()
        var sawWinding = false
        while Date().timeIntervalSince(start) < 8 {
            pause(pollInterval)
            if interrupted { deck.stop(); return .interrupted }
            guard let ts = deck.transportState(), ts.stable else { continue }
            if ts.isWinding { sawWinding = true }
            if ts.isStopped, sawWinding || Date().timeIntervalSince(start) > 3 {
                journal.record("end_of_tape", ["last_timecode": lastTimecode])
                return .endOfTape
            }
        }
        deck.stop()
        _ = waitForStop(timeout: 15, requireMotion: false)
        return .stuck("The deck stopped at \(lastTimecode) and would not resume playing, "
                      + "but the tape is not at its end. The rest of the tape was not captured.")
    }

    // MARK: - Transport helpers

    private enum WindResult { case reachedEnd, interrupted, failed(String) }

    /// Rewinds (or fast-forwards) until the deck stops by itself at the end of the tape.
    private func wind(rewind: Bool, timeout: Double) -> WindResult {
        // A playing deck must be stopped first or the command becomes a picture search.
        if let ts = deck.transportState(), !ts.isStopped {
            deck.stop()
            _ = waitForStop(timeout: 15, requireMotion: false)
        }
        guard rewind ? deck.rewind() : deck.fastForward() else { return .failed("command rejected") }
        if waitForStop(timeout: timeout, requireMotion: true) { return .reachedEnd }
        if interrupted { deck.stop(); return .interrupted }
        deck.stop()
        return .failed("the deck did not stop within \(Int(timeout)) s")
    }

    /// Waits for a stable "stopped". With requireMotion, an initial stopped reading in the
    /// first seconds (before the mechanism has reacted) does not count.
    private func waitForStop(timeout: Double, requireMotion: Bool) -> Bool {
        let start = Date()
        var sawMotion = false
        while Date().timeIntervalSince(start) < timeout {
            pause(0.3)
            if interrupted { return false }
            guard let ts = deck.transportState() else { continue }
            if !ts.isStopped { sawMotion = true }
            if ts.stable, ts.isStopped, !requireMotion || sawMotion || Date().timeIntervalSince(start) > 4 {
                return true
            }
        }
        return false
    }

    /// Plays the head of the tape briefly and asks the deck what it is reading.
    private func detectFormat() -> (format: TapeFormat, signalMode: UInt8, raw: String)? {
        guard deck.play() else { return nil }
        defer {
            deck.stop()
            _ = waitForStop(timeout: 15, requireMotion: false)
        }
        let start = Date()
        var result: (format: TapeFormat, signalMode: UInt8, raw: String)?
        var stableSince: Date?
        // Up to 15 s: long enough to get past a blank leader, where the answer is only a guess.
        while Date().timeIntervalSince(start) < 15 {
            pause(pollInterval)
            if interrupted { return nil }
            guard let ts = deck.transportState(), ts.stable, ts.isPlayingForward else { continue }
            guard let out = deck.outputFormat() else { continue }
            if let r = result, r.format == out.format, r.signalMode == out.signalMode {
                // Settled answer, and the deck is reading real timecode: good enough.
                if let since = stableSince, Date().timeIntervalSince(since) >= 1.5, deck.timecode() != nil { break }
            } else {
                result = out
                stableSince = Date()
            }
        }
        playSeconds += Date().timeIntervalSince(start)
        return result
    }

    private func rewindForStorage() {
        log("\(label): rewinding.")
        if case .failed(let why) = wind(rewind: true, timeout: 400) {
            log("\(label): final rewind did not finish (\(why)).")
        }
    }

    // MARK: - Segments

    private func openSegment(format: TapeFormat, signalMode: UInt8) throws {
        let n = record.segments.count + 1
        let name = String(format: "%@_s%02d.%@", id, n, format.fileExtension)
        try deck.startStream(format: format, dvMode: signalMode, path: dir.appendingPathComponent(name).path)
        currentFormat = format
        currentSignalMode = signalMode
        segmentOpen = true
        record.segments.append(SegmentRecord(file: name, format: format,
                                             signalMode: String(format: "0x%02X", signalMode), startedAt: nowISO()))
        library.saveTape(record, in: dir)
        journal.record("segment_start", ["file": name, "format": format.rawValue,
                                         "signal_mode": String(format: "0x%02X", signalMode)])
    }

    private func closeSegment(because reason: String) {
        guard segmentOpen else { return }
        segmentOpen = false
        deck.stopStream()
        drainEvents()
        let stats = deck.stats()
        updateSegmentTotals(stats)
        let i = record.segments.count - 1
        if var run = record.segments[i].runs.last, run.endOffset == nil {
            run.endOffset = stats.bytes
            run.endTimecode = Timecode(stats.tc)?.description
            run.endRecDate = recDateString(stats.date)
            record.segments[i].runs[record.segments[i].runs.count - 1] = run
        }
        record.segments[i].endedAt = nowISO()
        record.segments[i].endedBecause = reason
        library.saveTape(record, in: dir)
        journal.record("segment_end", ["file": record.segments[i].file, "bytes": stats.bytes, "reason": reason,
                                       "dv_wrong_mode": stats.dv_wrong_mode, "dv_dropped": stats.dv_dropped,
                                       "dv_damaged": stats.dv_damaged])
    }

    private func updateSegmentTotals(_ s: cavc_stats) {
        guard !record.segments.isEmpty else { return }
        let i = record.segments.count - 1
        record.segments[i].bytes = s.bytes
        record.segments[i].captureSeconds = s.elapsed
        record.segments[i].videoFrames = currentFormat == .hdv ? s.pictures : s.units
        record.segments[i].continuityErrors = s.cc_errors
        record.segments[i].syncErrors = s.sync_errors
        record.segments[i].dvDroppedFrames = s.dv_dropped
        record.segments[i].dvCorruptFrames = s.dv_corrupt
        if currentFormat == .dv {
            record.segments[i].dvDamagedFrames = s.dv_damaged
            record.segments[i].dvBadBlocksByHead = [s.dv_bad_blocks_a, s.dv_bad_blocks_b]
        }
        if currentFormat == .hdv, s.width > 0 {
            record.segments[i].video = VideoInfo(width: Int(s.width), height: Int(s.height),
                                                 frameRate: s.frame_rate, bitRate: Int(s.bit_rate))
            record.segments[i].hasAudio = s.have_audio != 0
            record.segments[i].hasTimecodeStream = s.have_aux != 0
        }
    }

    // MARK: - Stream events

    private func drainEvents() {
        while let e = deck.nextEvent() { handle(e) }
    }

    private func handle(_ e: cavc_event) {
        guard !record.segments.isEmpty else { return }
        let i = record.segments.count - 1
        let tcBefore = Timecode(e.tc_before)?.description
        let tcAfter = Timecode(e.tc_after)?.description
        let dateBefore = recDateString(e.date_before)
        let dateAfter = recDateString(e.date_after)
        if let date = dateAfter, let check = checkRecDate, !recDateChecked {
            recDateChecked = true
            wrongTape = check(date)
            journal.record("tape_check", ["first_rec_date": date, "result": wrongTape ?? "ok"])
            if let why = wrongTape { log("\(label): \(why)") }
        }

        func closeRun(at offset: UInt64, timecode: String?, date: String?) {
            guard var run = record.segments[i].runs.last, run.endOffset == nil else { return }
            run.endOffset = offset
            run.endTimecode = timecode
            run.endRecDate = date
            record.segments[i].runs[record.segments[i].runs.count - 1] = run
        }

        switch Int(e.type) {
        case CAVC_EV_FIRST_DATA:
            journal.record("data", ["offset": e.offset, "t": e.t])

        case CAVC_EV_DISCONTINUITY:
            let firstOfRun = e.a & 4 != 0, tcJump = e.a & 1 != 0, dateJump = e.a & 2 != 0
            if firstOfRun || tcJump {
                if tcJump { closeRun(at: e.offset, timecode: tcBefore, date: dateBefore) }
                let afterGap = !record.segments[i].gaps.isEmpty && !record.segments[i].runs.isEmpty
                let reason = tcJump ? "timecode-jump" : (afterGap ? "after-gap" : "start")
                record.segments[i].runs.append(RunRecord(startOffset: e.offset, startTimecode: tcAfter,
                                                         startRecDate: dateAfter, reason: reason))
                journal.record("timecode_run", ["offset": e.offset, "reason": reason, "from": tcBefore ?? "",
                                                "to": tcAfter ?? "", "rec_date": dateAfter ?? ""])
                if tcJump { log("\(label): timecode jumps \(tcBefore ?? "?") -> \(tcAfter ?? "?") (new recording run).") }
            } else if dateJump {
                record.segments[i].scenes.append(SceneRecord(offset: e.offset, timecode: tcAfter,
                                                             recDateBefore: dateBefore, recDate: dateAfter))
                journal.record("scene", ["offset": e.offset, "timecode": tcAfter ?? "",
                                         "from": dateBefore ?? "", "to": dateAfter ?? ""])
            }

        case CAVC_EV_GAP:
            closeRun(at: e.offset, timecode: tcBefore, date: dateBefore)
            record.segments[i].gaps.append(GapRecord(offset: e.offset, seconds: e.seconds,
                                                     captureSeconds: e.t, timecodeBefore: tcBefore))
            journal.record("gap", ["offset": e.offset, "seconds": e.seconds, "t": e.t, "timecode_before": tcBefore ?? ""])
            if let warning = readMonitor.noteGap(now: Date()) { warnReadTrouble(warning, deck.stats()) }
            log("\(label): no data for \(String(format: "%.1f", e.seconds)) s after \(tcBefore ?? "?") (blank or unreadable tape).")

        case CAVC_EV_ERROR_BURST:
            record.segments[i].errorBursts.append(ErrorBurstRecord(
                offset: e.offset, offsetEnd: e.offset_end, count: e.count, captureSeconds: e.t,
                timecodeStart: tcBefore, timecodeEnd: tcAfter))
            journal.record("error_burst", ["offset": e.offset, "offset_end": e.offset_end, "count": e.count,
                                           "t": e.t, "timecode_start": tcBefore ?? "", "timecode_end": tcAfter ?? ""])
            log("\(label): \(e.count) error(s) between \(tcBefore ?? "?") and \(tcAfter ?? "?").")

        case CAVC_EV_STREAM_INFO:
            let s = deck.stats()
            log("\(label): video \(s.width)x\(s.height) at \(String(format: "%.2f", s.frame_rate)) fps, "
                + "\(s.bit_rate / 1_000_000) Mbit/s; audio \(s.have_audio != 0 ? "yes" : "NO"); "
                + "timecode stream \(s.have_aux != 0 ? "yes" : "NO").")
            journal.record("stream_info", ["width": s.width, "height": s.height, "frame_rate": s.frame_rate,
                                           "bit_rate": s.bit_rate, "audio": s.have_audio != 0, "aux": s.have_aux != 0])

        case CAVC_EV_STREAM_MSG:
            journal.record("receiver_message", ["msg": e.a, "param": e.b, "t": e.t, "offset": e.offset])

        case CAVC_EV_DEVICE_MSG:
            journal.record("device_message", ["type": String(format: "0x%08X", e.a), "t": e.t])

        case CAVC_EV_LOG:
            let text = withUnsafeBytes(of: e.text) { raw in
                String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
            }
            journal.record("library_log", ["text": text])

        default:
            break
        }
    }

    private func errorTotal(_ s: cavc_stats) -> UInt64 {
        s.cc_errors + s.sync_errors + s.dv_dropped + s.dv_corrupt + s.dv_damaged
    }

    private func warnReadTrouble(_ warning: String, _ s: cavc_stats) {
        let at = Timecode(s.tc)?.description ?? "unknown timecode"
        let msg = "\(label): \(warning) near \(at). Dirty heads or damaged tape; consider stopping (Ctrl-C), "
            + "running a cleaning cassette, and capturing this tape again."
        log(msg)
        journal.record("read_trouble", ["timecode": at, "detail": warning])
        onReadTrouble?("\(label): reading badly", msg)
    }

    private func showStatus(_ s: cavc_stats) {
        let seg = record.segments.count
        let tc = Timecode(s.tc)?.description ?? "--:--:--:--"
        let date = recDateString(s.date) ?? "no rec date"
        let errors = errorTotal(s)
        let quiet = s.since_data > 2 ? String(format: "  NO DATA %.0fs", s.since_data) : ""
        Log.shared.status("\(label) s\(String(format: "%02d", seg)) \(currentFormat.rawValue.uppercased())  tc \(tc)  rec \(date)  "
                          + "\(sizeString(s.bytes))  \(durationString(s.elapsed))  errors \(errors)\(quiet)")
    }
}
