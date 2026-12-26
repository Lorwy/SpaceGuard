<p align="center">
  <img src="docs/assets/SG_LOGO.jpeg" alt="SpaceGuard Logo" width="840" />
</p>

<h1 align="center">SpaceGuard · 空间守卫</h1>

<p align="center">
  <strong>轻量、克制、原生 Swift 6 打造的 macOS 空间守护、存量释放与彻底卸载工具</strong><br/>
  Apple Silicon (<code>arm64</code>) · macOS 14.0+ · Swift 6 Strict Concurrency · SwiftUI + AppKit · 简体中文 / English · 零第三方依赖
</p>

---

## 为什么做 SpaceGuard？

日常在 macOS 上开发与使用电脑，最常遇到四个痛点：
1. **磁盘莫名其妙被吃满**：缓存、日志、模型或构建产物在后台疯狂膨胀，等系统弹窗报警时早已不知从哪长出来的；
2. **拖进废纸篓卸不干净**：直接从 `/Applications` 删除应用后，`~/Library`、`~/.xxx` 隐藏目录与 `~/.config` 里留下一堆不知该不该删的孤儿文件；
3. **非标准目录与构建产物难打理**：放在 `~/Downloads`、自建目录的便携软件，以及 `/private/tmp`、`DerivedData`、`.build` 里的测试/编译 `.app` 散落各处；
4. **开发工具链与独立 CLI 分散难管**：通过 Homebrew 安装的包、手动放到 `/usr/local/bin` 或 `~/.local/bin` 的独立二进制（如手动安装的 `ffmpeg`），以及 Rust/Node/Python/Gradle/Ollama 等隐藏大目录缺乏统一视图。

**SpaceGuard** 坚持原生轻量、透明可控、安全优先——**不塞臃肿功能、不抢前台 CPU、零第三方依赖、全部清理均经安全核验后移入系统废纸篓**。

---

## 核心功能（v1.0）

### 1. 总览与顶部状态栏
- 实时读取启动盘容量、已用比例与剩余可用空间，低空间自动高亮提醒；
- 极简顶部状态栏菜单：一眼查看剩余空间与暴增雷达状态，点击「打开主窗口」单实例唤起已有窗口，绝不重复多开；
- 支持 **浅色（白天） / 深色（黑夜） / 跟随系统** 外观模式切换，右上角一键秒切。

### 2. 暴增目录雷达（默认根目录下沉 ≤ 5 层）
- 基于 Darwin `getattrlistbulk` + `FSEvents` 局部增量分支复扫，毫秒级定位正在异常增长的目录，并按最深根因目录去重，避免上层祖先链刷屏；
- 支持将暴增/增长目录一键标记为 **「已知」或「已删」**，自动下调低水位基线，后续再次增长时立刻复现告警；
- 扫描深度（1–8 层，默认 5 层）与暴增告警阈值（默认 100 MB）均可在设置页自由调整，超出深度的变化自动归并到最末层目录；
- **系统 CPU 负载感知与自动错峰**：直接读取 Mach 内核 `HOST_CPU_LOAD_INFO` 与热节流状态；当其他程序占用较高（全机 CPU ≥ 55%）或设备发热时自动推迟复扫，待回落至 < 45% 再于 Apple Silicon 能效核（`.background` QoS + `IOPOL_THROTTLE`）平滑复扫，不抢前台性能。

### 3. 存量空间释放（分类清理 · 大文件 · 直属文件密集大目录）
- **六大精细分类**：开发构建与包管理缓存（Xcode DerivedData/DeviceSupport/Archives、CocoaPods、SwiftPM、Homebrew、npm、Gradle、Cargo 等）、应用缓存、临时目录、应用日志、崩溃诊断报告、下载目录安装包，支持按类折叠展开；
- **单一大文件与文件密集大目录**：单次高速扫描同时定位超过阈值的大文件，以及“单个不大但直属零散普通文件合起来占比很高”的大目录；对含子目录或标准用户目录（桌面/下载/文稿等）严格仅清理确认快照中的直属普通文件，绝不误删子目录与扫描后新增文件；
- 扫描结果跨页保留并标注上次扫描时间，跨标签勾选自动去重计数。

### 4. 软件彻底卸载（三类清晰归属）
- **应用程序目录**：自动扫描 `/Applications`、`~/Applications`（含一级子目录）；
- **便携 / 其他**：通过原生 Spotlight `MDQuery` 全局检索 + 运行中进程，发现散落在任意自定义目录、下载目录或外接盘的独立 `.app`；
- **临时 / 构建产物**：单独归集 `/private/tmp`、`/var/folders`、`DerivedData`、`.build`、`Caskroom` 中的临时/编译 `.app`，方便放心清理（精准区分同 Bundle ID 旧版本与正在运行的自身，运行中自身受保护不可自删）；
- 选中任意应用即深度扫描其关联 `Caches`、`Logs`、`Preferences`、`Application Support`、`Containers`、`Group Containers`、`LaunchAgents`，支持一键优雅退出并连同本体与全部勾选缓存移入系统废纸篓。

### 5. 软件残留清理（含 `~/.xxx` 隐藏目录）
- 交叉比对全部已安装应用、运行中进程与 `~/.Trash` 废纸篓，专门揪出直接把 `.app` 拖进废纸篓后残留在 `~/Library`、`~/.xxx` 隐藏目录、`~/.config`、`~/.cache`、`~/.local/share`、`Group Containers` 中的孤儿文件；
- 按原软件归组并区分 **「高置信残留」**（如废纸篓发现同 Bundle ID 应用）与 **「疑似残留（需核对）」**，提供「隐藏目录 (`.xxx`)」快捷筛选与持久化忽略名单；
- 自动排除系统核心服务、`.ssh` / `.gnupg` 密钥配置、单文件 dotfiles 与开发工具链。

### 6. 开发环境与独立 CLI 管理
- **Homebrew 软件包**：直接只读扫描 `Cellar` 与 `Caskroom`（毫秒级，不拉起缓慢的 `brew list` 子进程），支持复制或一键执行固定参数 `brew uninstall`；
- **独立命令行工具（非 Brew）**：扫描 `/usr/local/bin`、`~/.local/bin`、`~/bin`、`~/.cargo/bin`、`~/go/bin` 及 `PATH` 非系统目录，自动去重 Homebrew 软链，清晰列出手动安装的独立二进制（如 `ffmpeg`）与 App 内置 CLI；
- **开发运行时与高体积缓存**：统一展示 Rustup/Cargo、NVM/FNM/Volta/npm/pnpm/Yarn/Bun/Deno、pyenv/Conda/pip/uv/pipx、Go、Gradle、Maven、CocoaPods、Flutter Pub、Java JDK、Android SDK、Playwright/Puppeteer、Ollama/LM Studio/HuggingFace、Xcode DerivedData/CoreSimulator。

### 7. 完全磁盘访问权限（FDA）丝滑引导
- 真实探测受 TCC 保护路径，未授权时自动呼出置顶悬浮引导窗，支持直接拖拽 SpaceGuard 图标进入「系统设置 → 隐私与安全性 → 完全磁盘访问权限」，授权后回到应用自动识别并关闭引导。

---

## 安全护栏

- **硬编码红线保护（`HardcodedDenylist`）**：永久拒绝触碰 `/System`、`/usr`、`/bin`、`/Library/Keychains`、`~/Library/Keychains`、`~/.ssh`、`~/.gnupg`、微信/企业微信聊天数据库、Apple Photos/Mail/Messages 等核心数据；
- **TOCTOU 实时复核**：所有移入废纸篓操作前重新 `lstat` 核验 `(volumeID, fileID)` 物理身份，拒绝符号链接（`O_NOFOLLOW`）与中途替换；
- **Apple TN3150 防云占位下载**：扫描全程关闭 iCloud / FileProvider 自动实体化，跳过 `SF_DATALESS` 云文件；
- **Swift 6 零强解包**：全仓生产代码禁用 `!`、`try!`、`as!`、`fatalError()`，严格开启 `-strict-concurrency=complete` 与 `-warnings-as-errors`；
- **本地离线、零遥测**：不上传任何文件清单或用户数据，无第三方依赖包。

---

## 模块架构

```text
SpaceGuard/
├── Package.swift                       # Swift 6.0 Package 清单（macOS 14+，零外部依赖）
├── Sources/
│   ├── SpaceGuardCore/                 # 公共契约模型、FileIdentity、HardcodedDenylist、SpaceGuardError
│   ├── SpaceGuardScanner/              # getattrlistbulk 低负载并发扫描、TN3150 防护、Mach CPU 错峰监测
│   ├── SpaceGuardUninstaller/          # 应用发现（标准/Spotlight/临时构建）、彻底卸载、孤儿残留、开发环境扫描
│   └── SpaceGuardApp/                  # SwiftUI + AppKit 主窗口、状态栏、浅色/深色主题与悬浮 FDA 引导
├── Tests/                              # 全隔离临时目录单元测试（严禁触碰真实用户文件）
└── scripts/
    ├── build_acceptance_app.sh         # 本地离线构建签名 arm64 Release SpaceGuard.app 与 ZIP
    └── check_duplication.sh            # 代码重复率门禁检查
```

---

## 本地构建与打包

### 环境要求
- Apple Silicon Mac (`arm64`)
- macOS 14.0 (Sonoma) 或更高版本
- Xcode 16+ / Swift 6.0+

### 编译与测试
```bash
# 严格并发模式编译
swift build -Xswiftc -warnings-as-errors -Xswiftc -strict-concurrency=complete

# 运行全部单元测试（完全在临时目录隔离执行）
swift test
```

### 打包独立 Release `.app`
```bash
./scripts/build_acceptance_app.sh --output-dir "/private/tmp/SpaceGuard-Release"
open /private/tmp/SpaceGuard-Release/SpaceGuard.app
```

> **提示**：脚本会使用本地临时 ad-hoc 签名打包 `arm64` Release 版 `SpaceGuard.app`。如需给其他 Mac 正式分发，可使用自己的 Apple Developer ID 进行签名与公证。

---

## 开源协议

本项目基于 [MIT License](./LICENSE) 开源，欢迎提交 Issue 与 Pull Request。
