# Changelog

All notable changes to **SpaceGuard** are documented in this file.

## [v1.0.1] - 2026-12-27

### What's New / 更新内容

- **Local State Persistence Across Restarts (本地状态 LZFSE 原子落盘与跨重启恢复)** (#508)
  - **Burst Radar (暴增雷达)**: Attempts atomic `0600` LZFSE persistence of baseline snapshot, latest snapshot, **Known / Deleted** low-water acknowledgments, up to 100 recent alerts, and monitoring state in `~/Library/Application Support/SpaceGuard/State/`. Restarting keeps the original baseline intact and resumes delta tracking; added a permanent **Rebuild Baseline (重建基线)** button in the Burst Radar control bar.
  - **Space Reclaim (空间释放)**: Persists the latest scan snapshot (including scan timestamp, frozen direct-file manifests, threshold preset, and collapsed category states) so reopening SpaceGuard restores the historical scan view for quick review (re-verify or rescan before cleaning).
  - Excludes `~/Library/Application Support/SpaceGuard` from Burst Radar scanning so SpaceGuard's own state writes never trigger false alerts.
- **Sidebar Brand Layout Fix (侧栏默认与最小宽度优化，防止品牌标题换行)** (#506)
  - Widened the sidebar column (`min: 216, ideal: 224, max: 260`) and locked the `SpaceGuard` brand header and `1.0` badge to single-line layout.
- **Calmer Space Reclaim Coverage Notice (空间释放扫描边界提示温和化优化)** (#507)
  - Switched non-permission scan safety caps (450k item cap / 4,096 direct-file batch cap) from an amber warning triangle to a calm info banner (`info.circle.fill`) explaining the scan boundary caps and reminding users to review listed items before cleaning.

## [v1.0.0] - 2026-12-27

### Highlights / 核心亮点

- **Burst Radar (暴增雷达)**
  - Real-time disk growth monitoring powered by `getattrlistbulk` + `FSEvents` incremental branch rescans, rolled up to configurable depth (default 5 levels) with deepest root-cause deduplication.
  - One-click **Known / Deleted** low-water marking and Mach CPU / thermal load-aware backoff (defers auto-rescans when CPU ≥ 55%, resumes below 45% on efficiency cores).
- **Space Reclaim (空间释放)**
  - Audits 6 collapsible reclaim categories (Build & Package Caches, App Caches, Temporary Files, Application Logs, Crash Reports, Installers), Large Files, and Direct-File Heavy Folders.
  - Persistent scan snapshots across tab switches with background completion, cross-tab selection deduplication, honest Trash-byte reporting, and scan truncation/restricted-directory coverage notices.
- **App Uninstaller (软件彻底卸载)**
  - Discovers apps across `/Applications`, Spotlight portable/custom locations, and `/private/tmp` or `DerivedData` build outputs, cleanly removing associated caches, logs, preferences, containers, and launch agents while protecting running self-processes and shared data.
- **App Leftovers (软件残留清理)**
  - Cross-references installed apps, running processes, and `~/.Trash` to surface orphaned `~/Library`, `~/.config`, and `~/.xxx` dot-directories with confidence grading, collapsible groups, and persistent ignore lists.
- **Dev Environments & CLI Manager (开发环境与独立 CLI 管家)**
  - Instant read-only Homebrew `Cellar`/`Caskroom` inspection, standalone non-Brew CLI discovery, and unified visibility into language runtimes, build caches, and local AI model directories (Ollama, LM Studio, Hugging Face).
- **Safety-First Architecture (安全护栏)**
  - Hardcoded denylist (`HardcodedDenylist`), Trash-only cleanup, Apple TN3150 cloud-placeholder protection, frozen direct-file manifests, `fcntl(F_GETPATH)` parent-path anti-escape checks, and `fstatat` + `(volumeID, fileID)` identity verification.
- **Native Experience (原生精致体验)**
  - Pure Swift 6 strict concurrency, zero third-party dependencies, bilingual English / Simplified Chinese (`Localizable.xcstrings`), Light / Dark / System themes, interactive Full Disk Access drag-to-authorize panel, and single-instance Menu Bar Sentinel.
