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

/// 模块停止原因：区分「用户关闭模块」与「应用退出」，便于模块决定是否保留窗口/状态。
public enum ModuleStopReason: Sendable, Equatable {
    case disabled
    case appTerminating
}

/// 宿主注入给每个模块的最小权限基础设施上下文。
/// 目录与凭据按 moduleID 作用域下发，避免模块越权访问其他模块的配置、日志或宿主登录项。
@MainActor
public struct CoreContext {
    public let eventBus: SystemEventBus
    public let logStore: LogStore
    public let statusNotifier: StatusNotifier

    private let modulesRoot: URL
    private let logsRoot: URL
    private let cancellationScopes: ModuleCancellationScopeStore

    public init(
        eventBus: SystemEventBus? = nil,
        logStore: LogStore? = nil,
        statusNotifier: StatusNotifier? = nil,
        modulesDirectory: URL? = nil,
        logsDirectory: URL? = nil,
        cancellationScopes: ModuleCancellationScopeStore? = nil
    ) {
        self.eventBus = eventBus ?? .shared
        self.logStore = logStore ?? .shared
        self.statusNotifier = statusNotifier ?? .shared
        self.modulesRoot = modulesDirectory ?? BarKitPaths.modulesDirectory
        self.logsRoot = logsDirectory ?? BarKitPaths.logsDirectory
        self.cancellationScopes = cancellationScopes ?? ModuleCancellationScopeStore()
    }

    /// 仅返回该模块自己的 JSON 配置存储。
    public func configStore(for moduleID: String) -> ModuleConfigStore {
        ModuleConfigStore(moduleID: moduleID, directoryURL: modulesRoot)
    }

    /// 仅返回该模块自己的数据目录（用于服务器列表等模块私有文件）。
    public func dataDirectory(for moduleID: String) -> URL {
        modulesRoot.appendingPathComponent(moduleID, isDirectory: true)
    }

    /// 仅返回该模块自己的日志目录（如 frpc 日志）。
    public func logsDirectory(for moduleID: String) -> URL {
        logsRoot.appendingPathComponent(moduleID, isDirectory: true)
    }

    /// 仅返回该模块自己的 Keychain 服务；`legacyServices` 由模块显式声明迁移来源。
    public func keychainStore(for moduleID: String) -> KeychainStore {
        KeychainStore(service: "\(BarKitPaths.bundleID).\(moduleID)")
    }

    /// 该模块的后台任务取消域；关闭模块时宿主会调用 `cancelAll()`。
    public func cancellationScope(for moduleID: String) -> ModuleCancellationScope {
        cancellationScopes.scope(for: moduleID)
    }

    /// 取消所有模块的后台任务（宿主退出兜底）。
    public func cancelAllBackgroundWork() {
        cancellationScopes.cancelAll()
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
    var isRunning: Bool { get }

    /// 启动模块后台任务与事件订阅；失败时抛出，由宿主记录并继续启动其余模块。
    func start(context: CoreContext) async throws
    /// 同步彻底停止后台任务与子进程，保证退出前完成清理。
    func stop(reason: ModuleStopReason)
    func onSystemEvent(_ event: SystemEvent)

    func makeOverviewRow() -> AnyView
    func makePanelView() -> AnyView
    func makeSettingsView() -> AnyView
}

extension ToolModule {
    public func stop() {
        stop(reason: .disabled)
    }
}
