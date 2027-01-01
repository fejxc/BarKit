# BarKit

把个人维护的 3 个 macOS 菜单栏工具合并成的模块化、可扩展原生应用：**一个菜单栏图标、一套配置与日志体系、一条发布链路**。

新增小功能时只需新建一个独立 SPM Target 实现 `ToolModule` 协议并注册到宿主，无需改动宿主壳代码。

## 特性

- **单一菜单栏图标**：`MenuBarExtra(.window)`，状态按已启用模块的最高健康等级聚合（`error > warning > checking > running > idle`），悬停 Tooltip 显示每个模块的一行摘要。
- **436pt Popover**：顶部为「总览 + 各已启用模块」分段切换条与设置齿轮（`⌘,`）；总览页以卡片形式展示各模块关键状态与快捷操作。
- **统一的宿主设置**：模块开关、登录启动（`SMAppService`）、启动时自动检查更新，以及 GitHub Releases 更新（下载后校验 SHA-256 与代码签名再替换）。
- **模块边界清晰**：各功能模块彼此零直接依赖，只依赖 `CoreKit` 与 `ModuleAPI`；跨模块联动通过 `CoreKit.SystemEventBus` 广播/订阅；关闭模块立即停止其后台任务与子进程并隐藏 UI。
- **零第三方依赖**：纯 Swift 5.10+ / SwiftUI + AppKit，macOS 14+，仅需 Xcode Command Line Tools 即可 `swift build` / `swift test`，不引入 `.xcodeproj`。

## 性能与资源

- **零 fork 系统查询**：NetSwitch 直接解析 `preferences.plist`（按文件 mtime + size 缓存）读取网络位置与接口快照，仅在切换位置或写入配置时调用 `networksetup`；稳态网关校验优先读取内核 ARP 表（`sysctl NET_RT_FLAGS`），MAC 命中即零 fork 判定，未命中或不符时回退 `ping` + `arp` 实测。
- **事件驱动与退避**：frpBar 后台托管时进程退出走事件回调、无管理接口时彻底停表，面板可见且状态稳定时轮询间隔自动退避（2s→4s），面板关闭时健康/停止态分别放缓到 60s/120s；SSH 远端健康检查经 `ControlMaster` 复用已建隧道，避免周期性重新握手认证，且隧道连续保持健康时检查周期自动放宽到最多 4 倍（本地 30s→120s、远端 60s→240s，上限 240s/600s），任何降级、失败或系统事件立即回落到基础周期；低电量模式下所有周期再翻倍。
- **低唤醒等待**：子进程等待按 2ms→50ms 递进退避轮询（长时间探测每秒唤醒从 100 次降到约 20 次），回环流量统计在空闲时暂停定时器。
- **日志管线**：脱敏用纯 Swift 字节级匹配（普通日志零分配直接返回），写入按 40ms / 128 条批量聚合、按模块单次落盘，退出前同步 flush。
- **本地转发**：中继泵 256KB 缓冲 + `userInitiated` QoS，回环吞吐接近系统调用上限。

## 内置模块

| 模块 | Target | 能力 |
| --- | --- | --- |
| NetSwitch | `NetSwitchModule` | 按家庭旁路由 IP + MAC 自动切换 macOS 网络位置，后台探测、主线程应用结果，切换成功后广播 `.locationChanged` |
| frpBar | `FrpBarModule` | 托管 `frpc` 客户端与隧道状态轮询，TOML 可视化编辑与独立编辑窗口 |
| ProxyBridge | `ProxyBridgeModule` | SSH 反向代理桥接：服务器管理、静态转发 / 动态 SOCKS5、流量统计、健康检查；监听位置切换 / 网络恢复 / 唤醒并重扫本地代理、重验活跃隧道 |

## 安装

### 方式一：Release DMG（推荐）

下载 [GitHub Releases](https://github.com/fejxc/BarKit/releases) 中的 `BarKit-<version>-universal.dmg`（Apple Silicon + Intel），双击挂载后将 `BarKit.app` 拖入 `/Applications`。安装包使用本地自签证书 `BarKit Local Signing` 签名。

### 方式二：从源码安装到 `/Applications`

```bash
git clone https://github.com/fejxc/BarKit.git
cd BarKit
bash scripts/install_app.sh
```

`install_app.sh` 会执行 release 构建、停止运行中的实例、安装到 `/Applications/BarKit.app`、移除 quarantine 属性并启动。

## 开发与构建

```bash
cd BarKit

# 一键质量门禁：静态检查 + 零警告单测 + Release 构建 + 签名校验（CI 与 pre-push hook 共用）
bash scripts/verify.sh

# 仅跑单元测试（Swift Testing，199 个用例）
swift test --disable-sandbox        # 本机 sandbox-exec 不可用时需附 --disable-sandbox

# 构建 build/BarKit.app（优先 BarKit Local Signing，不存在则 ad-hoc）
bash scripts/build_app.sh

# 校验签名
codesign --verify --deep --strict build/BarKit.app

# 创建本地稳定签名证书（幂等，避免 Keychain 每次构建弹授权框）
bash scripts/make_codesign_cert.sh

# 构建 Universal DMG 与 SHA-256 校验文件
bash scripts/build_dmg.sh 1.0.0
```

> `--disable-sandbox` 仅为适应本机 SwiftPM 沙箱限制；GitHub Actions 上的工作流同样带该参数以保持一致。

## 工程结构

```text
Package.swift
Sources/
  CoreKit/                  # 单实例锁、SystemEventBus、配置/Keychain/日志、登录项、更新检查、脱敏
  ModuleAPI/                # ToolModule 协议、ModuleHealth、CoreContext
  BarKitApp/                # @main 入口、ModuleRegistry、PopoverRootView、SettingsWindowView
  Modules/
    _TemplateModule/        # 最小模块模板（不编入宿主）
    NetSwitchModule/
    FrpBarModule/
    ProxyBridgeModule/
Tests/BarKitTests/          # CoreKit / 各模块 / ProxyBridge 迁移测试
Resources/AppIcon.icns      # 应用图标（可由 scripts/generate_icon.swift 重新生成）
scripts/                    # 构建、签名、安装、DMG、Homebrew Tap 同步脚本
.github/workflows/          # ci.yml（测试 + 构建）与 release.yml（Universal DMG + Release）
```

### 核心基础设施（CoreKit）

- `SingleInstanceGuard`：`open(O_CREAT) + flock` 单实例锁，锁文件 `~/Library/Caches/dev.sunyun.barkit.single.lock`。
- `SystemEventBus`：封装 `NWPathMonitor` 与 `NSWorkspace` 休眠/唤醒，广播 `.sleep`、`.wake`、`.networkRestored`、`.networkPathChanged(_)`、`.locationChanged(String)`。
- `ModuleConfigStore`：原子写入 JSON，写前自动备份 `<module_id>.json.bak` 并支持失败回滚；自动标注 `_schemaVersion`，拒绝解码更高版本配置；配置落在 `~/Library/Application Support/BarKit/modules/<module_id>.json`，缺字段兼容。
- `ProcessRunLimit`：为 `networksetup` / `curl` / `codesign` / `frpc` 等外部命令提供有界等待，超时终止子进程，避免异常命令永久挂起。
- `KeychainStore`：通用 Keychain upsert，兼容旧 service 名称。
- `LogStore` + `LogRedaction`：分模块日志写入 `~/Library/Logs/BarKit/<module_id>.log`，内存环形缓冲 + 磁盘审计副本，敏感信息先脱敏。
- `LoginItemService`：基于 `SMAppService` 的统一登录项管理。
- `AppUpdater`：查询 `fejxc/BarKit` 最新 Release，校验 SHA-256 与签名后替换应用。

## 数据与旧配置迁移

| 项目 | 路径 / 来源 |
| --- | --- |
| 应用标识 | `dev.sunyun.barkit` |
| 模块配置 | `~/Library/Application Support/BarKit/modules/<module_id>.json` |
| ProxyBridge 服务器与流量数据 | `~/Library/Application Support/BarKit/modules/proxybridge/` |
| 日志 | `~/Library/Logs/BarKit/` |
| 单实例锁 | `~/Library/Caches/dev.sunyun.barkit.single.lock` |
| 本地签名证书 | `BarKit Local Signing` |

首次启动时自动无损迁移旧配置（不删除旧目录/旧数据）：

- NetSwitch：`UserDefaults(suiteName: "com.user.netswitch")` 的 `"com.user.netswitch.config"` → `netswitch.json`
- frpBar：`UserDefaults(suiteName: "com.sunyun.frpbar")` 的 `frpc` 二进制与 TOML 路径 → `frpbar.json`
- ProxyBridge：`~/Library/Application Support/ProxyBridge/` → `~/Library/Application Support/BarKit/modules/proxybridge/`（幂等标记 + 断点续传 + 失败回滚 + 子目录递归，不删旧目录）；Keychain 兼容旧 service 名称读取已保存的上游代理密码

## 新增模块

1. 复制 `Sources/Modules/_TemplateModule` 为新 Target 目录，只 import `CoreKit` 与 `ModuleAPI`。
2. 实现 `@MainActor protocol ToolModule`：提供 `id`、`displayName`、`symbolName`、`health`、`statusSummary`、`isRunning`；在 `start(context:) async throws` 启动后台任务并订阅 `context.eventBus`，在 `stop(reason:)` 彻底清理（区分 `.disabled` 与 `.appTerminating`），把游离 `Task` 注册到 `context.cancellationScope(for:)`，并实现总览卡片、面板与设置视图。`CoreContext` 按 `moduleID` 作用域下发 `configStore(for:)`、`dataDirectory(for:)`、`logsDirectory(for:)`、`keychainStore(for:)`，模块无法访问宿主登录项或其他模块目录。
3. 在 `Package.swift` 添加 `.target` 并挂入 `BarKitApp` 与 `BarKitTests`；在 `ModuleRegistry.defaultModuleFactories()` 注册工厂闭包。
4. 通过 `context.eventBus.publish(.locationChanged(...))` 与其他模块联动，不要直接引用其他模块类型。

## 发布链路

- 推送 `vX.Y.Z` 标签会触发 `.github/workflows/release.yml`：跑单测 → 构建 Universal DMG 与 SHA-256 → 创建 GitHub Release；如配置 `HOMEBREW_TAP_TOKEN` 会同步 `fejxc/homebrew-tap`。
- 也可本地发布：`bash scripts/build_dmg.sh <version>`，上传产物后运行 `bash scripts/sync_tap.sh v<version>`。
- `.github/workflows/ci.yml` 在推送 `master` 与 PR 时执行 `scripts/verify.sh`（静态检查 + 零警告单测 + Release 构建 + 签名校验），并额外在 Linux 上做脚本语法与模块边界静态门禁。
