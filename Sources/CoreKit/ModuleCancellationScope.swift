import Foundation

/// 模块级后台任务取消域。
/// 宿主为每个模块维护一个作用域；模块把 `Task.detached` / 清理闭包注册进来，
/// 关闭模块或应用退出时由宿主统一取消，避免任务游离于模块生命周期之外。
public final class ModuleCancellationScope: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelHandlers: [@Sendable () -> Void] = []

    public init() {}

    public func add(_ task: Task<Void, Never>) {
        addCancelHandler { task.cancel() }
    }

    public func addCancelHandler(_ handler: @escaping @Sendable () -> Void) {
        lock.lock()
        cancelHandlers.append(handler)
        lock.unlock()
    }

    public func cancelAll() {
        lock.lock()
        let handlers = cancelHandlers
        cancelHandlers.removeAll()
        lock.unlock()
        for handler in handlers { handler() }
    }
}

/// 按 moduleID 管理取消域的宿主级注册表（引用语义，供 CoreContext 值类型共享）。
public final class ModuleCancellationScopeStore: @unchecked Sendable {
    private let lock = NSLock()
    private var scopes: [String: ModuleCancellationScope] = [:]

    public init() {}

    public func scope(for moduleID: String) -> ModuleCancellationScope {
        lock.lock()
        defer { lock.unlock() }
        if let existing = scopes[moduleID] { return existing }
        let created = ModuleCancellationScope()
        scopes[moduleID] = created
        return created
    }

    public func cancelAll() {
        lock.lock()
        let all = Array(scopes.values)
        lock.unlock()
        for scope in all { scope.cancelAll() }
    }
}
