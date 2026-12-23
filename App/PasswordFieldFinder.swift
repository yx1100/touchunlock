import AppKit
import ApplicationServices
import Carbon.HIToolbox

/// 用户按压指纹时，按需查找当前屏幕上正在等待输入密码的目标输入框。
///
/// 不做后台轮询：只有在设备上报识别成功事件的那一刻才查询一次系统焦点、
/// 前台窗口的辅助功能树与系统认证弹窗。
@MainActor
enum PasswordFieldFinder {
    /// 找到的密码输入目标。
    enum Target {
        /// 具体的安全文本输入框（系统设置、Apple ID 弹窗、App/网页密码框等）。
        /// `needsFocusDelay` 为 true 表示刚刚通过 AX 把焦点切过去，打字前应稍等一下。
        case secureField(AXUIElement, needsFocusDelay: Bool)
        /// 系统认证弹窗（SecurityAgent / LocalAuthenticationRemoteService / AuthKit 等），
        /// 其内部输入框有时对辅助功能不可见。
        case authDialog
        /// 终端里的安全密码输入（如 sudo / ssh），开启了 Secure Event Input。
        case secureInput
    }

    static var accessibilityPermissionGranted: Bool { AXIsProcessTrusted() }

    /// 拉起一次系统授权弹窗。用户拒绝过之后只能去系统设置里改。
    static func requestAccessibilityPermission() {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue()
        _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
    }

    /// 按需查找当前需要输入密码的目标：
    /// 1. 当前键盘焦点已是 `AXSecureTextField`；
    /// 2. 屏幕上有系统授权 / Apple ID 认证弹窗（优先定位其内部的 `AXSecureTextField`）；
    /// 3. 前台窗口中存在可见且可编辑的 `AXSecureTextField`（自动将焦点切入）；
    /// 4. 系统处于 Secure Event Input（如终端 `sudo` 提示）。
    static func findTarget() -> Target? {
        guard AXIsProcessTrusted() else { return nil }
        let ownBundleID = Bundle.main.bundleIdentifier
        let frontApp = NSWorkspace.shared.frontmostApplication
        let frontBundleID = frontApp?.bundleIdentifier

        // 1. 当前键盘焦点已经落在某个密码框里（排除本应用自己的输入框）。
        if let focused = focusedElement(), isSecureTextField(focused), !isOwnedBy(focused, bundleID: ownBundleID) {
            return .secureField(focused, needsFocusDelay: false)
        }

        // 2. 屏幕上存在可见的系统授权 / Apple ID 认证弹窗。
        if let dialogPIDs = visibleAuthDialogPIDs(), !dialogPIDs.isEmpty {
            // 先尝试直接找到弹窗内部的 AXSecureTextField 并聚焦。
            for pid in dialogPIDs {
                let appElement = AXUIElementCreateApplication(pid)
                if let field = findSecureTextField(in: appElement) {
                    let alreadyFocused = isSameElement(focusedElement(), field)
                    if !alreadyFocused { focusElement(field) }
                    return .secureField(field, needsFocusDelay: !alreadyFocused)
                }
            }
            // SecurityAgent 等弹窗内部控件对 AX 不可见：只要焦点没落到其他应用的普通文本输入框里即可。
            if !textInputFocusedOutsideAuthDialog() {
                return .authDialog
            }
            return nil
        }

        // 3. 在前台应用的当前窗口里主动查找可见且启用的密码框并聚焦。
        if let frontApp, frontBundleID != ownBundleID {
            let appElement = AXUIElementCreateApplication(frontApp.processIdentifier)
            let window = copyElement(appElement, focusedWindowAttribute) ?? copyElement(appElement, mainWindowAttribute)
            if let window, let field = findSecureTextField(in: window) {
                let alreadyFocused = isSameElement(focusedElement(), field)
                if !alreadyFocused { focusElement(field) }
                return .secureField(field, needsFocusDelay: !alreadyFocused)
            }
        }

        // 4. 终端等无法通过 AX 暴露密码框的场景：依据 Secure Event Input 判定。
        if IsSecureEventInputEnabled(),
           frontBundleID != ownBundleID,
           frontBundleID != "com.apple.finder" {
            return .secureInput
        }

        return nil
    }

    /// 读取安全文本框的当前字符数，用于核对按键是否真正落入密码框。
    /// macOS 原生 `NSSecureTextField` 与主流浏览器通常会暴露 `AXNumberOfCharacters`（或掩码后的 `AXValue` 长度）。
    static func characterCount(of element: AXUIElement) -> Int? {
        var value: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, numberOfCharactersAttribute, &value) == .success,
           let number = value as? NSNumber {
            return number.intValue
        }
        var rawValue: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, valueAttribute, &rawValue) == .success,
           let text = rawValue as? String {
            return text.count
        }
        return nil
    }

    /// 打完密码、按回车前的二次确认：目标是否仍在等待输入，焦点有没有被其他窗口抢走。
    static func verifyStillTargeted(_ target: Target) -> Bool {
        switch target {
        case .secureField(let field, _):
            if let current = focusedElement() {
                if isSameElement(current, field) || isSecureTextField(current) { return true }
                // 焦点跑到了其他普通输入框里，中止回车。
                if isTextInput(current) { return false }
            }
            return true
        case .authDialog:
            return !(visibleAuthDialogPIDs()?.isEmpty ?? true) && !textInputFocusedOutsideAuthDialog()
        case .secureInput:
            return IsSecureEventInputEnabled()
        }
    }

    // MARK: 系统认证 / Apple ID 弹窗识别

    static let authDialogBundleIDs: Set<String> = [
        "com.apple.SecurityAgent",
        "com.apple.LocalAuthenticationRemoteService",
        "com.apple.AuthKitUIService",
        "com.apple.akd",
        "com.apple.CoreServicesUIAgent",
    ]
    private static let authDialogOwnerNames: Set<String> = [
        "SecurityAgent",
        "LocalAuthenticationRemoteService",
        "AuthKitUIService",
        "CoreServicesUIAgent",
    ]

    private static func visibleAuthDialogPIDs() -> [pid_t]? {
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] ?? []
        let knownPIDs = Set(authDialogBundleIDs.flatMap {
            NSRunningApplication.runningApplications(withBundleIdentifier: $0).map(\.processIdentifier)
        })
        var matched: [pid_t] = []
        for window in windows {
            if let alpha = window[kCGWindowAlpha as String] as? Double, alpha <= 0 { continue }
            if let bounds = window[kCGWindowBounds as String] as? [String: Any],
               let width = bounds["Width"] as? Double, let height = bounds["Height"] as? Double,
               width < 20 || height < 20 { continue }
            guard let pid = window[kCGWindowOwnerPID as String] as? pid_t else { continue }
            let nameMatch = (window[kCGWindowOwnerName as String] as? String).map(authDialogOwnerNames.contains) ?? false
            if (nameMatch || knownPIDs.contains(pid)), !matched.contains(pid) {
                matched.append(pid)
            }
        }
        return matched.isEmpty ? nil : matched
    }

    // MARK: AX 辅助方法

    private static let systemWide = AXUIElementCreateSystemWide()
    private static let focusedElementAttribute = kAXFocusedUIElementAttribute as CFString
    private static let focusedWindowAttribute = kAXFocusedWindowAttribute as CFString
    private static let mainWindowAttribute = kAXMainWindowAttribute as CFString
    private static let childrenAttribute = kAXChildrenAttribute as CFString
    private static let subroleAttribute = kAXSubroleAttribute as CFString
    private static let roleAttribute = kAXRoleAttribute as CFString
    private static let enabledAttribute = kAXEnabledAttribute as CFString
    private static let focusedAttribute = kAXFocusedAttribute as CFString
    private static let sizeAttribute = kAXSizeAttribute as CFString
    private static let numberOfCharactersAttribute = kAXNumberOfCharactersAttribute as CFString
    private static let valueAttribute = kAXValueAttribute as CFString

    private static let textInputRoles: Set<String> = [
        kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole, kAXSecureTextFieldSubrole,
    ]

    private static func asAXElement(_ ref: CFTypeRef?) -> AXUIElement? {
        guard let ref, CFGetTypeID(ref) == AXUIElementGetTypeID() else { return nil }
        return unsafeBitCast(ref, to: AXUIElement.self)
    }

    private static func focusedElement() -> AXUIElement? {
        var focused: CFTypeRef?
        guard AXUIElementCopyAttributeValue(systemWide, focusedElementAttribute, &focused) == .success else {
            return nil
        }
        return asAXElement(focused)
    }

    private static func copyElement(_ element: AXUIElement, _ attribute: CFString) -> AXUIElement? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute, &value) == .success else { return nil }
        return asAXElement(value)
    }

    private static func copyString(_ element: AXUIElement, _ attribute: CFString) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute, &value) == .success else { return nil }
        return value as? String
    }

    private static func copyChildren(_ element: AXUIElement) -> [AXUIElement] {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, childrenAttribute, &value) == .success,
              let array = value as? [AnyObject] else { return [] }
        return array.compactMap { asAXElement($0) }
    }

    private static func isSecureTextField(_ element: AXUIElement) -> Bool {
        if copyString(element, subroleAttribute) == kAXSecureTextFieldSubrole { return true }
        return copyString(element, roleAttribute) == kAXSecureTextFieldSubrole
    }

    private static func isTextInput(_ element: AXUIElement) -> Bool {
        let role = copyString(element, roleAttribute) ?? ""
        let subrole = copyString(element, subroleAttribute) ?? ""
        return textInputRoles.contains(role) || textInputRoles.contains(subrole)
    }

    private static func isEnabledAndVisible(_ element: AXUIElement) -> Bool {
        var enabledRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, enabledAttribute, &enabledRef) == .success,
           let enabled = enabledRef as? Bool, !enabled {
            return false
        }
        var sizeRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, sizeAttribute, &sizeRef) == .success,
           let raw = sizeRef, CFGetTypeID(raw) == AXValueGetTypeID() {
            var size = CGSize.zero
            let axVal = unsafeBitCast(raw, to: AXValue.self)
            if AXValueGetValue(axVal, .cgSize, &size), (size.width <= 1 || size.height <= 1) {
                return false
            }
        }
        return true
    }

    private static func isOwnedBy(_ element: AXUIElement, bundleID: String?) -> Bool {
        guard let bundleID else { return false }
        var pid: pid_t = 0
        guard AXUIElementGetPid(element, &pid) == .success else { return false }
        return NSRunningApplication(processIdentifier: pid)?.bundleIdentifier == bundleID
    }

    private static func isSameElement(_ a: AXUIElement?, _ b: AXUIElement) -> Bool {
        guard let a else { return false }
        return CFEqual(a, b)
    }

    private static func focusElement(_ element: AXUIElement) {
        AXUIElementSetAttributeValue(element, focusedAttribute, kCFBooleanTrue)
    }

    /// 键盘焦点是否落在系统认证弹窗**以外**的普通文字输入框里。
    private static func textInputFocusedOutsideAuthDialog() -> Bool {
        guard let ax = focusedElement() else { return false }
        var pid: pid_t = 0
        if AXUIElementGetPid(ax, &pid) == .success,
           let owner = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier,
           authDialogBundleIDs.contains(owner) {
            return false
        }
        return isTextInput(ax)
    }

    /// 有界广度优先遍历：在窗口或弹窗里找最合适的可见安全文本输入框。
    /// 限制深度与节点数，避免在复杂网页或 Electron 窗口里耗时过长。
    private static func findSecureTextField(in root: AXUIElement) -> AXUIElement? {
        let maxDepth = 14
        let maxNodes = 350
        var queue: [(AXUIElement, Int)] = [(root, 0)]
        var index = 0
        var candidates: [AXUIElement] = []

        while index < queue.count && index < maxNodes {
            let (node, depth) = queue[index]
            index += 1

            if isSecureTextField(node), isEnabledAndVisible(node) {
                candidates.append(node)
                continue
            }
            guard depth < maxDepth else { continue }
            for child in copyChildren(node) {
                if queue.count >= maxNodes { break }
                queue.append((child, depth + 1))
            }
        }

        // 优先挑一个当前为空的密码框（例如改密码页面或登录页），否则取第一个可见密码框。
        return candidates.first { (characterCount(of: $0) ?? 0) == 0 } ?? candidates.first
    }
}
