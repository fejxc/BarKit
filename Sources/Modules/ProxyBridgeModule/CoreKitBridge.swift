import AppKit
import CoreKit
import Foundation
import IOKit
import IOKit.pwr_mgt
import Observation
import OSLog
import Security
import UserNotifications

// MARK: - 统一复用 CoreKit 基础组件

typealias LogStore = CoreKit.LogStore
typealias LogLevel = CoreKit.LogLevel
typealias LogEntry = CoreKit.LogEntry
typealias LogRedaction = CoreKit.LogRedaction
typealias NetworkPathFingerprint = CoreKit.NetworkPathFingerprint

extension CoreKit.LogStore {
    /// 兼容 ProxyBridge 原有调用形态；统一落盘到 ~/Library/Logs/BarKit/app.log。
    static func live(directoryURL: URL? = nil) -> CoreKit.LogStore {
        CoreKit.LogStore(directoryURL: directoryURL)
    }

    @discardableResult
    func append(raw message: String, level: LogLevel, profileId: UUID? = nil) -> LogEntry {
        append(message, level: level, moduleID: nil, tag: profileId?.uuidString)
    }

    var entries: [LogEntry] { allEntries() }

    var fileURL: URL? {
        directoryURL?.appendingPathComponent("app.log", isDirectory: false)
    }

}

// MARK: - 日志修复建议（从 ProxyBridge/Services/LogStore.swift 保留，纯函数）

enum LogDiagnostics {
    struct Hint: Equatable, Sendable {
        let title: String
        let suggestion: String
    }

    static func needsCollapse(_ message: String) -> Bool {
        message.contains("\n") || message.count > 120
    }

    static func hint(for message: String) -> Hint? {
        let lowered = message.lowercased()
        let rules: [([String], Hint)] = [
            (["permission denied", "authentication failed", "认证失败"],
             Hint(title: L10n.t("SSH 认证失败"),
                  suggestion: L10n.t("核对用户名与密码 / 密钥；认证失败会自动清除已存密码，重新输入即可。"))),
            (["host key", "remote host identification has changed", "指纹"],
             Hint(title: L10n.t("主机指纹变化"),
                  suggestion: L10n.t("在应用内核对指纹后选择信任；若不是你操作的服务器，请勿信任。"))),
            (["connection refused", "拒绝连接"],
             Hint(title: L10n.t("SSH 端口拒连"),
                  suggestion: L10n.t("确认服务器 sshd 正在运行，SSH 端口与防火墙放行正确。"))),
            (["timed out", "timeout", "连接超时"],
             Hint(title: L10n.t("连接超时"),
                  suggestion: L10n.t("检查本机网络可达性（VPN / 代理），确认主机地址与端口。"))),
            (["address already in use", "端口冲突", "端口被占用"],
             Hint(title: L10n.t("远端端口冲突"),
                  suggestion: L10n.t("换一个远程监听端口，或清理占用端口的旧进程；应用会自动检测并提示。"))),
            (["curl"],
             Hint(title: L10n.t("远端缺少依赖"),
                  suggestion: L10n.t("按提示在服务器安装 curl，或改用 HTTP 兼容入口。"))),
            (["exit=255", "exit status 255", "kex exchange", "banner exchange", "connection reset"],
             Hint(title: L10n.t("SSH 连接中断"),
                  suggestion: L10n.t("多为网络抖动；开启「自动重连」后应用会自动恢复隧道。"))),
        ]
        return rules.first { keywords, _ in
            keywords.contains { lowered.contains($0.lowercased()) }
        }?.1
    }
}

// MARK: - Keychain：统一走 CoreKit.KeychainStore，并兼容旧 service 名称

protocol PasswordStoring: AnyObject, Sendable {
    @discardableResult
    func save(_ password: String, for profileID: UUID) -> Bool
    func load(for profileID: UUID) -> String?
    func delete(for profileID: UUID)
    func exists(for profileID: UUID) -> Bool
}

final class KeychainPasswordStore: PasswordStoring, @unchecked Sendable {
    static let legacySSHService = "dev.sunyun.ProxyBridge.ssh-password"
    static let legacyUpstreamService = "dev.sunyun.ProxyBridge.upstream-password"

    private let core: CoreKit.KeychainStore
    private let legacyServices: [String]

    init(service: String = BarKitPaths.bundleID) {
        self.core = CoreKit.KeychainStore(service: service)
        // 读取保持兼容旧 ProxyBridge service 名称，已保存的上游代理/SSH 密码无需重新录入。
        self.legacyServices = [Self.legacySSHService, Self.legacyUpstreamService]
            .filter { $0 != service }
    }

    @discardableResult
    func save(_ password: String, for profileID: UUID) -> Bool {
        core.save(password, for: profileID.uuidString)
    }

    func load(for profileID: UUID) -> String? {
        core.load(for: profileID.uuidString, legacyServices: legacyServices)
    }

    func delete(for profileID: UUID) {
        core.delete(for: profileID.uuidString)
        for legacy in legacyServices {
            core.delete(for: profileID.uuidString, service: legacy)
        }
    }

    func exists(for profileID: UUID) -> Bool {
        core.exists(for: profileID.uuidString, legacyServices: legacyServices)
    }
}

// MARK: - 系统服务：复用 CoreKit.SystemEventBus / LoginItemService，不重复建 NWPathMonitor / NSWorkspace

enum LoginItemState: Equatable {
    case disabled, enabled, requiresApproval, unavailable

    var description: String {
        switch self {
        case .disabled: return "未开启登录启动"
        case .enabled: return "已在系统注册，登录后启动应用"
        case .requiresApproval: return "等待系统授权：请到系统设置的「通用 → 登录项」确认"
        case .unavailable: return "系统未找到此应用；请先安装到 Applications"
        }
    }
}

enum NotificationPermission: Equatable, Sendable {
    case notDetermined, allowed, denied

    var description: String {
        switch self {
        case .notDetermined: return "尚未授权通知；点击「授权通知」后由系统询问"
        case .allowed: return "通知已授权；异常提醒会合并，避免重复打扰"
        case .denied: return "系统通知被关闭，可到系统设置的「通知」修改"
        }
    }
}

@MainActor
protocol AppSystemIntegrating: AnyObject {
    var onSleep: (() -> Void)? { get set }
    var onWake: (() -> Void)? { get set }
    var onNetworkRestored: (() -> Void)? { get set }
    var onNetworkPathChanged: ((NetworkPathFingerprint) -> Void)? { get set }
    var loginState: LoginItemState { get }
    func setLoginEnabled(_ enabled: Bool) async throws
    func notificationPermission(request: Bool) async throws -> NotificationPermission
    func postNotification(profileID: UUID, body: String) async throws
    func postUpdateNotification(version: String) async throws
    func clearNotifications()
    func stopObserving()
}

@MainActor
final class CoreKitSystemServices: AppSystemIntegrating {
    var onSleep: (() -> Void)?
    var onWake: (() -> Void)?
    var onNetworkRestored: (() -> Void)?
    var onNetworkPathChanged: ((NetworkPathFingerprint) -> Void)?
    private var bus: SystemEventBus
    private var token: UUID?

    init(bus: SystemEventBus? = nil) {
        let bus = bus ?? .shared
        self.bus = bus
        self.token = bus.subscribe(owner: self) { [weak self] event in
            MainActor.assumeIsolated {
                guard let self else { return }
                switch event {
                case .sleep: self.onSleep?()
                case .wake: self.onWake?()
                case .networkRestored: self.onNetworkRestored?()
                case .networkPathChanged(let fp): self.onNetworkPathChanged?(fp)
                case .locationChanged: break
                }
            }
        }
    }

    var loginState: LoginItemState {
        switch LoginItemService.status {
        case .enabled: return .enabled
        case .requiresApproval: return .requiresApproval
        case .disabled: return .disabled
        case .unavailable: return .unavailable
        }
    }

    func setLoginEnabled(_ enabled: Bool) async throws {
        try await LoginItemService.setEnabled(enabled)
    }

    func notificationPermission(request: Bool) async throws -> NotificationPermission {
        let center = UNUserNotificationCenter.current()
        let rawStatus: Int = await withCheckedContinuation { continuation in
            center.getNotificationSettings { continuation.resume(returning: $0.authorizationStatus.rawValue) }
        }
        let status = UNAuthorizationStatus(rawValue: rawStatus) ?? .denied
        if status == .notDetermined && request {
            return try await center.requestAuthorization(options: [.alert, .sound]) ? .allowed : .denied
        }
        switch status {
        case .authorized, .provisional, .ephemeral: return .allowed
        case .notDetermined: return .notDetermined
        default: return .denied
        }
    }

    func postNotification(profileID: UUID, body: String) async throws {
        guard !Task.isCancelled, try await notificationPermission(request: false) == .allowed else { return }
        let center = UNUserNotificationCenter.current()
        let content = UNMutableNotificationContent()
        content.title = "BarKit 连接异常"
        content.body = body
        content.sound = .default
        let id = "connection-\(profileID.uuidString)"
        try await center.add(UNNotificationRequest(identifier: id, content: content, trigger: nil))
        if Task.isCancelled {
            center.removePendingNotificationRequests(withIdentifiers: [id])
            center.removeDeliveredNotifications(withIdentifiers: [id])
        }
    }

    func postUpdateNotification(version: String) async throws {
        guard !Task.isCancelled, try await notificationPermission(request: false) == .allowed else { return }
        let center = UNUserNotificationCenter.current()
        let content = UNMutableNotificationContent()
        content.title = "BarKit 有新版本"
        content.body = "v\(version) 已发布，打开菜单栏面板可前往下载。"
        content.sound = .default
        try await center.add(UNNotificationRequest(identifier: "update-\(version)", content: content, trigger: nil))
    }

    func clearNotifications() {
        UNUserNotificationCenter.current().removeAllPendingNotificationRequests()
        UNUserNotificationCenter.current().removeAllDeliveredNotifications()
    }

    func stopObserving() {
        if let token { bus.unsubscribe(token) }
        token = nil
    }
}

// MARK: - 电源断言与通知策略（ProxyBridge 独有逻辑，未与 CoreKit 重复）

@MainActor
protocol PowerAssertionControlling: AnyObject {
    @discardableResult
    func acquire(reason: String) -> Bool
    func release()
    var isActive: Bool { get }
}

@MainActor
final class PowerAssertionService: PowerAssertionControlling {
    private var assertionID: IOPMAssertionID = 0
    private var holding = false

    func acquire(reason: String) -> Bool {
        guard !holding else { return true }
        var identifier: IOPMAssertionID = 0
        let result = IOPMAssertionCreateWithName(
            kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            reason as CFString,
            &identifier
        )
        guard result == kIOReturnSuccess else { return false }
        assertionID = identifier
        holding = true
        return true
    }

    func release() {
        guard holding else { return }
        IOPMAssertionRelease(assertionID)
        assertionID = 0
        holding = false
    }

    var isActive: Bool { holding }
}

struct ConnectionNotificationPolicy {
    var degradedDelay: TimeInterval = 60
    var cooldown: TimeInterval = 300
    private var lastSent: [UUID: Date] = [:]

    mutating func shouldSend(profileID: UUID, now: Date) -> Bool {
        if let previous = lastSent[profileID], now.timeIntervalSince(previous) < cooldown { return false }
        return true
    }

    mutating func markSent(profileID: UUID, now: Date) { lastSent[profileID] = now }
    mutating func reset(profileID: UUID) { lastSent[profileID] = nil }

    static func message(for phase: TunnelPhase) -> String? {
        switch phase {
        case .authRequired: return "SSH 身份验证或服务器指纹需要处理，请打开应用查看。"
        case .error: return "SSH 连接失败，请打开应用查看原因。"
        case .degraded: return "代理连接持续未通过验证，请打开应用检查。"
        default: return nil
        }
    }
}
