import Foundation

// MARK: - Time

let isoFormatter: ISO8601DateFormatter = {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    f.timeZone = .current
    return f
}()

func nowISO() -> String { isoFormatter.string(from: Date()) }

func clockString() -> String {
    let f = DateFormatter()
    f.dateFormat = "HH:mm:ss"
    return f.string(from: Date())
}

func durationString(_ seconds: Double) -> String {
    let s = Int(seconds.rounded())
    return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, (s / 60) % 60, s % 60)
                     : String(format: "%d:%02d", s / 60, s % 60)
}

func sizeString(_ bytes: UInt64) -> String {
    let gb = Double(bytes) / 1e9
    return gb >= 1 ? String(format: "%.2f GB", gb) : String(format: "%.0f MB", Double(bytes) / 1e6)
}

// MARK: - Durable file helpers

/// Writes a file atomically and flushes it to disk, so a power cut leaves either the old or the new version.
func writeDurably(_ data: Data, to url: URL) throws {
    let tmp = url.appendingPathExtension("tmp")
    FileManager.default.createFile(atPath: tmp.path, contents: nil)
    let h = try FileHandle(forWritingTo: tmp)
    try h.write(contentsOf: data)
    try h.synchronize()
    try h.close()
    _ = try FileManager.default.replaceItemAt(url, withItemAt: tmp)
}

func encodeJSON<T: Encodable>(_ value: T) throws -> Data {
    let e = JSONEncoder()
    e.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    return try e.encode(value)
}

/// Append-only text file, flushed to disk on every line.
final class AppendFile {
    private let handle: FileHandle

    init(_ url: URL) throws {
        if !FileManager.default.fileExists(atPath: url.path) {
            FileManager.default.createFile(atPath: url.path, contents: nil)
        }
        handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
    }

    func line(_ s: String) {
        try? handle.write(contentsOf: Data((s + "\n").utf8))
        try? handle.synchronize()
    }

    deinit { try? handle.close() }
}

// MARK: - Console and logs

/// Console output plus the library-wide log, and the per-tape log while a tape is open.
final class Log {
    static let shared = Log()
    private var libraryLog: AppendFile?
    var tapeLog: AppendFile?
    private var statusShown = false
    private let tty = isatty(STDOUT_FILENO) != 0

    func openLibraryLog(_ url: URL) { libraryLog = try? AppendFile(url) }

    func info(_ message: String) {
        clearStatus()
        print("\(clockString())  \(message)")
        fflush(stdout)
        let line = "\(nowISO())  \(message)"
        libraryLog?.line(line)
        tapeLog?.line(line)
    }

    /// A transient one-line progress display (terminal only, not logged).
    func status(_ message: String) {
        guard tty else { return }
        print("\r\u{1B}[2K\(message)", terminator: "")
        fflush(stdout)
        statusShown = true
    }

    func clearStatus() {
        if statusShown { print("\r\u{1B}[2K", terminator: ""); statusShown = false }
    }
}

func log(_ message: String) { Log.shared.info(message) }

// MARK: - Journal

/// Machine-readable record of everything that happens to a tape: one JSON object per line.
final class Journal {
    private let file: AppendFile

    init(_ url: URL) throws { file = try AppendFile(url) }

    func record(_ event: String, _ fields: [String: Any] = [:]) {
        var obj = fields
        obj["event"] = event
        obj["at"] = nowISO()
        if let data = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys, .withoutEscapingSlashes]),
           let s = String(data: data, encoding: .utf8) {
            file.line(s)
        }
    }
}

// MARK: - Configuration

struct Config: Codable {
    var library: String?
    var ntfyTopic: String?
    var ntfyServer: String = "https://ntfy.sh"
    /// Head-running hours after which a cleaning reminder is shown.
    var cleaningHours: Double = 25
    /// Seconds of blank tape after which the tool fast-forwards to look for more material.
    /// 0 turns the search off (every tape then plays to its physical end).
    var blankSearchSeconds: Double = 60

    static var url: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config/hdvcap/config.json")
    }

    static func load() -> Config {
        guard let data = try? Data(contentsOf: url),
              let c = try? JSONDecoder().decode(Config.self, from: data) else { return Config() }
        return c
    }

    func save() throws {
        try FileManager.default.createDirectory(at: Config.url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try writeDurably(try encodeJSON(self), to: Config.url)
    }

    init() {}
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        library = try c.decodeIfPresent(String.self, forKey: .library)
        ntfyTopic = try c.decodeIfPresent(String.self, forKey: .ntfyTopic)
        ntfyServer = try c.decodeIfPresent(String.self, forKey: .ntfyServer) ?? "https://ntfy.sh"
        cleaningHours = try c.decodeIfPresent(Double.self, forKey: .cleaningHours) ?? 25
        blankSearchSeconds = try c.decodeIfPresent(Double.self, forKey: .blankSearchSeconds) ?? 60
    }
}

// MARK: - Notifications

struct Notifier {
    let config: Config

    enum Priority: String { case normal = "default", high = "high", urgent = "urgent" }

    /// Sends a phone notification. Failure is logged and never stops a capture.
    func send(_ title: String, _ body: String, priority: Priority = .normal) {
        guard let topic = config.ntfyTopic, !topic.isEmpty,
              let url = URL(string: "\(config.ntfyServer)/\(topic)") else { return }
        var req = URLRequest(url: url, timeoutInterval: 15)
        req.httpMethod = "POST"
        req.setValue(title, forHTTPHeaderField: "Title")
        req.setValue(priority.rawValue, forHTTPHeaderField: "Priority")
        req.setValue("vhs", forHTTPHeaderField: "Tags")
        req.httpBody = Data(body.utf8)
        let done = DispatchSemaphore(value: 0)
        var failure: String?
        URLSession.shared.dataTask(with: req) { _, response, error in
            if let error { failure = error.localizedDescription }
            else if let http = response as? HTTPURLResponse, http.statusCode >= 300 { failure = "HTTP \(http.statusCode)" }
            done.signal()
        }.resume()
        if done.wait(timeout: .now() + 20) == .timedOut { failure = "timed out" }
        if let failure { log("Notification not delivered (\(failure)): \(title)") }
    }
}

// MARK: - Interrupt handling

/// Set by Ctrl-C / SIGTERM; the capture loop checks it and shuts down cleanly.
nonisolated(unsafe) var interruptCount: Int32 = 0

func installSignalHandlers() {
    let handler: @convention(c) (Int32) -> Void = { _ in
        interruptCount += 1
        if interruptCount >= 3 { _exit(130) }   // third Ctrl-C: give up waiting
    }
    signal(SIGINT, handler)
    signal(SIGTERM, handler)
}

var interrupted: Bool { interruptCount > 0 }

/// Sleeps in short steps so an interrupt is noticed quickly.
func pause(_ seconds: Double) { usleep(UInt32(seconds * 1_000_000)) }
