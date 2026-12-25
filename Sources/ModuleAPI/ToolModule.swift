import CoreKit
import SwiftUI

/// 模块健康等级，严格递增：`disabled < idle < running < checking < warning < error`。
/// 菜单栏图标按已启用模块的最高等级聚合：`enabledModules.map(\.health).max() ?? .idle`。
public enum ModuleHealth: Int, Comparable, CaseIterable, Sendable {
    case disabled = 0
    case idle = 1
    case running = 2
    case checking = 3
    case warning = 4
    case error = 5

    public static func < (lhs: ModuleHealth, rhs: ModuleHealth) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    public var displayName: String {
        switch self {
        case .disabled: return "已关闭"
        case .idle: return "空闲"
        case .running: return "运行中"
        case .checking: return "检测中"
        case .warning: return "警告"
        case .error: return "错误"
        }
    }

    public var symbolName: String {
        switch self {
        case .disabled: return "circle.dashed"
        case .idle: return "circle"
        case .running: return "circle.fill"
        case .checking: return "arrow.triangle.2.circlepath.circle.fill"
        case .warning: return "exclamationmark.triangle.fill"
        case .error: return "exclamationmark.octagon.fill"
        }
    }

    public var color: Color {
        switch self {
        case .disabled: return .gray
        case .idle: return .secondary
        case .running: return .green
        case .checking: return .blue
        case .warning: return .orange
        case .error: return .red
        }
    }

    /// 聚合一组已启用模块的健康等级（自动忽略 `.disabled`）。
    @MainActor
    public static func aggregate(_ modules: [any ToolModule]) -> ModuleHealth {
        guard !modules.isEmpty else { return .idle }
        return modules.reduce(ModuleHealth.disabled) { max($0, $1.health) }
    }
}

/// 系统事件类型由 CoreKit 定义并在此对外暴露，避免 CoreKit → ModuleAPI 循环依赖。
public typealias SystemEvent = CoreKit.SystemEvent
public typealias NetworkPathFingerprint = CoreKit.NetworkPathFingerprint

/// 宿主注入给每个模块的只读基础设施上下文。
@MainActor
public struct CoreContext {
    public let eventBus: SystemEventBus
    public let configStore: ModuleConfigStore.Type
    public let logStore: LogStore
    public let keychainStore: KeychainStore
    public let loginItemService: LoginItemService.Type
    public let statusNotifier: StatusNotifier
    public let modulesDirectory: URL
    public let logsDirectory: URL

    public init(
        eventBus: SystemEventBus? = nil,
        configStore: ModuleConfigStore.Type = ModuleConfigStore.self,
        logStore: LogStore? = nil,
        keychainStore: KeychainStore? = nil,
        loginItemService: LoginItemService.Type = LoginItemService.self,
        statusNotifier: StatusNotifier? = nil,
        modulesDirectory: URL? = nil,
        logsDirectory: URL? = nil
    ) {
        self.eventBus = eventBus ?? .shared
        self.configStore = configStore
        self.logStore = logStore ?? .shared
        self.keychainStore = keychainStore ?? KeychainStore()
        self.loginItemService = loginItemService
        self.statusNotifier = statusNotifier ?? .shared
        self.modulesDirectory = modulesDirectory ?? BarKitPaths.modulesDirectory
        self.logsDirectory = logsDirectory ?? BarKitPaths.logsDirectory
    }
}

/// 所有功能模块实现的插件协议。模块之间零直接依赖，仅依赖 CoreKit 与 ModuleAPI。
@MainActor
public protocol ToolModule: AnyObject, Identifiable where ID == String {
    var id: String { get }
    var displayName: String { get }
    var symbolName: String { get }
    var health: ModuleHealth { get }
    var statusSummary: String { get }

    func start(context: CoreContext)
    func stop()
    func onSystemEvent(_ event: SystemEvent)

    func makeOverviewRow() -> AnyView
    func makePanelView() -> AnyView
    func makeSettingsView() -> AnyView
}
