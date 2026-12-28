import CoreKit
import Foundation
import Testing

@MainActor
private final class MockAppUpdateChecker: AppUpdateChecking {
    var result: AppUpdateInfo?
    func latestRelease() async -> AppUpdateInfo? { result }
}

@MainActor
private final class MockAppUpdateInstaller: AppUpdateInstalling {
    var downloadedURL: URL?
    var expectedSHA256: String?
    var verifyResult: Bool = true
    var installResult: Bool = true
    private(set) var installCalled = false

    func download(url: URL, progress: @escaping (Double) -> Void) async -> URL? {
        progress(0.5)
        progress(1.0)
        return downloadedURL
    }

    func fetchExpectedSHA256(url: URL) async -> String? { expectedSHA256 }
    func verify(file: URL, expectedHex: String) async -> Bool { verifyResult }

    func install(dmg: URL, expectedVersion: String) async -> Bool {
        installCalled = true
        return installResult
    }
}

@Suite("CoreKit 宿主应用更新测试")
struct AppUpdaterTests {
    @Test("AppVersion 语义化版本比较与合法性校验")
    func versionComparison() {
        #expect(AppVersion.isNewer(candidate: "1.10.0", current: "1.9.0"))
        #expect(AppVersion.isNewer(candidate: "v1.2.0", current: "1.1.9"))
        #expect(!AppVersion.isNewer(candidate: "1.0.0", current: "1.0.0"))
        #expect(!AppVersion.isNewer(candidate: "1.0.0", current: "1.0.1"))
        #expect(!AppVersion.isNewer(candidate: "invalid", current: "1.0.0"))
        #expect(AppVersion.isValid("1.2.3"))
        #expect(!AppVersion.isValid("beta"))
    }

    @Test("SHA-256 文本解析校验")
    func parseSHA256() {
        let validHex = String(repeating: "a1", count: 32)
        #expect(BarKitDMGInstaller.parseSHA256Hex("\(validHex.uppercased())  BarKit-1.1.0-universal.dmg\n") == validHex)
        #expect(BarKitDMGInstaller.parseSHA256Hex("short  BarKit.dmg") == nil)
        #expect(BarKitDMGInstaller.parseSHA256Hex(String(repeating: "z", count: 64)) == nil)
    }

    @Test("发现新版本、已是最新与网络失败状态机")
    @MainActor
    func checkStates() async {
        let checker = MockAppUpdateChecker()
        let suiteName = "dev.sunyun.barkit.tests.updater.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let manager = AppUpdateManager(
            checker: checker,
            installer: nil,
            useDefaultServices: false,
            logStore: LogStore(persistToDisk: false),
            defaults: defaults,
            currentVersionProvider: { "1.0.0" }
        )

        // 网络失败
        checker.result = nil
        await manager.checkForUpdates(manual: true)
        if case .failed = manager.checkState {
            // expected
        } else {
            Issue.record("预期失败状态，实际为 \(manager.checkState)")
        }

        // 已是最新
        let releaseURL = URL(fileURLWithPath: "/tmp/release")
        checker.result = AppUpdateInfo(latestVersion: "1.0.0", releaseURL: releaseURL)
        await manager.checkForUpdates(manual: true)
        #expect(manager.checkState == .upToDate)
        #expect(manager.availableUpdate == nil)

        // 发现新版本
        checker.result = AppUpdateInfo(latestVersion: "1.1.0", releaseURL: releaseURL)
        await manager.checkForUpdates(manual: true)
        #expect(manager.availableUpdate?.latestVersion == "1.1.0")
        #expect(manager.checkState == .idle)
    }

    @Test("SHA-256 校验失败时拒绝安装并清理临时文件")
    @MainActor
    func rejectInstallOnChecksumFailure() async throws {
        let checker = MockAppUpdateChecker()
        let installer = MockAppUpdateInstaller()
        let tempDMG = FileManager.default.temporaryDirectory
            .appendingPathComponent("barkit-test-\(UUID().uuidString).dmg")
        try Data("fake-dmg".utf8).write(to: tempDMG)
        installer.downloadedURL = tempDMG
        installer.expectedSHA256 = String(repeating: "0", count: 64)
        installer.verifyResult = false

        let dummyURL = URL(fileURLWithPath: "/tmp/dummy")
        checker.result = AppUpdateInfo(
            latestVersion: "1.2.0",
            releaseURL: dummyURL,
            dmgURL: dummyURL,
            sha256URL: dummyURL
        )

        let suiteName = "dev.sunyun.barkit.tests.updater.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let manager = AppUpdateManager(
            checker: checker,
            installer: installer,
            useDefaultServices: false,
            logStore: LogStore(persistToDisk: false),
            defaults: defaults,
            currentVersionProvider: { "1.0.0" }
        )
        await manager.checkForUpdates(manual: true)
        manager.downloadAndInstallUpdate()

        // 等待异步安装 Task 完成
        for _ in 0..<40 {
            if case .failed = manager.installState { break }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        #expect(!installer.installCalled)
        #expect(!FileManager.default.fileExists(atPath: tempDMG.path))
        if case .failed(let reason) = manager.installState {
            #expect(reason.contains("SHA-256"))
        } else {
            Issue.record("预期 SHA-256 校验失败状态，实际为 \(manager.installState)")
        }
    }
}
