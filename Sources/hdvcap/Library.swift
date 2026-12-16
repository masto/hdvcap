import Foundation

// MARK: - Per-tape records (tape.json)

struct RunRecord: Codable {
    var startOffset: UInt64
    var endOffset: UInt64?
    var startTimecode: String?
    var endTimecode: String?
    var startRecDate: String?
    var endRecDate: String?
    /// Why this run began: "start", "timecode-jump", or "after-gap".
    var reason: String
}

struct SceneRecord: Codable {
    var offset: UInt64
    var timecode: String?
    var recDateBefore: String?
    var recDate: String?
}

struct ErrorBurstRecord: Codable {
    var offset: UInt64
    var offsetEnd: UInt64
    var count: UInt64
    var captureSeconds: Double
    var timecodeStart: String?
    var timecodeEnd: String?
}

struct GapRecord: Codable {
    var offset: UInt64
    var seconds: Double
    var captureSeconds: Double
    var timecodeBefore: String?
}

/// One fast-forward over blank tape.
struct BlankSearchRecord: Codable {
    var afterSegment: String?
    var lastTimecode: String?
    /// Seconds of blank tape played at normal speed before the search began.
    var blankPlayedSeconds: Double
    var windSeconds: Double
    /// "end-of-tape" or "found-recording".
    var result: String
    var foundTimecode: String?
    var at: String
}

struct VideoInfo: Codable {
    var width: Int
    var height: Int
    var frameRate: Double
    var bitRate: Int
}

struct SegmentRecord: Codable {
    var file: String
    var format: TapeFormat
    var signalMode: String
    var bytes: UInt64 = 0
    var captureSeconds: Double = 0
    var video: VideoInfo?
    var hasAudio: Bool?
    var hasTimecodeStream: Bool?
    var videoFrames: UInt64 = 0
    var continuityErrors: UInt64 = 0
    var syncErrors: UInt64 = 0
    var dvDroppedFrames: UInt64 = 0
    var dvCorruptFrames: UInt64 = 0
    /// DV frames with blocks the deck flagged as unreadable off tape (absent in older records).
    var dvDamagedFrames: UInt64?
    /// Those unreadable blocks split by head: even DIF sequences, then odd.
    var dvBadBlocksByHead: [UInt64]?
    var runs: [RunRecord] = []
    var scenes: [SceneRecord] = []
    var errorBursts: [ErrorBurstRecord] = []
    var gaps: [GapRecord] = []
    var startedAt: String
    var endedAt: String?
    var endedBecause: String?
}

struct TapeRecord: Codable {
    enum Status: String, Codable {
        case inProgress = "in-progress"
        case complete
        case incomplete
    }

    var id: String
    var status: Status
    var note: String?
    var attempt: Int
    var deck: String
    var startedAt: String
    var finishedAt: String?
    var segments: [SegmentRecord] = []
    var unexpectedStops: Int = 0
    var blankSearches: [BlankSearchRecord]?
    /// Set on a second or later pass over a tape: N for the files in `recapture-N/`.
    var recapture: Int?
    /// Head-running hours since the last cleaning when this capture started.
    var headHoursSinceCleaning: Double?

    var totalBytes: UInt64 { segments.reduce(0) { $0 + $1.bytes } }
    var totalErrors: UInt64 {
        segments.reduce(0) {
            $0 + $1.continuityErrors + $1.syncErrors + $1.dvDroppedFrames + $1.dvCorruptFrames + ($1.dvDamagedFrames ?? 0)
        }
    }
    var totalCaptureSeconds: Double { segments.reduce(0) { $0 + $1.captureSeconds } }
}

// MARK: - Library

struct LibraryState: Codable {
    var nextTape: Int = 1
    /// Seconds the heads have spent playing since the last cleaning.
    var headSecondsSinceCleaning: Double = 0
    var headSecondsTotal: Double = 0
    var lastCleaning: String?
    var tapesSinceCleaning: Int = 0
}

final class Library {
    let root: URL
    var state: LibraryState

    private var stateURL: URL { root.appendingPathComponent("library.json") }

    init(root: URL) throws {
        self.root = root
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        if let data = try? Data(contentsOf: root.appendingPathComponent("library.json")) {
            state = try JSONDecoder().decode(LibraryState.self, from: data)
        } else {
            state = LibraryState()
        }
    }

    func save() {
        do { try writeDurably(try encodeJSON(state), to: stateURL) }
        catch { log("Could not save library.json: \(error.localizedDescription)") }
    }

    static func tapeID(_ n: Int) -> String { String(format: "T%03d", n) }

    func tapeDir(_ id: String) -> URL { root.appendingPathComponent(id) }

    /// Where recapture N of a tape keeps its files: a folder laid out like the tape folder itself.
    func recaptureDir(_ id: String, _ n: Int) -> URL { tapeDir(id).appendingPathComponent("recapture-\(n)") }

    /// The recapture numbers that already have a folder, in order.
    func recaptures(_ id: String) -> [Int] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: tapeDir(id).path)) ?? []
        return names.compactMap { $0.hasPrefix("recapture-") ? Int($0.dropFirst("recapture-".count)) : nil }.sorted()
    }

    /// Reads the tape.json in `dir` (the tape folder unless given).
    func loadTape(_ id: String, in dir: URL? = nil) -> TapeRecord? {
        let url = (dir ?? tapeDir(id)).appendingPathComponent("tape.json")
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(TapeRecord.self, from: data)
    }

    /// Writes the tape.json in `dir` (the tape folder unless given).
    func saveTape(_ record: TapeRecord, in dir: URL? = nil) {
        let url = (dir ?? tapeDir(record.id)).appendingPathComponent("tape.json")
        do { try writeDurably(try encodeJSON(record), to: url) }
        catch { log("Could not save \(url.path): \(error.localizedDescription)") }
    }

    /// Every tape folder in the library, in ID order.
    func allTapeIDs() -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        return names.filter { $0.range(of: #"^T\d{3,}$"#, options: .regularExpression) != nil }.sorted()
    }

    /// Tapes whose capture started but never reached a final status (crash, power loss, kill).
    func interruptedTapes() -> [String] {
        allTapeIDs().filter { id in
            guard let r = loadTape(id) else { return true }   // folder without a readable record
            return r.status == .inProgress
        }
    }

    /// Recaptures of a tape left "in-progress" by a crash or power cut are marked incomplete.
    func closeInterruptedRecaptures(_ id: String) {
        for n in recaptures(id) {
            let dir = recaptureDir(id, n)
            guard var r = loadTape(id, in: dir), r.status == .inProgress else { continue }
            r.status = .incomplete
            r.note = "Capture was interrupted (crash, kill or power loss); found at next start."
            r.finishedAt = nowISO()
            saveTape(r, in: dir)
            log("\(id) recapture-\(n) was interrupted last time. Its partial files are kept.")
        }
    }

    func freeBytes() -> UInt64? {
        let values = try? root.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values?.volumeAvailableCapacityForImportantUsage.map { UInt64($0) }
    }

    /// Moves the files of an earlier attempt in `dir` (a tape or recapture folder) aside so
    /// nothing is ever overwritten. Recapture folders are left alone.
    /// Returns the attempt number the new capture should use.
    func archiveAttempt(in dir: URL) -> Int {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(atPath: dir.path) else { return 1 }
        let previous = items.filter { $0.hasPrefix("attempt-") }.count
        let files = items.filter { !$0.hasPrefix("attempt-") && !$0.hasPrefix("recapture-") }
        guard !files.isEmpty else { return previous + 1 }
        let dest = dir.appendingPathComponent("attempt-\(previous + 1)")
        try? fm.createDirectory(at: dest, withIntermediateDirectories: true)
        for f in files { try? fm.moveItem(at: dir.appendingPathComponent(f), to: dest.appendingPathComponent(f)) }
        return previous + 2
    }
}
