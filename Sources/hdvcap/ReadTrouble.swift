import CAVC
import Foundation

/// Spots a tape that is reading badly while it plays, so the operator can stop and clean the
/// heads instead of finding out from the files later. Warns at most once per tape attempt.
///
/// DV: the deck flags every video block it could not read. The monitor measures the share of
/// frames with flagged blocks in each 10 s of capture, and warns when that share is over 10% in
/// at least 5 of the last 12 periods (two minutes).
///
/// HDV: the deck sends nothing for pictures it cannot read, so the damage shows up as gaps in
/// the data. The monitor warns on 5 gaps within a minute.
///
/// Tuned by replaying the first 131-tape library: the rules fire on the six tapes with clogged
/// heads or long damaged stretches (DV: T045, T051, T061, T124; HDV: T060, T130). They stay quiet
/// on the other 125: short dropouts, the tape leader, the gaps between recordings.
struct ReadTroubleMonitor {
    static let period = 10.0
    static let periodsKept = 12
    static let periodsNeeded = 5
    static let damagedShare = 0.10
    static let gapsNeeded = 5
    static let gapWindow = 60.0

    private struct Counts {
        var frames: UInt64 = 0, damaged: UInt64 = 0, headA: UInt64 = 0, headB: UInt64 = 0
    }
    private struct Period { var bad: Bool; var frames: UInt64; var headA: UInt64; var headB: UInt64 }

    private var warned = false
    private var segment = -1
    private var periodStart = Date.distantPast
    private var base = Counts()
    private var recent: [Period] = []
    private var gapTimes: [Date] = []

    /// Call on every poll. Returns a warning the first time the tape crosses the threshold.
    mutating func update(_ s: cavc_stats, segment: Int, isDV: Bool, now: Date) -> String? {
        guard isDV, !warned else { return nil }
        let cur = Counts(frames: s.units, damaged: s.dv_damaged, headA: s.dv_bad_blocks_a, headB: s.dv_bad_blocks_b)
        // A new segment restarts the library's counters.
        if segment != self.segment || cur.frames < base.frames {
            self.segment = segment; periodStart = now; base = cur
            return nil
        }
        guard now.timeIntervalSince(periodStart) >= Self.period else { return nil }
        let frames = cur.frames - base.frames
        let period = Period(bad: Double(cur.damaged - base.damaged) > Self.damagedShare * Double(frames),
                            frames: frames, headA: cur.headA - base.headA, headB: cur.headB - base.headB)
        periodStart = now; base = cur
        // Blank tape and gaps are not evidence either way.
        guard Double(frames) >= Self.period * 15 else { return nil }
        recent.append(period)
        if recent.count > Self.periodsKept { recent.removeFirst() }

        let bad = recent.filter(\.bad)
        guard bad.count >= Self.periodsNeeded else { return nil }
        warned = true
        var text = "heavy read errors: more than \(Int(Self.damagedShare * 100))% of frames damaged in "
            + "\(bad.count) of the last \(recent.count) ten-second stretches"
        // Share of each head's video blocks that were unreadable over those stretches.
        let blocksPerHeadPerFrame = s.units > 0 ? Double(s.bytes / s.units) / 12000 / 2 * 135 : 675
        let badFrames = Double(bad.reduce(0) { $0 + $1.frames }) * blocksPerHeadPerFrame
        if badFrames > 0 {
            let a = Double(bad.reduce(0) { $0 + $1.headA }) / badFrames
            let b = Double(bad.reduce(0) { $0 + $1.headB }) / badFrames
            text += String(format: " (unreadable blocks: head A %.1f%%, head B %.1f%%)", a * 100, b * 100)
            if max(a, b) > 0.05, min(a, b) < max(a, b) / 10 { text += "; nearly all on one head, which points to a clog" }
        }
        return text
    }

    /// Call for each data gap. Returns a warning the first time gaps come thick and fast.
    mutating func noteGap(now: Date) -> String? {
        guard !warned else { return nil }
        gapTimes.append(now)
        gapTimes.removeAll { now.timeIntervalSince($0) > Self.gapWindow }
        guard gapTimes.count >= Self.gapsNeeded else { return nil }
        warned = true
        return "the picture dropped out \(gapTimes.count) times in the last minute"
    }
}
