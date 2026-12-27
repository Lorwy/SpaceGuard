# SpaceGuard — Swift 6 工程架构与安全契约

> **运行基线**：macOS 14.0+ (Sonoma) · Apple Silicon（`arm64` 原生）· Swift 6.0 Strict Concurrency · **零第三方依赖**
>
> **定位**：本文档与当前仓库真实源码 1:1 对齐，作为日常研发、安全审计与开源贡献的技术事实基准。

---

## 1. SwiftPM 分层架构与目录布局

项目采用 **3 个核心库 Target + 1 个 macOS 原生应用 Target** 的严格单向无环结构（全部声明于 [Package.swift](../Package.swift)），不引入任何外部 SwiftPM 依赖，仅使用 Apple 原生框架（`Foundation`、`SwiftUI`、`AppKit`、`Darwin`、`Combine`、`Observation`、`CoreServices`、`UniformTypeIdentifiers`、`os`）。

```text
SpaceGuard/
├── Package.swift                               # Swift 6.0 清单 (macOS 14+, 0 external dependencies)
├── Sources/
│   ├── SpaceGuardCore/                         # 基础值类型、FileIdentity、HardcodedDenylist、LocalizedMessage、错误域与权限状态
│   ├── SpaceGuardScanner/                      # 暴增雷达高速扫描 (getattrlistbulk)、存量空间释放扫描、TN3150 防云实体化、Mach CPU/热负载采样
│   ├── SpaceGuardUninstaller/                  # 应用目录/Spotlight/临时构建三类发现、关联残留扫描、废纸篓对照孤儿残留、Brew/CLI/运行时扫描
│   └── SpaceGuardApp/                          # SwiftUI + AppKit 原生应用（主窗口 6 页 + 状态栏哨兵 + 4 大安全清理执行器 + LZFSE 原子落盘 + .xcstrings）
├── Tests/
│   ├── SpaceGuardCoreTests/                    # Denylist 与核心类型单测
│   ├── SpaceGuardScannerTests/                 # 暴增目录扫描、空间释放扫描与覆盖边界单测
│   ├── SpaceGuardUninstallerTests/             # 应用图谱、卸载产物、孤儿残留与开发环境扫描单测
│   └── SpaceGuardAppTests/                     # 清理安全执行器、持久化重启恢复、暴增雷达对比与 UI 壳层冒烟单测
├── scripts/
│   ├── build_release.sh                        # 正式发行版离线打包入口 (.dmg + .zip + SHA256SUMS.txt + RELEASE_NOTES.md)
│   ├── build_acceptance_app.sh                 # 本地内部验收离线打包脚本
│   ├── acceptance_resource_probe.swift         # 无 GUI 离线资源包中英文零缺失探针
│   ├── check_duplication.sh                    # jscpd 跨语言代码重复率棘轮门禁
│   └── release/                                # package_release.py / release_guard.py 及对应 Python 离线回归单测
├── .github/workflows/                          # ci.yml (Swift 6 + actionlint，自 #509 起合入 main) 与 release.yml (自动构建与不可变发版)
└── docs/                                       # 工程文档与中英文界面截图资产
```

### 模块依赖拓扑（严格单向无环）

- `SpaceGuardCore`：底层公共契约，零业务依赖。
- `SpaceGuardScanner` → `SpaceGuardCore`
- `SpaceGuardUninstaller` → `SpaceGuardCore`, `SpaceGuardScanner`
- `SpaceGuardApp` → `SpaceGuardCore`, `SpaceGuardScanner`, `SpaceGuardUninstaller`

---

## 2. Swift 6 并发与生产安全规范

1. **Strict Concurrency 零警告**：
   - 全仓构建门禁使用 `swift build -Xswiftc -warnings-as-errors -Xswiftc -strict-concurrency=complete`。
   - 跨模块传递模型均实现 `Sendable`（并在需要持久化时实现 `Codable`）；UI 状态与会话控制器统一标注 `@MainActor @Observable`；耗时磁盘扫描与清理通过隔离的后台 `Task.detached` 执行，避免阻塞主线程。
2. **零强解包与零崩溃红线**：
   - 生产源码（`Sources/**`）严禁使用强制解包 `!`、`try!`、`as!`、`fatalError()`（单元测试 `Tests/**` 除外）。
   - 所有 POSIX / Darwin / Foundation 失败必须显式处理并转化为结构化 `SpaceGuardError` 或安全降级结果。
3. **洁净室与许可证合规**：
   - 本仓库采用 MIT 协议开源，严禁复制 `GPL` 项目源码进入仓库。

---

## 3. 核心数据契约与安全护栏

### 3.1 物理文件身份与不可删红线（`SpaceGuardCore`）

- **`FileIdentity`**：`volumeID: UInt64`（`st_dev`）+ `fileID: UInt64`（`st_ino`），用于硬链接去重、扫描期到清理期的 TOCTOU 身份复核以及卷身份一致性验证。
- **`HardcodedDenylist`**：编译期固化的永久禁碰名单，覆盖：
  - 系统根目录与系统区：`/`、`~`、`/System`、`/usr`、`/bin`、`/sbin`、`/Library` 核心目录、`/Applications` 本体等；
  - 敏感凭据与密钥：`~/Library/Keychains`、`/Library/Keychains`、`~/.ssh`、`~/.gnupg`、`~/.aws`、`~/.kube`；
  - AI 工具核心配置与用户资产：Claude / Codex 关键配置与项目目录、微信聊天数据库等。
  - 任何扫描器与清理执行器均在入口和执行前双重校验 `HardcodedDenylist`，无法被任何配置绕过。
- **`LocalizedMessage`**：底层引擎仅产出稳定语义 `key`、动态位置参数 `arguments` 与兜底文本 `fallback`，由应用层 `LocalizationController` 统一查表渲染，确保引擎层与多语言文案彻底解耦。

### 3.2 Apple TN3150 防云占位实体化（`DatalessPolicyGuard`）

- 所有扫描路径在进入文件系统遍历前调用 `DatalessPolicyGuard.withMaterializationDisabled` 禁用当前线程的 iCloud / FileProvider 隐式实体化，并显式识别跳过带 `SF_DATALESS` 标志的云端占位文件，绝不意外触发 iCloud 下载。

### 3.3 统一防逃逸与 TOCTOU 清理验证（`SafeTrashPathVerifier`）

所有清理执行器——`SpaceReclaimCleaner`、`AppCompleteUninstallExecutor`、`LocalLeftoverCleaner` 与 `DevEnvironmentRemover`——均遵循以下安全契约：

1. **只进系统废纸篓，绝不硬删**：全部清理均调用 `FileManager.default.trashItem(at:resultingItemURL:)`（除用户显式选择的固定参数 `brew uninstall` 外，绝不执行 `rm -rf`）。
2. **双层路径与父目录符号链接防逃逸**：
   - 先对词法路径做 `HardcodedDenylist` 检查；
   - 再以 `O_NOFOLLOW` 逐级或按父目录打开文件描述符，通过 `fcntl(fd, F_GETPATH, ...)` 获取内核真实解析路径并二次核验 `HardcodedDenylist`，防止父目录被切换为指向敏感路径的符号链接。
3. **TOCTOU 物理身份一致性复核**：
   - 使用 `fstatat(parentFD, name, &st, AT_SYMLINK_NOFOLLOW)` 读取目标实时元数据，与扫描阶段记录的 `FileIdentity(volumeID, fileID)` 比对；
   - 任何不匹配（如文件已被替换或类型变化）立即拦截跳过并回报失败，绝不误删。
4. **大目录冻结直属文件清单（`DirectFileSnapshot`）**：
   - 清理「直属文件密集大目录」时**永不整目录移动**，严格按扫描确认时冻结的 `directFiles` 清单逐项复核路径、父目录与 `FileIdentity` 后移入废纸篓，绝不误伤子目录或扫描后新写入的文件。
   - 单目录冻结清单上限为 **4,096 项**；超出上限时标记 `directFilesTruncated = true` 并在 UI 诚实提示，仅操作已冻结项。

---

## 4. 核心引擎设计要点

### 4.1 暴增目录雷达（`BurstVolumeScanner` + `BurstRadarMonitorSession`）

- **高速低内存遍历**：使用 Darwin `getattrlistbulk` 批量获取目录条目元数据，超出设定监控深度（默认 **5 层**，支持 **1–8 层**）后仅在栈上累加字节、不分配路径字符串；第 3 层及以下裁掉 `< 32 KiB` 的极小目录键，将常驻紧凑快照控制在极低内存占用。
- **局部增量复扫**：结合 `FSEvents` 捕获活跃写入分支（`VolumeRootSignals`），按祖先/后代去重归并脏分支（超 48 支自动逐级向上归并），仅重扫变化子树并同步祖先净变化；发生事件丢失或异常时安全回退整卷复扫。
- **最深根因去重**：对增长目录做祖先链解释归属去重，过滤被子目录完全解释的上层祖先噪声，同时保留父目录自身的独立直属增量。
- **已知 / 已删低水位棘轮（Low-Water Mark Ratchet）**：支持单目录标记「已知」或「已删」，同步吸收其对祖先链的贡献；当该目录后续体积缩小时自动下调水位，再度增长时立刻重新报警。
- **系统负载感知错峰（`SystemLoadMonitor`）**：直接读取 Mach 内核 `HOST_CPU_LOAD_INFO` 与 macOS 热状态；当整机 CPU **≥ 55%** 或出现热节流时自动推迟后台自动复扫，回落至 **< 45%** 后再以 `.background` QoS + `IOPOL_THROTTLE` 温和执行。

### 4.2 存量空间释放（`SpaceReclaimScanner` + `SpaceReclaimCleaner`）

- **单次低开销体检**：同时产出 6 大可折叠清理分类（开发构建与包管理缓存、应用缓存、临时目录、应用日志、崩溃诊断报告、下载安装包）、单一大文件排行与直属文件密集大目录（自动过滤仅含子目录的顶层壳目录）。
- **透明覆盖边界**：遍历设 450,000 条目与 24 层深度上限，完整记录 `wasTruncated`、`skippedDirectoryCount` 与 `hasTruncatedHeavyDirectories` 并在 UI 以温和信息条透明展示。
- **跨标签去重与诚实口径**：清理前自动去重跨分类与嵌套大文件的重叠勾选，明确区分「预计移入废纸篓大小」与实际物理释放空间；清理后按实际成功对象精确更新界面列表。

### 4.3 应用卸载、孤儿残留与开发环境（`SpaceGuardUninstaller`）

- **三类应用发现（`LocalInstalledAppCatalog`）**：
  1. 标准应用目录（`/Applications`、`~/Applications` 含一级子目录）；
  2. 便携 / 自定义位置（Spotlight `MDQuery` + 运行中进程）；
  3. 临时 / 构建产物（`/private/tmp`、`/var/folders`、`DerivedData`、`.build`、`Caskroom`），自动保护运行中的自身进程，检测同 Bundle ID 多副本或共享组容器时自动锁定共享数据。
- **孤儿残留（`LocalLeftoverScanner`）**：交叉比对本机全部应用、运行进程与 `~/.Trash`，扫描 `~/Library`、`~/.xxx` 隐藏目录、`~/.config`、`~/.cache`、`~/.local/share` 与 `Group Containers`，区分高置信残留与需核对项。
- **开发环境与独立 CLI（`DevEnvironmentScanner`）**：直读 Homebrew `Cellar`/`Caskroom`（无需拉起慢速 `brew list`）、扫描非 Brew 独立 CLI（去重 Brew 软链），并汇总主流语言运行时、构建缓存与本地 AI 模型目录；扫描阶段记录 `FileIdentity`，清理非 Brew 目标前强制复核身份。

---

## 5. 本地状态持久化契约（`LocalStatePersistence`）

- **落盘位置**：`~/Library/Application Support/SpaceGuard/State/`（新建目录时设为 `0700`、新写入文件设为 `0600`；不强行重写已存在目录权限），并已在 `BurstVolumeScanner.collectPrivateExclusions` 中排除，避免自身落盘触发暴增雷达。
- **保存范围与历史边界**：
  - 暴增雷达仅保留**原始基线快照、最新一次快照、已确认低水位字典与最近最多 100 条告警记录**，并非全量时间序列历史；
  - 空间释放仅保留**最近一次扫描快照供打开页面时快速查看历史结果**，旧快照条目在执行实际清理前需重新核对或重新扫描确认。
- **格式与原子替换尝试**：
  - 使用 Apple 原生 `Codable` + `JSONEncoder` + **LZFSE 压缩**（无第三方库），独立存放 `burst-radar-state.v1.lzfse` 与 `space-reclaim-state.v1.lzfse`。
  - 写入在后台串行队列（`.utility`）通过 `O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC` 写临时文件并调用 `fsync`（未断言其返回值）与 `rename` 尝试原子替换；应用退出（`applicationShouldTerminate`）前同步落盘。
  - 读取时拒绝符号链接与非普通文件，在读取前限制压缩文件 ≤ 16 MiB、解压后执行 ≤ 64 MiB 大小检查并校验 `schemaVersion`；文件损坏时静默降级返回 `nil`。
- **测试目录隔离说明**：`LocalStatePersistence` 默认通过 `XCTestConfigurationFilePath` 环境变量切换为内存替身，但 SwiftPM `swift test` 未必设置该变量；需要确保零副作用不写入宿主用户目录时，请使用隔离 `HOME` 与 `CFFIXED_USER_HOME` 运行测试（详见 [03-features-and-release-guide.md](./03-features-and-release-guide.md)）。
- **偏好持久化**：语言偏好、浅色/深色外观、暴增雷达层级与阈值、残留忽略名单分别托管于独立可注入协议的 `UserDefaults` 存储。

---

## 6. 国际化与资源打包契约（`AppLocalization`）

- 应用全部可见文本统一托管于 `Sources/SpaceGuardApp/Resources/Localizable.xcstrings`（当前完整覆盖 `zh-Hans` 与 `en`，684 词条零缺失）。
- `AppLocalization` 支持双格式加载：既兼容 Xcode 编译后的 `*.lproj/Localizable.strings`，也兼容 SwiftPM 保留的原始 `.xcstrings` JSON，彻底消除不同构建环境的资源读取差异。
- `scripts/acceptance_resource_probe.swift` 在离线打包产物上执行无 GUI 探针，验证解包后的 `SpaceGuard.app` 真实 `Bundle.module` 路径与中英文零缺失。
