import Foundation

@main
enum TimingTest {
    static func main() {
        let iso = ISO8601DateFormatter()
        precondition(iso.string(from: openingTime) == "2026-12-08T23:00:00Z")
        precondition(SendTiming.state(at: openingTime.addingTimeInterval(-0.001), target: openingTime) == .waiting)
        precondition(SendTiming.state(at: openingTime, target: openingTime) == .ready)
        precondition(SendTiming.state(at: openingTime.addingTimeInterval(0.999), target: openingTime) == .ready)
        precondition(SendTiming.state(at: openingTime.addingTimeInterval(1), target: openingTime) == .missed)
        let target = Date().addingTimeInterval(2)
        var ready = false
        var attempts = 0
        let prepareTimer = SendTiming.schedule(at: target.addingTimeInterval(-1)) {
            precondition(Date() >= target.addingTimeInterval(-1))
            ready = true
        }
        let sendTimer = SendTiming.schedule(at: target) {
            let offset = Date().timeIntervalSince(target)
            precondition(ready)
            precondition(offset >= 0 && offset < 1)
            attempts += 1
            print(String(format: "Toronto conversion, no-early and stale guards, one-second checkpoint, dispatch at +%.3f ms", offset * 1000))
        }
        withExtendedLifetime((prepareTimer, sendTimer)) {
            RunLoop.main.run(until: target.addingTimeInterval(1.5))
        }
        precondition(attempts == 1)
    }
}
