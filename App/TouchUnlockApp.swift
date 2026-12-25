import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        AppModel.shared.start()
    }

    /// 退出前清掉设备的「激活」标志。等设备确认写入（或超时）后再真正退出，
    /// 免得退出太快把这条写入丢掉，设备停在「应用还在」的状态里。
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard AppModel.shared.leaveAssistMode(completion: { NSApp.reply(toApplicationShouldTerminate: true) }) else {
            return .terminateNow
        }
        return .terminateLater
    }

    // 关掉窗口后继续在后台运行。
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    /// 再次打开应用（点击程序坞图标、从聚焦搜索或应用程序目录重新打开）时显示主界面。
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        AppModel.shared.showMainWindow()
        return true
    }
}

@main
struct TouchUnlockApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @Environment(\.openWindow) private var openWindow
    private let model = AppModel.shared

    var body: some Scene {
        let _ = { model.openMainWindow = { openWindow(id: "main") } }()

        // 菜单栏放在前面：它是主场景，启动时默认驻留后台，不自动开窗口。
        // 实测「窗口 + 菜单栏」的应用，窗口场景一被构建就要多占约 25MB，
        // 而日常使用几乎不需要那个窗口。
        MenuBarExtra(isInserted: Binding(get: { model.showMenuBarIcon }, set: model.setShowMenuBarIcon)) {
            MenuBarView(model: model)
        } label: {
            MenuBarIcon(model: model)
        }

        // 窗口按需拉起：菜单栏「打开触达」或再次打开应用时调用 openWindow(id: "main")。
        Window("TouchUnlock", id: "main") {
            RootView(model: model)
                .frame(minWidth: 680, minHeight: 480)
        }
        .defaultSize(width: 780, height: 560)
        // 边栏固定显示，去掉「显示/隐藏边栏」菜单项及其快捷键。
        .commands { CommandGroup(replacing: .sidebar) {} }
    }
}
