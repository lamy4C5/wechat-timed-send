import AppKit
import ApplicationServices

struct BookingError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

struct WeChatChat {
    static let bundleID = "com.tencent.xinWeChat"
    static let rehearsalTitles: Set<String> = ["File Transfer", "文件传输助手", "檔案傳輸助手", "文件傳輸助手"]
    private static let sendLabels: Set<String> = ["Send", "发送", "傳送", "發送", "发送消息", "傳送訊息"]
    /// Accessibility description of the message table in WeChat 3.x.
    private static let legacyMessageTables: Set<String> = ["Messages", "消息", "訊息"]

    /// WeChat 4 labels its elements with identifiers and has a Send button.
    /// WeChat 3.x has neither: the input box's title is the chat name, and Return sends.
    enum Layout { case current, legacy }

    let app: NSRunningApplication
    let window: AXUIElement
    let layout: Layout
    let titleElement: AXUIElement
    let editor: AXUIElement
    let sendButton: AXUIElement?
    let messages: AXUIElement?

    var title: String? {
        Self.attribute(titleElement, layout == .legacy ? kAXTitleAttribute : kAXValueAttribute) as? String
    }
    var draft: String? { Self.attribute(editor, kAXValueAttribute) as? String }
    /// WeChat 3.x has no Send button; there a non-empty draft is what Return needs.
    var sendEnabled: Bool {
        guard let sendButton else { return draft?.isEmpty == false }
        return Self.attribute(sendButton, kAXEnabledAttribute) as? Bool == true
    }

    static func read() throws -> WeChatChat {
        guard AXIsProcessTrusted() else {
            throw BookingError("请先在系统设置中允许「微信定时发送」使用辅助功能。")
        }
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first else {
            throw BookingError("请先打开并登录 Mac 微信。")
        }
        let root = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(root, 0.25)
        guard let window = focusedWindow(root) else {
            throw BookingError("请打开微信主窗口，并选中要发送的聊天。")
        }

        var title: AXUIElement?
        var editor: AXUIElement?
        var messages: AXUIElement?
        var legacyMessages: AXUIElement?
        var textAreas: [AXUIElement] = []
        var buttons: [AXUIElement] = []
        var queue = [window]
        var index = 0
        while index < queue.count && index < 160 {
            let element = queue[index]
            index += 1
            let role = attribute(element, kAXRoleAttribute) as? String
            let identifier = attribute(element, kAXIdentifierAttribute) as? String
            switch identifier {
            case "current_chat_name_label": title = element
            case "chat_input_field": editor = element
            case "chat_message_list": messages = element
            default: break
            }
            if role == kAXTableRole, let label = attribute(element, kAXDescriptionAttribute) as? String,
               legacyMessageTables.contains(label) {
                legacyMessages = element
            }
            if role == kAXListRole || role == kAXTableRole || role == kAXOutlineRole { continue }
            if role == kAXTextAreaRole { textAreas.append(element) }
            if role == kAXButtonRole {
                buttons.append(element)
            } else {
                queue.append(contentsOf: children(element))
            }
        }

        let sendButtons = buttons.filter(isSendButton)
        if let title, let editor, sendButtons.count == 1, let sendButton = sendButtons.first {
            return Self(app: app, window: window, layout: .current, titleElement: title, editor: editor,
                        sendButton: sendButton, messages: messages)
        }
        if textAreas.count == 1, let editor = textAreas.first,
           let name = attribute(editor, kAXTitleAttribute) as? String, !name.isEmpty {
            return Self(app: app, window: window, layout: .legacy, titleElement: editor, editor: editor,
                        sendButton: nil, messages: legacyMessages)
        }
        throw BookingError("微信当前没有可识别的聊天输入框。请打开主窗口中的私聊。")
    }

    func prepare(_ message: String) throws {
        guard let draft else {
            throw BookingError("无法读取微信输入框。请点一下正确的聊天，再试一次。")
        }
        guard draft.isEmpty || draft == message else {
            throw BookingError("这个聊天已有其他草稿。请先处理原草稿，再启动定时发送。")
        }
        if draft != message {
            guard AXUIElementSetAttributeValue(editor, kAXValueAttribute as CFString, message as CFString) == .success else {
                throw BookingError("无法自动填入草稿。可以把目标消息粘贴到微信输入框，再启动定时发送。")
            }
        }
        _ = AXUIElementSetAttributeValue(editor, kAXFocusedAttribute as CFString, kCFBooleanTrue)
    }

    func verified(title expectedTitle: String, draft expectedDraft: String) throws {
        let root = AXUIElementCreateApplication(app.processIdentifier)
        guard let currentWindow = Self.focusedWindow(root), CFEqual(window, currentWindow),
              title == expectedTitle else {
            throw BookingError("微信聊天或窗口已改变，定时发送已取消。")
        }
        guard draft == expectedDraft, sendEnabled else {
            throw BookingError("草稿已改变或发送按钮不可用，定时发送已取消。")
        }
    }

    func makeReturnKeystroke() throws -> ReturnKeystroke {
        guard CGPreflightPostEventAccess() else {
            throw BookingError("请允许「微信定时发送」使用辅助功能。")
        }
        let root = AXUIElementCreateApplication(app.processIdentifier)
        guard let focused = Self.attribute(root, kAXFocusedUIElementAttribute),
              CFEqual(focused, editor) else {
            throw BookingError("微信光标已离开聊天输入框，定时发送已取消。")
        }
        // Return is the verified send shortcut in this user's WeChat.
        guard let source = CGEventSource(stateID: .privateState),
              let down = CGEvent(keyboardEventSource: source, virtualKey: 36, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: 36, keyDown: false) else {
            throw BookingError("无法创建回车按键。")
        }
        down.flags = []
        up.flags = []
        return ReturnKeystroke(down: down, up: up, target: app.processIdentifier)
    }

    struct ReturnKeystroke {
        let down: CGEvent
        let up: CGEvent
        let target: pid_t

        func post() {
            down.postToPid(target)
            up.postToPid(target)
        }
    }

    func visibleMessageCount(matching text: String) -> Int? {
        guard let messages else { return nil }
        if layout == .legacy {
            // Row → cell → message view titled "<sender>Said:<text>".
            return Self.children(messages).suffix(16).count { row in
                guard let view = Self.children(row).first.map(Self.children)?.first,
                      let title = Self.attribute(view, kAXTitleAttribute) as? String else { return false }
                return Self.legacyMessage(title, matches: text)
            }
        }
        return Self.children(messages).suffix(16).count { element in
            guard Self.attribute(element, kAXIdentifierAttribute) as? String == "chat_bubble_item_view" else {
                return false
            }
            return [kAXValueAttribute, kAXTitleAttribute, kAXDescriptionAttribute].contains { key in
                Self.attribute(element, key) as? String == text
            }
        }
    }

    static func legacyMessage(_ title: String, matches text: String) -> Bool {
        title.hasSuffix(":" + text)
    }

    private static func focusedWindow(_ root: AXUIElement) -> AXUIElement? {
        for key in [kAXFocusedWindowAttribute, kAXMainWindowAttribute] {
            if let value = attribute(root, key), CFGetTypeID(value) == AXUIElementGetTypeID() {
                return (value as! AXUIElement)
            }
        }
        return nil
    }

    private static func isSendButton(_ element: AXUIElement) -> Bool {
        for key in [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute] {
            if let label = attribute(element, key) as? String, sendLabels.contains(label) {
                return true
            }
        }
        return children(element).contains {
            guard let label = attribute($0, kAXValueAttribute) as? String else { return false }
            return sendLabels.contains(label)
        }
    }

    private static func children(_ element: AXUIElement) -> [AXUIElement] {
        attribute(element, kAXChildrenAttribute) as? [AXUIElement] ?? []
    }

    private static func attribute(_ element: AXUIElement, _ key: String) -> CFTypeRef? {
        var result: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, key as CFString, &result) == .success else { return nil }
        return result
    }
}
