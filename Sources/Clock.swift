import Foundation

struct ClockError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

/// How far this Mac's clock is from true time, measured against an NTP server.
struct ClockOffset: Equatable {
    /// True time minus this Mac's clock, in seconds. Positive means the Mac is slow.
    let offset: TimeInterval
    /// Half the round trip of the sample used: the most the offset can be wrong by.
    let uncertainty: TimeInterval
    /// When it was measured, on this Mac's clock.
    let measuredAt: Date

    var summary: String {
        let ms = Int((abs(offset) * 1000).rounded())
        let error = Int((uncertainty * 1000).rounded())
        let direction = offset >= 0 ? "慢" : "快"
        return "本机时钟\(direction) \(ms) 毫秒（±\(error)）"
    }
}

/// A minimal SNTP client (RFC 4330) that only measures; it never sets the system clock.
enum NTP {
    static let server = "time.apple.com"
    static let samples = 6
    static let timeout: TimeInterval = 1
    /// Seconds from the NTP epoch (1900) to the Unix epoch (1970).
    static let unixEpochOffset: Double = 2_208_988_800

    struct Sample: Equatable {
        let offset: TimeInterval
        let delay: TimeInterval
    }

    static func timestamp(_ date: Date) -> UInt64 {
        let seconds = date.timeIntervalSince1970 + unixEpochOffset
        let whole = floor(seconds)
        let fraction = min(UInt64((seconds - whole) * 4_294_967_296), 0xFFFF_FFFF)
        return UInt64(whole) << 32 | fraction
    }

    static func date(_ timestamp: UInt64) -> Date {
        let seconds = Double(timestamp >> 32) + Double(timestamp & 0xFFFF_FFFF) / 4_294_967_296
        return Date(timeIntervalSince1970: seconds - unixEpochOffset)
    }

    /// A client request (version 4, mode 3) carrying `transmit`, which the server echoes back.
    static func request(transmit: UInt64) -> [UInt8] {
        var packet = [UInt8](repeating: 0, count: 48)
        packet[0] = 0b00_100_011
        write(transmit, into: &packet, at: 40)
        return packet
    }

    /// Reads a server reply. `t1` and `t4` are this Mac's clock when the request
    /// left and when the reply arrived.
    static func parse(_ reply: [UInt8], sent: UInt64, t1: Date, t4: Date) throws -> Sample {
        guard reply.count >= 48 else { throw ClockError("时间服务器回复不完整。") }
        let leap = reply[0] >> 6
        let mode = reply[0] & 0b111
        let stratum = reply[1]
        guard mode == 4, leap != 3, (1...15).contains(stratum) else {
            throw ClockError("时间服务器暂不可用。")
        }
        guard read(reply, at: 24) == sent else { throw ClockError("时间服务器回复不匹配。") }
        let t2 = date(read(reply, at: 32))
        let t3 = date(read(reply, at: 40))
        let delay = t4.timeIntervalSince(t1) - t3.timeIntervalSince(t2)
        guard delay >= 0 else { throw ClockError("时间服务器回复无效。") }
        let offset = (t2.timeIntervalSince(t1) + t3.timeIntervalSince(t4)) / 2
        return Sample(offset: offset, delay: delay)
    }

    /// The sample with the shortest round trip has the tightest error bound.
    static func best(_ samples: [Sample]) -> Sample? {
        samples.min { $0.delay < $1.delay }
    }

    static func measure() async throws -> ClockOffset {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(with: Result { try measureBlocking() })
            }
        }
    }

    static func measureBlocking() throws -> ClockOffset {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_DGRAM
        var addresses: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(server, "123", &hints, &addresses) == 0, let address = addresses else {
            throw ClockError("无法连接时间服务器 \(server)，请检查网络。")
        }
        defer { freeaddrinfo(addresses) }

        let socket = Darwin.socket(address.pointee.ai_family, address.pointee.ai_socktype, address.pointee.ai_protocol)
        guard socket >= 0 else { throw ClockError("无法创建网络连接。") }
        defer { close(socket) }
        var wait = timeval(tv_sec: Int(timeout), tv_usec: Int32((timeout - floor(timeout)) * 1_000_000))
        setsockopt(socket, SOL_SOCKET, SO_RCVTIMEO, &wait, socklen_t(MemoryLayout<timeval>.size))
        guard connect(socket, address.pointee.ai_addr, address.pointee.ai_addrlen) == 0 else {
            throw ClockError("无法连接时间服务器 \(server)，请检查网络。")
        }

        var results: [Sample] = []
        for index in 0..<samples {
            if index > 0 { usleep(250_000) }
            let t1 = Date()
            let sent = timestamp(t1)
            let packet = request(transmit: sent)
            guard packet.withUnsafeBytes({ send(socket, $0.baseAddress, $0.count, 0) }) == packet.count else { continue }
            var buffer = [UInt8](repeating: 0, count: 128)
            let count = buffer.withUnsafeMutableBytes { recv(socket, $0.baseAddress, $0.count, 0) }
            let t4 = Date()
            guard count >= 48, let sample = try? parse(Array(buffer[0..<count]), sent: sent, t1: t1, t4: t4) else {
                continue
            }
            results.append(sample)
        }

        guard let best = best(results) else {
            throw ClockError("时间服务器 \(server) 没有回应，请检查网络。")
        }
        guard abs(best.offset) < 3600 else {
            throw ClockError("测得的时钟偏差超过一小时，结果不可信。请检查系统时间设置。")
        }
        return ClockOffset(offset: best.offset, uncertainty: best.delay / 2, measuredAt: Date())
    }

    private static func read(_ bytes: [UInt8], at index: Int) -> UInt64 {
        bytes[index..<index + 8].reduce(0) { $0 << 8 | UInt64($1) }
    }

    private static func write(_ value: UInt64, into bytes: inout [UInt8], at index: Int) {
        for byte in 0..<8 {
            bytes[index + byte] = UInt8(truncatingIfNeeded: value >> (56 - 8 * byte))
        }
    }
}
