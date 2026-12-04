import CAVC
import Foundation

struct DeckError: Error, CustomStringConvertible {
    let code: Int32
    let description: String
}

enum TapeFormat: String, Codable {
    case hdv, dv
    var fileExtension: String { self == .hdv ? "m2t" : "dv" }
    var cavcValue: Int32 { Int32(self == .hdv ? CAVC_FORMAT_HDV : CAVC_FORMAT_DV) }
}

/// What the deck's mechanism is doing, from the AV/C TRANSPORT STATE inquiry.
struct TransportState: Equatable, CustomStringConvertible {
    let mode: UInt8     // 0xC3 play, 0xC4 wind, 0xC2 record, 0xC1 load
    let state: UInt8
    let stable: Bool    // false while the mechanism is still changing state

    var isStopped: Bool { mode == 0xC4 && state == 0x60 }
    var isPlayingForward: Bool { mode == 0xC3 && state == 0x75 }
    var isPaused: Bool { mode == 0xC3 && state == 0x7D }
    var isWinding: Bool { mode == 0xC4 && state != 0x60 }
    var isRecording: Bool { mode == 0xC2 }

    var description: String {
        let name: String
        if isStopped { name = "stopped" }
        else if isPlayingForward { name = "playing" }
        else if isPaused { name = "paused" }
        else if mode == 0xC4 && state == 0x65 { name = "rewinding" }
        else if mode == 0xC4 && state == 0x75 { name = "fast-forwarding" }
        else if isRecording { name = "recording" }
        else if mode == 0xC3 { name = "playing (shuttle)" }
        else { name = "unknown" }
        return String(format: "%@ [%02X %02X]%@", name, mode, state, stable ? "" : " (in transition)")
    }
}

struct Timecode: Codable, Equatable, CustomStringConvertible {
    var h: Int, m: Int, s: Int, f: Int
    var description: String { String(format: "%02d:%02d:%02d:%02d", h, m, s, f) }
    init(h: Int, m: Int, s: Int, f: Int) { self.h = h; self.m = m; self.s = s; self.f = f }
    init?(_ t: cavc_tc) {
        guard t.valid != 0 else { return nil }
        h = Int(t.h); m = Int(t.m); s = Int(t.s); f = Int(t.f)
    }
}

func recDateString(_ d: cavc_date) -> String? {
    guard d.valid != 0 else { return nil }
    return String(format: "%04d-%02d-%02d %02d:%02d:%02d", d.year, d.month, d.day, d.hour, d.minute, d.second)
}

/// The exclusive connection to the deck: AV/C commands plus the stream receiver.
final class Deck {
    private let handle: OpaquePointer
    private static let tape: UInt8 = 0x20   // tape recorder/player subunit 0

    let name: String
    let vendor: String
    let guid: UInt64

    init() throws {
        var h: OpaquePointer?
        let rc = cavc_open(&h)
        guard rc == 0, let h else { throw DeckError(code: rc, description: Deck.explainOpen(rc)) }
        handle = h
        name = String(cString: cavc_device_name(h))
        vendor = String(cString: cavc_vendor_name(h))
        guid = cavc_guid(h)
    }

    deinit { cavc_close(handle) }

    static func explainOpen(_ rc: Int32) -> String {
        switch rc {
        case Int32(CAVC_ERR_NO_FW):
            return "FireWire support is not available (this needs macOS 15 or earlier)."
        case Int32(CAVC_ERR_NO_DEVICE):
            return "No deck found on the FireWire bus. Check the cable and that the deck is on."
        case Int32(bitPattern: 0xE00002C5):   // kIOReturnExclusiveAccess
            return """
                Another process is holding the deck. This is usually Apple's AVCAssistant, \
                started by Final Cut, iMovie, QuickTime or a video-call app. Quit those apps, then run:
                    sudo killall AVCAssistant
                """
        case Int32(bitPattern: 0xE00002BE):   // refused by macOS privacy policy
            return """
                macOS refused access to the deck. The terminal app running hdvcap needs Camera \
                permission: System Settings > Privacy & Security > Camera.
                """
        default:
            return String(format: "Could not open the deck (error 0x%08X).", UInt32(bitPattern: rc))
        }
    }

    var isGone: Bool { cavc_device_gone(handle) != 0 }

    // MARK: AV/C

    /// Sends one AV/C frame. Returns the response bytes, or nil if the bus call failed.
    func command(_ bytes: [UInt8]) -> [UInt8]? {
        var resp = [UInt8](repeating: 0, count: 64)
        var len = UInt32(resp.count)
        let rc = cavc_command(handle, bytes, UInt32(bytes.count), &resp, &len)
        guard rc == 0, len > 0 else { return nil }
        return Array(resp.prefix(Int(len)))
    }

    /// A CONTROL command to the tape subunit; true if the deck accepted it.
    @discardableResult
    private func control(_ opcode: UInt8, _ operand: UInt8) -> Bool {
        command([0x00, Deck.tape, opcode, operand])?.first == 0x09
    }

    @discardableResult func play() -> Bool { control(0xC3, 0x75) }
    @discardableResult func stop() -> Bool { control(0xC4, 0x60) }
    @discardableResult func rewind() -> Bool { control(0xC4, 0x65) }
    @discardableResult func fastForward() -> Bool { control(0xC4, 0x75) }
    @discardableResult func eject() -> Bool { control(0xC1, 0x60) }

    func transportState() -> TransportState? {
        guard let r = command([0x01, Deck.tape, 0xD0, 0x7F]), r.count >= 4,
              r[0] == 0x0C || r[0] == 0x0B else { return nil }
        return TransportState(mode: r[2], state: r[3], stable: r[0] == 0x0C)
    }

    /// Cassette information bytes, or nil if the deck did not answer.
    func mediumInfo() -> (type: UInt8, grade: UInt8)? {
        guard let r = command([0x01, Deck.tape, 0xDA, 0x7F, 0x7F]), r.count >= 5, r[0] == 0x0C else { return nil }
        return (r[3], r[4])
    }

    /// True when a cassette is loaded. 0x60 is the AV/C "no cassette" value.
    func cassettePresent() -> Bool? {
        guard let m = mediumInfo() else { return nil }
        return m.type != 0x60
    }

    /// The deck's own timecode readout; nil on blank tape.
    func timecode() -> Timecode? {
        guard let r = command([0x01, Deck.tape, 0x51, 0x71, 0xFF, 0xFF, 0xFF, 0xFF]), r.count >= 8,
              r[0] == 0x0C, r[4] != 0xFF else { return nil }
        func bcd(_ v: UInt8) -> Int { Int(v >> 4) * 10 + Int(v & 0x0F) }
        return Timecode(h: bcd(r[7]), m: bcd(r[6]), s: bcd(r[5]), f: bcd(r[4]))
    }

    /// Format the deck is putting on the bus right now. Only meaningful while playing:
    /// a stopped M10 always claims DV.
    func outputFormat() -> (format: TapeFormat, signalMode: UInt8, raw: String)? {
        guard let plug = command([0x01, 0xFF, 0x18, 0x00, 0xFF, 0xFF, 0xFF, 0xFF]), plug.count >= 6, plug[0] == 0x0C,
              let sig = command([0x01, Deck.tape, 0x78, 0xFF]), sig.count >= 4, sig[0] == 0x0C else { return nil }
        let raw = String(format: "plug %02X %02X signal %02X", plug[4], plug[5], sig[3])
        // FMT field of the plug format: 0x20 (seen as 0xA0) is MPEG-2 TS, 0x00 (0x80) is DV.
        return ((plug[4] & 0x3F) == 0x20 ? .hdv : .dv, sig[3], raw)
    }

    // MARK: Stream

    func startStream(format: TapeFormat, dvMode: UInt8, path: String) throws {
        let rc = cavc_start(handle, format.cavcValue, Int32(dvMode), path)
        guard rc == 0 else {
            let why: String
            switch rc {
            case Int32(CAVC_ERR_FILE): why = "could not create \(path): \(String(cString: strerror(stats().write_errno)))"
            case Int32(CAVC_ERR_STREAM): why = "could not start the FireWire receive stream"
            default: why = String(format: "error 0x%08X", UInt32(bitPattern: rc))
            }
            throw DeckError(code: rc, description: why)
        }
    }

    func stopStream() { cavc_stop(handle) }
    func sync() { cavc_sync(handle) }

    func stats() -> cavc_stats {
        var s = cavc_stats()
        cavc_get_stats(handle, &s)
        return s
    }

    func nextEvent() -> cavc_event? {
        var e = cavc_event()
        return cavc_next_event(handle, &e) != 0 ? e : nil
    }
}
