import CAVC
import Foundation

let usage = """
    hdvcap — bulk capture of HDV/DV tapes from a FireWire deck

    usage:
      hdvcap run [--yes] [--once] [--no-eject]   capture tapes one after another
      hdvcap recapture [--yes] [--no-eject] <ID>...
                                      capture tapes in the library again, in the order given;
                                      each pass goes to <ID>/recapture-N/, the original is kept
      hdvcap status                   deck state and library summary
      hdvcap doctor                   check deck access, disk and notifications
      hdvcap eject                    eject the tape
      hdvcap cleaned                  record that the heads were just cleaned
      hdvcap config [--library <dir>] [--ntfy-topic <topic>] [--ntfy-server <url>] [--cleaning-hours <n>]
                    [--blank-search <seconds, 0 = off>]
      hdvcap notify-test              send a test notification

    options:
      --library <dir>   use this library folder for one command (overrides the configured one)
      --yes             do not ask before capturing a tape that is already in the deck
      --once            stop after one tape
      --no-eject        leave the tape in the deck when it is done (use with --once)
    """

func fail(_ message: String, code: Int32 = 1) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(code)
}

var args = Array(CommandLine.arguments.dropFirst())
guard let command = args.first else { print(usage); exit(64) }
args.removeFirst()

func flag(_ name: String) -> Bool {
    if let i = args.firstIndex(of: name) { args.remove(at: i); return true }
    return false
}

func option(_ name: String) -> String? {
    guard let i = args.firstIndex(of: name) else { return nil }
    guard i + 1 < args.count else { fail("\(name) needs a value") }
    let v = args[i + 1]
    args.removeSubrange(i...i + 1)
    return v
}

var config = Config.load()
let libraryOverride = option("--library")

func openLibrary() -> Library {
    guard let path = libraryOverride ?? config.library else {
        fail("No library folder set. Run: hdvcap config --library /path/to/folder")
    }
    let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
    do {
        let lib = try Library(root: url)
        Log.shared.openLibraryLog(url.appendingPathComponent("hdvcap.log"))
        return lib
    } catch {
        fail("Cannot use library folder \(url.path): \(error.localizedDescription)")
    }
}

/// Keeps the Mac awake for as long as this process lives.
func keepAwake() {
    let caffeinate = Process()
    caffeinate.executableURL = URL(fileURLWithPath: "/usr/bin/caffeinate")
    caffeinate.arguments = ["-i", "-m", "-w", "\(ProcessInfo.processInfo.processIdentifier)"]
    try? caffeinate.run()
}

func openDeck() -> Deck {
    do { return try Deck() }
    catch { fail("\(error)") }
}

switch command {
case "run":
    let yes = flag("--yes"), once = flag("--once"), noEject = flag("--no-eject")
    let testLimit = option("--test-limit").flatMap(Double.init)
    guard args.isEmpty else { fail("Unknown argument: \(args[0])\n\n\(usage)", code: 64) }
    let library = openLibrary()
    let deck = openDeck()
    installSignalHandlers()
    keepAwake()
    let session = Session(config: config, library: library, deck: deck, assumeYes: yes, once: once, noEject: noEject)
    session.testLimit = testLimit
    exit(session.run())

case "recapture":
    let yes = flag("--yes"), noEject = flag("--no-eject")
    let testLimit = option("--test-limit").flatMap(Double.init)
    if let bad = args.first(where: { $0.hasPrefix("-") }) { fail("Unknown option: \(bad)\n\n\(usage)", code: 64) }
    guard !args.isEmpty else { fail("Name the tapes to capture again, e.g. hdvcap recapture T060 T061", code: 64) }
    let library = openLibrary()
    // Accept T060, t060 or 60.
    let ids: [String] = args.map { arg in
        let digits = arg.uppercased().hasPrefix("T") ? String(arg.dropFirst()) : arg
        guard let n = Int(digits) else { fail("Not a tape ID: \(arg)") }
        let id = Library.tapeID(n)
        guard library.loadTape(id) != nil else { fail("\(id) is not in the library at \(library.root.path).") }
        return id
    }
    guard Set(ids).count == ids.count else { fail("A tape is named twice.") }
    let deck = openDeck()
    installSignalHandlers()
    keepAwake()
    let session = Session(config: config, library: library, deck: deck, assumeYes: yes, once: false, noEject: noEject)
    session.testLimit = testLimit
    exit(session.recapture(ids))

case "status":
    let deck = openDeck()
    print("Deck:       \(deck.vendor) \(deck.name)")
    print("Transport:  \(deck.transportState()?.description ?? "no answer")")
    if let m = deck.mediumInfo() {
        print(String(format: "Cassette:   %@ [%02X %02X]", m.type == 0x60 ? "none" : "loaded", m.type, m.grade))
    } else {
        print("Cassette:   no answer")
    }
    print("Timecode:   \(deck.timecode()?.description ?? "none (blank tape or tape start/end)")")
    if libraryOverride != nil || config.library != nil {
        let library = openLibrary()
        let ids = library.allTapeIDs()
        let records = ids.compactMap { library.loadTape($0) }
        let bytes = records.reduce(UInt64(0)) { $0 + $1.totalBytes }
        print("Library:    \(library.root.path)")
        print("Tapes:      \(ids.count) (\(records.filter { $0.status == .complete }.count) complete, "
              + "\(records.filter { $0.status != .complete }.count) not complete), \(sizeString(bytes))")
        print("Next ID:    \(Library.tapeID(library.state.nextTape))")
        print(String(format: "Head time:  %.1f h since cleaning (reminder at %.0f h), %.1f h total",
                     library.state.headSecondsSinceCleaning / 3600, config.cleaningHours,
                     library.state.headSecondsTotal / 3600))
        for r in records where r.status != .complete {
            print("  \(r.id): \(r.status.rawValue) — \(r.note ?? "")")
        }
    }

case "doctor":
    var ok = true
    do {
        let deck = try Deck()
        print("ok    deck: \(deck.vendor) \(deck.name), \(deck.transportState()?.description ?? "no transport answer")")
    } catch {
        ok = false
        print("FAIL  deck: \(error)")
    }
    if let path = libraryOverride ?? config.library {
        let library = openLibrary()
        if let free = library.freeBytes() {
            print("\(free > 20_000_000_000 ? "ok  " : "FAIL")  library: \(path), \(sizeString(free)) free")
            if free <= 20_000_000_000 { ok = false }
        }
    } else {
        ok = false
        print("FAIL  library: not configured (hdvcap config --library <dir>)")
    }
    if let topic = config.ntfyTopic {
        print("ok    notifications: \(config.ntfyServer)/\(topic) (send one with: hdvcap notify-test)")
    } else {
        print("warn  notifications: no ntfy topic configured")
    }
    exit(ok ? 0 : 1)

case "rawcap":
    // Debugging aid: hdvcap rawcap <hdv|dv> <dv signal mode, hex> <seconds> <file>
    // Starts the receiver, plays from the current position and prints receiver counters.
    let land = flag("--land"), prime = flag("--prime")
    guard args.count == 4, let fmt = TapeFormat(rawValue: args[0]), let mode = UInt8(args[1], radix: 16),
          let secs = Double(args[2]) else { fail("usage: hdvcap rawcap <hdv|dv> <mode hex> <seconds> <file>", code: 64) }
    let deck = openDeck()
    if land || prime {
        if prime {   // open and close an HDV receiver first, as a search after an HDV segment does
            do { try deck.startStream(format: .hdv, dvMode: 0, path: args[3] + ".prime") } catch { fail("\(error)") }
            pause(3); deck.stopStream()
            try? FileManager.default.removeItem(atPath: args[3] + ".prime")
        }
        if land {
            deck.rewind()
            var seen = false, blankSince: Date?
            while !interrupted {
                pause(0.04)
                if deck.timecode() != nil { seen = true; blankSince = nil }
                else if seen { if blankSince == nil { blankSince = Date() }
                               if Date().timeIntervalSince(blankSince!) >= 0.5 { break } }
            }
            deck.stop(); pause(3)
            print("landed in blank; deck tc \(deck.timecode()?.description ?? "-")")
        }
    }
    do { try deck.startStream(format: fmt, dvMode: mode, path: args[3]) } catch { fail("\(error)") }
    deck.play()
    let t0 = Date()
    while Date().timeIntervalSince(t0) < secs, !interrupted {
        pause(1)
        let s = deck.stats()
        let out = deck.outputFormat()?.raw ?? "?"
        print("bytes \(s.bytes) units \(s.units) dropped \(s.dv_dropped) corrupt \(s.dv_corrupt) wrongMode \(s.dv_wrong_mode) "
              + "tc \(Timecode(s.tc)?.description ?? "-") deck tc \(deck.timecode()?.description ?? "-") \(out)")
        while let e = deck.nextEvent() { if Int(e.type) == CAVC_EV_STREAM_MSG { print("  receiver message \(e.a) param \(e.b)") } }
    }
    deck.stopStream()
    if let n = ProcessInfo.processInfo.environment["HDVCAP_CYCLES"].flatMap(Int.init) {
        for i in 2...max(2, n) {
            let path = args[3] + ".\(i)"
            try? FileManager.default.removeItem(atPath: path)
            do { try deck.startStream(format: fmt, dvMode: mode, path: path) } catch { fail("\(error)") }
            pause(4)
            print("stream \(i): bytes \(deck.stats().bytes) deck tc \(deck.timecode()?.description ?? "-")")
            deck.stopStream()
            try? FileManager.default.removeItem(atPath: path)
        }
    }
    deck.stop()

case "eject":
    let deck = openDeck()
    print(deck.eject() ? "Ejecting." : "The deck did not accept the eject command.")

case "cleaned":
    let library = openLibrary()
    library.state.headSecondsSinceCleaning = 0
    library.state.tapesSinceCleaning = 0
    library.state.lastCleaning = nowISO()
    library.save()
    print("Recorded a head cleaning; the counter is back to zero.")

case "config":
    if let v = option("--library") ?? libraryOverride { config.library = (v as NSString).expandingTildeInPath }
    if let v = option("--ntfy-topic") { config.ntfyTopic = v.isEmpty ? nil : v }
    if let v = option("--ntfy-server") { config.ntfyServer = v }
    if let v = option("--cleaning-hours") {
        guard let h = Double(v), h > 0 else { fail("--cleaning-hours needs a positive number") }
        config.cleaningHours = h
    }
    if let v = option("--blank-search") {
        guard let n = Double(v), n == 0 || n >= 45 else { fail("--blank-search needs 0 (off) or at least 45 seconds") }
        config.blankSearchSeconds = n
    }
    guard args.isEmpty else { fail("Unknown argument: \(args[0])\n\n\(usage)", code: 64) }
    do { try config.save() } catch { fail("Could not save \(Config.url.path): \(error.localizedDescription)") }
    print("library:         \(config.library ?? "(not set)")")
    print("ntfy topic:      \(config.ntfyTopic ?? "(not set)")")
    print("ntfy server:     \(config.ntfyServer)")
    print("cleaning hours:  \(config.cleaningHours)")
    print("blank search:    " + (config.blankSearchSeconds > 0 ? "after \(Int(config.blankSearchSeconds)) s of blank tape" : "off"))

case "notify-test":
    guard config.ntfyTopic != nil else { fail("No ntfy topic set. Run: hdvcap config --ntfy-topic <topic>") }
    Notifier(config: config).send("hdvcap test", "Notifications are working.")
    print("Sent.")

case "help", "--help", "-h":
    print(usage)

default:
    fail("Unknown command: \(command)\n\n\(usage)", code: 64)
}
