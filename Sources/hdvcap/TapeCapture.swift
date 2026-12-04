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
    private var dataStoppedLogged = false

    init(deck: Deck, library: Library, id: String) {
        self.deck = deck
        self.library = library
        self.id = id
        dir = library.tapeDir(id)
        record = TapeRecord(id: id, status: .inProgress, attempt: 1,
                            deck: "\(deck.vendor) \(deck.name)", startedAt: nowISO())
    }

    var finalRecord: TapeRecord { record }
    var headSeconds: Double { playSeconds }

    // MARK: - Top level

    func run() -> TapeOutcome {
        record.attempt = library.archiveAttempt(id)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            journal = try Journal(dir.appendingPathComponent("events.jsonl"))
            Log.shared.tapeLog = try AppendFile(dir.appendingPathComponent("capture.log"))
        } catch {
            return .fatal("Cannot write to \(dir.path): \(error.localizedDescription)")
        }
        defer { Log.shared.tapeLog = nil }

        library.saveTape(record)   // "in-progress" on disk before the tape moves
        journal.record("tape_start", ["tape": id, "attempt": record.attempt, "deck": record.deck])
        log("\(id): starting (attempt \(record.attempt)).")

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
        library.saveTape(record)
        journal.record("tape_end", ["status": record.status.rawValue, "note": record.note ?? "",
                                    "bytes": record.totalBytes, "errors": record.totalErrors])
        log("\(id): \(record.status.rawValue) — \(sizeString(record.totalBytes)) in \(record.segments.count) segment(s), "
            + "\(record.totalErrors) stream error(s)" + (record.note.map { ". \($0)" } ?? "."))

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
        log("\(id): rewinding to the start.")
        switch wind(rewind: true, timeout: 400) {
        case .reachedEnd: break
        case .interrupted: return .fatal("Interrupted during rewind.")
        case .failed(let why): return .incomplete("Rewind failed: \(why)")
        }

        // Find out what the tape holds before the real pass: a stopped deck always claims DV.
        guard let detected = detectFormat() else {
            if interrupted { return .fatal("Interrupted during format detection.") }
            return .incomplete("The deck would not play this tape.")
        }
        log("\(id): tape starts as \(detected.format.rawValue.uppercased()) (\(detected.raw)).")
        journal.record("format_detected", ["format": detected.format.rawValue, "raw": detected.raw])

        if case .interrupted = wind(rewind: true, timeout: 120) { return .fatal("Interrupted during rewind.") }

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
        let playStart = Date()
        defer { playSeconds += Date().timeIntervalSince(playStart) }

        while true {
            pause(pollInterval)
            drainEvents()
            let stats = deck.stats()

            if interrupted { return .fatal("Stopped by the operator (Ctrl-C).") }
            if deck.isGone { return .fatal("The deck disappeared from the FireWire bus.") }
            if stats.write_errno != 0 {
                return .fatal("Writing to disk failed: \(String(cString: strerror(stats.write_errno))).")
            }

            let now = Date()
            if now.timeIntervalSince(lastSync) >= 5 { deck.sync(); lastSync = now }
            if now.timeIntervalSince(lastCheckpoint) >= 30 {
                lastCheckpoint = now
                updateSegmentTotals(stats)
                library.saveTape(record)
                journal.record("checkpoint", ["bytes": stats.bytes, "timecode": Timecode(stats.tc)?.description ?? "",
                                              "errors": stats.cc_errors + stats.sync_errors + stats.dv_dropped + stats.dv_corrupt])
            }
            if now.timeIntervalSince(lastStatus) >= 1 { lastStatus = now; showStatus(stats) }

            // Say so when the picture runs out; the tape still plays to its physical end.
            if stats.bytes > 0, stats.since_data > 5, !dataStoppedLogged {
                dataStoppedLogged = true
                let last = Timecode(stats.tc)?.description ?? "unknown"
                log("\(id): no data since timecode \(last) (blank or unreadable tape); still playing to the end.")
                journal.record("data_stopped", ["last_timecode": last, "bytes": stats.bytes])
            } else if stats.since_data < 1 {
                dataStoppedLogged = false
            }
            if let limit = testLimit, Date().timeIntervalSince(playStart) >= limit {
                log("\(id): test limit of \(Int(limit)) s reached; treating as end of tape.")
                return .complete
            }

            guard let ts = deck.transportState() else {
                noStatePolls += 1
                if noStatePolls == 40 { log("\(id): the deck has not answered status requests for 10 s.") }
                if noStatePolls >= 240 { return .fatal("The deck stopped answering for 60 s.") }
                continue
            }
            noStatePolls = 0
            guard ts.stable else { continue }

            if ts.isPlayingForward {
                // Follow format changes (DV <-> HDV on one tape), but only once the current
                // receiver has gone quiet, so a deck guessing on blank tape cannot cost data.
                if let out = deck.outputFormat(),
                   out.format != currentFormat || (out.format == .dv && out.signalMode != currentSignalMode),
                   stats.since_data > 1.0 {
                    mismatchPolls += 1
                    if mismatchPolls >= 3 {
                        mismatchPolls = 0
                        log("\(id): format changed to \(out.format.rawValue.uppercased()) (\(out.raw)) near "
                            + "\(Timecode(stats.tc)?.description ?? "unknown timecode"); starting a new segment.")
                        journal.record("format_change", ["to": out.format.rawValue, "raw": out.raw,
                                                         "last_timecode": Timecode(stats.tc)?.description ?? ""])
                        closeSegment(because: "format change")
                        do { try openSegment(format: out.format, signalMode: out.signalMode) }
                        catch { return .fatal("Could not restart capture after a format change: \(error)") }
                    }
                } else {
                    mismatchPolls = 0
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
                log("\(id): deck was paused at \(where_); resuming play.")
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
            log("\(id): the deck is \(ts) — its buttons were used during capture. Stopping it.")
            deck.stop()
            _ = waitForStop(timeout: 30, requireMotion: false)
            return .restart("The tape was moved with the deck's controls at \(where_).")
        }
    }

    private enum StopResolution { case resumed, endOfTape, stuck(String), interrupted }

    /// The deck stopped by itself. Either the tape ran out, or someone pressed stop,
    /// or the deck gave up on a bad stretch. Find out which.
    private func resolveStop(lastTimecode: String) -> StopResolution {
        log("\(id): the deck stopped (last timecode \(lastTimecode)); checking whether this is the end of the tape.")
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
                        log("\(id): play resumed, so that was not the end of the tape. "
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
        log("\(id): rewinding.")
        if case .failed(let why) = wind(rewind: true, timeout: 400) {
            log("\(id): final rewind did not finish (\(why)).")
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
        library.saveTape(record)
        journal.record("segment_start", ["file": name, "format": format.rawValue])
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
        library.saveTape(record)
        journal.record("segment_end", ["file": record.segments[i].file, "bytes": stats.bytes, "reason": reason])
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
                if tcJump { log("\(id): timecode jumps \(tcBefore ?? "?") -> \(tcAfter ?? "?") (new recording run).") }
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
            log("\(id): no data for \(String(format: "%.1f", e.seconds)) s after \(tcBefore ?? "?") (blank or unreadable tape).")

        case CAVC_EV_ERROR_BURST:
            record.segments[i].errorBursts.append(ErrorBurstRecord(
                offset: e.offset, offsetEnd: e.offset_end, count: e.count, captureSeconds: e.t,
                timecodeStart: tcBefore, timecodeEnd: tcAfter))
            journal.record("error_burst", ["offset": e.offset, "offset_end": e.offset_end, "count": e.count,
                                           "t": e.t, "timecode_start": tcBefore ?? "", "timecode_end": tcAfter ?? ""])
            log("\(id): \(e.count) stream error(s) between \(tcBefore ?? "?") and \(tcAfter ?? "?").")

        case CAVC_EV_STREAM_INFO:
            let s = deck.stats()
            log("\(id): video \(s.width)x\(s.height) at \(String(format: "%.2f", s.frame_rate)) fps, "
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

    private func showStatus(_ s: cavc_stats) {
        let seg = record.segments.count
        let tc = Timecode(s.tc)?.description ?? "--:--:--:--"
        let date = recDateString(s.date) ?? "no rec date"
        let errors = s.cc_errors + s.sync_errors + s.dv_dropped + s.dv_corrupt
        let quiet = s.since_data > 2 ? String(format: "  NO DATA %.0fs", s.since_data) : ""
        Log.shared.status("\(id) s\(String(format: "%02d", seg)) \(currentFormat.rawValue.uppercased())  tc \(tc)  rec \(date)  "
                          + "\(sizeString(s.bytes))  \(durationString(s.elapsed))  errors \(errors)\(quiet)")
    }
}
