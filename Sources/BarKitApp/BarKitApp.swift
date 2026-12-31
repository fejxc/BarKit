import AppKit
import CoreKit
import ModuleAPI
import SwiftUI

/// 宿主共享运行环境（App 与 AppDelegate 共用同一注册表与更新器）。
@MainActor
final class AppEnvironment {
    static let shared = AppEnvironment()
    let registry: ModuleRegistry
    let updater: AppUpdateManager

    init(factories: [() -> any ToolModule]? = nil) {
        self.registry = ModuleRegistry(factories: factories ?? ModuleRegistry.defaultModuleFactories())
        self.updater = AppUpdateManager()
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    static var acquiredInstance = true
    private var didStopModules = false
    private var activateObserver: NSObjectProtocol?

    func applicationDidFinishLaunching(_ notification: Notification) {
        if !Self.acquiredInstance {
            SingleInstanceGuard.notifyExistingInstance()
            NSApp.terminate(nil)
            return
        }
        Task { @MainActor in
            await AppEnvironment.shared.registry.startAllEnabled()
        }

        // 后台清理或恢复上次更新可能中断的原子切换，并启动宿主自动更新检查。
        Task.detached(priority: .utility) {
            if let recovery = BarKitDMGInstaller.recoverInterruptedSwap() {
                await MainActor.run {
                    let level: LogLevel = recovery.restored ? .warning : .error
                    LogStore.shared.append(recovery.message, level: level, moduleID: nil)
                }
            }
        }
        let updater = AppEnvironment.shared.updater
        updater.relaunchAfterUpdate = {
            Self.scheduleRelaunchAndTerminate()
        }
        updater.startAutomaticChecks(eventBus: SystemEventBus.shared)

        activateObserver = DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name(SingleInstanceGuard.activateNotificationName),
            object: nil, queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                NSApp.activate(ignoringOtherApps: true)
                if let window = NSApp.windows.first(where: { $0.canBecomeMain && $0.isVisible }) {
                    window.makeKeyAndOrderFront(nil)
                }
            }
        }
    }

    /// 退出前拉起延迟重开脚本，等旧实例释放单实例锁后再启动新版 BarKit.app。
    private static func scheduleRelaunchAndTerminate() {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "sleep 1.2; open -a /Applications/BarKit.app"]
        try? process.run()
        NSApp.terminate(nil)
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !didStopModules else { return .terminateNow }
        didStopModules = true
        AppEnvironment.shared.registry.stopAllEnabled(reason: .appTerminating)
        SystemEventBus.shared.stop()
        return .terminateNow
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let observer = activateObserver {
            DistributedNotificationCenter.default().removeObserver(observer)
            activateObserver = nil
        }
        if !didStopModules {
            didStopModules = true
            AppEnvironment.shared.registry.stopAllEnabledImmediately()
        }
        LogStore.shared.flush()
        SingleInstanceGuard.release()
    }
}

@main
struct BarKitApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    /// 直接观测 ModuleRegistry，确保菜单栏图标状态与 Tooltip 随健康度实时刷新。
    @StateObject private var registry = AppEnvironment.shared.registry
    @StateObject private var updater = AppEnvironment.shared.updater

    init() {
        // 入口第一件事：启动前单实例锁
        AppDelegate.acquiredInstance = SingleInstanceGuard.acquire()
    }

    var body: some Scene {
        MenuBarExtra {
            PopoverRootView(registry: registry, updater: updater)
                .frame(width: 436)
        } label: {
            Image(systemName: menuBarSymbol(for: registry.aggregateHealth))
                .symbolRenderingMode(.monochrome)
                .help(registry.tooltipText)
        }
        .menuBarExtraStyle(.window)

        Settings {
            SettingsWindowView(registry: registry, updater: updater)
        }
        .commands {
            CommandGroup(replacing: .appSettings) {
                Button("设置…") {
                    NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil)
                }
                .keyboardShortcut(",", modifiers: .command)
            }
        }
    }

    private func menuBarSymbol(for health: ModuleHealth) -> String {
        switch health {
        case .disabled, .idle: return "square.grid.2x2"
        case .running: return "square.grid.2x2.fill"
        case .checking: return "arrow.triangle.2.circlepath"
        case .warning: return "exclamationmark.triangle"
        case .error: return "exclamationmark.octagon"
        }
    }
}
