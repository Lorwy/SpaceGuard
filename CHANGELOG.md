# Changelog

All notable changes to **SpaceGuard** are documented in this file.

## [v1.0.3] - 2026-12-29

### What's New / 更新内容

- **Menu Bar Three-Section Governance & Notch-Safe Auto-Arrange (顶部状态栏三分区治理与刘海安全区自动移动)** (#520)
  - Added a dedicated **Menu Bar Manager (状态栏治理)** page and a compact toggle arrow beside the SpaceGuard Sentinel icon, organizing menu bar items into **Always Visible (常显)**, **Hidden (折叠)**, and **Always Hidden (彻底隐藏)** sections while hidden apps keep running uninterrupted in the background.
  - Defaults to **disabled** so no unconfigured icons are hidden automatically; disabling governance or quitting SpaceGuard immediately removes placeholder dividers (actual visible count remains subject to menu bar / notch width).
  - Supports zero-permission manual `⌘ + drag` across dividers out of the box, plus optional Accessibility-powered auto-move guarded by `NSScreen.auxiliaryTopRightArea` notch-safe bounds, serialized cancellation barriers, pre-drag `windowID` & live separator verification, user-takeover immediate abort, and unconfirmed-release safety lock.
  - Filters out secondary-display mirrors, off-screen/transparent ghost windows, and same-process overlapping helper windows; uses stable app-level rule keys with independent rule / actual-section / visibility states.
- **Git Worktree Governance & Periodic Guardian (Git Worktree 自动发现、双平台核验、安全清理与三端定期守护)** (#519)
  - Added a **Git Worktree** management view alongside Dev Tools (`DevEnvironmentManagerPage`) that discovers worktrees across authorized developer and AI agent roots, deduplicates shared `.git` storage accounting, and inspects branch status, dirty state, unique commits, and active processes.
  - Added read-only GitHub + GitLab PR/MR merge verification, recursive evidence-hash and live active-process rechecks, Trash-only cleanup of selected worktrees and their exact `.git/worktrees/<adminName>` administrative metadata (without repository-wide `git worktree prune`), optional safe local `branch -d` (off by default, never deleting remote branches), plus gentle reminders across Overview, Burst Radar, and Menu Bar Sentinel.
- **App Leftovers Wrapper Compatibility & Coverage UX Hardening (软件残留清理 Wrapper 应用包兼容与覆盖校验加固)** (#518)
  - Supported non-standard wrapper `.app` bundles with physical-identity node stamps and evidence-integrity verification, decoupled wrapper-bundle warnings from blocking standard leftover cleanup, and unified bilingual coverage notices.

## [v1.0.2] - 2026-12-27

### What's New / 更新内容

- **Full-Coverage Space Reclaim Index, Resumable Scans & Auto-Batched Cleanup (空间释放全量索引、断点续扫与 4096 项分批流式清理)** (#514)
  - Removed the 450,000-entry traversal cap, depth cap, and default Top-N ranking truncation for Space Reclaim while defaulting to the user's Home folder (with optional custom folder/volume selection) and continuing to exclude `~/Library`, `/Library`, `/System`, `/private/var/vm`, `/opt`, `/usr`, `/Applications`, and other user accounts from generic Large File / Heavy Folder scans.
  - Added a local SQLite index (`reclaim-index.sqlite`) supporting 100-item paginated browsing, cross-page localized category search and selection, incremental FSEvents invalidation, pause/resume across interruptions, and automatic 4,096-item batched Trash cleanup over the frozen confirmation plan.
- **Burst Radar Anti-Starvation CPU Backoff & Thermal Protection (暴增雷达 CPU 错峰阈值调优与防饿死兜底机制)** (#512)
  - Raised Burst Radar background rescan CPU backoff thresholds from **55% / 45%** to **75% / 65%** (keeping a 10% hysteresis band) and added a bounded anti-starvation guarantee (**max 6 consecutive deferrals or 90 seconds**) so sustained moderate/high CPU no longer starves scans indefinitely.
  - Separated `.critical` thermal protection (stays paused until cooled) and full-volume 180s cooldown state from the 90s CPU deferral window.
- **Comprehensive Cleanup & Engine Security Hardening (全量安全审计 P0/P1/P2 修复)** (#511)
  - **App Uninstaller**: Prevented prefix collisions with sibling installed apps, narrowed default preselection to exact Bundle ID caches/logs only, and aborted associated-artifact cleanup immediately if moving the primary `.app` fails.
  - **Space Reclaim**: Required complete scan-time file size + nanosecond `mtime` evidence before moving regular files, marked restored historical snapshots read-only until rescanned, unified cross-view frozen-path planning with physical-identity byte deduplication (including hard-link composite `(path, FileIdentity)` UI sync), and explicitly invalidated legacy `v1` snapshots.
  - **App Leftovers & Dev Environments**: Propagated installed-app catalog coverage gaps to disable auto-selection and block leftover removal when coverage is incomplete or an app becomes active mid-batch; narrowed Gradle/Maven targets to `~/.gradle/caches` and `~/.m2/repository`; added non-blocking pipe draining with timeout for `brew` subprocesses.
  - **Scanner Hygiene**: Fixed incremental Burst Radar upward drift on pruned `< 32 KiB` deep directories, surfaced incomplete directory measurement metadata, and restored thread-level `IOPOL_THROTTLE` disk I/O policy on exit.
- **Release Pipeline & Documentation Alignment (发版门禁加固与文档收敛对齐)** (#509, #510)
  - Fixed `release.yml` step-level `runner.temp` context usage, added `actionlint`, `test_pr_device_gate.py`, and `check_duplication.sh` to CI, enforced real-file SHA-256 and complete DMG+ZIP verification in `release_guard.py`, retired legacy planning docs/scripts, and aligned READMEs and architecture docs with the current codebase.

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
