<div align="center">

<img src="docs/assets/SG_LOGO.jpeg" alt="SpaceGuard Banner" width="840" />

# SpaceGuard

**The Native macOS Disk Space Guardian for the AI Agent Era**

Lightweight · Zero Dependencies · Real-Time Burst Radar · Stock Space Reclaim · Clean App & Dev Toolchain Removal

[![Release](https://img.shields.io/github/v/release/Lorwy/SpaceGuard?color=0F998F)](https://github.com/Lorwy/SpaceGuard/releases/latest)
[![Platform](https://img.shields.io/badge/macOS-14.0%2B%20(Apple%20Silicon)-0F998F?logo=apple&logoColor=white)](https://www.apple.com/macos/)
[![Swift](https://img.shields.io/badge/Swift-6.0%20Strict%20Concurrency-F05138?logo=swift&logoColor=white)](https://swift.org/)
[![Dependencies](https://img.shields.io/badge/Dependencies-Zero-2E9E6E)](#safety-first-architecture)
[![Languages](https://img.shields.io/badge/i18n-English%20%7C%20%E7%AE%80%E4%BD%93%E4%B8%AD%E6%96%87-247FE0)](#contributing--license)
[![License](https://img.shields.io/badge/License-MIT-64748B)](LICENSE)

**English** | [简体中文](README.zh-CN.md)

[Why SpaceGuard?](#why-spaceguard-in-the-ai-agent-era) · [Screenshots](#screenshots) · [Core Features](#core-features) · [Safety](#safety-first-architecture) · [Download](#download--install) · [Build & Run](#build--run)

</div>

---

## Why SpaceGuard in the AI Agent Era?

If you use **AI coding agents** (Claude Code, Codex, Cursor, Antigravity, MCP servers) or run local models on a Mac, your SSD is quietly under siege every single day:

* **Agents install and cache things behind your back** — `brew`, `uv`, `pip`, `npm/pnpm`, `cargo`, `gradle`, headless Playwright browsers, gigabytes of Ollama / HuggingFace weights, and hidden `~/.xxx` caches pile up while you are just shipping code.
* **Build outputs and temporary `.app` bundles sprawl silently** — `/private/tmp`, `DerivedData`, `.build`, and stray artifacts balloon until macOS suddenly flashes *"Your startup disk is almost full"*, leaving you guessing what grew and where.
* **Dragging apps to Trash never cleans up** — orphaned folders in `~/Library`, `~/.config`, and `~/.xxx` accumulate with no clear way to know what is safe to remove.
* **Most disk cleaners are bloated, opaque, or aggressive** — they eat background CPU, ask for subscriptions, or risk wiping critical files.

**SpaceGuard** is the calm, native guardian your Mac actually needs: built from scratch in **Swift 6** with **zero third-party dependencies**, it catches sudden disk bloat the moment it happens, exposes every hidden cache and agent-installed toolchain, and moves verified clutter safely to the macOS Trash.

---

## Screenshots

### 1. Overview — Disk Health & Live Radar at a Glance
Monitor startup disk capacity, live burst status, and Full Disk Access state in one clean dashboard, with one-click Light / Dark theme switching.

<p align="center">
  <img src="docs/assets/screenshots/en/01-overview.jpg" alt="SpaceGuard Overview" width="840" />
</p>

### 2. Burst Radar — Catch Silent Disk Bloat in Real Time
Pinpoint rapidly growing directories rolled up to your configured depth (default 5 levels), deduplicated to the deepest root cause, with one-click **Known / Deleted** low-water marking.

<p align="center">
  <img src="docs/assets/screenshots/en/02-burst-radar.jpg" alt="SpaceGuard Burst Radar" width="840" />
</p>

### 3. Space Reclaim — Categorized Cleanup, Large Files & File-Heavy Folders
Audit 6 collapsible reclaim categories (build caches, app caches, temp files, logs, crash reports, installers), large files, and folders packed with loose direct files—with persistent scan snapshots across tab switches.

<p align="center">
  <img src="docs/assets/screenshots/en/03-space-reclaim.jpg" alt="SpaceGuard Space Reclaim" width="840" />
</p>

### 4. App Uninstaller — Standard, Portable & Temp/Build Apps
Discover apps across `/Applications`, Spotlight-indexed custom folders, and `/private/tmp` or `DerivedData` build outputs, then remove the app bundle together with all associated caches and support data.

<p align="center">
  <img src="docs/assets/screenshots/en/04-app-uninstaller.jpg" alt="SpaceGuard App Uninstaller" width="840" />
</p>

### 5. App Leftovers — Hunt Down Orphaned `~/Library` & `~/.xxx` Folders
Cross-reference installed apps, running processes, and `~/.Trash` to surface leftover app folders with confidence grading, collapsible groups, and a persistent ignore list.

<p align="center">
  <img src="docs/assets/screenshots/en/05-app-leftovers.jpg" alt="SpaceGuard App Leftovers" width="840" />
</p>

### 6. Dev Tools & CLI Environments — Tame Every Agent-Installed Toolchain
Inspect Homebrew packages, non-Brew standalone CLIs (e.g. manually placed `ffmpeg`), and heavy runtimes or local AI model caches in one unified view.

<p align="center">
  <img src="docs/assets/screenshots/en/06-dev-tools.jpg" alt="SpaceGuard Dev Environments and CLI Tools" width="840" />
</p>

### 7. Menu Bar Sentinel — Always There, Never in the Way
Check free space and active Burst Radar alerts directly from the macOS menu bar and focus the single main window without spawning duplicate windows.

<p align="center">
  <img src="docs/assets/screenshots/en/07-menubar-popover.jpg" alt="SpaceGuard Menu Bar Popover" width="840" />
</p>

---

## Core Features

### 1. Burst Radar (Real-Time Growth Detection + CPU Load Backoff)
* **Native Darwin Speed**: Combines `getattrlistbulk` and `FSEvents` incremental branch rescans to pinpoint growing directories in milliseconds.
* **Root-Cause Deduplication**: Automatically suppresses redundant parent-chain noise (`/Users`, `/Users/<you>`, etc.) while still surfacing independent direct growth in parent folders.
* **Known / Deleted Acknowledgment & Persistent Baselines**: Mark expected or cleaned directories to hide them immediately and lower their watermark—SpaceGuard alerts you again the moment they start growing anew. The original baseline, latest snapshot, acknowledgments, and up to 100 recent alerts attempt atomic `LZFSE` persistence in `~/Library/Application Support/SpaceGuard/State/` (falling back safely if disk read/write fails), with a one-click **Rebuild Baseline** button whenever you want a fresh starting point.
* **Zero Foreground Interference**: Samples Mach `HOST_CPU_LOAD_INFO` and macOS thermal states directly. Auto-rescans defer when system CPU hits **≥ 55%** or thermal pressure rises, and resume smoothly below **45%** on Apple Silicon efficiency cores (`.background` QoS + `IOPOL_THROTTLE`).

### 2. Space Reclaim (Stock Cleanup Without Guesswork)
* **6 Collapsible Categories**: Build & Package Caches (Xcode `DerivedData` / `DeviceSupport` / `Archives`, CocoaPods, SwiftPM, Homebrew, npm, Gradle, Cargo, Hugging Face, Ollama), App Caches, Temporary Files, Application Logs, Crash & Diagnostic Reports, and Downloaded Installers.
* **Large Files & Direct-File Heavy Folders**: A single low-footprint traversal finds both oversized individual files and folders where loose direct files dominate total size (ignoring hollow parent shells).
* **Honest Reporting & Historical Snapshot Restore**: Deduplicates overlapping selections across tabs, distinguishes bytes moved to Trash from emptied disk space, surfaces scan caps or restricted-directory counts calmly, keeps results across tab switches, and attempts local persistence to restore the last historical snapshot with timestamp for quick review after restart (re-verify or rescan before cleaning; degrades safely if persistence fails).

### 3. App Uninstaller (3 Clear Locations)
| Category | How It Discovers Apps | Typical Targets |
| :--- | :--- | :--- |
| **Applications** | Direct scan of `/Applications` & `~/Applications` (including first-level subfolders) | Standard macOS apps |
| **Portable & Custom** | Native Spotlight `MDQuery` + running processes | Standalone `.app` bundles in `~/Downloads`, custom directories, or external drives |
| **Temp & Build Outputs** | Isolates `/private/tmp`, `/var/folders`, `DerivedData`, `.build`, `Caskroom` | Test builds and old compiled copies (protects the running SpaceGuard process itself) |

* Deeply scans `Caches`, `Logs`, `Preferences`, `Application Support`, `Containers`, `Group Containers`, and `LaunchAgents`, automatically locking shared data when duplicate copies or shared App Groups exist.

### 4. App Leftovers (Including `~/.xxx` Hidden Directories)
* Cross-checks installed apps, active processes, and `~/.Trash` to catch remnants left in `~/Library`, `~/.xxx`, `~/.config`, `~/.cache`, `~/.local/share`, and `Group Containers`.
* Separates **High Confidence** leftovers (e.g. matching deleted app found in Trash) from **Review Needed** entries, with a dedicated `Hidden (.xxx)` filter, collapsible groups, and persistent ignore list.

### 5. Dev Environments & Standalone CLI Manager
* **Homebrew Formulae & Casks**: Direct read-only inspection of `Cellar` and `Caskroom` (instant, no slow `brew list` subprocess), with one-click copy or fixed-argument `brew uninstall`.
* **Standalone CLIs (Non-Brew)**: Scans `/usr/local/bin`, `~/.local/bin`, `~/bin`, `~/.cargo/bin`, `~/go/bin`, and custom `PATH` directories while deduplicating Homebrew symlinks.
* **Runtimes, Caches & AI Model Hubs**: Unified visibility into Rustup/Cargo, NVM/FNM/Volta/npm/pnpm/Yarn/Bun/Deno, pyenv/Conda/pip/uv/pipx, Go, Java JDK, Gradle, Maven, CocoaPods, Flutter Pub, Xcode `DerivedData` / `CoreSimulator`, Android SDK, Playwright/Puppeteer, Ollama, LM Studio, and Hugging Face.

### 6. Polished Native Experience
* **Bilingual Out of the Box**: Full **English** and **Simplified Chinese** support backed by Apple's standard `Localizable.xcstrings` String Catalog, switchable instantly without restarting.
* **Light / Dark / Follow System**: Adaptive surface hierarchy and custom capsule controls tuned for both light and dark modes.
* **Interactive Full Disk Access Guide**: Floating drag-and-drop onboarding panel lets you drag the SpaceGuard icon straight into **System Settings → Privacy & Security → Full Disk Access**, auto-detecting permission as soon as it is granted.

---

## Safety-First Architecture

* **Hardcoded Denylist (`HardcodedDenylist`)**: Permanently blocks `/System`, `/usr`, `/bin`, Keychains, `~/.ssh`, `~/.gnupg`, `~/.aws`, `~/.kube`, AI agent credentials/configs (Claude / Codex), and WeChat chat databases.
* **Frozen Manifests & Parent-Path Anti-Escape Verification**: Every Trash action validates both the lexical path and the kernel-resolved real parent path (`fcntl(F_GETPATH)`), checks `fstatat(AT_SYMLINK_NOFOLLOW)` and `(volumeID, fileID)` identity, and for heavy folders only moves individual direct files frozen at confirmation time—never touching subfolders or newly written files.
* **Trash-Only Cleanup**: Nothing is permanently `rm -rf`'d; every verified item moves to the macOS Trash.
* **Apple TN3150 Compliant**: Disables iCloud/FileProvider materialization during scans and skips `SF_DATALESS` cloud placeholders so cloud files are never accidentally downloaded.
* **100% Local & Zero Telemetry**: Built in pure Swift 6 with zero external packages; your filesystem metadata never leaves your Mac.

---

## Download & Install

Grab the latest Apple Silicon `.dmg` or `.zip` from [GitHub Releases](https://github.com/Lorwy/SpaceGuard/releases/latest), open the `.dmg`, and drag **SpaceGuard.app** into `/Applications`.

> **First launch tip (unsigned / ad-hoc builds)**: If macOS Gatekeeper warns about an unverified developer, go to **System Settings → Privacy & Security → Open Anyway**, or run:
> ```bash
> xattr -cr /Applications/SpaceGuard.app
> open /Applications/SpaceGuard.app
> ```

---

## Build & Run

### Requirements
* Apple Silicon Mac (`arm64`)
* macOS 14.0 (Sonoma) or later
* Xcode 16+ / Swift 6.0+

### Clone, Build & Test
```bash
git clone https://github.com/Lorwy/SpaceGuard.git
cd SpaceGuard

# Build with Swift 6 strict concurrency
swift build -Xswiftc -warnings-as-errors -Xswiftc -strict-concurrency=complete

# Run the full unit test suite with an isolated HOME (avoids writing to real user Application Support under SwiftPM)
TMP_HOME="$(mktemp -d)"
HOME="${TMP_HOME}" CFFIXED_USER_HOME="${TMP_HOME}" swift test
rm -rf "${TMP_HOME}"
```

### Package a Standalone Release (`.dmg` + `.zip` + `SHA256SUMS.txt`)
```bash
./scripts/build_release.sh --version 1.0.0 --output-dir "/private/tmp/SpaceGuard-Release-1.0.0"
open /private/tmp/SpaceGuard-Release-1.0.0/SpaceGuard.app
```

> **Note**: `./scripts/build_release.sh` produces an ad-hoc signed `arm64` Release bundle, `.dmg` installer, `.zip` archive, and `SHA256SUMS.txt` out of the box. When `APPLE_SIGN_IDENTITY` (and optional notarization credentials) are set—either locally or via GitHub Actions Secrets on tag push (`v*.*.*`)—it automatically signs and notarizes the release.

---

## Permissions & Privacy

To inspect `~/Library`, `~/.Trash`, sandbox containers, and hidden dot-directories, SpaceGuard asks for macOS **Full Disk Access (FDA)**.

* If permission is not yet granted, SpaceGuard pops up a floating drag-to-authorize guide to finish setup in seconds.
* Without FDA, SpaceGuard still works cleanly on non-TCC-protected directories and clearly flags any restricted areas instead of failing silently.

---

## Contributing & License

Issues, toolchain path suggestions, new language translations (by adding a locale to `Sources/SpaceGuardApp/Resources/Localizable.xcstrings`), and Pull Requests are very welcome! For architecture details and release docs, see [docs/README.md](docs/README.md).

Released under the [MIT License](LICENSE).
