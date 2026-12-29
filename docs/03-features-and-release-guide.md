# SpaceGuard — 当前功能现状、测试矩阵与构建发版指南

> **对应基线**：`main` 主线（含 `v1.0.1` 标签 `b824d06` 及后续合入 `main` 的 #509 发布门禁加固）
>
> **版本区分说明**：`v1.0.1` 已发布标签（`b824d06`）对应基础版发版流程（不含 `actionlint` 门禁与发布前真实文件 SHA-256 逐字节校验）；下述 `ci.yml` `actionlint` 校验、`release.yml` step 级 `runner.temp` 修复与 `release_guard.py` 真实文件哈希/完整资产集门禁均由后续合入 `main` 的 **#509** 引入，将在下一发行版生效。
>
> **适用读者**：开源用户、代码审查者与参与功能迭代的贡献者。

---

## 1. 当前功能现状总览

SpaceGuard 主窗口（最小与默认尺寸 `1180×700`，适配 13 寸 MacBook Air，支持自由放大）包含 **7 大核心功能页**与 **顶部状态栏哨兵**：

| 模块 | 页面 / 入口 | 当前已实现的核心能力 |
| :--- | :--- | :--- |
| **空间总览** | `OverviewPage` | 启动盘容量与可用空间进度条、暴增雷达实时摘要、完全磁盘访问权限状态与一键引导、浅色/深色主题切换与设置入口。 |
| **暴增雷达** | `BurstRadarView` + `BurstRadarMonitorSession` | 根目录下沉最多 N 层（默认 5 层，可在设置页调整 1–8 层）实时增长监控；可调暴增阈值（默认 100 MB）；最深根因去重；单目录「已知 / 已删」低水位标记；Mach CPU/热节流错峰；**通过 LZFSE 尝试原子落盘保留原始基线、最新快照、已确认标记与最近最多 100 条告警记录**；支持退出前监控自动续监与控制栏一键「重建基线」。 |
| **空间释放** | `SpaceReclaimPage` + `SpaceReclaimController` | 顶部 3 张概览卡一体切换视图；6 大可折叠分类（构建与包缓存、应用缓存、临时目录、应用日志、崩溃报告、下载安装包）、单一大文件与直属文件密集大目录；切页保留扫描状态且后台跑完自动回收临时堆页；**重启后恢复上次扫描历史结果与扫描时间以供快速查看（清理前建议重新核对或重新扫描）**；跨标签勾选去重、冻结直属文件清单清理与覆盖边界提示。 |
| **软件卸载** | `InstalledAppsUninstallPage` | 固定左右分栏布局；按「应用程序目录 / 便携与其他位置 / 临时与构建产物」三类归属展示；深度扫描关联缓存、日志、偏好、Application Support、容器、组容器与启动项；运行中自保护与同 Bundle ID 共享数据锁定；优雅退出进程后统一移入废纸篓。 |
| **软件残留清理** | `AppLeftoverCleanupPage` | 交叉比对已安装应用、运行进程与 `~/.Trash`，扫描 `~/Library` 与 `~/.xxx` 隐藏目录孤儿残留；按原应用可折叠分组、高置信/疑似分级、`隐藏目录 (.xxx)` 筛选与持久化忽略名单。 |
| **开发环境与 CLI** | `DevEnvironmentManagerPage` | 直读 Homebrew Formulae/Casks（支持复制或固定参数 `brew uninstall`）；扫描非 Brew 独立 CLI 并去重 Brew 软链；统一展示主流语言运行时、构建缓存与本地 AI 模型大户（Ollama、LM Studio、Hugging Face）；非 Brew 移除前强制核验物理 `FileIdentity`。 |
| **状态栏治理** | `MenuBarGovernancePage` + `MenuBarGovernanceController` | 默认关闭、按需开启的顶部状态栏三分区治理（常显 / 折叠 / 彻底隐藏，原应用继续后台运行）；紧挨 SpaceGuard 哨兵左侧提供极简 `‹` 展开箭头（单击展开折叠区、`⌥+单击` 展开含彻底隐藏区的分隔线、右键快捷菜单）；零权限支持按住 `⌘` 手动拖过分隔线，授权辅助功能后支持列表一键自动移动与串行可取消整理；内置 `NSScreen.auxiliaryTopRightArea` 刘海安全区守卫（若刘海右侧空间不足或图标被刘海遮挡会安全中止防误拖，此时可点「展开隐藏分隔线」手动 `⌘ + 拖动` 到目标分隔线左侧后点击「刷新」同步状态）；关闭治理开关或退出应用立即移除占位分隔符，不再隐藏状态栏图标（实际可见数量仍受当前屏幕菜单栏及刘海右侧物理宽度限制）。 |
| **状态栏哨兵** | `MenuBarSentinelView` | 常驻 macOS 顶部菜单栏展示磁盘余量与暴增雷达动态；单实例唤醒主窗口，绝不重复多开。 |
| **权限与体验** | `FDAFloatingGuidePanel` / `SettingsView` | 置顶拖拽式完全磁盘访问（FDA）授权引导窗（授权后自动感应关闭）；浅色 / 深色 / 跟随系统；应用内秒切简体中文 / English。 |

---

## 2. 自动化测试与质量门禁矩阵

本地与当前 `main` 主线 CI（含 #509 新增的 `actionlint` 与真实文件哈希校验）使用以下质量门禁：

```bash
# 1. Swift 6 严格并发零警告编译
swift build -Xswiftc -warnings-as-errors -Xswiftc -strict-concurrency=complete

# 2. 在隔离 HOME 中运行全部单元测试（77 项，避免 SwiftPM 未设 XCTestConfigurationFilePath 时写入真实用户 Application Support 目录）
TMP_HOME="$(mktemp -d)"
HOME="${TMP_HOME}" CFFIXED_USER_HOME="${TMP_HOME}" swift test
rm -rf "${TMP_HOME}"

# 3. 运行发版打包与不可变发布门禁 Python 单元测试（当前 main 含 #509 共 13 项；v1.0.1 标签为 12 项）
python3 -m unittest discover -s scripts/release -p 'test_*.py' -v

# 4. 跨语言代码重复率棘轮门禁（阈值固定于 .jscpd.json，只降不升）
scripts/check_duplication.sh
```

### 测试套分布

- `SpaceGuardCoreTests`：硬编码 Denylist 边界与核心值类型测试。
- `SpaceGuardScannerTests`：高速目录扫描、空间释放六大分类/大文件/文件密集大目录及权限跳过覆盖提示测试。
- `SpaceGuardUninstallerTests`：三类应用目录发现、关联卸载产物与共享冲突锁定、孤儿残留（含 `~/.xxx`）与开发环境识别测试。
- `SpaceGuardAppTests`：
  - 清理安全回归：`SpaceReclaimCleanerTests`、`AppCompleteUninstallExecutorTests`、`LeftoverAndDevCleanupTests`（覆盖冻结清单防后建文件误删、父路径符号链接逃逸拦截、部分成功精确同步与身份漂移拦截）；
  - 持久化与监控回归：`LocalStatePersistenceTests`、`BurstRadarMonitorTests`、`GrowthRouteVisibilityTests`；
  - 壳层与国际化回归：`ShellTests`、`LiveFDACheckerTests`、`AppLastUsePresentationTests`（中英文零缺失、最小窗口与侧栏布局断言、多路由离屏挂载）。
- `scripts/release/test_*.py`：语义化版本解析、公证凭据日志/stderr/异常脱敏、workflow 上下文与 shell 注入静态检查、发布前真实文件 SHA-256 校验与不可变 Release 门禁测试。

---

## 3. 本地构建与正式发版指南

### 3.1 本地一键构建正式发行包（`.dmg` + `.zip` + `SHA256SUMS.txt`）

```bash
./scripts/build_release.sh --version 1.0.2 --output-dir "/private/tmp/SpaceGuard-Release-1.0.2"
```

脚本会从当前干净的 Git 提交导出离线快照，以 SwiftPM `native` Release 模式编译纯 `arm64` 成品 `SpaceGuard.app`（`CFBundleIdentifier = com.lorwy.spaceguard`），依次执行：
1. `plutil -lint`、`lipo -archs`、`codesign --verify --deep --strict`；
2. 解包副本离线运行 `scripts/acceptance_resource_probe.swift` 验证 684 条中英文词条零缺失；
3. 原生 `hdiutil` 生成带 `/Applications` 快捷方式的拖拽安装 `.dmg`（并通过 `hdiutil verify`）；
4. 生成 `SpaceGuard-<version>-arm64.zip`、`SHA256SUMS.txt`、`build-info.txt` 与中英双语 `RELEASE_NOTES.md`。

> 无 Apple Developer 证书时自动采用 `ad-hoc` 签名并在 Release 标题与正文显式标明 `Ad-hoc / Unnotarized`；当配置 `APPLE_SIGN_IDENTITY` 以及公证凭据（`APPLE_NOTARY_KEYCHAIN_PROFILE` 或 `APPLE_ID` + `APPLE_APP_SPECIFIC_PASSWORD` + `APPLE_TEAM_ID`）时自动执行 Developer ID 签名与 Apple 公证装订。

### 3.2 GitHub Actions 自动发版（`.github/workflows/release.yml`）

> 以下 step 级 `runner.temp` 路径修复、DMG+ZIP 完整产物校验与发布前真实文件 SHA-256 逐字节核验已由 **#509** 合入当前 `main`（`v1.0.1` 标签发布时早于 #509，不包含该次加固）。

- **自动触发**：将符合 SemVer 的标签（如 `v1.0.2`）推送到 `main` 上对应提交，自动在 `macos-15` 执行门禁、构建并发布 GitHub Release。
- **手动触发**：在 GitHub Actions 页面运行 `workflow_dispatch`，填写目标版本号、可选 `prerelease` / `draft` / `require_notarized`。
- **不可变制品门禁（`scripts/release/release_guard.py`，main 主线）**：
  - 发布前强制校验远端标签最终解引用 commit 与构建 SHA 一致、构建元数据 `VERSION`/`TAG`/`COMMIT` 一致、DMG+ZIP 完整交付集合齐全且全部待上传文件真实 SHA-256 与 `SHA256SUMS.txt` 逐字节一致；
  - 严禁使用 `--clobber` 覆写已发布的不同内容；仅在标签、资产集合与全部真实摘要完全一致时幂等跳过。

### 3.3 本机直接通过不可变门禁发布（备选）

当需要在本机 Apple Silicon 直接发布 GitHub Release 时，使用与 CI 完全相同的门禁命令：

```bash
MAIN_SHA="$(git rev-parse HEAD)"
OUT_DIR="/private/tmp/SpaceGuard-Release-v1.0.2"

./scripts/build_release.sh --version 1.0.2 --output-dir "${OUT_DIR}"
python3 scripts/release/release_guard.py publish \
  --tag v1.0.2 \
  --commit "${MAIN_SHA}" \
  --release-dir "${OUT_DIR}" \
  --repo .
```
