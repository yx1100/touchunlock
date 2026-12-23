import AppKit
import DurianCore
import Observation
import os
import ServiceManagement

enum EnrollState: Equatable {
    case idle
    case starting(id: Int)
    case progress(id: Int, step: Int, total: Int)
    case done(id: Int)
    case failed(String)

    var isBusy: Bool {
        switch self {
        case .starting, .progress: return true
        case .idle, .done, .failed: return false
        }
    }
}

/// 单条日志，带单调递增的 ID，确保超过上限截断后列表仍能稳定标识新条目并自动滚到底部。
struct LogEntry: Identifiable, Equatable {
    let id: Int
    let text: String
}

/// 短暂的状态提示，几秒后自动消失。
struct Toast: Identifiable, Equatable {
    enum Kind { case success, info, warning, error }
    let id = UUID()
    let kind: Kind
    let text: String
}

/// 手动测试指纹的进度。面板要一直挂到用户点叉，所以状态留在模型里，
/// 而不是用会自动消失的 toast。
enum FingerprintTest: Equatable {
    /// 已发出识别请求，等手指。
    case waiting
    /// 识别成功，附指纹编号（界面上让对应那一行闪一下）。
    case matched(Int)
    /// 有手指按下，但没录入过。
    case unmatched
    /// 传感器没等到手指。
    case timedOut

    var kind: Toast.Kind {
        switch self {
        case .waiting: return .info
        case .matched: return .success
        case .unmatched, .timedOut: return .warning
        }
    }

    var symbol: String {
        switch self {
        case .waiting: return "hand.point.up.left.fill"
        case .matched: return "checkmark.circle.fill"
        case .unmatched: return "questionmark.circle.fill"
        case .timedOut: return "clock.badge.questionmark"
        }
    }
}

@MainActor @Observable
final class AppModel {
    static let shared = AppModel()

    /// 本版本应用要求的最低配套固件版本：
    /// 1.4.0 在未锁屏时无条件上报 fp=15，在未录入指纹按压时上报 fp=16，并封死了 fp=24 与 BLE OTA。
    static let minimumFirmwareVersion = "1.4.0"

    private(set) var bleState: BLEState = .idle
    private(set) var deviceName: String?
    private(set) var firmwareVersion: String?
    private(set) var fingerprints: FingerprintInfo?
    private(set) var enroll: EnrollState = .idle
    private(set) var toast: Toast?
    /// 手动测试的进度；非 nil 时底部显示测试面板，面板不自动消失。
    private(set) var fingerprintTest: FingerprintTest?
    /// 刚识别到的那一枚，用来让它所在的那一行闪一下。
    private(set) var flashingFingerprint: Int?
    @ObservationIgnored private var flashTimer: Timer?
    @ObservationIgnored private var testDismissTimer: Timer?
    private(set) var hasStoredPassword = PasswordStore.exists()
    /// 单独设置了密码的指纹编号缓存。供 SwiftUI 响应式刷新，避免在视图 `body` 里同步查钥匙串。
    private(set) var customPasswordIDs: Set<Int> = []
    private(set) var macState = MacState()
    /// 系统是否已为设备创建蓝牙键盘；false 时设备在锁屏下键入的密码无人接收。
    private(set) var keyboardLinked = KeyboardLink.isPresent()
    /// 设备连得上却不回应（推测内存耗尽），只能断电重启。界面据此提示拔插；
    /// 收到任何一条正常报文就清掉。
    private(set) var deviceStalled = false
    /// 还没判定卡死前累计的迹象条数。收到正常报文就清零。
    @ObservationIgnored private var stallSigns = 0
    /// 连上后等第一条回包的计时器。到点还没有任何回包，记一条迹象。
    @ObservationIgnored private var replyWatchdog: Timer?
    private(set) var logLines: [LogEntry] = []
    @ObservationIgnored private var nextLogID = 0
    private(set) var launchAtLogin = SMAppService.mainApp.status == .enabled
    /// 是否在程序坞显示图标。默认显示；关闭后只留菜单栏图标。
    private(set) var showDockIcon = UserDefaults.standard.object(forKey: "TouchUnlock.showDockIcon") as? Bool ?? true

    @ObservationIgnored private let client = BLEClient()
    @ObservationIgnored private let monitor = MacStateMonitor()
    /// 屏幕正中央的提示面板。
    @ObservationIgnored let hud = HUD()
    /// 设置默认密码期间暂存，设备确认成功后才写入钥匙串，用完即清。
    /// 不加 `@ObservationIgnored`：密码页据 `isSavingPassword` 禁用保存按钮。
    private var pendingPassword: String?
    /// 设备当前是否处于武装状态（激活位已置，仅锁屏/屏保期间武装）。避免重复下发 ble=1 / ble=2。
    @ObservationIgnored private var deviceArmed = false
    /// 锁屏心跳期间持有的活动凭证，防止 App Nap 把 0.7 秒定时器拉长超过固件 2 秒超时。
    @ObservationIgnored private var heartbeatActivity: NSObjectProtocol?
    /// 最近一次武装的时刻。设备键入要花几百毫秒，期间可能刚解锁，给几秒宽限。
    @ObservationIgnored private var lastArmedAt: Date?
    /// 本轮武装期间连续失败的心跳条数。成功一次就清零。
    @ObservationIgnored private var heartbeatFailures = 0
    /// 本轮武装期间是否已经提示过「设备没有响应」。每轮只提示一次，免得刷屏。
    @ObservationIgnored private var warnedDeviceUnresponsive = false
    /// 防止用户连续误触指纹导致两次 `KeyTyper` 并发交错打字。
    @ObservationIgnored private var isTypingPassword = false
    @ObservationIgnored private var started = false
    @ObservationIgnored private var toastTask: Task<Void, Never>?
    /// 锁屏/屏保期间的心跳计时器：定期向设备发消息，让固件确认应用仍在运行。未锁屏时停止。
    @ObservationIgnored private var heartbeat: Timer?
    /// 默认密码写入超时：设备不回包时放掉状态，免得界面卡死。
    @ObservationIgnored private var passwordTimeout: Timer?
    /// 录入启动/取消超时兜底：防止设备无响应时录入弹窗关不掉。
    @ObservationIgnored private var enrollTimeout: Timer?
    @ObservationIgnored private var linkTimer: Timer?
    @ObservationIgnored private var activeObserver: NSObjectProtocol?

    var isReady: Bool { bleState == .ready }
    var fingerprintCount: Int { fingerprints?.registeredIds.count ?? 0 }
    /// 默认密码已发给设备、还在等确认。期间不接受新的保存。
    var isSavingPassword: Bool { pendingPassword != nil }

    /// 设备固件是否低于本应用要求的最低版本（1.4.0）。
    var isFirmwareOutdated: Bool {
        guard let version = firmwareVersion else { return false }
        return Self.compareVersion(version, Self.minimumFirmwareVersion) < 0
    }

    /// 是否显示屏幕正中央的提示面板。
    var showHUD = UserDefaults.standard.object(forKey: "TouchUnlock.showHUD") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(showHUD, forKey: "TouchUnlock.showHUD")
            hud.isEnabled = showHUD
        }
    }

    /// 辅助功能授权状态（应用激活或打开界面时刷新，不做后台高频轮询）。
    private(set) var hasAccessibilityPermission = PasswordFieldFinder.accessibilityPermissionGranted

    /// 菜单栏图标：正常时是指纹，需要用户处理时换成警告。
    var menuBarSymbol: String {
        switch bleState {
        case .ready: return keyboardLinked && !deviceStalled && !isFirmwareOutdated ? "touchid" : "exclamationmark.triangle"
        case .searching, .connecting: return deviceStalled ? "exclamationmark.triangle" : "dot.radiowaves.left.and.right"
        case .unauthorized, .poweredOff, .unsupported: return "exclamationmark.triangle"
        case .idle: return "touchid"
        }
    }

    // MARK: 启动

    func start() {
        guard !started else { return }
        started = true

        client.onLog = { [weak self] in self?.log("ble: \($0)") }
        client.onStateChange = { [weak self] state in
            MainActor.assumeIsolated { self?.bleStateChanged(state) }
        }
        client.onEvent = { [weak self] event in
            MainActor.assumeIsolated { self?.handle(event) }
        }
        client.onStall = { [weak self] stall in
            MainActor.assumeIsolated { self?.noteStall(String(describing: stall)) }
        }
        monitor.onChange = { [weak self] state in
            MainActor.assumeIsolated { self?.macStateChanged(state) }
        }

        // 从系统设置切回应用时，顺手同步权限和开机自启状态（不再靠高频定时器轮询）。
        activeObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshSystemPermissions() }
        }

        applyDockPolicy()
        hud.isEnabled = showHUD
        monitor.start()
        client.start()

        // 蓝牙 HID 键盘配对状态没有系统通知，低频查一次 IORegistry。
        let timer = Timer(timeInterval: 5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshKeyboardLink() }
        }
        RunLoop.main.add(timer, forMode: .common)
        linkTimer = timer
    }

    func refreshSystemPermissions() {
        hasAccessibilityPermission = PasswordFieldFinder.accessibilityPermissionGranted
        launchAtLogin = SMAppService.mainApp.status == .enabled
        refreshKeyboardLink()
    }

    private func refreshKeyboardLink() {
        guard isReady else { return }
        let linked = KeyboardLink.isPresent()
        guard linked != keyboardLinked else { return }
        keyboardLinked = linked
        log("keyboard link: \(linked ? "present" : "missing")")
    }

    // MARK: 提示

    private func post(_ kind: Toast.Kind, _ text: String) {
        toastTask?.cancel()
        toast = Toast(kind: kind, text: text)
        toastTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(kind == .error ? 6 : 4))
            guard !Task.isCancelled else { return }
            self?.toast = nil
        }
    }

    func dismissToast() {
        toastTask?.cancel()
        toast = nil
    }

    // MARK: 设备连接

    func reconnect() {
        clearStall()
        client.stop()
        client.start()
    }

    func disconnect() {
        clearStall()
        leaveAssistMode { [weak self] in self?.client.stop() }
    }

    func forgetDevice() {
        clearStall()
        firmwareVersion = nil
        fingerprints = nil
        customPasswordIDs = []
        leaveAssistMode { [weak self] in self?.client.forgetDevice() }
    }

    /// 离开前发 assistOff，清掉设备的「激活」标志，设备立即回到不键入状态。
    @discardableResult
    func leaveAssistMode(completion: (() -> Void)? = nil) -> Bool {
        guard isReady else {
            completion?()
            return false
        }
        stopHeartbeat()
        sendIndicator(colorType: Self.indicatorOff, count: 1)
        do {
            try client.send(.assistOff) { _ in completion?() }
            return true
        } catch {
            log("send failed: \(error)")
            completion?()
            return false
        }
    }

    func refreshDevice() {
        send(.queryVersion)
        send(.queryFingerprints)
    }

    func pairDevice() { send(.pair) }

    private func bleStateChanged(_ state: BLEState) {
        bleState = state
        deviceName = client.deviceName
        if state == .ready {
            // 设备可能残留上一次会话的激活位，连上后显式下发一次当前该有的状态。
            macState = monitor.state
            deviceArmed = !currentArmedState
            setDeviceArmed(currentArmedState)
            sendMacReport()
            refreshDevice()
            startReplyWatchdog()
        } else {
            replyWatchdog?.invalidate()
            replyWatchdog = nil
            stopHeartbeat()
            endFingerprintTest()
            cancelEnrollTimeout()
            if enroll.isBusy {
                enroll = .failed(String(localized: "The connection to the device was lost."))
            }
            pendingPassword = nil
            cancelPasswordTimeout()
        }
    }

    // MARK: 设备卡死

    /// 连上后会立刻发版本查询，正常设备 1 秒内就回。等这么久还没有任何回包，算一条迹象。
    private static let replyDeadline: TimeInterval = 6
    /// 累计几条迹象才判定卡死。
    private static let stallSignLimit = 2

    private func startReplyWatchdog() {
        replyWatchdog?.invalidate()
        let timer = Timer(timeInterval: Self.replyDeadline, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.noteStall("no reply within \(Int(Self.replyDeadline))s of connecting") }
        }
        RunLoop.main.add(timer, forMode: .common)
        replyWatchdog = timer
    }

    private func noteStall(_ reason: String) {
        replyWatchdog?.invalidate()
        replyWatchdog = nil
        stallSigns += 1
        log("device stall sign \(stallSigns): \(reason)")
        guard stallSigns >= Self.stallSignLimit, !deviceStalled else { return }
        deviceStalled = true
        log("device stalled: it connects but does not respond; it needs a power cycle")
        let text = String(localized: "The device is stuck and needs a restart. Unplug it and plug it back in.")
        post(.error, text)
        if showHUD { hud.show(String(localized: "The device is stuck. Unplug it and plug it back in."), kind: .error) }
    }

    /// 收到一条能解开的报文：设备在正常工作。
    private func deviceResponded() {
        replyWatchdog?.invalidate()
        replyWatchdog = nil
        stallSigns = 0
        guard deviceStalled else { return }
        deviceStalled = false
        log("device responds again")
        post(.success, String(localized: "The device is responding again."))
    }

    private func clearStall() {
        replyWatchdog?.invalidate()
        replyWatchdog = nil
        stallSigns = 0
        deviceStalled = false
    }

    /// 向设备发一次 Mac 状态；锁屏期间也兼作心跳，刷新固件的「最近收到消息」时间戳。
    private func sendMacReport(quiet: Bool = false) {
        guard isReady else { return }
        send(.reportMacState(macState), quiet: quiet) { [weak self] result in
            self?.heartbeatResult(result)
        }
    }

    private func heartbeatResult(_ result: WriteResult) {
        guard deviceArmed else { return }
        switch result {
        case .delivered:
            heartbeatFailures = 0
        case .failed, .timedOut:
            heartbeatFailures += 1
            if heartbeatFailures == Self.heartbeatFailureLimit {
                warnDeviceUnresponsive("\(heartbeatFailures) heartbeats in a row were not delivered")
            }
        case .linkLost:
            break
        }
    }

    private static let heartbeatFailureLimit = 3

    private func startHeartbeat() {
        heartbeat?.invalidate()
        let timer = Timer(timeInterval: 0.7, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.sendMacReport(quiet: true) }
        }
        RunLoop.main.add(timer, forMode: .common)
        heartbeat = timer
        if heartbeatActivity == nil {
            heartbeatActivity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiatedAllowingIdleSystemSleep], reason: "Heartbeat to the fingerprint device")
        }
    }

    private func stopHeartbeat() {
        heartbeat?.invalidate()
        heartbeat = nil
        if let activity = heartbeatActivity { ProcessInfo.processInfo.endActivity(activity) }
        heartbeatActivity = nil
    }

    private func send(_ request: DeviceRequest, quiet: Bool = false,
                      completion: ((WriteResult) -> Void)? = nil) {
        do {
            try client.send(request, quiet: quiet, completion: completion)
        } catch {
            log("send failed: \(error)")
            if !quiet { post(.warning, String(localized: "The device is not connected.")) }
            completion?(.linkLost)
        }
    }

    // MARK: Mac 状态与武装（仅锁屏/屏保武装硬件）

    private func macStateChanged(_ state: MacState) {
        macState = state
        setDeviceArmed(currentArmedState)
        sendMacReport()
    }

    /// 硬件 HID 键入仅在锁屏或屏保期间武装。
    /// 未锁屏时硬件始终解除武装、停掉心跳，按压指纹后由固件上报 fp=15，
    /// 应用再现场定位密码框并逐字输入（或触发快捷键）。
    private var currentArmedState: Bool {
        macState.isScreenLocked || macState.isScreensaver
    }

    private func setDeviceArmed(_ armed: Bool) {
        guard armed != deviceArmed else { return }
        deviceArmed = armed
        if armed { lastArmedAt = .now }
        log("device \(armed ? "armed for lock screen" : "disarmed on desktop")"
            + " [locked: \(macState.isScreenLocked), screensaver: \(macState.isScreensaver)]")
        heartbeatFailures = 0
        if armed { warnedDeviceUnresponsive = false }
        sendArmCommand(armed)
        if armed { startHeartbeat() } else { stopHeartbeat() }
    }

    private func sendArmCommand(_ armed: Bool, attempt: Int = 1) {
        send(armed ? .assistOn : .assistPause, quiet: true) { [weak self] result in
            guard let self else { return }
            switch result {
            case .delivered, .linkLost:
                return
            case .failed, .timedOut:
                guard self.isReady, self.deviceArmed == armed else { return }
                if attempt < Self.armCommandAttempts {
                    self.log("\(armed ? "arm" : "disarm") command not delivered (\(result)), retrying")
                    DispatchQueue.main.asyncAfter(deadline: .now() + Self.armCommandRetryDelay) { [weak self] in
                        guard let self, self.isReady, self.deviceArmed == armed else { return }
                        self.sendArmCommand(armed, attempt: attempt + 1)
                    }
                } else if armed {
                    self.warnDeviceUnresponsive("arm command not delivered after \(attempt) attempts (\(result))")
                } else {
                    self.log("disarm command not delivered after \(attempt) attempts (\(result)); the heartbeat timeout covers it")
                }
            }
        }
    }

    private static let armCommandAttempts = 3
    private static let armCommandRetryDelay: TimeInterval = 0.3

    private func warnDeviceUnresponsive(_ reason: String) {
        log("device not responding: \(reason)")
        guard !warnedDeviceUnresponsive else { return }
        warnedDeviceUnresponsive = true
        let text = String(localized: "The device is not responding. Touching the sensor may not type the password. If this keeps happening, unplug the device and plug it back in.")
        post(.warning, text)
        if showHUD { hud.show(String(localized: "The device is not responding."), kind: .warning) }
    }

    // MARK: 指示灯反馈（绿灯成功 / 红灯失败）

    /// 真机实测的色值：0 熄灭、1 蓝、2 绿、3 青、4 红、5 紫；count 是闪烁次数。
    private static let indicatorOff = 0
    private static let indicatorGreen = 2
    private static let indicatorRed = 4
    private static let indicatorFeedbackBlinks = 3

    private func flashDeviceGreen() {
        sendIndicator(colorType: Self.indicatorGreen, count: Self.indicatorFeedbackBlinks)
    }

    private func flashDeviceRed() {
        sendIndicator(colorType: Self.indicatorRed, count: Self.indicatorFeedbackBlinks)
    }

    private func sendIndicator(colorType: Int, count: Int) {
        guard isReady else { return }
        send(.setIndicator(colorType: colorType, count: count), quiet: true)
    }

    // MARK: 密码

    /// 把默认系统密码发给设备（用于锁屏 HID 解锁）；设备确认后写入本机钥匙串。
    func setPassword(_ password: String) {
        guard PasswordPolicy.isValid(password) else {
            post(.warning, String(localized: "Use 1 to \(PasswordPolicy.maxLength) printable ASCII characters."))
            return
        }
        guard isReady else {
            post(.warning, String(localized: "The device is not connected."))
            return
        }
        guard pendingPassword == nil else { return }
        pendingPassword = password
        schedulePasswordTimeout()
        send(.setDefaultPassword(password))
    }

    private func schedulePasswordTimeout() {
        cancelPasswordTimeout()
        let timer = Timer(timeInterval: 5, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.defaultPasswordTimedOut() }
        }
        RunLoop.main.add(timer, forMode: .common)
        passwordTimeout = timer
    }

    private func cancelPasswordTimeout() {
        passwordTimeout?.invalidate()
        passwordTimeout = nil
    }

    private func defaultPasswordTimedOut() {
        guard pendingPassword != nil else { return }
        pendingPassword = nil
        cancelPasswordTimeout()
        log("no reply for the default password write")
        post(.warning, String(localized: "The device did not confirm the password."))
    }

    func removeStoredPassword() {
        PasswordStore.deleteAll()
        hasStoredPassword = false
        customPasswordIDs = []
        post(.info, String(localized: "Removed the copy on this Mac. The device keeps its own copy."))
    }

    private func confirmsPassword(_ input: String) -> Bool {
        guard let stored = PasswordStore.load() else { return true }
        return stored == input
    }

    // MARK: 每枚指纹自己的密码（仅存本机钥匙串，不经蓝牙发送）

    private(set) var fingerprintNames: [String: String] =
        UserDefaults.standard.dictionary(forKey: "TouchUnlock.fingerprintNames") as? [String: String] ?? [:]

    func displayName(for id: Int) -> String {
        fingerprintNames[String(id)] ?? String(localized: "Fingerprint \(id)")
    }

    func rename(_ id: Int, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            fingerprintNames[String(id)] = nil
        } else {
            fingerprintNames[String(id)] = String(trimmed.prefix(40))
        }
        UserDefaults.standard.set(fingerprintNames, forKey: "TouchUnlock.fingerprintNames")
    }

    private(set) var fingerprintShortcuts: [String: Shortcut] =
        UserDefaults.standard.data(forKey: "TouchUnlock.fingerprintShortcuts")
            .flatMap { try? JSONDecoder().decode([String: Shortcut].self, from: $0) } ?? [:]

    func shortcut(for id: Int) -> Shortcut? { fingerprintShortcuts[String(id)] }

    func setShortcut(_ shortcut: Shortcut?, for id: Int) {
        fingerprintShortcuts[String(id)] = shortcut
        if let data = try? JSONEncoder().encode(fingerprintShortcuts) {
            UserDefaults.standard.set(data, forKey: "TouchUnlock.fingerprintShortcuts")
        }
    }

    func customPassword(for id: Int) -> String? {
        PasswordStore.load(account: PasswordStore.fingerprintAccount(id))
    }

    func hasCustomPassword(_ id: Int) -> Bool {
        customPasswordIDs.contains(id)
    }

    private func refreshCustomPasswordIDs() {
        let ids = fingerprints?.registeredIds ?? []
        customPasswordIDs = Set(ids.filter { PasswordStore.exists(account: PasswordStore.fingerprintAccount($0)) })
    }

    /// 给某枚指纹单独设置密码：只保存在本机钥匙串中，未锁屏状态下按此指纹时由应用输入。
    /// 锁屏仍由设备使用系统密码解锁。
    func setCustomPassword(_ password: String, for id: Int) {
        guard PasswordPolicy.isValid(password) else {
            post(.warning, String(localized: "Use 1 to \(PasswordPolicy.maxLength) printable ASCII characters."))
            return
        }
        do {
            try PasswordStore.save(password, account: PasswordStore.fingerprintAccount(id))
            customPasswordIDs.insert(id)
            post(.success, String(localized: "Password saved for fingerprint \(id)."))
        } catch {
            log("keychain save failed: \(error)")
            post(.error, String(localized: "Could not save the password to the keychain."))
        }
    }

    /// 让这枚指纹改回「跟随系统密码」：删掉本机钥匙串里为它单独保存的密码。
    func useSystemPassword(for id: Int) {
        PasswordStore.delete(account: PasswordStore.fingerprintAccount(id))
        customPasswordIDs.remove(id)
        post(.success, String(localized: "Password saved for fingerprint \(id)."))
    }

    // MARK: 未锁屏按指纹：现场查找密码框并输入，否则触发快捷键或闪红灯

    private func handleDesktopFingerprint(_ id: Int) async {
        hasAccessibilityPermission = PasswordFieldFinder.accessibilityPermissionGranted

        // 如果设备上报的编号不在应用已知的已录入指纹列表中，视为未记录指纹，闪红灯。
        if let known = fingerprints?.registeredIds, !known.contains(id) {
            log("recognized fingerprint \(id) is not in the known list; flashing red")
            flashDeviceRed()
            if showHUD { hud.show(String(localized: "This finger is not enrolled."), kind: .warning) }
            return
        }

        guard hasAccessibilityPermission else {
            log("desktop fingerprint \(id) ignored: accessibility permission not granted")
            flashDeviceRed()
            let text = String(localized: "Password not typed: allow Device Control and Data Access first.")
            post(.warning, text)
            if showHUD { hud.show(text, kind: .warning) }
            return
        }

        // 1. 现场查找当前屏幕/窗口是否需要输入密码。
        if let target = PasswordFieldFinder.findTarget() {
            guard !isTypingPassword else {
                log("already typing a password; ignored duplicate touch for fingerprint \(id)")
                return
            }
            guard let password = customPassword(for: id) ?? PasswordStore.load(), !password.isEmpty else {
                log("no password configured for fingerprint \(id); flashing red")
                flashDeviceRed()
                let text = String(localized: "Set the unlock password first.")
                post(.warning, text)
                if showHUD { hud.show(text, kind: .warning) }
                return
            }

            isTypingPassword = true
            defer { isTypingPassword = false }

            log("typing password for fingerprint \(id) into detected password field")
            let typed = await KeyTyper.typePassword(password, into: target)
            if typed {
                log("password delivered and confirmed with Return for fingerprint \(id)")
                flashDeviceGreen()
                if showHUD { hud.show(String(localized: "Fingerprint recognized. Password typed."), kind: .success) }
            } else {
                log("password was not entered into the target field for fingerprint \(id); flashing red")
                flashDeviceRed()
                let text = String(localized: "Could not type the password into the field.")
                post(.warning, text)
                if showHUD { hud.show(text, kind: .warning) }
            }
            return
        }

        // 2. 当前没有需要输入密码的输入框：若该指纹绑定了快捷键则触发快捷键，否则闪红灯。
        if let shortcut = shortcut(for: id) {
            log("shortcut for fingerprint \(id): \(shortcut.display)")
            shortcut.post()
        } else {
            log("no password field found for fingerprint \(id); flashing red")
            flashDeviceRed()
            if showHUD { hud.show(String(localized: "No password field found."), kind: .warning) }
        }
    }

    // MARK: 指纹

    func startEnroll() {
        guard isReady, !enroll.isBusy else { return }
        guard hasStoredPassword else {
            post(.warning, String(localized: "Set the unlock password first."))
            return
        }
        guard let id = (fingerprints ?? FingerprintInfo(registeredIds: [])).nextFreeID else {
            post(.warning, String(localized: "There is no free fingerprint slot."))
            return
        }
        enroll = .starting(id: id)
        scheduleEnrollTimeout(seconds: 12) { [weak self] in
            guard let self, case .starting = self.enroll else { return }
            self.enroll = .failed(String(localized: "The device did not start enrollment."))
        }
        send(.startEnroll(id: id, rejectDuplicate: true)) { [weak self] result in
            guard let self, !result.isDelivered, case .starting = self.enroll else { return }
            self.cancelEnrollTimeout()
            self.enroll = .failed(String(localized: "The device did not start enrollment."))
        }
    }

    func cancelEnroll() {
        send(.cancelEnroll)
        // 设备若忙或丢包导致不回 fp=10，2 秒后放行关闭，免得弹窗卡死。
        scheduleEnrollTimeout(seconds: 2) { [weak self] in
            guard let self, self.enroll.isBusy else { return }
            self.enroll = .idle
            self.post(.info, String(localized: "Enrollment cancelled."))
        }
    }

    func closeEnroll() {
        if !enroll.isBusy { enroll = .idle }
    }

    private func scheduleEnrollTimeout(seconds: TimeInterval, action: @escaping () -> Void) {
        cancelEnrollTimeout()
        let timer = Timer(timeInterval: seconds, repeats: false) { _ in
            MainActor.assumeIsolated { action() }
        }
        RunLoop.main.add(timer, forMode: .common)
        enrollTimeout = timer
    }

    private func cancelEnrollTimeout() {
        enrollTimeout?.invalidate()
        enrollTimeout = nil
    }

    func deleteFingerprint(_ id: Int, confirming input: String) {
        guard confirmsPassword(input) else {
            post(.error, String(localized: "The password is incorrect."))
            return
        }
        send(.deleteFingerprint(id: id))
    }

    func startFingerprintTest() {
        guard isReady else {
            post(.warning, String(localized: "The device is not connected."))
            return
        }
        testDismissTimer?.invalidate()
        testDismissTimer = nil
        flashingFingerprint = nil
        fingerprintTest = .waiting
        send(.identify(targetId: nil))
    }

    func endFingerprintTest() {
        testDismissTimer?.invalidate()
        testDismissTimer = nil
        fingerprintTest = nil
        stopFlashing()
    }

    private func scheduleTestAutoDismiss() {
        testDismissTimer?.invalidate()
        let timer = Timer(timeInterval: 4, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.endFingerprintTest() }
        }
        RunLoop.main.add(timer, forMode: .common)
        testDismissTimer = timer
    }

    private func flashFingerprint(_ id: Int) {
        flashingFingerprint = id
        flashTimer?.invalidate()
        let timer = Timer(timeInterval: 2.4, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.stopFlashing() }
        }
        RunLoop.main.add(timer, forMode: .common)
        flashTimer = timer
    }

    private func stopFlashing() {
        flashTimer?.invalidate()
        flashTimer = nil
        flashingFingerprint = nil
    }

    // MARK: 设置项

    func setLaunchAtLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            post(.error, String(localized: "Could not change the login item: \(error.localizedDescription)"))
        }
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }

    func setShowDockIcon(_ on: Bool) {
        showDockIcon = on
        UserDefaults.standard.set(on, forKey: "TouchUnlock.showDockIcon")
        applyDockPolicy()
        NSApp.activate(ignoringOtherApps: true)
    }

    private func applyDockPolicy() {
        NSApp.setActivationPolicy(showDockIcon ? .regular : .accessory)
    }

    func openBluetoothSettings() {
        open("x-apple.systempreferences:com.apple.BluetoothSettings")
    }

    func openBluetoothPrivacySettings() {
        open("x-apple.systempreferences:com.apple.preference.security?Privacy_Bluetooth")
    }

    func requestAccessibilityPermission() {
        PasswordFieldFinder.requestAccessibilityPermission()
    }

    func openAccessibilitySettings() {
        open("x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
    }

    private func open(_ url: String) {
        if let url = URL(string: url) { NSWorkspace.shared.open(url) }
    }

    // MARK: 设备事件

    private func handle(_ event: DeviceEvent) {
        log("event: \(event)")
        deviceResponded()
        switch event {
        case .version(let v):
            firmwareVersion = v
            if isFirmwareOutdated {
                post(.warning, String(localized: "Firmware \(v) is outdated. Update to \(Self.minimumFirmwareVersion) for full functionality."))
            }
        case .pairing(let ok):
            if ok { post(.success, String(localized: "Paired with this Mac.")) }
            else { post(.warning, String(localized: "Pairing failed. Put the device into pairing mode first.")) }
        case .fingerprintInfo(let info):
            fingerprints = info
            refreshCustomPasswordIDs()
        case .fingerprintInfoFailed:
            post(.error, String(localized: "Could not read the fingerprint list."))

        case .defaultPasswordSet(let ok):
            defaultPasswordResult(ok)
        case .passwordSet:
            break

        // 锁屏/屏保下设备经蓝牙 HID 键入系统密码并回车后主动推送。
        case .passwordTyped:
            let weAskedForIt = deviceArmed || (lastArmedAt.map { Date.now.timeIntervalSince($0) < 5 } ?? false)
            guard weAskedForIt else {
                log("device reported typing while it was never armed; ignored")
                return
            }
            let linked = KeyboardLink.isPresent()
            keyboardLinked = linked
            if linked {
                flashDeviceGreen()
                if showHUD { hud.show(String(localized: "Fingerprint recognized. Password typed."), kind: .success) }
            } else {
                log("device typed via HID, but macOS has no keyboard link for it; flashing red")
                flashDeviceRed()
                if showHUD { hud.show(String(localized: "The Mac has no keyboard for the device"), kind: .error) }
            }

        case .passwordHandedOver:
            break

        case .enrollStarted:
            cancelEnrollTimeout()
        case .enrollProgress(let id, let step, let total):
            cancelEnrollTimeout()
            enroll = .progress(id: id, step: step, total: total)
        case .enrollSucceeded:
            cancelEnrollTimeout()
            enrollSucceeded()
        case .enrollFailed(_, let failure, let reason):
            cancelEnrollTimeout()
            enrollFailed(failure, reason: reason)

        case .identified(let id):
            if fingerprintTest != nil {
                fingerprintTest = .matched(id)
                flashFingerprint(id)
                flashDeviceGreen()
                scheduleTestAutoDismiss()
            } else {
                flashFingerprint(id)
                Task { [weak self] in
                    await self?.handleDesktopFingerprint(id)
                }
            }
        case .identifyFailed:
            flashDeviceRed()
            if fingerprintTest != nil {
                fingerprintTest = .unmatched
                scheduleTestAutoDismiss()
            } else if showHUD {
                hud.show(String(localized: "This finger is not enrolled."), kind: .warning)
            }
        case .identifyTimeout:
            if fingerprintTest != nil {
                fingerprintTest = .timedOut
                scheduleTestAutoDismiss()
            }

        case .deleted(let id, let ok):
            if ok {
                if let id {
                    rename(id, to: "")
                    setShortcut(nil, for: id)
                    PasswordStore.delete(account: PasswordStore.fingerprintAccount(id))
                    customPasswordIDs.remove(id)
                }
                post(.success, String(localized: "Fingerprint deleted."))
            } else {
                post(.error, String(localized: "Could not delete the fingerprint."))
            }
            send(.queryFingerprints)

        case .unknown:
            break
        }
    }

    private func defaultPasswordResult(_ ok: Bool) {
        guard let password = pendingPassword else {
            if !ok { log("device rejected a pw request we did not send (ignored)") }
            return
        }
        pendingPassword = nil
        cancelPasswordTimeout()

        guard ok else {
            post(.error, String(localized: "The device rejected the password."))
            return
        }
        do {
            try PasswordStore.save(password)
            hasStoredPassword = true
            post(.success, String(localized: "Password saved."))
        } catch {
            log("keychain save failed: \(error)")
            post(.warning, String(localized: "The device accepted the password, but saving it to the keychain failed."))
        }
    }

    private func enrollSucceeded() {
        let id: Int
        switch enroll {
        case .starting(let i), .progress(let i, _, _): id = i
        default: return
        }
        enroll = .done(id: id)
        send(.queryFingerprints)
    }

    private func enrollFailed(_ failure: EnrollFailure, reason: String?) {
        switch failure {
        case .cancelled:
            enroll = .idle
            post(.info, String(localized: "Enrollment cancelled."))
        case .timeout: enroll = .failed(String(localized: "No finger was detected in time."))
        case .alreadyExists: enroll = .failed(String(localized: "This finger is already enrolled."))
        case .duplicateID: enroll = .failed(String(localized: "That fingerprint slot is already in use."))
        case .generic: enroll = .failed(reason ?? String(localized: "Enrollment did not finish."))
        }
    }

    // MARK: 版本比较

    private static func compareVersion(_ a: String, _ b: String) -> Int {
        let lhs = a.split(separator: ".").map { Int($0) ?? 0 }
        let rhs = b.split(separator: ".").map { Int($0) ?? 0 }
        let count = max(lhs.count, rhs.count)
        for i in 0..<count {
            let l = i < lhs.count ? lhs[i] : 0
            let r = i < rhs.count ? rhs[i] : 0
            if l != r { return l < r ? -1 : 1 }
        }
        return 0
    }

    // MARK: 日志

    @ObservationIgnored private static let systemLog = Logger(subsystem: "local.touchunlock", category: "app")

    func log(_ line: String) {
        Self.systemLog.notice("\(line, privacy: .public)")
        let stamp = Date.now.formatted(.dateTime.hour().minute().second())
        nextLogID += 1
        logLines.append(LogEntry(id: nextLogID, text: "\(stamp)  \(line)"))
        if logLines.count > 300 { logLines.removeFirst(logLines.count - 300) }
    }

    func clearLog() { logLines.removeAll() }
}
