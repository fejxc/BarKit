import Foundation
import ServiceManagement

public enum LoginItemState: Equatable, Sendable {
    case disabled, enabled, requiresApproval, unavailable

    public var description: String {
        switch self {
        case .disabled: return "未开启登录启动"
        case .enabled: return "已在系统注册，登录后自动启动 BarKit"
        case .requiresApproval: return "等待系统授权：请到系统设置 → 通用 → 登录项确认"
        case .unavailable: return "系统未找到此应用；请先安装到 /Applications"
        }
    }
}

/// 统一登录项服务：全应用仅此一处管理开机自启，各模块设置页不重复提供。
public enum LoginItemService {
    public static var status: LoginItemState {
        switch SMAppService.mainApp.status {
        case .enabled: return .enabled
        case .requiresApproval: return .requiresApproval
        case .notRegistered: return .disabled
        case .notFound: return .unavailable
        @unknown default: return .unavailable
        }
    }

    public static func setEnabled(_ enabled: Bool) async throws {
        if enabled {
            if status != .enabled && status != .requiresApproval {
                try SMAppService.mainApp.register()
            }
        } else if status == .enabled || status == .requiresApproval {
            try await SMAppService.mainApp.unregister()
        }
    }
}
