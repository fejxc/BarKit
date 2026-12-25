import Combine
import Foundation

/// 模块状态变更信号：模块健康度或摘要变化时调用 `notify()`，
/// 宿主注册表据此刷新菜单栏聚合图标与 Tooltip（无需模块暴露内部实现）。
@MainActor
public final class StatusNotifier: ObservableObject {
    public static let shared = StatusNotifier()
    @Published public private(set) var revision = 0

    public func notify() {
        revision += 1
    }
}
