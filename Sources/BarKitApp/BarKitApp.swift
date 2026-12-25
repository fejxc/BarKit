import AppKit
import CoreKit
import ModuleAPI
import NetSwitchModule
import SwiftUI

/// 宿主共享运行环境（App 与 AppDelegate 共用同一注册表）。
@MainActor
final class AppEnvironment: ObservableObject {
    static let shared = AppEnvironment()
    let registry: ModuleRegistry

    init(factories: [() -> any ToolModule]? = nil) {
        self.registry = ModuleRegistry(factories: factories ?? ModuleRegistry.defaultModuleFactories())
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    static var acquiredInstance = true
    private var didStopModules = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        if !Self.acquiredInstance {
            SingleInstanceGuard.notifyExistingInstance()
            NSApp.terminate(nil)
            return
        }
        let env = AppEnvironment.shared
        env.registry.startAllEnabled()
        DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name(SingleInstanceGuard.activateNotificationName),
            object: nil, queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                NSApp.activate(ignoringOtherApps: true)
                if let window = NSApp.windows.first { window.makeKeyAndOrderFront(nil) }
            }
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !didStopModules else { return .terminateNow }
        didStopModules = true
        Task { @MainActor in
            await AppEnvironment.shared.registry.stopAllEnabled()
            SystemEventBus.shared.stop()
            NSApp.terminate(nil)
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        if !didStopModules {
            didStopModules = true
            AppEnvironment.shared.registry.stopAllEnabledImmediately()
        }
        SingleInstanceGuard.release()
    }
}

@main
struct BarKitApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var env = AppEnvironment.shared

    init() {
        // 入口第一件事：启动前单实例锁
        AppDelegate.acquiredInstance = SingleInstanceGuard.acquire()
    }

    var body: some Scene {
        MenuBarExtra {
            PopoverRootView(registry: env.registry)
                .frame(width: 380)
        } label: {
            Image(systemName: env.registry.aggregateHealth.symbolName)
                .symbolRenderingMode(.palette)
                .foregroundStyle(env.registry.aggregateHealth.color)
                .help(env.registry.tooltipText)
        }
        .menuBarExtraStyle(.window)

        Settings {
            SettingsWindowView(registry: env.registry)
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
}
