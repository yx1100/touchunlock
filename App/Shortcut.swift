import AppKit

/// 指纹触发的快捷键：虚拟键码加修饰键。
struct Shortcut: Codable, Equatable {
    var keyCode: UInt16
    /// `NSEvent.ModifierFlags` 的原始值，只保留 ⌃⌥⇧⌘。
    var modifiers: UInt
    /// 录入时按键的字符，只用于显示。
    var label: String

    private static let mask: NSEvent.ModifierFlags = [.control, .option, .shift, .command]

    /// 常用的非字符键。字符键直接取事件里的字符。
    private static let names: [UInt16: String] = [
        36: "↩", 48: "⇥", 49: "Space", 51: "⌫", 53: "⎋", 117: "⌦",
        115: "↖", 119: "↘", 116: "⇞", 121: "⇟",
        123: "←", 124: "→", 125: "↓", 126: "↑",
        122: "F1", 120: "F2", 99: "F3", 118: "F4", 96: "F5", 97: "F6",
        98: "F7", 100: "F8", 101: "F9", 109: "F10", 103: "F11", 111: "F12",
    ]

    init(event: NSEvent) {
        keyCode = event.keyCode
        modifiers = event.modifierFlags.intersection(Self.mask).rawValue
        label = Self.names[event.keyCode]
            ?? event.charactersIgnoringModifiers?.uppercased() ?? "?"
    }

    /// 按键逐个拆开：修饰键按系统顺序 ⌃⌥⇧⌘ 在前，主键在最后。界面里画成一排键帽。
    var keys: [String] {
        let flags = NSEvent.ModifierFlags(rawValue: modifiers)
        let symbols: [(NSEvent.ModifierFlags, String)] = [
            (.control, "⌃"), (.option, "⌥"), (.shift, "⇧"), (.command, "⌘"),
        ]
        return symbols.filter { flags.contains($0.0) }.map(\.1) + [label]
    }

    var display: String { keys.joined() }

    /// 向系统发出这组按键。使用独立 `.privateState` 事件源，避免物理键盘上
    /// 恰好按着的修饰键串扰。需要「辅助功能」授权，否则事件会被丢弃。
    func post() {
        let source = CGEventSource(stateID: .privateState)
        // NSEvent 与 CGEvent 的修饰键位相同。
        let flags = CGEventFlags(rawValue: UInt64(modifiers))
        for down in [true, false] {
            guard let event = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: down) else { continue }
            event.flags = flags
            event.post(tap: .cghidEventTap)
        }
    }
}

/// 用系统按键事件把一段文字逐字打入密码框，核对落入后再按回车。需要「辅助功能」授权。
///
/// 串行队列执行、使用 `.privateState` 事件源并清空 `flags`，避免连续按压导致字符交错
/// 或被物理键盘上正按着的修饰键干扰。
enum KeyTyper {
    private static let queue = DispatchQueue(label: "local.touchunlock.keytyper", qos: .userInteractive)

    /// 向已定位的密码框逐字输入密码，核对是否真正输入进去，确认后再按回车。
    /// 返回 true 表示密码已确认输入并回车；false 表示未能输入（此时不按回车）。
    @MainActor
    static func typePassword(_ password: String, into target: PasswordFieldFinder.Target) async -> Bool {
        guard !password.isEmpty else { return false }

        if case .secureField(_, let needsFocusDelay) = target, needsFocusDelay {
            try? await Task.sleep(for: .milliseconds(40))
        }

        let beforeCount: Int?
        if case .secureField(let field, _) = target {
            beforeCount = PasswordFieldFinder.characterCount(of: field)
        } else {
            beforeCount = nil
        }

        let postedAll = await postCharacters(password)
        guard postedAll else { return false }

        // 给目标控件一点时间处理刚投递完的按键事件。
        try? await Task.sleep(for: .milliseconds(50))

        // 校验密码是否真的落进了密码框。
        let delivered: Bool
        switch target {
        case .secureField(let field, _):
            if let before = beforeCount, let after = PasswordFieldFinder.characterCount(of: field) {
                // 正常情况下字符数增加；若原先已有选中内容被替换，则至少等于本次输入长度。
                delivered = after > before || (before > 0 && after >= password.count)
            } else {
                delivered = PasswordFieldFinder.verifyStillTargeted(target)
            }
        case .authDialog, .secureInput:
            delivered = PasswordFieldFinder.verifyStillTargeted(target)
        }

        guard delivered else { return false }
        await postReturnKey()
        return true
    }

    private static func postCharacters(_ text: String) async -> Bool {
        await withCheckedContinuation { continuation in
            queue.async {
                let source = CGEventSource(stateID: .privateState)
                var ok = true
                for character in text {
                    let units = Array(String(character).utf16)
                    for down in [true, false] {
                        guard let event = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: down) else {
                            ok = false
                            continue
                        }
                        event.flags = []
                        event.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
                        event.post(tap: .cghidEventTap)
                    }
                    usleep(12_000)
                }
                continuation.resume(returning: ok)
            }
        }
    }

    private static func postReturnKey() async {
        await withCheckedContinuation { continuation in
            queue.async {
                let source = CGEventSource(stateID: .privateState)
                usleep(40_000)
                for down in [true, false] {
                    guard let event = CGEvent(keyboardEventSource: source, virtualKey: 36, keyDown: down) else { continue }
                    event.flags = []
                    event.post(tap: .cghidEventTap)
                }
                continuation.resume()
            }
        }
    }
}
