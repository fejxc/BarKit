import Foundation

/// Profile 操作 facade（CRUD / 草稿 / ssh config 导入）与主机指纹引导。
/// 存储与校验实现在 ProfileManager；此处保持视图与测试的访问路径不变。
extension AppViewModel {

    // MARK: - 主机指纹引导（P0：首次连接免终端）

    var pendingHostKeyProfileName: String? {
        pendingHostKeyProfileId.flatMap { id in profiles.first { $0.id == id }?.name }
    }

    func requestHostKeyScan() {
        guard let id = hostKeys.pendingID, let profile = profileManager.profile(id: id) else { return }
        hostKeys.scan(profile)
    }

    func confirmHostKeyAndReconnect() {
        guard let id = hostKeys.pendingID, let profile = profileManager.profile(id: id),
              hostKeys.confirm(profile) else { return }
        connect(profile: profile)
    }

    func dismissHostKeyPrompt() { hostKeys.dismiss() }
    // MARK: - Profile 操作 facade（实现在 ProfileManager）

    func selectProfile(_ id: UUID) {
        completeStartupIfNeeded()
        profileManager.selectProfile(id)
    }

    /// 默认服务器（启动时选中）；nil = 恢复「上次使用的服务器」。
    var defaultServerProfileId: UUID? { profileManager.defaultProfileId }

    func setDefaultServerProfile(_ id: UUID?) {
        completeStartupIfNeeded()
        profileManager.setDefaultProfile(id)
    }

    /// 新 profile 的编辑初值。不含真实服务器默认值（约束：示例不得内置为默认）。
    func makeNewProfileDraft() -> ServerProfile {
        profileManager.makeNewProfileDraft()
    }

    func requestCreateProfile() {
        completeStartupIfNeeded()
        profileManager.requestCreateProfile()
    }

    /// 编辑器保存草稿。校验失败的非法配置拒绝保存（U06「拒绝保存」半边）。
    @discardableResult
    func saveDraftProfile(_ profile: ServerProfile) -> Bool {
        completeStartupIfNeeded()
        return profileManager.saveDraftProfile(profile)
    }

    /// F02「端口冲突提示」：同主机同远程监听端口会互相顶掉远端监听。
    func remotePortConflictDescription(for profile: ServerProfile) -> String? {
        profileManager.remotePortConflictDescription(for: profile)
    }

    /// 放弃草稿。
    func discardDraft() {
        profileManager.discardDraft()
    }

    /// 新增或更新。若目标 profile 存在活跃连接，则按规范提示需要重连。
    func upsertProfile(_ profile: ServerProfile) {
        completeStartupIfNeeded()
        profileManager.upsert(profile)
    }

    /// 删除前的安全检查：活跃连接先断开（由本 App 管理的进程）。
    func deleteProfile(_ id: UUID) {
        completeStartupIfNeeded()
        profileManager.delete(id)
    }

    /// ProfileManager.delete 回调：清理会话侧状态（隧道、密码、通知、快照、卡片）。
    /// 顺序与拆分前 deleteProfile 的清理序列一致。
    func tearDownProfileState(_ id: UUID) {
        if tunnel.isActive(profileID: id) {
            tunnel.disconnect(profileID: id)
        }
        secrets.delete(for: id) // 清掉可能记住的 SSH 密码
        upstreamSecrets.delete(for: id) // 清掉可能记住的上游代理密码
        snapshots[id] = nil
        trafficStore.remove(id)
        trafficTotals.remove(id)
        // 运行期私有状态整对象移除：升级冷却、端点记录、通知任务、提示标记等
        // 全部键由结构保证一次清空（平行字典时代这里先后漏清过八个键）
        profileStates[id] = nil
        connectedSince.removeValue(forKey: id)
        pendingStartupProfiles.remove(id)
        notifications.reset(id)
        finishPasswordPrompt(profileID: id)
        hostKeys.clear(id)
        conflicts.dropIfProfileRemoved(id)
    }

    /// 可导入的 ssh config 条目；文件不存在返回 nil。
    func availableSSHConfigEntries() -> [SSHConfigEntry]? {
        profileManager.availableSSHConfigEntries()
    }

    /// 导入选中的条目为服务器（校验失败或与既有配置重复的跳过）。返回成功导入数。
    @discardableResult
    func importSSHConfigEntries(_ entries: [SSHConfigEntry]) -> Int {
        completeStartupIfNeeded()
        return profileManager.importSSHConfigEntries(entries)
    }

    /// 跨模块联动（NetSwitch 位置切换 / 网络恢复 / 唤醒）：
    /// 本地代理重扫 + 活跃隧道远端重验（不新建/断开隧道）。
    func rescanAndReverifyActiveTunnels(reason: String) {
        proxyDetector.detect()
        for profile in profiles where tunnel.isActive(profileID: profile.id) {
            tunnel.runHealthCheck(profileID: profile.id)
        }
        logStore.append(raw: "[\(reason)] 本地代理重扫与活跃隧道远端重验", level: .info)
    }
}
