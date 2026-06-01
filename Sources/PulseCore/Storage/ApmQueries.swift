import Foundation
import GRDB

/// Actions-per-minute curve over a rolling window.
///
/// APM = key presses + mouse clicks per minute. The combined signal is a
/// compact proxy for "how actively is the user providing input?" without
/// asking them to interpret two separate streams. Gaming communities use
/// APM to measure execution speed; here it measures engagement intensity.
///
/// Reads from `min_key` (press_count) and `min_mouse` (click_events) —
/// both are L2 per-minute aggregates. No new collector or migration needed.
public extension EventStore {

    /// Returns one entry per minute inside `[endingAt - minutes, endingAt)`,
    /// chronologically ordered. Minutes with no activity surface as `apm = 0`
    /// so the caller can render gaps verbatim.
    func apmCurve(
        endingAt: Date,
        minutes: Int = 60
    ) throws -> ApmCurve {
        precondition(minutes >= 1, "minutes must be at least 1")
        let endMinute  = Int64(endingAt.timeIntervalSince1970 / 60) * 60
        let startMinute = endMinute - Int64(minutes) * 60

        let (keyRows, mouseRows): ([(Int64, Int)], [(Int64, Int)]) = try database.queue.read { db in
            let k = try Row.fetchAll(db, sql: """
                SELECT ts_minute, press_count
                FROM min_key
                WHERE ts_minute >= ? AND ts_minute < ?
                """, arguments: [startMinute, endMinute])
                .map { row in (row["ts_minute"] as Int64, row["press_count"] as Int) }

            let m = try Row.fetchAll(db, sql: """
                SELECT ts_minute, click_events
                FROM min_mouse
                WHERE ts_minute >= ? AND ts_minute < ?
                """, arguments: [startMinute, endMinute])
                .map { row in (row["ts_minute"] as Int64, row["click_events"] as Int) }

            return (k, m)
        }

        // Merge key + click counts per minute bucket in Swift.
        var perMinute: [Int64: Int] = [:]
        for (ts, count) in keyRows  { perMinute[ts, default: 0] += count }
        for (ts, count) in mouseRows { perMinute[ts, default: 0] += count }

        var samples: [ApmCurve.Sample] = []
        samples.reserveCapacity(minutes)
        for offset in 0..<minutes {
            let minuteStart = startMinute + Int64(offset) * 60
            samples.append(ApmCurve.Sample(
                minuteStart: Date(timeIntervalSince1970: TimeInterval(minuteStart)),
                apm: perMinute[minuteStart] ?? 0
            ))
        }
        return ApmCurve(samples: samples)
    }
}

// MARK: - ApmCurve

/// One rolling window of combined input activity — chronologically-ordered
/// per-minute APM counts plus convenience aggregates for the card's subtitle.
public struct ApmCurve: Sendable, Equatable {

    public struct Sample: Sendable, Equatable, Identifiable {
        /// Start of the one-minute bucket (UTC epoch).
        public let minuteStart: Date
        /// Key presses + mouse clicks in this minute.
        public let apm: Int

        public var id: Date { minuteStart }

        public init(minuteStart: Date, apm: Int) {
            self.minuteStart = minuteStart
            self.apm = apm
        }
    }

    public let samples: [Sample]

    public init(samples: [Sample]) {
        self.samples = samples
    }

    /// Highest single-minute APM in the window.
    public var peakAPM: Int {
        samples.map(\.apm).max() ?? 0
    }

    /// Average APM across active minutes only (minutes with zero actions
    /// don't drag the figure down). Returns `0` when the window is empty.
    public var avgAPMActive: Double {
        let active = samples.filter { $0.apm > 0 }
        guard !active.isEmpty else { return 0 }
        return Double(active.reduce(0) { $0 + $1.apm }) / Double(active.count)
    }

    /// Sum of all actions in the window; used as the visibility guard
    /// (`totalActions == 0` → hide the card).
    public var totalActions: Int {
        samples.reduce(0) { $0 + $1.apm }
    }
}
