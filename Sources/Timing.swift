import Foundation

let toronto = TimeZone(identifier: "America/Toronto")!

var torontoCalendar: Calendar {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = toronto
    return calendar
}

let openingTime = torontoCalendar.date(
    from: DateComponents(year: 2026, month: 12, day: 8, hour: 18)
)!

enum SendTiming {
    static let lateLimit: TimeInterval = 1

    enum State {
        case waiting, ready, missed
    }

    static func state(at now: Date, target: Date) -> State {
        let seconds = now.timeIntervalSince(target)
        if seconds < 0 { return .waiting }
        if seconds >= lateLimit { return .missed }
        return .ready
    }

    static func deadline(for date: Date) -> DispatchWallTime {
        let epoch = date.timeIntervalSince1970
        let seconds = floor(epoch)
        return DispatchWallTime(timespec: timespec(
            tv_sec: Int(seconds),
            tv_nsec: Int(ceil((epoch - seconds) * 1_000_000_000))
        ))
    }

    static func schedule(at date: Date, _ action: @escaping () -> Void) -> DispatchSourceTimer {
        let timer = DispatchSource.makeTimerSource(flags: .strict, queue: .main)
        timer.schedule(wallDeadline: deadline(for: date), leeway: .nanoseconds(0))
        timer.setEventHandler(handler: action)
        timer.resume()
        return timer
    }
}

enum Lead {
    static let range = 0...1000

    /// The moment to press Return so the keypress lands `leadMs` before `minute`.
    static func fireTime(minute: Date, leadMs: Int) -> Date {
        minute.addingTimeInterval(-Double(leadMs) / 1000)
    }
}

enum Calibration {
    /// Time needed before a trial's keypress to fill the draft and run the one-second check.
    static let preparation: TimeInterval = 5

    /// Parses "300, 250 200，150" into lead times in milliseconds.
    static func parseLeads(_ text: String) -> [Int]? {
        let parts = text.split(whereSeparator: { ",，、; \n\t".contains($0) })
        let leads = parts.compactMap { Int($0) }
        guard !leads.isEmpty, leads.count == parts.count,
              leads.allSatisfy(Lead.range.contains) else { return nil }
        return leads
    }

    /// First Toronto minute boundary at or after `date`.
    static func minute(atOrAfter date: Date) -> Date {
        let start = torontoCalendar.dateInterval(of: .minute, for: date)!.start
        return start == date ? start : start.addingTimeInterval(60)
    }

    /// The minute a trial targets: far enough ahead to prepare, and at least
    /// `gapMinutes` after the previous trial's minute.
    static func nextMinute(now: Date, leadMs: Int, after previous: Date?, gapMinutes: Int) -> Date {
        var earliest = now.addingTimeInterval(preparation + Double(leadMs) / 1000)
        if let previous {
            earliest = max(earliest, previous.addingTimeInterval(Double(max(1, gapMinutes)) * 60))
        }
        return minute(atOrAfter: earliest)
    }

    struct Summary: Equatable {
        /// Largest lead that still showed the target minute.
        let maxOnTime: Int?
        /// Smallest lead that showed the previous minute.
        let minEarly: Int?
        var overlaps: Bool {
            guard let maxOnTime, let minEarly else { return false }
            return maxOnTime >= minEarly
        }
    }

    static func summary(_ results: [(leadMs: Int, early: Bool)]) -> Summary {
        Summary(maxOnTime: results.filter { !$0.early }.map(\.leadMs).max(),
                minEarly: results.filter(\.early).map(\.leadMs).min())
    }
}
