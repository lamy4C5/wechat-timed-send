import AppKit
import ApplicationServices
import IOKit.pwr_mgt
import SwiftUI

@MainActor
final class Booking: ObservableObject {
    enum Kind { case booking, rehearsal, calibration }

    struct Job {
        let id = UUID()
        let chat: WeChatChat
        let title: String
        let text: String
        /// The minute the message should be stamped with, in true time.
        let minute: Date
        let leadMs: Int
        let kind: Kind
        /// Latest clock measurement; nil means this Mac's clock is used as is.
        var clock: ClockOffset?

        var offset: TimeInterval { clock?.offset ?? 0 }
        /// When to press Return, on this Mac's clock.
        var target: Date { Lead.fireTime(minute: minute, leadMs: leadMs).addingTimeInterval(-offset) }
    }

    struct Trial: Identifiable {
        enum Mark: CaseIterable { case unmarked, onTime, early }

        let id: Int
        let text: String
        let leadMs: Int
        let minute: Date
        let clock: ClockOffset
        /// When Return was pressed, in true time.
        var pressed: Date?
        var mark = Mark.unmarked

        /// Measured lead of the actual keypress, in milliseconds.
        var actualLeadMs: Int? {
            pressed.map { Int((minute.timeIntervalSince($0) * 1000).rounded()) }
        }
    }

    /// Offered when the clock cannot be measured before a booking.
    struct ClockPrompt {
        let reason: String
        let proceedLabel: String
        let proceed: () -> Void
    }

    @Published var target = openingTime
    @Published var message = "覆潮+12.26"
    @Published var leadMs = UserDefaults.standard.integer(forKey: "leadMs") {
        didSet { UserDefaults.standard.set(leadMs, forKey: "leadMs") }
    }
    @Published var calibrationLeads = "300, 250, 200, 150, 100"
    @Published var calibrationGap = 1
    @Published var trials: [Trial] = []
    @Published var clockPrompt: ClockPrompt?
    @Published private(set) var clock: ClockOffset?
    @Published private(set) var measuring = false
    @Published private(set) var calibrating = false
    @Published private(set) var calibrationTotal = 0
    @Published private(set) var recipient: String?
    @Published private(set) var job: Job?
    @Published private(set) var status = "等待设置"
    @Published private(set) var detail = "建议先在文件传输助手预演一次。"
    @Published private(set) var hasError = false

    private var selection: WeChatChat?
    private var prepareTimer: DispatchSourceTimer?
    private var sendTimer: DispatchSourceTimer?
    private var remeasureTimer: DispatchSourceTimer?
    private var assertion = IOPMAssertionID(0)
    private var observers: [NSObjectProtocol] = []
    private var receiptID: UUID?
    private var previousMessageCount: Int?
    private var pendingLeads: [Int] = []
    /// Identifies the measurement in flight; cancelling clears it so its result is ignored.
    private var measurementID: UUID?

    /// Re-measure the clock 30 s before the keypress when the last measurement is older than this.
    private static let remeasureAge: TimeInterval = 120

    init() {
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification,
                     NSWorkspace.sessionDidResignActiveNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.isBusy else { return }
                    self.fail(BookingError("Mac 进入休眠或离开当前会话，定时发送已取消。"))
                }
            })
        }
        measure { _ in }
    }

    var isBusy: Bool { job != nil || calibrating || measuring }
    var cleanMessage: String { message.trimmingCharacters(in: .whitespacesAndNewlines) }
    var sendTime: Date { torontoCalendar.dateInterval(of: .minute, for: target)?.start ?? target }
    var pressTime: Date { Lead.fireTime(minute: sendTime, leadMs: leadMs) }

    var canSchedule: Bool {
        recipient != nil && !cleanMessage.isEmpty && !cleanMessage.contains("xx") && !cleanMessage.contains(where: \.isNewline)
            && Lead.range.contains(leadMs)
    }

    var canCalibrate: Bool {
        recipient != nil && Calibration.parseLeads(calibrationLeads) != nil
    }

    var calibrationSummary: Calibration.Summary {
        Calibration.summary(trials.compactMap { trial in
            guard trial.mark != .unmarked, let lead = trial.actualLeadMs else { return nil }
            return (lead, trial.mark == .early)
        })
    }

    func openAccessibilitySettings() {
        if AXIsProcessTrusted() {
            show("辅助功能已授权", "现在可以读取微信聊天，或运行十秒预演。")
            return
        }
        let prompt = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true]
        _ = AXIsProcessTrustedWithOptions(prompt as CFDictionary)
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
        show("等待辅助功能授权", "在系统设置中打开「微信定时发送」旁的开关，再返回本窗口。")
    }

    func readRecipient() {
        do {
            let chat = try WeChatChat.read()
            guard let title = chat.title, !title.isEmpty else {
                throw BookingError("当前聊天没有可读的名称。")
            }
            selection = chat
            recipient = title
            show("已读取当前聊天", "请核对收件人，然后设定发送。")
        } catch {
            selection = nil
            recipient = nil
            fail(error)
        }
    }

    // MARK: Clock

    func measureClock() {
        guard !isBusy else { return }
        show("正在测量时钟偏差", "连接 \(NTP.server)…")
        measure { [weak self] result in
            switch result {
            case .success(let clock): self?.show("已测量时钟偏差", clock.summary + "。")
            case .failure(let error): self?.show("无法测量时钟偏差", error.localizedDescription, error: true)
            }
        }
    }

    /// Measures the clock off the main thread. `done` is skipped if the measurement was cancelled.
    private func measure(_ done: @escaping (Result<ClockOffset, Error>) -> Void) {
        let id = UUID()
        measurementID = id
        measuring = true
        updateAssertion()
        Task { [weak self] in
            let result: Result<ClockOffset, Error>
            do { result = .success(try await NTP.measure()) } catch { result = .failure(error) }
            guard let self, self.measurementID == id else { return }
            self.measurementID = nil
            self.measuring = false
            if case .success(let clock) = result { self.clock = clock }
            self.updateAssertion()
            done(result)
        }
    }

    // MARK: Booking

    func armBooking() {
        guard canSchedule, !isBusy else { return }
        show("正在测量时钟偏差", "连接 \(NTP.server)…")
        measure { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let clock):
                self.armBooking(clock: clock)
            case .failure(let error):
                let previous = self.clock
                self.show("无法测量时钟偏差", error.localizedDescription, error: true)
                self.clockPrompt = ClockPrompt(
                    reason: error.localizedDescription + (previous.map {
                        "\n上次测量（\(formatClock($0.measuredAt, fractional: false))）：\($0.summary)。"
                    } ?? "\n没有可用的测量结果，将按本机时钟发送。"),
                    proceedLabel: previous == nil ? "按本机时钟继续" : "用上次测量继续"
                ) { [weak self] in self?.armBooking(clock: previous) }
            }
        }
    }

    private func armBooking(clock: ClockOffset?) {
        guard canSchedule, !isBusy else { return }
        do {
            let (chat, title) = try selectedChat()
            try arm(chat: chat, title: title, text: cleanMessage, minute: sendTime, leadMs: leadMs,
                    clock: clock, kind: .booking)
        } catch {
            fail(error)
        }
    }

    func rehearse() {
        guard !isBusy else { return }
        do {
            let chat = try WeChatChat.read()
            guard let title = chat.title, WeChatChat.rehearsalTitles.contains(title) else {
                throw BookingError("十秒预演仅在「文件传输助手」中可用。请打开这个聊天后再试。")
            }
            try arm(chat: chat, title: title, text: "test message", minute: Date().addingTimeInterval(10),
                    leadMs: 0, clock: nil, kind: .rehearsal)
        } catch {
            fail(error)
        }
    }

    /// Re-reads WeChat and checks it still shows the chat chosen with 读取微信当前聊天.
    private func selectedChat() throws -> (WeChatChat, String) {
        guard let recipient, let selection else { throw BookingError("请先读取微信当前聊天。") }
        let chat = try WeChatChat.read()
        guard CFEqual(chat.window, selection.window), chat.title == recipient else {
            throw BookingError("微信聊天已改变。请重新读取并核对收件人。")
        }
        return (chat, recipient)
    }

    // MARK: Calibration

    func startCalibration() {
        guard canCalibrate, !isBusy, let leads = Calibration.parseLeads(calibrationLeads) else { return }
        trials = []
        pendingLeads = leads
        calibrationTotal = leads.count
        calibrating = true
        updateAssertion()
        continueCalibration()
    }

    private func continueCalibration() {
        guard calibrating else { return }
        guard !pendingLeads.isEmpty else {
            calibrating = false
            updateAssertion()
            show("校准完成", "请在微信中查看每条「校准 #n」消息显示的分钟，并在下方逐条标记。")
            return
        }
        show("校准 \(trials.count + 1)/\(calibrationTotal)", "正在测量时钟偏差…")
        // Every trial needs a fresh measurement, or the clock error leaks into the result.
        measure { [weak self] result in
            guard let self, self.calibrating else { return }
            switch result {
            case .success(let clock): self.armTrial(clock: clock)
            case .failure(let error): self.fail(BookingError("校准需要准确的时钟，已停止。" + (error.localizedDescription)))
            }
        }
    }

    private func armTrial(clock: ClockOffset) {
        let lead = pendingLeads.removeFirst()
        let number = trials.count + 1
        let now = Date().addingTimeInterval(clock.offset)
        let minute = Calibration.nextMinute(now: now, leadMs: lead, after: trials.last?.minute,
                                            gapMinutes: calibrationGap)
        let text = "校准 #\(number) 提前\(lead)ms"
        do {
            let (chat, title) = try selectedChat()
            try arm(chat: chat, title: title, text: text, minute: minute, leadMs: lead, clock: clock, kind: .calibration)
            trials.append(Trial(id: number, text: text, leadMs: lead, minute: minute, clock: clock))
            show("校准 \(number)/\(calibrationTotal)",
                 "将在 \(formatClock(minute, fractional: false)) 前 \(lead) 毫秒按回车。\(clock.summary)。请保持微信停在这个聊天。")
        } catch {
            fail(error)
        }
    }

    // MARK: Sending

    private func arm(chat: WeChatChat, title: String, text: String, minute: Date, leadMs: Int,
                     clock: ClockOffset?, kind: Kind) throws {
        let job = Job(chat: chat, title: title, text: text, minute: minute, leadMs: leadMs, kind: kind, clock: clock)
        guard self.job == nil, job.target.timeIntervalSinceNow > 1 else {
            throw BookingError("发送时间至少要在一秒以后。请选择未来的时间。")
        }
        guard chat.title == title else { throw BookingError("微信聊天已改变，请重新选择。") }
        try chat.prepare(text)
        receiptID = nil
        previousMessageCount = chat.visibleMessageCount(matching: text)
        self.job = job
        updateAssertion()
        let correction = switch (kind, clock) {
        case (.rehearsal, _): ""
        case (_, let clock?): clock.summary + "，已校正。"
        case (_, nil): "未校正时钟，按本机时间发送。"
        }
        show(kind == .rehearsal ? "预演倒计时" : "已设置定时发送",
             "草稿已填入「\(title)」。请让光标停在微信聊天输入框，保持 Mac 唤醒。\(correction)")

        NSApp.yieldActivation(to: chat.app)
        _ = chat.app.activate()
        scheduleTimers(job)
        if kind != .rehearsal { scheduleRemeasure(job) }
    }

    private func scheduleTimers(_ job: Job) {
        prepareTimer?.cancel()
        sendTimer?.cancel()
        let id = job.id
        prepareTimer = SendTiming.schedule(at: job.target.addingTimeInterval(-1)) { [weak self] in
            self?.prepareToSend(id)
        }
        sendTimer = SendTiming.schedule(at: job.target) { [weak self] in
            self?.send(id)
        }
    }

    /// Re-measures 30 s before the keypress, so a long wait doesn't rely on an old measurement.
    private func scheduleRemeasure(_ job: Job) {
        remeasureTimer?.cancel()
        remeasureTimer = nil
        let at = job.target.addingTimeInterval(-30)
        let measuredAt = job.clock?.measuredAt ?? .distantPast
        guard at.timeIntervalSinceNow > 0, at.timeIntervalSince(measuredAt) > Self.remeasureAge else { return }
        let id = job.id
        remeasureTimer = SendTiming.schedule(at: at) { [weak self] in
            self?.remeasure(id)
        }
    }

    private func remeasure(_ id: UUID) {
        guard job?.id == id else { return }
        Task { [weak self] in
            let result: Result<ClockOffset, Error>
            do { result = .success(try await NTP.measure()) } catch { result = .failure(error) }
            guard let self, var job = self.job, job.id == id else { return }
            switch result {
            case .success(let clock):
                let shift = Int(((clock.offset - job.offset) * 1000).rounded())
                job.clock = clock
                self.clock = clock
                // Keep the old timers if the keypress is too close to move safely.
                guard job.target.timeIntervalSinceNow > 1.5 else { return }
                self.job = job
                self.scheduleTimers(job)
                self.show("已重新测量时钟", "\(clock.summary)，按回车时刻调整 \(shift) 毫秒。")
            case .failure(let error):
                let previous = job.clock.map { "沿用 \(formatClock($0.measuredAt, fractional: false)) 的测量：\($0.summary)。" }
                    ?? "仍按本机时钟发送。"
                self.show("重新测量时钟失败", error.localizedDescription + previous)
            }
        }
    }

    private func prepareToSend(_ id: UUID) {
        guard let job, job.id == id else { return }
        do {
            try job.chat.verified(title: job.title, draft: job.text)
            _ = try job.chat.makeReturnKeystroke()
            previousMessageCount = job.chat.visibleMessageCount(matching: job.text)
            show("发送前校验通过", "等待 \(formatClock(Lead.fireTime(minute: job.minute, leadMs: job.leadMs), fractional: true))。")
        } catch {
            fail(error)
        }
    }

    private func send(_ id: UUID) {
        guard let job, job.id == id else { return }
        switch SendTiming.state(at: Date(), target: job.target) {
        case .waiting:
            sendTimer?.cancel()
            sendTimer = SendTiming.schedule(at: job.target) { [weak self] in self?.send(id) }
            return
        case .missed:
            fail(BookingError("已超过设定时间一秒，定时发送已取消。"))
            return
        case .ready:
            break
        }

        do {
            try job.chat.verified(title: job.title, draft: job.text)
            let keystroke = try job.chat.makeReturnKeystroke()
            let attemptTime = Date()
            guard SendTiming.state(at: attemptTime, target: job.target) == .ready else {
                throw BookingError("微信校验结束时已超出发送窗口，定时发送已取消。")
            }
            // Consume the pending job before posting the single Return keypress.
            clearJob()
            keystroke.post()
            let pressed = attemptTime.addingTimeInterval(job.offset)
            if job.kind == .calibration, !trials.isEmpty {
                trials[trials.count - 1].pressed = pressed
            }
            let offset = Int((pressed.timeIntervalSince(job.minute) * 1_000).rounded())
            let relation = offset < 0 ? "整点前 \(-offset) 毫秒" : "+\(offset) 毫秒"
            let uncorrected = job.clock == nil && job.kind != .rehearsal ? "，未校正时钟" : ""
            let when = "多伦多时间 \(formatClock(pressed, fractional: true))（\(relation)\(uncorrected)）。"
            show("已按回车，正在核对", when)
            receiptID = job.id
            let expectedCount = previousMessageCount
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
                guard let self, self.receiptID == job.id else { return }
                self.receiptID = nil
                if job.chat.title == job.title, let expectedCount,
                   let actualCount = job.chat.visibleMessageCount(matching: job.text),
                   actualCount > expectedCount {
                    let title = switch job.kind {
                    case .rehearsal: "已发出预演消息"
                    case .calibration: "已发出校准消息"
                    case .booking: "已发出预约消息"
                    }
                    self.show(title, when)
                } else {
                    self.show("请在微信核对发送结果", when + "应用已按回车，请查看「\(job.title)」是否出现消息。")
                }
                // The draft is empty again by now, so the next trial can fill it.
                if job.kind == .calibration { self.continueCalibration() }
            }
        } catch {
            fail(error)
        }
    }

    func cancel() {
        guard isBusy else { return }
        stopAll()
        show("已取消", "微信里的草稿已保留，可按需处理。")
    }

    func copyCalibrationLog() {
        let lines = trials.map { trial in
            let mark = switch trial.mark {
            case .unmarked: "未标记"
            case .onTime: "整点"
            case .early: "上一分钟"
            }
            let pressed = trial.pressed.map { formatClock($0, fractional: true) } ?? "未发送"
            let actual = trial.actualLeadMs.map(String.init) ?? "-"
            let clock = String(format: "%+.0f±%.0fms", trial.clock.offset * 1000, trial.clock.uncertainty * 1000)
            return "#\(trial.id)\t目标 \(formatClock(trial.minute, fractional: false))\t设定提前 \(trial.leadMs)ms\t按下 \(pressed)\t实际提前 \(actual)ms\t时钟校正 \(clock)\t\(mark)"
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(lines.joined(separator: "\n"), forType: .string)
        show("已复制校准记录", "共 \(trials.count) 条。")
    }

    /// Stops any calibration run, pending measurement, scheduled send and receipt check.
    private func stopAll() {
        calibrating = false
        pendingLeads = []
        measurementID = nil
        measuring = false
        receiptID = nil
        clearJob()
    }

    private func clearJob() {
        job = nil
        prepareTimer?.cancel()
        sendTimer?.cancel()
        remeasureTimer?.cancel()
        prepareTimer = nil
        sendTimer = nil
        remeasureTimer = nil
        updateAssertion()
    }

    /// Keeps the display awake while a send, measurement or calibration run is pending.
    private func updateAssertion() {
        if isBusy, assertion == 0 {
            IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
                                        IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                        "微信定时发送 · 等待微信定时发送" as CFString, &assertion)
        } else if !isBusy, assertion != 0 {
            IOPMAssertionRelease(assertion)
            assertion = 0
        }
    }

    private func fail(_ error: Error) {
        stopAll()
        show("未能完成发送", error.localizedDescription, error: true)
        NSSound.beep()
    }

    private func show(_ title: String, _ message: String, error: Bool = false) {
        status = title
        detail = message
        hasError = error
    }
}

func formatClock(_ date: Date, fractional: Bool) -> String {
    date.formatted(
        Date.FormatStyle(locale: Locale(identifier: "en_GB"), timeZone: toronto)
            .hour(.twoDigits(amPM: .omitted)).minute(.twoDigits)
            .second(.twoDigits)
    ) + (fractional ? String(format: ".%03d", torontoCalendar.component(.nanosecond, from: date) / 1_000_000) : "")
}

struct BookingView: View {
    @StateObject private var booking = Booking()
    @State private var confirmBooking = false
    @State private var confirmCalibration = false

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            VStack(alignment: .leading, spacing: 6) {
                Text("微信定时发送").font(.largeTitle.weight(.semibold))
                Text("在指定时间向当前微信聊天发送一条消息。")
                    .foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 12) {
                Text("预约设置").font(.headline)
                DatePicker("发送时间 · 多伦多", selection: $booking.target, displayedComponents: [.date, .hourAndMinute])
                    .environment(\.timeZone, toronto)
                    .environment(\.locale, Locale(identifier: "en_GB"))
                HStack {
                    Text("提前量")
                    Spacer()
                    TextField("毫秒", value: $booking.leadMs, format: .number)
                        .textFieldStyle(.roundedBorder)
                        .multilineTextAlignment(.trailing)
                        .frame(width: 70)
                    Stepper("毫秒", value: $booking.leadMs, in: Lead.range, step: 10)
                }
                Text(booking.leadMs == 0
                     ? "在整点按回车。"
                     : "在 \(formatClock(booking.pressTime, fractional: true)) 按回车，比整点早 \(booking.leadMs) 毫秒。")
                    .font(.caption)
                    .foregroundStyle(Lead.range.contains(booking.leadMs) ? Color.secondary : Color.red)
                HStack {
                    Text("时钟偏差")
                    Spacer()
                    Text(clockText).foregroundStyle(.secondary).monospacedDigit()
                    Button("测量", action: booking.measureClock)
                }
                HStack {
                    Text("收件人")
                    Spacer()
                    Text(booking.recipient ?? "尚未读取").foregroundStyle(.secondary)
                    Button("读取微信当前聊天", action: booking.readRecipient)
                }
                TextField("预约消息", text: $booking.message, prompt: Text("覆潮+12.xx"))
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel("预约消息")
            }
            .disabled(booking.isBusy)

            calibration

            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline) {
                    Text(booking.status).font(.headline)
                        .foregroundStyle(booking.hasError ? Color.red : Color.primary)
                    Spacer()
                    if let job = booking.job {
                        TimelineView(.periodic(from: .now, by: 0.2)) { context in
                            let seconds = max(0, Int(ceil(job.target.timeIntervalSince(context.date))))
                            Text("\(seconds) 秒").monospacedDigit().foregroundStyle(.secondary)
                        }
                    }
                }
                Text(booking.detail)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(14)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))

            HStack {
                Button("辅助功能设置", action: booking.openAccessibilitySettings)
                Spacer()
                if !booking.isBusy {
                    Button("十秒预演", action: booking.rehearse)
                    Button("设定发送") { confirmBooking = true }
                        .buttonStyle(.borderedProminent)
                        .disabled(!booking.canSchedule)
                } else {
                    Button(booking.calibrating ? "停止校准" : "取消发送", role: .cancel, action: booking.cancel)
                }
            }
        }
        .padding(24)
        .frame(width: 510)
        .alert("确认定时发送", isPresented: $confirmBooking) {
            Button("取消", role: .cancel) {}
            Button("确认并开始", action: booking.armBooking)
        } message: {
            let lead = booking.leadMs == 0 ? "" : "\n提前 \(booking.leadMs) 毫秒，于 \(formatClock(booking.pressTime, fractional: true)) 按回车"
            Text("多伦多时间 \(booking.sendTime.formatted(Date.FormatStyle(date: .abbreviated, time: .omitted, timeZone: toronto))) \(formatClock(booking.sendTime, fractional: false))\(lead)\n发送给「\(booking.recipient ?? "")」\n\(booking.cleanMessage)\n\n开始前会连接 \(NTP.server) 校正本机时钟，并在发送前 30 秒再次校正。")
        }
        .alert("无法测量时钟偏差", isPresented: Binding(
            get: { booking.clockPrompt != nil },
            set: { if !$0 { booking.clockPrompt = nil } }
        ), presenting: booking.clockPrompt) { prompt in
            Button("取消", role: .cancel) {}
            Button(prompt.proceedLabel, action: prompt.proceed)
        } message: { prompt in
            Text(prompt.reason)
        }
        .alert("开始提前量校准", isPresented: $confirmCalibration) {
            Button("取消", role: .cancel) {}
            Button("开始", action: booking.startCalibration)
        } message: {
            let count = Calibration.parseLeads(booking.calibrationLeads)?.count ?? 0
            Text("将向「\(booking.recipient ?? "")」发送 \(count) 条测试消息，每条间隔至少 \(booking.calibrationGap) 分钟，在整点前按设定的提前量按回车。\n请使用你能查看的联系人，不要用正式收件人。每条消息前会连接 \(NTP.server) 校正本机时钟。")
        }
    }

    private var calibration: some View {
        DisclosureGroup("提前量校准") {
            VStack(alignment: .leading, spacing: 10) {
                Text("向「收件人」在整点前发送测试消息，再按微信显示的分钟逐条标记，找出不会显示为上一分钟的最大提前量。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    Text("提前量（毫秒）")
                    TextField("300, 200, 100", text: $booking.calibrationLeads)
                        .textFieldStyle(.roundedBorder)
                }
                .disabled(booking.isBusy)
                HStack {
                    Stepper("每条间隔 \(booking.calibrationGap) 分钟", value: $booking.calibrationGap, in: 1...10)
                    Spacer()
                    Button("开始校准") { confirmCalibration = true }
                        .disabled(!booking.canCalibrate || booking.isBusy)
                }
                .disabled(booking.isBusy)

                if !booking.trials.isEmpty {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach($booking.trials) { $trial in
                                HStack {
                                    Text(trialLabel(trial))
                                        .monospacedDigit()
                                        .font(.caption)
                                    Spacer()
                                    Picker("", selection: $trial.mark) {
                                        Text("未标记").tag(Booking.Trial.Mark.unmarked)
                                        Text("整点").tag(Booking.Trial.Mark.onTime)
                                        Text("上一分钟").tag(Booking.Trial.Mark.early)
                                    }
                                    .pickerStyle(.segmented)
                                    .labelsHidden()
                                    .frame(width: 190)
                                    .disabled(trial.pressed == nil)
                                }
                            }
                        }
                    }
                    .frame(maxHeight: 150)
                    HStack {
                        Text(summaryText).font(.caption)
                            .foregroundStyle(booking.calibrationSummary.overlaps ? Color.orange : Color.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer()
                        Button("复制记录", action: booking.copyCalibrationLog)
                    }
                }
            }
            .padding(.top, 8)
        }
    }

    private var clockText: String {
        if booking.measuring { return "测量中…" }
        guard let clock = booking.clock else { return "未测量" }
        return "\(clock.summary) · \(formatClock(clock.measuredAt, fractional: false))"
    }

    private func trialLabel(_ trial: Booking.Trial) -> String {
        let minute = formatClock(trial.minute, fractional: false).dropLast(3)
        guard let actual = trial.actualLeadMs else {
            let pending = booking.calibrating && trial.id == booking.trials.last?.id
            return "#\(trial.id) · \(minute) 前 \(trial.leadMs) ms · \(pending ? "等待" : "未发送")"
        }
        return "#\(trial.id) · \(minute) 前 \(actual) ms"
    }

    private var summaryText: String {
        let summary = booking.calibrationSummary
        if summary.maxOnTime == nil && summary.minEarly == nil { return "标记后在此显示结果。" }
        var parts: [String] = []
        if let onTime = summary.maxOnTime { parts.append("显示整点的最大提前：\(onTime) ms") }
        if let early = summary.minEarly { parts.append("显示上一分钟的最小提前：\(early) ms") }
        if summary.overlaps { parts.append("两者重叠，说明延迟有波动，请在这一范围多测几次。") }
        return parts.joined(separator: "\n")
    }
}

struct BookingApp: App {
    var body: some Scene {
        WindowGroup("微信定时发送") {
            BookingView()
        }
        .windowResizability(.contentSize)
        .commands {
            CommandGroup(replacing: .newItem) {}
        }
    }
}

BookingApp.main()
