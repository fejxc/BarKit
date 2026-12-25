import Testing
import Foundation
@testable import ProxyBridgeModule

/// U18：保存 / 重启 / 删除 profile 的 JSON round-trip 与损坏恢复。
@Suite("ProfileRepositoryTests")
final class ProfileRepositoryTests {

    private var temp: TempDirectory!

    init() {
        temp = TempDirectory.make()
    }

    deinit {
        temp.removeAll()
    }

    private func makeRepo() -> ProfileRepository {
        ProfileRepository(directoryURL: temp.url)
    }

    private func sampleDocument() -> ProfilesDocument {
        var profile = ServerProfile(
            name: "实验室 GPU 服务器",
            host: "10.11.154.192",
            sshPort: 20064,
            username: "sunyun",
            authMode: .identityFile,
            identityFilePath: "~/.ssh/id_ed25519",
            remotePort: 7890,
            proxySelectionMode: .manual,
            manualEndpoint: LocalProxyEndpoint(
                host: "127.0.0.1", port: 7897, protocol: .socks5,
                origin: .manual, verifiedAt: Date(timeIntervalSince1970: 1_770_000_000)
            ),
            preferredProtocol: .socks5,
            reconnectEnabled: false,
            connectAtLaunch: true
        )
        profile.id = UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-000000000001")!
        return ProfilesDocument(
            schemaVersion: ProfilesDocument.currentSchemaVersion,
            profiles: [profile],
            currentProfileId: profile.id
        )
    }

    // MARK: Round-trip

    @Test func testMissingFileLoadsEmpty() throws {
        let doc = try makeRepo().load()
        #expect(doc.profiles.isEmpty)
        #expect(doc.currentProfileId == nil)
    }

    @Test func testSaveLoadRoundTripPreservesAllFields() throws {
        let repo = makeRepo()
        let original = sampleDocument()
        try repo.save(original)

        let reloaded = try ProfileRepository(directoryURL: temp.url).load()
        #expect(reloaded.profiles == original.profiles, Comment(rawValue: "全字段 round-trip 必须一致"))
        #expect(reloaded.currentProfileId == original.currentProfileId)
        #expect(reloaded.schemaVersion == original.schemaVersion)

        let p = reloaded.profiles[0]
        #expect(p.manualEndpoint?.protocol == .socks5)
        #expect(p.manualEndpoint?.verifiedAt == Date(timeIntervalSince1970: 1_770_000_000))
        #expect(p.authMode == .identityFile)
        #expect(p.identityFilePath == "~/.ssh/id_ed25519")
        #expect(!(p.reconnectEnabled))
        #expect(p.connectAtLaunch)
        #expect(p.httpAdapterEnabled, Comment(rawValue: "新建配置默认保留 Codex HTTP 代理入口"))
    }

    @Test func testDeleteProfilePersists() throws {
        let repo = makeRepo()
        var doc = sampleDocument()
        let extra = ServerProfile(name: "第二台", host: "192.168.1.100", sshPort: 22, username: "dev", remotePort: 7891)
        doc.profiles.append(extra)
        doc.currentProfileId = extra.id
        try repo.save(doc)

        doc.profiles.removeAll { $0.id == extra.id }
        doc.currentProfileId = doc.profiles.first?.id
        try repo.save(doc)

        let reloaded = try repo.load()
        #expect(reloaded.profiles.count == 1)
        #expect(reloaded.currentProfileId != extra.id)
    }

    // MARK: 损坏恢复

    @Test func testCorruptFileThrowsAndCanBeQuarantined() throws {
        let fileURL = temp.url.appendingPathComponent("profiles.json")
        try #"{"profiles": [broken json"#.data(using: .utf8)!.write(to: fileURL)

        let repo = makeRepo()
        do {
            _ = try repo.load()
            Issue.record("应抛出错误")
        } catch let error {
            guard case ProfileRepositoryError.corrupted = error else {
                Issue.record("应抛出 .corrupted，实际 \(error)")
                return
            }
        }

        let quarantined = try repo.quarantineCorruptFile()
        #expect(FileManager.default.fileExists(atPath: quarantined.path), Comment(rawValue: "损坏文件应被改名保留"))
        #expect(!(FileManager.default.fileExists(atPath: fileURL.path)))

        let doc = try repo.load()
        #expect(doc.profiles.isEmpty, Comment(rawValue: "隔离后重新加载为空文档"))
    }

    /// 逐条容错：个别条目损坏只隔离坏条目，其余服务器照常加载。
    @Test func testPartiallyCorruptFileKeepsGoodEntries() throws {
        let fileURL = temp.url.appendingPathComponent("profiles.json")
        let goodID = UUID()
        let json = """
        {"schemaVersion":1,"currentProfileId":"\(goodID.uuidString)","profiles":[
        {"id":"\(goodID.uuidString)","name":"好服务器","host":"good.example.com","sshPort":22,"username":"u","authMode":"agent","remotePort":7890},
        {"id":"\(UUID().uuidString)","name":"坏服务器","sshPort":"not-a-number"}]}
        """
        try json.data(using: .utf8)!.write(to: fileURL)

        let repo = makeRepo()
        let doc = try repo.load()
        #expect(doc.profiles.count == 1, Comment(rawValue: "好条目应照常加载"))
        #expect(doc.profiles.first?.id == goodID)
        #expect(doc.currentProfileId == goodID)
        #expect(repo.lastLoadCorruptedEntryCount == 1)
        let sides = try FileManager.default.contentsOfDirectory(at: temp.url, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("corrupt-profiles-") }
        #expect(sides.count == 1, Comment(rawValue: "坏条目应隔离至 corrupt-profiles-*.json"))
    }

    /// 版本门：高于当前版本的 schemaVersion 拒绝解码，原文件不动。
    @Test func testFutureSchemaVersionIsRejected() throws {
        let fileURL = temp.url.appendingPathComponent("profiles.json")
        try #"{"schemaVersion":99,"currentProfileId":null,"profiles":[]}"#.data(using: .utf8)!.write(to: fileURL)
        let repo = makeRepo()
        let original = try Data(contentsOf: fileURL)
        do {
            _ = try repo.load()
            Issue.record("应抛出错误")
        } catch let error {
            #expect(error as? ProfileRepositoryError == .unsupportedVersion(99))
        }
        #expect(throws: (any Error).self) { try repo.save(.empty()) }
        #expect(try Data(contentsOf: fileURL) == original)
    }

    // MARK: 防御性去重

    @Test func testDuplicateProfileIDsAreDeduplicatedOnLoad() throws {
        let fileURL = temp.url.appendingPathComponent("profiles.json")
        let id = "AAAAAAAA-BBBB-CCCC-DDDD-000000000001"
        let json = """
        {"schemaVersion":1,"currentProfileId":"\(id)","profiles":[
          {"id":"\(id)","name":"A","host":"a.example.com","sshPort":22,"username":"u","authMode":"agent","remotePort":7890,"proxySelectionMode":"automatic","preferredProtocol":"http","reconnectEnabled":true,"connectAtLaunch":false},
          {"id":"\(id)","name":"B","host":"b.example.com","sshPort":22,"username":"u","authMode":"agent","remotePort":7891,"proxySelectionMode":"automatic","preferredProtocol":"http","reconnectEnabled":true,"connectAtLaunch":false}
        ]}
        """
        try json.data(using: .utf8)!.write(to: fileURL)

        let doc = try makeRepo().load()
        #expect(doc.profiles.count == 1, Comment(rawValue: "重复 id 去重后只保留首个"))
        #expect(doc.profiles.first?.name == "A")
        #expect(doc.profiles.first?.connectionMode == .automatic, Comment(rawValue: "旧配置应自动迁移到自动选择"))
        #expect(doc.profiles.first?.remoteSocksPort == 17_890)
        #expect(doc.profiles.first?.remoteHTTPPort == 7_890)
        #expect(doc.profiles.first?.httpAdapterEnabled ?? false, Comment(rawValue: "旧配置升级后默认保留 Codex 的 7890 HTTP 入口"))
        #expect(doc.currentProfileId?.uuidString == id)
    }

    @Test func testExplicitHTTPAdapterOptOutSurvivesRoundTrip() throws {
        let repo = makeRepo()
        var document = sampleDocument()
        document.profiles[0].httpAdapterEnabled = false
        try repo.save(document)

        let reloaded = try repo.load()
        #expect(!(reloaded.profiles[0].httpAdapterEnabled))
    }

    @Test func testStaleCurrentProfileIdFallsBackToFirst() throws {
        let fileURL = temp.url.appendingPathComponent("profiles.json")
        let ghost = UUID(uuidString: "99999999-9999-9999-9999-999999999999")!
        let real = UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-000000000001")!
        let json = """
        {"schemaVersion":1,"currentProfileId":"\(ghost.uuidString)","profiles":[
          {"id":"\(real.uuidString)","name":"A","host":"a.example.com","sshPort":22,"username":"u","authMode":"agent","remotePort":7890,"proxySelectionMode":"automatic","preferredProtocol":"http","reconnectEnabled":true,"connectAtLaunch":false}
        ]}
        """
        try json.data(using: .utf8)!.write(to: fileURL)

        let doc = try makeRepo().load()
        #expect(doc.currentProfileId == real, Comment(rawValue: "悬空的 currentProfileId 应回退到首个 profile"))
    }

    // MARK: 默认服务器

    @Test func testDefaultProfileIdRoundTripsAndLegacyFilesDecodeAsNil() throws {
        let fileURL = temp.url.appendingPathComponent("profiles.json")
        let real = UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-000000000002")!
        let json = """
        {"schemaVersion":1,"currentProfileId":"\(real.uuidString)","defaultProfileId":"\(real.uuidString)","profiles":[
          {"id":"\(real.uuidString)","name":"A","host":"a.example.com","sshPort":22,"username":"u","authMode":"agent","remotePort":7890,"proxySelectionMode":"automatic","preferredProtocol":"http","reconnectEnabled":true,"connectAtLaunch":false}
        ]}
        """
        try json.data(using: .utf8)!.write(to: fileURL)
        let saved = try makeRepo().load()
        #expect(saved.defaultProfileId == real)

        // 重新落盘再读：字段在 round-trip 中不丢
        try makeRepo().save(saved)
        #expect(try makeRepo().load().defaultProfileId == real)

        // 旧格式文件没有该字段 → 解码为 nil，不报错
        let legacy = """
        {"schemaVersion":1,"currentProfileId":"\(real.uuidString)","profiles":[]}
        """
        try legacy.data(using: .utf8)!.write(to: fileURL)
        #expect(try makeRepo().load().defaultProfileId == nil, Comment(rawValue: "旧文件缺 defaultProfileId 必须解码为 nil"))
    }

    // MARK: 存储 URL

    @Test func testDefaultDirectoryIsInApplicationSupport() {
        let url = ProfileRepository.defaultDirectory()
        #expect(url.path.contains("Application Support"), Comment(rawValue: "存储必须在用户 Application Support"))
        #expect(url.path.contains("BarKit/modules/proxybridge"), Comment(rawValue: "存储迁入 BarKit 模块统一目录"))
    }
}
