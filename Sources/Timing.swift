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
