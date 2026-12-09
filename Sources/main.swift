import AppKit
import ApplicationServices
import IOKit.pwr_mgt
import SwiftUI

@MainActor
final class Booking: ObservableObject {
    struct Job {
        let id = UUID()
        let chat: WeChatChat
        let title: String
        let text: String
        let target: Date
        let rehearsal: Bool
    }

    @Published var target = openingTime
    @Published var message = "覆潮+12.26"
    @Published private(set) var recipient: String?
    @Published private(set) var job: Job?
    @Published private(set) var status = "等待设置"
    @Published private(set) var detail = "建议先在文件传输助手预演一次。"
    @Published private(set) var hasError = false

    private var selection: WeChatChat?
    private var prepareTimer: DispatchSourceTimer?
    private var sendTimer: DispatchSourceTimer?
    private var assertion = IOPMAssertionID(0)
    private var observers: [NSObjectProtocol] = []
    private var receiptID: UUID?
    private var previousMessageCount: Int?

    init() {
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification,
                     NSWorkspace.sessionDidResignActiveNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.job != nil else { return }
                    self.fail(BookingError("Mac 进入休眠或离开当前会话，定时发送已取消。"))
                }
            })
        }
    }

    var cleanMessage: String { message.trimmingCharacters(in: .whitespacesAndNewlines) }
    var sendTime: Date { torontoCalendar.dateInterval(of: .minute, for: target)?.start ?? target }

    var canSchedule: Bool {
        recipient != nil && !cleanMessage.isEmpty && !cleanMessage.contains("xx") && !cleanMessage.contains(where: \.isNewline)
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

    func armBooking() {
        guard canSchedule, let recipient, let selection else { return }
        do {
            let chat = try WeChatChat.read()
            guard CFEqual(chat.window, selection.window), chat.title == recipient else {
                throw BookingError("微信聊天已改变。请重新读取并核对收件人。")
            }
            try arm(chat: chat, title: recipient, text: cleanMessage, target: sendTime, rehearsal: false)
        } catch {
            fail(error)
        }
    }

    func rehearse() {
        do {
            let chat = try WeChatChat.read()
            guard let title = chat.title, WeChatChat.rehearsalTitles.contains(title) else {
                throw BookingError("十秒预演仅在「文件传输助手」中可用。请打开这个聊天后再试。")
            }
            let message = "test message"
            try arm(chat: chat, title: title, text: message, target: Date().addingTimeInterval(10), rehearsal: true)
        } catch {
            fail(error)
        }
    }

    private func arm(chat: WeChatChat, title: String, text: String, target: Date, rehearsal: Bool) throws {
        guard job == nil, target.timeIntervalSinceNow > 1 else {
            throw BookingError("发送时间至少要在一秒以后。请选择未来的时间。")
        }
        guard chat.title == title else { throw BookingError("微信聊天已改变，请重新选择。") }
        try chat.prepare(text)
        let job = Job(chat: chat, title: title, text: text, target: target, rehearsal: rehearsal)
        receiptID = nil
        previousMessageCount = chat.visibleMessageCount(matching: text)
        self.job = job

        IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
                                    IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                    "微信定时发送 · 等待微信定时发送" as CFString, &assertion)
        show(rehearsal ? "预演倒计时" : "已设置定时发送", "草稿已填入「\(title)」。请让光标停在微信聊天输入框，保持 Mac 唤醒。")

        NSApp.yieldActivation(to: chat.app)
        _ = chat.app.activate()
        prepareTimer = SendTiming.schedule(at: target.addingTimeInterval(-1)) { [weak self] in
            self?.prepareToSend(job)
        }
        sendTimer = SendTiming.schedule(at: target) { [weak self] in
            self?.send(job)
        }
    }

    private func prepareToSend(_ job: Job) {
        guard self.job?.id == job.id else { return }
        do {
            try job.chat.verified(title: job.title, draft: job.text)
            _ = try job.chat.makeReturnKeystroke()
            previousMessageCount = job.chat.visibleMessageCount(matching: job.text)
            show("发送前校验通过", "等待 \(formatClock(job.target, fractional: false))。")
        } catch {
            fail(error)
        }
    }

    private func send(_ job: Job) {
        guard self.job?.id == job.id else { return }
        switch SendTiming.state(at: Date(), target: job.target) {
        case .waiting:
            sendTimer?.cancel()
            sendTimer = SendTiming.schedule(at: job.target) { [weak self] in self?.send(job) }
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
            let offset = Int(attemptTime.timeIntervalSince(job.target) * 1_000)
            let when = "多伦多时间 \(formatClock(attemptTime, fractional: true))（+\(offset) 毫秒）。"
            show("已按回车，正在核对", when)
            receiptID = job.id
            let expectedCount = previousMessageCount
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
                guard let self, self.receiptID == job.id else { return }
                self.receiptID = nil
                if job.chat.title == job.title, let expectedCount,
                   let actualCount = job.chat.visibleMessageCount(matching: job.text),
                   actualCount > expectedCount {
                    self.show(job.rehearsal ? "已发出预演消息" : "已发出预约消息", when)
                } else {
                    self.show("请在微信核对发送结果", when + "应用已按回车，请查看「\(job.title)」是否出现消息。")
                }
            }
        } catch {
            fail(error)
        }
    }

    func cancel() {
        guard job != nil else { return }
        clearJob()
        show("已取消", "微信里的草稿已保留，可按需处理。")
    }

    private func clearJob() {
        job = nil
        prepareTimer?.cancel()
        sendTimer?.cancel()
        prepareTimer = nil
        sendTimer = nil
        if assertion != 0 {
            IOPMAssertionRelease(assertion)
            assertion = 0
        }
    }

    private func fail(_ error: Error) {
        clearJob()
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
                    Text("收件人")
                    Spacer()
                    Text(booking.recipient ?? "尚未读取").foregroundStyle(.secondary)
                    Button("读取微信当前聊天", action: booking.readRecipient)
                }
                TextField("预约消息", text: $booking.message, prompt: Text("覆潮+12.xx"))
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel("预约消息")
            }
            .disabled(booking.job != nil)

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
                if booking.job == nil {
                    Button("十秒预演", action: booking.rehearse)
                    Button("设定发送") { confirmBooking = true }
                        .buttonStyle(.borderedProminent)
                        .disabled(!booking.canSchedule)
                } else {
                    Button("取消发送", role: .cancel, action: booking.cancel)
                }
            }
        }
        .padding(24)
        .frame(width: 510)
        .alert("确认定时发送", isPresented: $confirmBooking) {
            Button("取消", role: .cancel) {}
            Button("确认并开始", action: booking.armBooking)
        } message: {
            Text("多伦多时间 \(booking.sendTime.formatted(Date.FormatStyle(date: .abbreviated, time: .omitted, timeZone: toronto))) \(formatClock(booking.sendTime, fractional: false))\n发送给「\(booking.recipient ?? "")」\n\(booking.cleanMessage)")
        }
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
