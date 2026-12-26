# Changelog

All notable changes to **SpaceGuard** are documented in this file.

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
