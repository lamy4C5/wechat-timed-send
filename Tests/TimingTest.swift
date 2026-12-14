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

        // Lead time moves the keypress before the minute.
        precondition(Lead.fireTime(minute: openingTime, leadMs: 0) == openingTime)
        precondition(iso.string(from: Lead.fireTime(minute: openingTime, leadMs: 1000)) == "2026-12-08T22:59:59Z")
        precondition(abs(openingTime.timeIntervalSince(Lead.fireTime(minute: openingTime, leadMs: 150)) - 0.15) < 1e-6)

        // Lead lists.
        precondition(Calibration.parseLeads("300, 250 200，150、100") == [300, 250, 200, 150, 100])
        precondition(Calibration.parseLeads("") == nil)
        precondition(Calibration.parseLeads("100, abc") == nil)
        precondition(Calibration.parseLeads("1001") == nil)
        precondition(Calibration.parseLeads("-5") == nil)

        // Minute boundaries.
        precondition(Calibration.minute(atOrAfter: openingTime) == openingTime)
        precondition(Calibration.minute(atOrAfter: openingTime.addingTimeInterval(0.001)) == openingTime.addingTimeInterval(60))
        precondition(Calibration.minute(atOrAfter: openingTime.addingTimeInterval(-0.4)) == openingTime)

        // Trials leave room to prepare and respect the gap.
        let at = openingTime.addingTimeInterval(-6)
        precondition(Calibration.nextMinute(now: at, leadMs: 300, after: nil, gapMinutes: 1) == openingTime)
        precondition(Calibration.nextMinute(now: at.addingTimeInterval(1), leadMs: 300, after: nil, gapMinutes: 1)
                     == openingTime.addingTimeInterval(60))
        precondition(Calibration.nextMinute(now: openingTime.addingTimeInterval(3), leadMs: 300, after: openingTime, gapMinutes: 1)
                     == openingTime.addingTimeInterval(60))
        precondition(Calibration.nextMinute(now: openingTime.addingTimeInterval(3), leadMs: 300, after: openingTime, gapMinutes: 3)
                     == openingTime.addingTimeInterval(180))

        // Summary.
        let summary = Calibration.summary([(300, true), (250, true), (200, false), (150, false)])
        precondition(summary == Calibration.Summary(maxOnTime: 200, minEarly: 250) && !summary.overlaps)
        precondition(Calibration.summary([(200, true), (220, false)]).overlaps)
        precondition(Calibration.summary([]) == Calibration.Summary(maxOnTime: nil, minEarly: nil))

        // NTP timestamps round-trip to well under a microsecond.
        let now = Date()
        precondition(abs(NTP.date(NTP.timestamp(now)).timeIntervalSince(now)) < 1e-6)
        precondition(NTP.timestamp(Date(timeIntervalSince1970: 0)) == UInt64(2_208_988_800) << 32)

        // Request: version 4, client mode, our transmit timestamp in bytes 40-47.
        let t1 = openingTime
        let sent = NTP.timestamp(t1)
        let request = NTP.request(transmit: sent)
        precondition(request.count == 48 && request[0] == 0x23)
        precondition(request[40..<48].reduce(UInt64(0)) { $0 << 8 | UInt64($1) } == sent)

        // Mac clock 200 ms slow, 25 ms each way, 1 ms on the server.
        func reply(originate: UInt64, t2: Date, t3: Date, mode: UInt8 = 4, stratum: UInt8 = 1) -> [UInt8] {
            var bytes = [UInt8](repeating: 0, count: 48)
            bytes[0] = 0b00_100_000 | mode
            bytes[1] = stratum
            for (index, value) in [(24, originate), (32, NTP.timestamp(t2)), (40, NTP.timestamp(t3))] {
                for byte in 0..<8 { bytes[index + byte] = UInt8(truncatingIfNeeded: value >> (56 - 8 * byte)) }
            }
            return bytes
        }
        let t2 = t1.addingTimeInterval(0.225)
        let t3 = t2.addingTimeInterval(0.001)
        let t4 = t1.addingTimeInterval(0.051)
        let sample = try! NTP.parse(reply(originate: sent, t2: t2, t3: t3), sent: sent, t1: t1, t4: t4)
        precondition(abs(sample.offset - 0.2) < 1e-6 && abs(sample.delay - 0.05) < 1e-6)
        let good = reply(originate: sent, t2: t2, t3: t3)
        precondition((try? NTP.parse(reply(originate: sent &+ 1, t2: t2, t3: t3), sent: sent, t1: t1, t4: t4)) == nil)
        precondition((try? NTP.parse(reply(originate: sent, t2: t2, t3: t3, mode: 3), sent: sent, t1: t1, t4: t4)) == nil)
        precondition((try? NTP.parse(reply(originate: sent, t2: t2, t3: t3, stratum: 0), sent: sent, t1: t1, t4: t4)) == nil)
        precondition((try? NTP.parse(Array(good.prefix(47)), sent: sent, t1: t1, t4: t4)) == nil)
        precondition(NTP.best([.init(offset: 0.3, delay: 0.08), .init(offset: 0.2, delay: 0.02), .init(offset: 0.25, delay: 0.05)])
                     == .init(offset: 0.2, delay: 0.02))
        precondition(NTP.best([]) == nil)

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
