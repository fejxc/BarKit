import AppKit
import Foundation
import Network

/// NWPath 的可比较摘要：只保留影响出站路径判断的特征。
public struct NetworkPathFingerprint: Equatable, Sendable {
    public let isSatisfied: Bool
    public let interfaceTypes: Set<NWInterface.InterfaceType>
    public let isConstrained: Bool
    public let isExpensive: Bool
    public let supportsIPv4: Bool
    public let supportsIPv6: Bool

    public init(path: NWPath) {
        self.isSatisfied = path.status == .satisfied
        self.interfaceTypes = Set(path.availableInterfaces.map(\.type))
        self.isConstrained = path.isConstrained
        self.isExpensive = path.isExpensive
        self.supportsIPv4 = path.supportsIPv4
        self.supportsIPv6 = path.supportsIPv6
    }

    public init(
        isSatisfied: Bool,
        interfaceTypes: Set<NWInterface.InterfaceType> = [],
        isConstrained: Bool = false,
        isExpensive: Bool = false,
        supportsIPv4: Bool = true,
        supportsIPv6: Bool = false
    ) {
        self.isSatisfied = isSatisfied
        self.interfaceTypes = interfaceTypes
        self.isConstrained = isConstrained
        self.isExpensive = isExpensive
        self.supportsIPv4 = supportsIPv4
        self.supportsIPv6 = supportsIPv6
    }
}

/// 系统级事件。各模块只依赖 CoreKit，跨模块联动一律经此总线（如 `.locationChanged`）。
public enum SystemEvent: Equatable, Sendable {
    case sleep
    case wake
    /// 网络路径从断开恢复（NWPathMonitor 边沿 + 1.5s 收敛去抖）
    case networkRestored
    case networkPathChanged(NetworkPathFingerprint)
    /// 自定义事件：网络位置切换结果，由 NetSwitchModule 广播
    case locationChanged(String)
}

private struct Subscriber {
    weak var owner: AnyObject?
    let handler: (SystemEvent) -> Void
}

/// 全局唯一的系统事件源与多订阅者广播器。
/// 参考 ProxyBridge/Services/AppSystemServices.swift 的 NWPathMonitor + NSWorkspace 实现。
@MainActor
public final class SystemEventBus {
    public static let shared = SystemEventBus()

    private var subscribers: [UUID: Subscriber] = [:]
    private var observers: [NSObjectProtocol] = []
    private var pathMonitor: NWPathMonitor?
    private var pathWasDown = false
    private var lastNotifiedPath: NetworkPathFingerprint?
    private var restoreTask: Task<Void, Never>?
    private var isMonitoring = false

    /// `startMonitoring: false` 供单元测试使用，避免触碰真实 NWPathMonitor / NSWorkspace。
    public init(startMonitoring: Bool = true) {
        if startMonitoring { start() }
    }

    public var subscriberCount: Int {
        subscribers = subscribers.filter { $0.value.owner != nil }
        return subscribers.count
    }

    /// 注册订阅者；owner 释放后订阅自动失效。返回取消令牌。
    @discardableResult
    public func subscribe(owner: AnyObject, _ handler: @escaping (SystemEvent) -> Void) -> UUID {
        let token = UUID()
        subscribers[token] = Subscriber(owner: owner, handler: handler)
        return token
    }

    public func unsubscribe(_ token: UUID) {
        subscribers.removeValue(forKey: token)
    }

    /// 广播事件给所有存活订阅者（快照遍历，允许回调中增删订阅，并自动清理失效弱引用）。
    public func publish(_ event: SystemEvent) {
        subscribers = subscribers.filter { $0.value.owner != nil }
        let snapshot = Array(subscribers.values)
        for subscriber in snapshot where subscriber.owner != nil {
            subscriber.handler(event)
        }
    }

    public func start() {
        guard !isMonitoring else { return }
        isMonitoring = true
        let center = NSWorkspace.shared.notificationCenter
        observers.append(center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.publish(.sleep) }
        })
        observers.append(center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.publish(.wake) }
        })
        startNetworkPathMonitoring()
    }

    public func stop() {
        restoreTask?.cancel()
        restoreTask = nil
        let center = NSWorkspace.shared.notificationCenter
        observers.forEach { center.removeObserver($0) }
        observers.removeAll()
        pathMonitor?.cancel()
        pathMonitor = nil
        isMonitoring = false
    }

    private func startNetworkPathMonitoring() {
        let monitor = NWPathMonitor()
        pathMonitor = monitor
        monitor.pathUpdateHandler = { [weak self] path in
            let fingerprint = NetworkPathFingerprint(path: path)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.handlePathTransition(fingerprint)
                }
            }
        }
        monitor.start(queue: DispatchQueue(label: "dev.sunyun.barkit.pathmonitor", qos: .utility))
    }

    /// 只在 断开→恢复 的边沿发 `.networkRestored`；持续在线时仅在路径特征变化时发 `.networkPathChanged`。
    private func handlePathTransition(_ fingerprint: NetworkPathFingerprint) {
        guard fingerprint.isSatisfied else {
            restoreTask?.cancel()
            restoreTask = nil
            lastNotifiedPath = nil
            pathWasDown = true
            return
        }
        let restored = pathWasDown
        let meaningfulChange = !restored && lastNotifiedPath != nil && lastNotifiedPath != fingerprint
        guard restored || meaningfulChange else {
            if lastNotifiedPath == nil { lastNotifiedPath = fingerprint }
            return
        }
        pathWasDown = false
        lastNotifiedPath = fingerprint
        restoreTask?.cancel()
        restoreTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard !Task.isCancelled else { return }
            if restored { self?.publish(.networkRestored) }
            if meaningfulChange { self?.publish(.networkPathChanged(fingerprint)) }
        }
    }
}
