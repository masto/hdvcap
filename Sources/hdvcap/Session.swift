import Foundation

/// The bulk loop: wait for a tape, capture it, eject, notify, repeat.
final class Session {
    private let config: Config
    private let library: Library
    private let notifier: Notifier
    private let deck: Deck
    private let assumeYes: Bool
    private let once: Bool
    private let noEject: Bool
    private var cleaningAnnounced = false
    var testLimit: Double?

    init(config: Config, library: Library, deck: Deck, assumeYes: Bool, once: Bool, noEject: Bool) {
        self.config = config
        self.library = library
        self.deck = deck
        self.assumeYes = assumeYes
        self.once = once
        self.noEject = noEject
        notifier = Notifier(config: config)
    }

    func run() -> Int32 {
        log("Deck: \(deck.vendor) \(deck.name). Library: \(library.root.path).")
        if config.ntfyTopic == nil { log("Phone notifications are off (no ntfy topic configured).") }

        var redo = reviewInterruptedTapes()
        var first = true

        while !interrupted {
            checkCleaning()
            guard checkDiskSpace() else { return 1 }

            let id = redo ?? Library.tapeID(library.state.nextTape)
            guard waitForTape(id: id, isRedo: redo != nil, firstRound: first) else { break }
            first = false

            if redo == nil {
                // Reserve the ID before the tape moves, so a crash can never hand it out twice.
                library.state.nextTape += 1
                library.save()
            }
            redo = nil

            let (outcome, record) = captureTape(id)
            if let code = finishTape(id, outcome, record) { return code }
            if once { break }
            waitForRemoval()
        }
        log("Session ended.")
        return 0
    }

    /// Captures tapes that are already in the library again, each into a new `recapture-N/`
    /// folder next to the original files, which are never touched.
    func recapture(_ ids: [String]) -> Int32 {
        log("Deck: \(deck.vendor) \(deck.name). Library: \(library.root.path). Recapturing \(ids.joined(separator: ", ")).")
        if config.ntfyTopic == nil { log("Phone notifications are off (no ntfy topic configured).") }

        for (i, id) in ids.enumerated() {
            if interrupted { break }
            checkCleaning()
            guard checkDiskSpace() else { return 1 }
            library.closeInterruptedRecaptures(id)
            let n = (library.recaptures(id).last ?? 0) + 1
            guard waitForTape(id: id, isRedo: false, firstRound: i == 0, recapture: true) else { break }
            let check = library.loadTape(id).flatMap(Session.recDateCheck)
            if check == nil { log("\(id): the original capture has no recording dates, so the tape cannot be checked.") }
            let (outcome, record) = captureTape(id, recapture: n, checkRecDate: check)
            if let code = finishTape("\(id) recapture-\(n)", outcome, record) { return code }
            if i < ids.count - 1 { waitForRemoval() }
        }
        log("Session ended.")
        return 0
    }

    /// A check for a recapture: the first recording date read off the tape must be within
    /// 30 minutes of a date the original capture logged (the start or end of a timecode run,
    /// or either side of a scene change). Both passes start from the beginning of the tape, so
    /// the right tape matches near its first date. It catches the wrong cassette in most cases;
    /// one recorded the same day can still pass. Nil when the original has no dates (blank or
    /// non-camera tape).
    static func recDateCheck(_ original: TapeRecord) -> ((String) -> String?)? {
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.timeZone = TimeZone(identifier: "UTC")
        fmt.dateFormat = "yyyy-MM-dd HH:mm:ss"
        var logged: [String?] = []
        for seg in original.segments {
            for r in seg.runs { logged += [r.startRecDate, r.endRecDate] }
            for sc in seg.scenes { logged += [sc.recDateBefore, sc.recDate] }
        }
        let dates = logged.compactMap { $0.flatMap(fmt.date(from:)) }
        guard let first = dates.min(), let last = dates.max() else { return nil }
        let id = original.id
        return { seen in
            guard let d = fmt.date(from: seen) else { return nil }
            if dates.contains(where: { abs($0.timeIntervalSince(d)) <= 1800 }) { return nil }
            return "This does not look like \(id): the first recording date on it is \(seen), but \(id) "
                + "was recorded between \(fmt.string(from: first)) and \(fmt.string(from: last)). Stopping this tape."
        }
    }

    // MARK: - Steps

    /// Captures one tape (or one recapture of it), starting over up to three times when the
    /// transport was disturbed.
    private func captureTape(_ id: String, recapture: Int? = nil,
                             checkRecDate: ((String) -> String?)? = nil) -> (TapeOutcome, TapeRecord?) {
        var outcome = TapeOutcome.incomplete("not started")
        var record: TapeRecord?
        let label = recapture.map { "\(id) recapture-\($0)" } ?? id
        for attempt in 1...3 {
            let capture = TapeCapture(deck: deck, library: library, id: id, recapture: recapture)
            capture.testLimit = testLimit
            capture.blankSearchAfter = config.blankSearchSeconds
            capture.headHoursSinceCleaning = library.state.headSecondsSinceCleaning / 3600
            capture.checkRecDate = checkRecDate
            capture.onReadTrouble = { [notifier] title, body in notifier.send(title, body, priority: .high) }
            outcome = capture.run()
            record = capture.finalRecord
            library.state.headSecondsSinceCleaning += capture.headSeconds
            library.state.headSecondsTotal += capture.headSeconds
            library.save()
            guard case .restart(let why) = outcome else { break }
            if attempt == 3 {
                outcome = .incomplete("Gave up after three attempts: \(why)")
            } else {
                log("\(label): \(why) Capturing it again from the start; the partial files are kept.")
                notifier.send("\(label): starting over", why, priority: .high)
            }
        }
        library.state.tapesSinceCleaning += 1
        library.save()
        return (outcome, record)
    }

    /// Ejects the tape and sends the notification. Returns an exit code if the session must stop.
    private func finishTape(_ label: String, _ outcome: TapeOutcome, _ record: TapeRecord?) -> Int32? {
        let summary = record.map(summarize) ?? ""
        switch outcome {
        case .complete:
            ejectTape()
            notifier.send("\(label) done — swap tapes", summary)
        case .incomplete(let why), .restart(let why):
            ejectTape()
            notifier.send("\(label) INCOMPLETE — swap tapes", "\(why)\n\(summary)", priority: .high)
        case .fatal(let why):
            log("Stopping: \(why)")
            if !interrupted { notifier.send("hdvcap stopped at \(label)", why, priority: .urgent) }
            return interrupted ? 130 : 1
        }
        return nil
    }

    /// Tapes left "in-progress" by a crash or power cut are marked incomplete; the most
    /// recent one can be redone if it is still in the deck.
    private func reviewInterruptedTapes() -> String? {
        let pending = library.interruptedTapes()
        guard !pending.isEmpty else { return nil }
        for id in pending {
            if var r = library.loadTape(id) {
                r.status = .incomplete
                r.note = "Capture was interrupted (crash, kill or power loss); found at next start."
                r.finishedAt = nowISO()
                library.saveTape(r)
            }
            log("\(id) was interrupted last time. Its partial files are kept.")
        }
        guard let last = pending.last, deck.cassettePresent() == true else { return nil }
        if assumeYes { return last }
        print("A tape is in the deck. If it is \(last), press Enter to capture it again from the start.")
        print("Type n and Enter if it is a different tape: ", terminator: "")
        let answer = readLine()?.trimmingCharacters(in: .whitespaces).lowercased() ?? "n"
        return answer.isEmpty || answer == "y" ? last : nil
    }

    private func waitForTape(id: String, isRedo: Bool, firstRound: Bool, recapture: Bool = false) -> Bool {
        if deck.cassettePresent() == true {
            if isRedo || assumeYes { return true }
            if firstRound {
                print(recapture ? "A tape is already in the deck. If it is \(id), press Enter to capture it again"
                                : "A tape is already in the deck. Label it \(id) and press Enter to capture it")
                print("(or type e and Enter to eject it): ", terminator: "")
                let answer = readLine()?.trimmingCharacters(in: .whitespaces).lowercased() ?? "e"
                if answer.isEmpty || answer == "y" { return true }
                ejectTape()
                waitForRemoval()
            }
        }
        log(recapture ? "Next: insert tape \(id) to capture it again." : "Next tape is \(id). Write \(id) on it and insert it.")
        var announcedAt = Date()
        while !interrupted {
            if deck.isGone { log("The deck disappeared from the FireWire bus."); return false }
            if deck.cassettePresent() == true {
                let m = deck.mediumInfo()
                log(String(format: "Tape detected [%02X %02X]; waiting for it to load.", m?.type ?? 0, m?.grade ?? 0))
                pause(6)
                return !interrupted
            }
            if Date().timeIntervalSince(announcedAt) > 1800 {
                announcedAt = Date()
                notifier.send("hdvcap is waiting", "Insert tape \(id).")
            }
            Log.shared.status("Waiting for tape \(id)…")
            pause(1)
        }
        return false
    }

    private func waitForRemoval() {
        var reminded = false
        let start = Date()
        while !interrupted, deck.cassettePresent() == true {
            if !reminded, Date().timeIntervalSince(start) > 20 {
                reminded = true
                log("The tape is still in the deck. Remove it to continue.")
            }
            pause(1)
        }
        if !interrupted {
            let m = deck.mediumInfo()
            log(m.map { String(format: "Tape removed [%02X %02X].", $0.type, $0.grade) } ?? "Tape removed [no answer].")
        }
    }

    private func ejectTape() {
        if noEject { log("Leaving the tape in the deck (--no-eject)."); return }
        pause(1)
        if deck.eject() { log("Ejecting.") }
        else { log("Press EJECT on the deck and take the tape out (this deck does not eject by remote command).") }
    }

    private func checkCleaning() {
        let hours = library.state.headSecondsSinceCleaning / 3600
        guard hours >= config.cleaningHours, !cleaningAnnounced else { return }
        cleaningAnnounced = true
        let msg = String(format: "%.0f hours of play since the last head cleaning (%d tapes). "
                         + "Run a cleaning cassette, then `hdvcap cleaned`.", hours, library.state.tapesSinceCleaning)
        log(msg)
        notifier.send("Head cleaning due", msg)
    }

    private func checkDiskSpace() -> Bool {
        guard let free = library.freeBytes() else { return true }
        if free < 20_000_000_000 {
            let msg = "Only \(sizeString(free)) free on the library disk; a tape needs up to 14 GB."
            log(msg)
            notifier.send("hdvcap stopped: disk nearly full", msg, priority: .urgent)
            return false
        }
        return true
    }

    private func summarize(_ r: TapeRecord) -> String {
        let runs = r.segments.reduce(0) { $0 + $1.runs.count }
        let formats = Set(r.segments.map { $0.format.rawValue.uppercased() }).sorted().joined(separator: "+")
        var parts = ["\(durationString(r.totalCaptureSeconds)) played", sizeString(r.totalBytes), formats,
                     "\(runs) timecode run(s)", "\(r.totalErrors) error(s)"]
        if let searches = r.blankSearches, !searches.isEmpty {
            parts.append("\(searches.count) blank stretch(es) skipped")
        }
        if r.unexpectedStops > 0 { parts.append("\(r.unexpectedStops) unexpected stop(s)") }
        return parts.joined(separator: ", ")
    }
}
