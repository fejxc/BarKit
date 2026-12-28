import CoreKit
import Foundation
import ModuleAPI

/// frpBar 模块配置（持久化于 `~/Library/Application Support/BarKit/modules/frpbar.json`）。
struct FrpBarStoredConfig: Codable, Equatable {
    static let moduleID = "frpbar"
    static let legacySuiteName = "com.sunyun.frpbar"
    static let legacyBinaryKey = "frpcBinaryPath"
    static let legacyTomlKey = "frpcTomlPath"
    static let legacyConfigPathKey = "configPath"

    var configPath: String = ""
    var frpcBinaryPath: String = ""
    var autoStartFrpc: Bool = true
    var stopFrpcOnQuit: Bool = false

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        configPath = try c.decodeIfPresent(String.self, forKey: .configPath) ?? ""
        frpcBinaryPath = try c.decodeIfPresent(String.self, forKey: .frpcBinaryPath) ?? ""
        autoStartFrpc = try c.decodeIfPresent(Bool.self, forKey: .autoStartFrpc) ?? true
        stopFrpcOnQuit = try c.decodeIfPresent(Bool.self, forKey: .stopFrpcOnQuit) ?? false
    }

    /// 首次加载 `frpbar.json` 不存在时，从旧 UserDefaults 无损迁移 frpc 二进制路径与 frpc.toml 路径。
    static func load(
        store: ModuleConfigStore,
        legacyDefaults: UserDefaults? = UserDefaults(suiteName: legacySuiteName),
        standardDefaults: UserDefaults = .standard
    ) -> FrpBarStoredConfig {
        if !store.exists {
            let toml = legacyDefaults?.string(forKey: legacyTomlKey)
                ?? legacyDefaults?.string(forKey: legacyConfigPathKey)
                ?? standardDefaults.string(forKey: legacyConfigPathKey)
            let binary = legacyDefaults?.string(forKey: legacyBinaryKey) ?? ""
            if toml != nil || !binary.isEmpty {
                var migrated = FrpBarStoredConfig()
                migrated.configPath = toml ?? ""
                migrated.frpcBinaryPath = binary
                store.save(migrated)
                return migrated
            }
        }
        return store.load(FrpBarStoredConfig.self, default: FrpBarStoredConfig())
    }

    func save(to store: ModuleConfigStore) {
        store.save(self)
    }
}

/// frpBar 状态映射：runningOK / runningNoAdmin -> .running，starting -> .checking，
/// stopped / unknown -> .idle，runningWithError -> .warning，
/// configError / serverUnreachable / adminAuthFailed -> .error。
enum FrpHealthMapper {
    static func health(for state: OverallState) -> ModuleHealth {
        switch state {
        case .runningOK, .runningNoAdmin: return .running
        case .starting: return .checking
        case .stopped, .unknown: return .idle
        case .runningWithError: return .warning
        case .configError, .serverUnreachable, .adminAuthFailed: return .error
        }
    }
}

import SwiftUI

enum FrpStatusColor {
    static func of(_ state: OverallState) -> Color {
        switch state {
        case .runningOK: return .green
        case .runningWithError: return .orange
        case .runningNoAdmin, .starting: return .blue
        case .serverUnreachable, .adminAuthFailed, .configError: return .red
        case .stopped, .unknown: return .gray
        }
    }
}
