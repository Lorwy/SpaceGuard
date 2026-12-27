<div align="center">

<img src="docs/assets/SG_LOGO.jpeg" alt="SpaceGuard 横幅 Logo" width="840" />

# SpaceGuard · 空间守卫

**AI Agent 时代的原生 macOS 磁盘空间守卫**

原生轻量 · 零第三方依赖 · 暴增目录实时雷达 · 存量空间释放 · 彻底卸载与开发环境管家

[![Release](https://img.shields.io/github/v/release/Lorwy/SpaceGuard?color=0F998F)](https://github.com/Lorwy/SpaceGuard/releases/latest)
[![Platform](https://img.shields.io/badge/macOS-14.0%2B%20(Apple%20Silicon)-0F998F?logo=apple&logoColor=white)](https://www.apple.com/macos/)
[![Swift](https://img.shields.io/badge/Swift-6.0%20Strict%20Concurrency-F05138?logo=swift&logoColor=white)](https://swift.org/)
[![Dependencies](https://img.shields.io/badge/Dependencies-Zero-2E9E6E)](#安全架构与护栏)
[![Languages](https://img.shields.io/badge/i18n-English%20%7C%20%E7%AE%80%E4%BD%93%E4%B8%AD%E6%96%87-247FE0)](#参与贡献与开源协议)
[![License](https://img.shields.io/badge/License-MIT-64748B)](LICENSE)

[English](README.md) | **简体中文**

[为什么需要 SpaceGuard](#为什么-ai-时代你迫切需要-spaceguard) · [界面预览](#界面预览) · [核心能力](#核心能力) · [安全护栏](#安全架构与护栏) · [下载安装](#下载与安装) · [构建与运行](#本地构建与打包)

</div>

---

## 为什么 AI 时代你迫切需要 SpaceGuard？

在各种 **AI Coding Agent**（Claude Code、Codex、Cursor、Antigravity、各类 MCP 工具）和本地大模型成为标配的今天，你的 Mac 硬盘每天都在后台承受看不见的“偷袭”：

* **各路 Agent 在你背后随手装工具、狂写缓存** — 它们为了完成一次任务，随时会执行 `brew`、`uv`、`pip`、`npm/pnpm`、`cargo`、`gradle`，下载数 GB 的 Playwright 浏览器内核、拉取 Ollama / HuggingFace 模型权重，在 `~/.cache`、`~/.xxx` 里塞满隐藏目录——**任务跑完了，你的 512 GB / 1 TB 硬盘却在不知不觉中迅速飘红。**
* **构建产物与临时 `.app` 四处蔓延** — `/private/tmp`、`DerivedData`、`.build` 与各类临时目录悄悄膨胀，等系统弹出“启动磁盘几乎已满”时，根本不知道到底是谁吃掉了空间。
* **拖进废纸篓卸不干净** — 从 `/Applications` 删除应用后，`~/Library`、`~/.config` 与 `~/.xxx` 里留下一堆孤儿残留，想删又不敢删。
* **传统清理软件笨重、不透明还爱抢 CPU** — 塞满冗余“全家桶”功能、后台高占用，甚至存在激进误删风险。

**SpaceGuard（空间守卫）** 就是为这个时代而生的原生守护者：纯 **Swift 6** 打造、**零第三方依赖**，第一时间抓出偷吃空间的暴增目录，把存量垃圾、隐藏残留与 Agent 装出的工具链全部摊在阳光下，安全核验后移入系统废纸篓。

---

## 界面预览

### 1. 空间总览 — 磁盘余量与雷达状态一眼掌握
实时展示启动盘容量、已用比例、暴增雷达摘要与完全磁盘访问权限状态，右上角一键切换白天 / 黑夜模式。

<p align="center">
  <img src="docs/assets/screenshots/zh/01-overview.jpg" alt="SpaceGuard 空间总览" width="840" />
</p>

### 2. 暴增雷达 — 谁在偷吃硬盘，实时抓现行
毫秒级捕捉异常膨胀目录，自动归并至设定层数（默认 5 层）并按最深根因去重，支持一键标记 **「已知 / 已删」** 刷新水位。

<p align="center">
  <img src="docs/assets/screenshots/zh/02-burst-radar.jpg" alt="SpaceGuard 暴增雷达" width="840" />
</p>

### 3. 空间释放 — 六大分类清理、单一大文件与文件密集大目录
全面梳理存量构建缓存、应用缓存、临时目录、日志、崩溃报告、下载安装包、大文件与直属零散文件密集的大目录；支持分类折叠展开与切页缓存结果。

<p align="center">
  <img src="docs/assets/screenshots/zh/03-space-reclaim.jpg" alt="SpaceGuard 空间释放" width="840" />
</p>

### 4. 软件卸载 — 应用程序、便携软件与临时/构建产物一网打尽
统一发现 `/Applications`、Spotlight 全局便携应用以及 `/private/tmp` / `DerivedData` 编译产物，选中即穿透扫描全部关联缓存与配置，一键优雅退出并彻底移入废纸篓。

<p align="center">
  <img src="docs/assets/screenshots/zh/04-app-uninstaller.jpg" alt="SpaceGuard 软件卸载" width="840" />
</p>

### 5. 软件残留清理 — 精准揪出 `~/Library` 与 `~/.xxx` 孤儿目录
交叉比对已安装应用、运行进程与 `~/.Trash`，对残留按原软件归组与置信度分级，支持折叠展开、隐藏目录筛选与忽略名单。

<p align="center">
  <img src="docs/assets/screenshots/zh/05-app-leftovers.jpg" alt="SpaceGuard 软件残留清理" width="840" />
</p>

### 6. 开发环境与命令行工具 — Agent 装过的所有工具链一目了然
集中管理 Homebrew 软件包、非 Brew 独立 CLI（如手动安装的 `ffmpeg`）以及常见语言运行时与本地 AI 模型目录。

<p align="center">
  <img src="docs/assets/screenshots/zh/06-dev-tools.jpg" alt="SpaceGuard 开发环境与命令行工具" width="840" />
</p>

### 7. 状态栏哨兵 — 常驻顶部、轻盈无打扰
随时在菜单栏查看剩余可用空间与暴增雷达实时动态，点击「打开主窗口」单实例唤起，绝不重复多开。

<p align="center">
  <img src="docs/assets/screenshots/zh/07-menubar-popover.jpg" alt="SpaceGuard 状态栏弹窗" width="840" />
</p>

---

## 核心能力

### 1. 暴增雷达（实时增量监测 + CPU 负载感知错峰）
* **底层原生高速**：基于 Darwin `getattrlistbulk` + `FSEvents` 局部增量分支复扫，毫秒级定位正在膨胀的目录。
* **最深根因去重**：自动消除 `/Users`、`/Users/<用户名>` 等上层祖先链刷屏，精准直指真正增长的目录，同时保留父目录自身独立直属增量。
* **已知 / 已删低水位标记与跨重启持久化基线**：确认过的目录一键标为「已知」或「已删」，立刻移出榜单并刷新低水位基线，后续再度暴增第一时间重新告警；原始基线、最新快照、已确认标记与最近最多 100 条告警记录通过原生 `LZFSE` 尝试原子落盘保存在 `~/Library/Application Support/SpaceGuard/State/`（落盘或读取失败时安全降级），重启后自动延续原基线，控制栏也随时支持一键 **「重建基线」**。
* **绝不抢占前台算力**：直接读取 Mach 内核 `HOST_CPU_LOAD_INFO` 与热节流状态；全机 CPU **≥ 55%** 或设备发热时自动错峰推迟复扫，回落至 **< 45%** 后再调度到 Apple Silicon 能效核（`.background` QoS + `IOPOL_THROTTLE`）平滑执行。

### 2. 空间释放（存量体检，看得清、删得稳）
* **六大可折叠分类**：开发构建与包管理缓存（Xcode `DerivedData` / `DeviceSupport` / `Archives`、CocoaPods、SwiftPM、Homebrew、npm、Gradle、Cargo、Hugging Face、Ollama）、应用缓存、临时目录、应用日志、崩溃诊断报告、下载目录安装包。
* **单一大文件与直属文件密集大目录**：单次低开销遍历同时挖掘超阈值大文件，以及“单文件不大、但直属零散普通文件合起来占比极高”的大目录（自动过滤只装子目录的顶层壳目录）。
* **透明统计与历史快照恢复**：跨标签勾选自动去重，诚实区分“移入废纸篓大小”与实际清倒后释放量，温和提示遍历边界与受限目录；扫描结果与上次扫描时间跨切页保留，并尝试原生落盘以便重启后恢复上次历史快照供快速查看（清理前需重新核对或重新扫描确认；落盘失败时静默降级）。

### 3. 软件彻底卸载（三类清晰归属）
| 分类 | 发现范围与机制 | 典型场景 |
| :--- | :--- | :--- |
| **应用程序目录** | 直接扫描 `/Applications` 与 `~/Applications`（含一级子目录） | 常规安装的 macOS 应用 |
| **便携 / 其他位置** | 原生 Spotlight `MDQuery` 全局检索 + 运行中进程识别 | 放在 `~/Downloads`、自定义目录或外接盘的独立 `.app` |
| **临时 / 构建产物** | 归集 `/private/tmp`、`/var/folders`、`DerivedData`、`.build`、`Caskroom` | 测试包、编译产物（精准区分同 Bundle ID 旧副本，同时保护运行中的自身） |

* 深度扫描 `Caches`、`Logs`、`Preferences`、`Application Support`、`Containers`、`Group Containers` 与 `LaunchAgents`；检测到同 Bundle ID 多副本或共享组容器时自动锁定共享数据，避免误伤。

### 4. 软件残留清理（覆盖 `~/.xxx` 隐藏目录）
* 交叉比对本机全部已安装应用、运行进程与 `~/.Trash`，揪出直接拖入废纸篓后遗留在 `~/Library`、`~/.xxx`、`~/.config`、`~/.cache`、`~/.local/share` 与 `Group Containers` 中的孤儿文件。
* 明确区分 **「高置信残留」**（如废纸篓存在同标识已删应用）与 **「疑似残留（需核对）」**，内置「隐藏目录 (`.xxx`)」筛选、分组折叠展开与持久化忽略名单。

### 5. 开发环境与独立 CLI 统一管理
* **Homebrew 软件包**：直接只读解析 `Cellar` 与 `Caskroom`（毫秒级，不拉起缓慢的 `brew list` 子进程），支持一键复制或执行固定参数 `brew uninstall`。
* **独立 CLI（非 Brew）**：扫描 `/usr/local/bin`、`~/.local/bin`、`~/bin`、`~/.cargo/bin`、`~/go/bin` 及自定义 `PATH` 目录，自动去重 Homebrew 软链，清晰列出手动安装的独立工具（如 `ffmpeg`）与 App 内置 CLI。
* **开发运行时与 AI 模型大户全景**：一站式查看 Rustup/Cargo、NVM/FNM/Volta/npm/pnpm/Yarn/Bun/Deno、pyenv/Conda/pip/uv/pipx、Go、Java JDK、Gradle、Maven、CocoaPods、Flutter Pub、Xcode `DerivedData`/`CoreSimulator`、Android SDK、Playwright/Puppeteer、Ollama、LM Studio 与 Hugging Face。

### 6. 原生精致体验
* **原生中英双语**：基于 Apple 标准 String Catalog（`Localizable.xcstrings`），应用内秒切「跟随系统 / 简体中文 / English」，开源社区可轻松扩展新语言。
* **浅色 / 深色 / 跟随系统**：全应用统一清透圆角卡片与渐变胶囊按钮体系，白天与暗黑模式独立精调。
* **拖拽式完全磁盘访问引导**：未授权时浮出置顶引导窗，像原生大厂应用一样直接把 SpaceGuard 图标拖入系统设置列表，授权后自动感应关闭。

---

## 安全架构与护栏

* **硬编码安全红线（`HardcodedDenylist`）**：永久禁止触碰 `/System`、`/usr`、`/bin`、系统与用户钥匙串、`~/.ssh`、`~/.gnupg`、`~/.aws`、`~/.kube`、Claude / Codex 核心配置与凭证、微信聊天数据库等核心资产。
* **冻结确认清单 + 父路径防逃逸 + TOCTOU 复核**：每次移入废纸篓前均校验词法路径与内核真实父路径（`fcntl(F_GETPATH)`），执行 `fstatat(AT_SYMLINK_NOFOLLOW)` 与 `(volumeID, fileID)` 物理身份比对；大目录严格只按用户确认时冻结的直属文件清单逐项移除，绝不误删子目录或扫描后新增的文件。
* **只进废纸篓，绝不硬删**：所有清理均移入 macOS 系统废纸篓，随时可反悔找回。
* **遵守 Apple TN3150**：扫描全程禁用云占位实体化并跳过 `SF_DATALESS` 文件，绝不触发 iCloud 下载。
* **100% 本地离线 · 零第三方依赖 · 零遥测**：纯 Swift 6 严格并发构建，所有分析均在本机完成，绝不上传任何目录结构或个人数据。

---

## 下载与安装

前往 [GitHub Releases](https://github.com/Lorwy/SpaceGuard/releases/latest) 下载最新的 Apple Silicon `.dmg` 安装镜像或 `.zip` 压缩包，双击 `.dmg` 将 **SpaceGuard.app** 拖入 `/Applications` 即可使用。

> **首次打开提示（未公证签名版本）**：若 macOS 提示“无法验证开发者”，请前往 **系统设置 → 隐私与安全性 → 仍要打开** 放行，或执行：
> ```bash
> xattr -cr /Applications/SpaceGuard.app
> open /Applications/SpaceGuard.app
> ```

---

## 本地构建与打包

### 环境要求
* Apple Silicon Mac（`arm64`）
* macOS 14.0（Sonoma）或更高版本
* Xcode 16+ / Swift 6.0+

### 克隆、编译与测试
```bash
git clone https://github.com/Lorwy/SpaceGuard.git
cd SpaceGuard

# Swift 6 严格并发零警告编译
swift build -Xswiftc -warnings-as-errors -Xswiftc -strict-concurrency=complete

# 在隔离 HOME 目录中运行全量单元测试（避免 SwiftPM 未设 XCTestConfigurationFilePath 时写入本机用户目录）
TMP_HOME="$(mktemp -d)"
HOME="${TMP_HOME}" CFFIXED_USER_HOME="${TMP_HOME}" swift test
rm -rf "${TMP_HOME}"
```

### 打包正式发行版（`.dmg` + `.zip` + `SHA256SUMS.txt`）
```bash
./scripts/build_release.sh --version 1.0.0 --output-dir "/private/tmp/SpaceGuard-Release-1.0.0"
open /private/tmp/SpaceGuard-Release-1.0.0/SpaceGuard.app
```

> **提示**：`./scripts/build_release.sh` 开箱即用，自动生成 `arm64` Release `SpaceGuard.app`、拖拽安装 `.dmg`、`.zip` 与 `SHA256SUMS.txt`；本地配置 `APPLE_SIGN_IDENTITY`（及公证凭据）或推送 `v*.*.*` 标签触发 GitHub Actions 时，若存在开发者证书 Secrets 则自动完成签名与 Apple 公证。

---

## 权限与隐私说明

为了扫描 `~/Library`、`~/.Trash`、应用沙盒容器与隐藏目录，SpaceGuard 需要获取 macOS 的 **完全磁盘访问权限（Full Disk Access）**。

* 未授权时，应用会自动弹出置顶拖拽引导窗，几秒即可完成授权。
* 若暂不授权，你依然可以正常查看基础磁盘容量与常规目录，受限目录也会透明提示而非静默遗漏。

---

## 参与贡献与开源协议

欢迎提交 Issue 反馈问题、补充更多 AI / 开发工具链目录规则、在 `Sources/SpaceGuardApp/Resources/Localizable.xcstrings` 中贡献新语言翻译，或直接发起 Pull Request！更多架构契约与发版说明见 [docs/README.md](docs/README.md)。

本项目基于 [MIT License](LICENSE) 开源。
