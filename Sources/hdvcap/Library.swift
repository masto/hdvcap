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

    func loadTape(_ id: String) -> TapeRecord? {
        guard let data = try? Data(contentsOf: tapeDir(id).appendingPathComponent("tape.json")) else { return nil }
        return try? JSONDecoder().decode(TapeRecord.self, from: data)
    }

    func saveTape(_ record: TapeRecord) {
        do { try writeDurably(try encodeJSON(record), to: tapeDir(record.id).appendingPathComponent("tape.json")) }
        catch { log("Could not save tape.json for \(record.id): \(error.localizedDescription)") }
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

    func freeBytes() -> UInt64? {
        let values = try? root.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values?.volumeAvailableCapacityForImportantUsage.map { UInt64($0) }
    }

    /// Moves the files of an earlier attempt aside so nothing is ever overwritten.
    /// Returns the attempt number the new capture should use.
    func archiveAttempt(_ id: String) -> Int {
        let dir = tapeDir(id)
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(atPath: dir.path) else { return 1 }
        let previous = items.filter { $0.hasPrefix("attempt-") }.count
        let files = items.filter { !$0.hasPrefix("attempt-") }
        guard !files.isEmpty else { return previous + 1 }
        let dest = dir.appendingPathComponent("attempt-\(previous + 1)")
        try? fm.createDirectory(at: dest, withIntermediateDirectories: true)
        for f in files { try? fm.moveItem(at: dir.appendingPathComponent(f), to: dest.appendingPathComponent(f)) }
        return previous + 2
    }
}
