import AppKit
import CoreGraphics
import DurianCore
import LocalAuthentication

/// 收集要上报给设备的 Mac 系统状态（docs/BLE-PROTOCOL.md 第 4 节），状态变化时回调。
///
/// 纯系统通知驱动，不做任何轮询；`allowsTyping` 由 `AppModel` 根据锁屏/屏保状态计算，
/// 避免 `MacStateMonitor` 与 `AppModel` 双向重入导致重复下发 `pw=10`。
@MainActor
final class MacStateMonitor {
    private(set) var state = MacState()
    var onChange: ((MacState) -> Void)?

    private var started = false
    private var locked = false
    private var displaySleep = false
    private var systemSleep = false
    private var screensaver = false
    private var observers: [(NotificationCenter, NSObjectProtocol)] = []

    func start() {
        guard !started else { return }
        started = true
        locked = Self.sessionIsLocked()
        add(NSWorkspace.shared.notificationCenter, NSWorkspace.screensDidSleepNotification) { $0.displaySleep = true }
        add(NSWorkspace.shared.notificationCenter, NSWorkspace.screensDidWakeNotification) { $0.displaySleep = false }
        add(NSWorkspace.shared.notificationCenter, NSWorkspace.willSleepNotification) { $0.systemSleep = true }
        add(NSWorkspace.shared.notificationCenter, NSWorkspace.didWakeNotification) { $0.systemSleep = false }
        add(NotificationCenter.default, NSApplication.didChangeScreenParametersNotification) { _ in }

        let distributed = DistributedNotificationCenter.default()
        add(distributed, Notification.Name("com.apple.screenIsLocked")) { $0.locked = true }
        add(distributed, Notification.Name("com.apple.screenIsUnlocked")) { $0.locked = false }
        add(distributed, Notification.Name("com.apple.screensaver.didstart")) { $0.screensaver = true }
        add(distributed, Notification.Name("com.apple.screensaver.didstop")) { $0.screensaver = false }

        recompute()
    }

    private func add(_ center: NotificationCenter, _ name: Notification.Name, _ update: @escaping (MacStateMonitor) -> Void) {
        let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                update(self)
                self.recompute()
            }
        }
        observers.append((center, token))
    }

    private func recompute() {
        var s = MacState()
        s.isScreenLocked = locked
        s.isDisplaySleep = displaySleep
        s.isSystemSleep = systemSleep
        s.isScreensaver = screensaver
        s.allowsTyping = locked || screensaver
        s.hasExternalScreen = Self.hasExternalDisplay()
        // 每次系统状态变化按需创建 LAContext，避免复用导致外接 Touch ID 键盘插拔后结果陈旧。
        s.isTouchIDAvailability = LAContext().canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil)
        guard s != state else { return }
        state = s
        onChange?(s)
    }

    private static func sessionIsLocked() -> Bool {
        let dict = CGSessionCopyCurrentDictionary() as? [String: Any]
        return dict?["CGSSessionScreenIsLocked"] as? Bool ?? false
    }

    private static func hasExternalDisplay() -> Bool {
        NSScreen.screens.contains { screen in
            guard let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID else { return false }
            return CGDisplayIsBuiltin(id) == 0
        }
    }
}
