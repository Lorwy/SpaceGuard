#!/usr/bin/env python3
"""SpaceGuard 正式发行版离线打包与 Release Notes 生成引擎。

仅依赖 macOS 自带工具链（Swift 6、hdiutil、ditto、codesign、plutil、shasum）与 Python 标准库，
可在本地 Apple Silicon Mac 与 GitHub Actions macOS Runner 中保持完全一致的构建与校验行为。
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import platform
import plistlib
import re
import shutil
import subprocess
import sys
import tempfile
from dataclasses import dataclass
from pathlib import Path

SEMVER_PATTERN = re.compile(
    r"^v?(?P<core>(?:0|[1-9]\d*)\.(?:0|[1-9]\d*)\.(?:0|[1-9]\d*))"
    r"(?:-(?P<prerelease>[0-9A-Za-z.-]+))?$"
)
BUNDLE_ID_PATTERN = re.compile(r"^[A-Za-z0-9][A-Za-z0-9.-]{1,127}$")
RESOURCE_BUNDLE_NAME = "SpaceGuard_SpaceGuardApp.bundle"
DEFAULT_BUNDLE_ID = "com.lorwy.spaceguard"
MIN_MACOS_MAJOR = 14


@dataclass(frozen=True)
class ReleaseVersion:
    """解析后的语义化版本信息。"""

    tag: str
    display: str
    short_bundle_version: str
    is_prerelease: bool


def parse_release_version(raw: str) -> ReleaseVersion:
    """校验并规范化版本号（支持 1.0.0、v1.0.0、v1.0.0-beta.1）。"""
    trimmed = raw.strip()
    match = SEMVER_PATTERN.match(trimmed)
    if not match:
        raise ValueError(
            f"无效版本号 '{raw}'，请使用标准语义化版本（如 1.0.0、v1.0.0 或 v1.0.0-rc.1）。"
        )
    core = match.group("core")
    prerelease = match.group("prerelease")
    display = f"{core}-{prerelease}" if prerelease else core
    return ReleaseVersion(
        tag=f"v{display}",
        display=display,
        short_bundle_version=core,
        is_prerelease=prerelease is not None,
    )


def validate_bundle_id(bundle_id: str) -> str:
    """校验应用 CFBundleIdentifier 格式。"""
    cleaned = bundle_id.strip()
    if not BUNDLE_ID_PATTERN.match(cleaned) or ".." in cleaned:
        raise ValueError(f"无效的 CFBundleIdentifier：'{bundle_id}'")
    return cleaned


def extract_changelog_section(changelog_text: str, version: ReleaseVersion) -> str | None:
    """从 CHANGELOG.md 提取指定版本对应的变更说明正文。"""
    heading_re = re.compile(
        rf"^##\s+\[?v?{re.escape(version.display)}\]?(?:\s+-\s+.*)?\s*$"
    )
    lines = changelog_text.splitlines()
    start_idx: int | None = None
    for index, line in enumerate(lines):
        if heading_re.match(line.strip()):
            start_idx = index + 1
            break
    if start_idx is None:
        return None

    collected: list[str] = []
    for line in lines[start_idx:]:
        if line.startswith("## "):
            break
        collected.append(line)
    body = "\n".join(collected).strip()
    return body or None


SENSITIVE_FLAGS = frozenset({"--password", "-P", "-p", "--token"})


def sanitize_command(args: list[str], secret_values: tuple[str, ...] = ()) -> str:
    """将命令参数中的敏感标志值与显式凭据全部替换为脱敏占位符。"""
    sanitized: list[str] = []
    mask_next = False
    for token in args:
        if mask_next:
            sanitized.append("***")
            mask_next = False
            continue
        if token in SENSITIVE_FLAGS:
            sanitized.append(token)
            mask_next = True
            continue
        matched_flag = next(
            (flag for flag in SENSITIVE_FLAGS if token.startswith(f"{flag}=")),
            None,
        )
        if matched_flag is not None:
            sanitized.append(f"{matched_flag}=***")
            continue
        sanitized.append(redact_secrets(token, secret_values))
    return " ".join(sanitized)


def redact_secrets(text: str, secret_values: tuple[str, ...] = ()) -> str:
    """从日志文本或异常消息中彻底擦除任何已知凭据字面值。"""
    redacted = text
    for secret in secret_values:
        if secret:
            redacted = redacted.replace(secret, "***")
    return redacted


def release_title_for(version: ReleaseVersion, *, signing_mode: str, notarized: bool) -> str:
    """根据签名与公证状态生成清晰区分渠道的 Release 标题。"""
    if signing_mode == "developer-id" and notarized:
        return f"SpaceGuard {version.tag}"
    return f"SpaceGuard {version.tag} (Ad-hoc / Unnotarized)"


def render_release_notes(
    *,
    version: ReleaseVersion,
    commit: str,
    build_number: str,
    signing_mode: str,
    notarized: bool,
    checksums: list[tuple[str, str]],
    changelog_section: str | None,
) -> str:
    """组装中英双语 GitHub Release Notes，明确区分正式公证版与未公证试用版。"""
    short_sha = commit[:7]
    is_official_notarized = signing_mode == "developer-id" and notarized
    lines: list[str] = [
        f"# {release_title_for(version, signing_mode=signing_mode, notarized=notarized)}",
        "",
    ]
    if is_official_notarized:
        lines.extend([
            "> **Distribution Channel / 发行状态**: Signed with Apple Developer ID & Notarized by Apple（已通过 Apple Developer ID 正式签名与公证）。",
            "",
        ])
    else:
        lines.extend([
            "> [!WARNING]",
            "> **Unnotarized / Ad-hoc Preview Build · 未公证自签版本**  ",
            "> This release is signed ad-hoc without Apple Developer ID notarization (for personal evaluation / open-source testing). Follow the first-launch steps below if Gatekeeper prompts.  ",
            "> 本版本为开源自签（`ad-hoc`）构建，尚未经 Apple Developer ID 签名与公证，不等同于正式公证发行版；首次打开若遇系统拦截请按下方步骤放行。",
            "",
        ])
    if changelog_section:
        lines.extend([changelog_section, ""])
    else:
        lines.extend([
            "Native macOS disk space guardian for Apple Silicon (`macOS 14.0+`).",
            "",
            "原生 macOS 磁盘空间守卫（支持 Apple Silicon 与 `macOS 14.0+`）。",
            "",
        ])

    lines.extend([
        "---",
        "",
        "## Downloads & Verification / 下载与校验",
        "",
        "| File / 文件 | Purpose / 用途 | SHA-256 |",
        "| :--- | :--- | :--- |",
    ])
    for filename, digest in checksums:
        if filename.endswith(".dmg"):
            purpose = "Drag-to-Applications installer / 拖拽安装镜像（推荐）"
        elif filename.endswith(".zip"):
            purpose = "Portable `.app` archive / 便携压缩包"
        else:
            purpose = "Release artifact / 发行产物"
        lines.append(f"| `{filename}` | {purpose} | `{digest}` |")

    lines.extend([
        "",
        "```bash",
        "shasum -a 256 -c SHA256SUMS.txt",
        "```",
        "",
        "## Install Notes / 安装说明",
        "",
        "- **Requirements / 系统要求**: Apple Silicon (`arm64`), macOS 14.0 (Sonoma) or later.",
        f"- **Build Metadata / 构建信息**: Version `{version.display}` (Build `{build_number}`), Commit `{short_sha}`, Signing: `{signing_mode}`, Notarized: `{'yes' if notarized else 'no'}`.",
    ])

    if not is_official_notarized:
        lines.extend([
            "- **First Launch on macOS (Unnotarized / Ad-hoc Build) / 首次打开提示（未公证自签版本）**:",
            "  - Move `SpaceGuard.app` into `/Applications`.",
            "  - If macOS Gatekeeper blocks the first launch, either go to **System Settings → Privacy & Security → Open Anyway**, or run:",
            "  - 将 `SpaceGuard.app` 拖入 `/Applications` 后，若系统提示无法验证开发者，请在 **系统设置 → 隐私与安全性 → 仍要打开** 放行，或执行：",
            "  ```bash",
            "  xattr -cr /Applications/SpaceGuard.app",
            "  open /Applications/SpaceGuard.app",
            "  ```",
        ])

    lines.append("")
    return "\n".join(lines)


def sha256_file(path: Path) -> str:
    """计算文件 SHA-256 十六进制摘要。"""
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def run_cmd(
    args: list[str],
    *,
    cwd: Path | None = None,
    env: dict[str, str] | None = None,
    log_file: Path | None = None,
    capture: bool = False,
    redact_values: tuple[str, ...] = (),
) -> subprocess.CompletedProcess[str]:
    """统一执行子进程命令；对命令行、日志内容与异常消息全程执行凭据脱敏。"""
    safe_cmd = sanitize_command(args, redact_values)
    if log_file is not None:
        result = subprocess.run(
            args,
            cwd=cwd,
            env=env,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
            check=False,
        )
        safe_output = redact_secrets(result.stdout or "", redact_values)
        with log_file.open("a", encoding="utf-8") as log_handle:
            log_handle.write(f"\n$ {safe_cmd}\n")
            if safe_output:
                log_handle.write(safe_output)
                if not safe_output.endswith("\n"):
                    log_handle.write("\n")
            log_handle.flush()
        if result.returncode != 0:
            tail_lines = log_file.read_text(encoding="utf-8", errors="replace").splitlines()[-60:]
            safe_tail = redact_secrets("\n".join(tail_lines), redact_values)
            sys.stderr.write(safe_tail + "\n")
            raise RuntimeError(f"命令执行失败（退出码 {result.returncode}）：{safe_cmd}")
        return result

    result = subprocess.run(
        args,
        cwd=cwd,
        env=env,
        stdout=subprocess.PIPE if capture else None,
        stderr=subprocess.PIPE if capture else None,
        text=True,
        check=False,
    )
    if result.returncode != 0:
        detail = redact_secrets((result.stderr or result.stdout or "").strip(), redact_values)
        raise RuntimeError(
            f"命令执行失败（退出码 {result.returncode}）：{safe_cmd}\n{detail}"
        )
    return result


def ensure_macos_arm64_host() -> tuple[str, str, str]:
    """校验运行环境为 Apple Silicon macOS 14+ 与 Swift 6.x，并返回工具路径。"""
    if platform.system() != "Darwin" or platform.machine() != "arm64":
        raise RuntimeError("正式打包需要 Apple Silicon (arm64) macOS 环境。")
    macos_ver = run_cmd(["/usr/bin/sw_vers", "-productVersion"], capture=True).stdout.strip()
    major = int(macos_ver.split(".", 1)[0])
    if major < MIN_MACOS_MAJOR:
        raise RuntimeError(f"需要 macOS {MIN_MACOS_MAJOR}+，当前为 {macos_ver}。")

    swift = run_cmd(["/usr/bin/xcrun", "--find", "swift"], capture=True).stdout.strip()
    swiftc = run_cmd(["/usr/bin/xcrun", "--find", "swiftc"], capture=True).stdout.strip()
    sdk = run_cmd(["/usr/bin/xcrun", "--sdk", "macosx", "--show-sdk-path"], capture=True).stdout.strip()
    swift_ver = run_cmd([swift, "--version"], capture=True).stdout
    if "Swift version 6." not in swift_ver:
        raise RuntimeError(f"需要 Swift 6.x 工具链，当前输出：\n{swift_ver}")
    return swift, swiftc, sdk


def resolve_repo_commit(repo_root: Path, allow_dirty: bool) -> tuple[str, str]:
    """核验仓库状态并返回 (HEAD_SHA, commit_count)。"""
    if not allow_dirty:
        diff_res = subprocess.run(
            ["/usr/bin/git", "-C", str(repo_root), "diff", "--quiet", "HEAD", "--"],
            check=False,
        )
        if diff_res.returncode != 0:
            raise RuntimeError("检测到已跟踪文件存在未提交改动；请提交干净后再发版，或显式传入 --allow-dirty。")
    commit = run_cmd(
        ["/usr/bin/git", "-C", str(repo_root), "rev-parse", "--verify", "HEAD^{commit}"],
        capture=True,
    ).stdout.strip()
    if not re.fullmatch(r"[0-9a-f]{40}", commit):
        raise RuntimeError(f"无法解析合法 Git 提交 SHA：'{commit}'")
    count = run_cmd(
        ["/usr/bin/git", "-C", str(repo_root), "rev-list", "--count", "HEAD"],
        capture=True,
    ).stdout.strip()
    return commit, count


def assemble_app_bundle(
    *,
    swift_scratch: Path,
    bin_path: Path,
    app_bundle: Path,
    scratch: Path,
    version: ReleaseVersion,
    build_number: str,
    bundle_id: str,
    commit: str,
    log_file: Path,
) -> Path:
    """封装独立 SpaceGuard.app 并重写 Bundle.module 访问器以指向 Contents/Resources。"""
    original_resources = bin_path / RESOURCE_BUNDLE_NAME
    accessor = bin_path / "SpaceGuardApp.build/DerivedSources/resource_bundle_accessor.swift"
    manifest = swift_scratch / "release.yaml"
    has_localization = (
        (original_resources / "Localizable.xcstrings").is_file()
        or (
            (original_resources / "zh-Hans.lproj/Localizable.strings").is_file()
            and (original_resources / "en.lproj/Localizable.strings").is_file()
        )
    )
    if not (
        has_localization
        and (original_resources / "Info.plist").is_file()
        and accessor.is_file()
        and manifest.is_file()
    ):
        raise RuntimeError("SwiftPM 未产出预期资源包、资源访问器或 release.yaml，已中止打包。")
    if not accessor.resolve().is_relative_to(swift_scratch.resolve()):
        raise RuntimeError("衍生资源访问器路径超出隔离构建目录。")

    contents = app_bundle / "Contents"
    executable = contents / "MacOS/SpaceGuard"
    executable.parent.mkdir(parents=True, exist_ok=True)
    resources = contents / "Resources"
    resources.mkdir(parents=True, exist_ok=True)
    shutil.copytree(original_resources, resources / RESOURCE_BUNDLE_NAME)

    app_icon_src = original_resources / "AppIcon.icns"
    if app_icon_src.is_file():
        shutil.copy2(app_icon_src, resources / "AppIcon.icns")

    info_plist: dict[str, object] = {
        "CFBundleIdentifier": bundle_id,
        "CFBundleName": "SpaceGuard",
        "CFBundleDisplayName": "SpaceGuard",
        "CFBundleExecutable": "SpaceGuard",
        "CFBundleVersion": build_number,
        "CFBundleShortVersionString": version.short_bundle_version,
        "CFBundleInfoDictionaryVersion": "6.0",
        "CFBundlePackageType": "APPL",
        "LSMinimumSystemVersion": f"{MIN_MACOS_MAJOR}.0",
        "LSApplicationCategoryType": "public.app-category.utilities",
        "NSHighResolutionCapable": True,
        "NSHumanReadableCopyright": "Copyright © 2026 Lorwy. MIT License.",
        "SpaceGuardGitCommit": commit,
        "SpaceGuardReleaseVersion": version.display,
    }
    if (resources / "AppIcon.icns").is_file():
        info_plist["CFBundleIconFile"] = "AppIcon"
    with (contents / "Info.plist").open("wb") as handle:
        plistlib.dump(info_plist, handle)

    commands: list[list[str]] = []
    for line in manifest.read_text(encoding="utf-8").splitlines():
        if line.startswith("    args: ["):
            command = json.loads(line.split("args: ", 1)[1])
            if "-module-name" in command:
                mod_idx = command.index("-module-name")
                if mod_idx + 1 < len(command) and command[mod_idx + 1] == "SpaceGuardApp":
                    commands.append(command)

    compile_candidates = [cmd for cmd in commands if "-emit-dependencies" in cmd]
    link_candidates = [cmd for cmd in commands if "-emit-dependencies" not in cmd and "-o" in cmd]
    if len(compile_candidates) != 1 or len(link_candidates) != 1:
        raise RuntimeError("SwiftPM release.yaml 中 SpaceGuardApp 编译/链接指令结构异常。")
    compile_app = compile_candidates[0]
    link_app = list(link_candidates[0])

    expected_sources = (bin_path / "SpaceGuardApp.build/sources").read_text(encoding="utf-8")
    if str(accessor) not in expected_sources:
        raise RuntimeError("SwiftPM 编译源文件列表未包含衍生资源访问器。")
    output_idx = link_app.index("-o") + 1
    if Path(link_app[output_idx]) != bin_path / "SpaceGuardApp":
        raise RuntimeError("SwiftPM 链接目标路径与预期不符。")
    link_app[output_idx] = str(executable)

    standalone_accessor = f"""import Foundation

extension Foundation.Bundle {{
    static let module: Bundle = {{
        guard let url = Bundle.main.resourceURL,
              let bundle = Bundle(url: url.appendingPathComponent("{RESOURCE_BUNDLE_NAME}")) else {{
            Swift.fatalError("Bundled SpaceGuard resources are unavailable.")
        }}
        return bundle
    }}()
}}
"""
    accessor_copy = scratch / "resource_bundle_accessor.swift"
    accessor_copy.write_text(standalone_accessor, encoding="utf-8")
    original_accessor_bytes = accessor.read_bytes()
    try:
        accessor.write_text(standalone_accessor, encoding="utf-8")
        run_cmd(compile_app, log_file=log_file)
        run_cmd(link_app, log_file=log_file)
    finally:
        accessor.write_bytes(original_accessor_bytes)
    return accessor_copy


def verify_app_bundle(bundle: Path, expected_commit: str, expected_short_version: str, log_file: Path) -> None:
    """校验成品 .app 的 Info.plist、架构、提交标记与签名完整性。"""
    plist_path = bundle / "Contents/Info.plist"
    run_cmd(["/usr/bin/plutil", "-lint", str(plist_path)], log_file=log_file)
    archs = run_cmd(
        ["/usr/bin/lipo", "-archs", str(bundle / "Contents/MacOS/SpaceGuard")],
        capture=True,
    ).stdout.strip()
    if archs != "arm64":
        raise RuntimeError(f"成品二进制架构异常：期望 arm64，实际为 '{archs}'")

    with plist_path.open("rb") as handle:
        plist_data = plistlib.load(handle)
    if plist_data.get("SpaceGuardGitCommit") != expected_commit:
        raise RuntimeError("成品 Info.plist 提交 SHA 与当前仓库不一致。")
    if plist_data.get("CFBundleShortVersionString") != expected_short_version:
        raise RuntimeError("成品 Info.plist 短版本号与目标版本不一致。")

    run_cmd(["/usr/bin/codesign", "--verify", "--deep", "--strict", str(bundle)], log_file=log_file)


def build_notary_command(
    target: Path,
    *,
    env: dict[str, str] | None = None,
) -> tuple[list[str], tuple[str, ...]] | None:
    """构建 Apple Notary Service 公证命令与需要脱敏的凭据列表。

    优先使用已存入系统钥匙串的 `APPLE_NOTARY_KEYCHAIN_PROFILE`（命令行不携带密码），
    其次支持 Apple ID + App 专用密码，并返回需全程脱敏的敏感字面值。
    """
    source_env = os.environ if env is None else env
    profile = source_env.get("APPLE_NOTARY_KEYCHAIN_PROFILE", "").strip()
    apple_id = source_env.get("APPLE_ID", "").strip()
    app_password = source_env.get("APPLE_APP_SPECIFIC_PASSWORD", "").strip()
    team_id = source_env.get("APPLE_TEAM_ID", "").strip()

    if profile:
        return (
            [
                "/usr/bin/xcrun",
                "notarytool",
                "submit",
                str(target),
                "--keychain-profile",
                profile,
                "--wait",
            ],
            (),
        )
    if apple_id and app_password and team_id:
        return (
            [
                "/usr/bin/xcrun",
                "notarytool",
                "submit",
                str(target),
                "--apple-id",
                apple_id,
                "--password",
                app_password,
                "--team-id",
                team_id,
                "--wait",
            ],
            (app_password,),
        )
    return None


def notarize_artifact(target: Path, log_file: Path, *, env: dict[str, str] | None = None) -> bool:
    """按环境变量自动执行 Apple Notary Service 公证；未配置凭据则返回 False。"""
    built = build_notary_command(target, env=env)
    if built is None:
        return False
    cmd, secret_values = built
    run_cmd(cmd, log_file=log_file, redact_values=secret_values)
    return True


def create_dmg_installer(app_bundle: Path, dmg_path: Path, version: ReleaseVersion, scratch: Path, log_file: Path) -> None:
    """使用 macOS 原生 hdiutil 构建带 Applications 软链接的拖拽安装 DMG。"""
    dmg_root = scratch / "dmg-staging"
    dmg_root.mkdir(parents=True, exist_ok=True)
    staged_app = dmg_root / "SpaceGuard.app"
    run_cmd(["/usr/bin/ditto", str(app_bundle), str(staged_app)], log_file=log_file)
    os.symlink("/Applications", dmg_root / "Applications")

    run_cmd(
        [
            "/usr/bin/hdiutil",
            "create",
            "-volname",
            f"SpaceGuard {version.display}",
            "-srcfolder",
            str(dmg_root),
            "-ov",
            "-format",
            "UDZO",
            "-imagekey",
            "zlib-level=9",
            str(dmg_path),
        ],
        log_file=log_file,
    )
    run_cmd(["/usr/bin/hdiutil", "verify", str(dmg_path)], log_file=log_file)


def run_offline_resource_probe(
    *,
    unpacked_app: Path,
    accessor_copy: Path,
    source_root: Path,
    scratch: Path,
    swiftc: str,
    sdk: str,
    out_dir: Path,
) -> None:
    """在解包副本上执行无 GUI 离线资源探针，验证中英文本地化零缺失。"""
    probe_dir = scratch / "probe"
    probe_app = probe_dir / "SpaceGuard.app"
    probe_dir.mkdir(parents=True, exist_ok=True)
    run_cmd(["/usr/bin/ditto", str(unpacked_app), str(probe_app)])
    run_cmd(
        [
            swiftc,
            "-sdk",
            sdk,
            "-target",
            f"arm64-apple-macosx{MIN_MACOS_MAJOR}.0",
            "-warnings-as-errors",
            str(accessor_copy),
            str(source_root / "Sources/SpaceGuardApp/App/AppLocalization.swift"),
            str(source_root / "scripts/acceptance_resource_probe.swift"),
            "-o",
            str(probe_app / "Contents/MacOS/SpaceGuard"),
        ]
    )
    probe_result = run_cmd(
        [str(probe_app / "Contents/MacOS/SpaceGuard")],
        cwd=probe_dir,
        capture=True,
    )
    probe_log = out_dir / "resource-probe.log"
    probe_log.write_text(probe_result.stdout, encoding="utf-8")
    print(probe_result.stdout.strip())


def build_release(args: argparse.Namespace) -> int:
    """主入口：执行正式 Release 构建、校验、打包与 Release Notes 生成。"""
    version = parse_release_version(args.version)
    bundle_id = validate_bundle_id(args.bundle_id)
    script_path = Path(__file__).resolve()
    repo_root = Path(
        run_cmd(["/usr/bin/git", "-C", str(script_path.parent), "rev-parse", "--show-toplevel"], capture=True).stdout.strip()
    )
    commit, commit_count = resolve_repo_commit(repo_root, allow_dirty=args.allow_dirty)
    build_number = args.build_number or commit_count
    if not re.fullmatch(r"[1-9]\d*", build_number):
        raise RuntimeError(f"构建号 --build-number 必须为正整数，当前为 '{build_number}'")

    out_dir = Path(args.output_dir).expanduser().resolve()
    if out_dir.exists():
        if any(out_dir.iterdir()):
            raise RuntimeError(f"输出目录非空，拒绝覆盖：{out_dir}")
    else:
        out_dir.mkdir(parents=True, mode=0o755)

    changelog_path = repo_root / "CHANGELOG.md"
    changelog_section = (
        extract_changelog_section(changelog_path.read_text(encoding="utf-8"), version)
        if changelog_path.is_file()
        else None
    )

    if args.notes_only:
        notes = render_release_notes(
            version=version,
            commit=commit,
            build_number=build_number,
            signing_mode="ad-hoc",
            notarized=False,
            checksums=[],
            changelog_section=changelog_section,
        )
        (out_dir / "RELEASE_NOTES.md").write_text(notes, encoding="utf-8")
        print(f"Release Notes 已写入：{out_dir / 'RELEASE_NOTES.md'}")
        return 0

    swift, swiftc, sdk = ensure_macos_arm64_host()
    build_log = out_dir / "build.log"
    package_log = out_dir / "package.log"

    with tempfile.TemporaryDirectory(prefix="spaceguard-release-", dir=str(out_dir)) as tmp_name:
        scratch = Path(tmp_name)
        for sub in ("source", "home", "tmp", "cache", "config", "security", "stage", "unpacked"):
            (scratch / sub).mkdir(parents=True, exist_ok=True)

        source_root = scratch / "source"
        archive_proc = subprocess.Popen(
            ["/usr/bin/git", "-C", str(repo_root), "archive", "--format=tar", commit],
            stdout=subprocess.PIPE,
        )
        assert archive_proc.stdout is not None
        tar_res = subprocess.run(
            ["/usr/bin/tar", "-xf", "-", "-C", str(source_root)],
            stdin=archive_proc.stdout,
            check=False,
        )
        archive_proc.stdout.close()
        if archive_proc.wait() != 0 or tar_res.returncode != 0:
            raise RuntimeError("导出干净 Git 快照失败。")

        isolated_env = os.environ.copy()
        isolated_env.update({
            "HOME": str(scratch / "home"),
            "CFFIXED_USER_HOME": str(scratch / "home"),
            "TMPDIR": f"{scratch / 'tmp'}/",
            "CLANG_MODULE_CACHE_PATH": str(scratch / "cache/clang"),
            "GIT_OPTIONAL_LOCKS": "0",
        })

        swift_scratch = scratch / "build"
        spm_common = [
            "--package-path",
            str(source_root),
            "--scratch-path",
            str(swift_scratch),
            "--cache-path",
            str(scratch / "cache"),
            "--config-path",
            str(scratch / "config"),
            "--security-path",
            str(scratch / "security"),
            "--disable-automatic-resolution",
        ]
        manifest_json = run_cmd(
            [swift, "package", *spm_common, "dump-package"],
            env=isolated_env,
            capture=True,
        ).stdout
        manifest_obj = json.loads(manifest_json)
        if manifest_obj.get("dependencies") != []:
            raise RuntimeError("正式发版门禁要求保持零外部 SwiftPM 依赖。")

        release_build_args = [
            *spm_common,
            "--build-system",
            "native",
            "-c",
            "release",
            "--arch",
            "arm64",
            "-Xswiftc",
            "-warnings-as-errors",
        ]
        print(f"开始构建 SpaceGuard {version.tag} (build {build_number}, commit {commit[:7]}, arm64)...")
        run_cmd([swift, "build", *release_build_args], env=isolated_env, log_file=build_log)
        bin_path = Path(
            run_cmd(
                [swift, "build", *release_build_args, "--show-bin-path"],
                env=isolated_env,
                capture=True,
            ).stdout.strip()
        )

        app_bundle = scratch / "stage/SpaceGuard.app"
        accessor_copy = assemble_app_bundle(
            swift_scratch=swift_scratch,
            bin_path=bin_path,
            app_bundle=app_bundle,
            scratch=scratch,
            version=version,
            build_number=build_number,
            bundle_id=bundle_id,
            commit=commit,
            log_file=package_log,
        )

        dsym_dir = app_bundle / "Contents/MacOS/SpaceGuard.dSYM"
        if dsym_dir.is_dir():
            shutil.move(str(dsym_dir), str(out_dir / "SpaceGuard.dSYM"))

        run_cmd(["/usr/bin/strip", "-x", str(app_bundle / "Contents/MacOS/SpaceGuard")], log_file=package_log)

        sign_identity = os.environ.get("APPLE_SIGN_IDENTITY", "").strip()
        if sign_identity:
            signing_mode = "developer-id"
            run_cmd(
                [
                    "/usr/bin/codesign",
                    "--force",
                    "--options",
                    "runtime",
                    "--timestamp",
                    "--sign",
                    sign_identity,
                    str(app_bundle),
                ],
                log_file=package_log,
            )
        else:
            signing_mode = "ad-hoc"
            run_cmd(
                ["/usr/bin/codesign", "--force", "--sign", "-", str(app_bundle)],
                log_file=package_log,
            )

        verify_app_bundle(app_bundle, commit, version.short_bundle_version, package_log)

        notarized = False
        zip_name = f"SpaceGuard-{version.display}-arm64.zip"
        dmg_name = f"SpaceGuard-{version.display}-arm64.dmg"
        zip_stage = scratch / "stage" / zip_name

        if signing_mode == "developer-id" and not args.skip_notarize:
            notary_zip = scratch / "stage/notary-submit.zip"
            run_cmd(
                ["/usr/bin/ditto", "-c", "-k", "--sequesterRsrc", "--keepParent", str(app_bundle), str(notary_zip)],
                log_file=package_log,
            )
            if notarize_artifact(notary_zip, package_log):
                run_cmd(["/usr/bin/xcrun", "stapler", "staple", str(app_bundle)], log_file=package_log)
                verify_app_bundle(app_bundle, commit, version.short_bundle_version, package_log)
                notarized = True

        run_cmd(
            ["/usr/bin/ditto", "-c", "-k", "--sequesterRsrc", "--keepParent", str(app_bundle), str(zip_stage)],
            log_file=package_log,
        )
        run_cmd(["/usr/bin/ditto", "-x", "-k", str(zip_stage), str(scratch / "unpacked")], log_file=package_log)
        unpacked_app = scratch / "unpacked/SpaceGuard.app"
        verify_app_bundle(unpacked_app, commit, version.short_bundle_version, package_log)
        run_offline_resource_probe(
            unpacked_app=unpacked_app,
            accessor_copy=accessor_copy,
            source_root=source_root,
            scratch=scratch,
            swiftc=swiftc,
            sdk=sdk,
            out_dir=out_dir,
        )

        artifacts: list[Path] = []
        final_zip = out_dir / zip_name
        shutil.move(str(zip_stage), str(final_zip))
        artifacts.append(final_zip)

        if not args.skip_dmg:
            final_dmg = out_dir / dmg_name
            create_dmg_installer(app_bundle, final_dmg, version, scratch, package_log)
            if signing_mode == "developer-id":
                run_cmd(
                    ["/usr/bin/codesign", "--force", "--timestamp", "--sign", sign_identity, str(final_dmg)],
                    log_file=package_log,
                )
                if notarized:
                    notarize_artifact(final_dmg, package_log)
                    run_cmd(["/usr/bin/xcrun", "stapler", "staple", str(final_dmg)], log_file=package_log)
            artifacts.insert(0, final_dmg)

        shutil.move(str(app_bundle), str(out_dir / "SpaceGuard.app"))

    checksums = [(artifact.name, sha256_file(artifact)) for artifact in artifacts]
    (out_dir / "SHA256SUMS.txt").write_text(
        "".join(f"{digest}  {name}\n" for name, digest in checksums),
        encoding="utf-8",
    )
    release_title = release_title_for(version, signing_mode=signing_mode, notarized=notarized)
    (out_dir / "build-info.txt").write_text(
        "\n".join([
            f"VERSION={version.display}",
            f"TAG={version.tag}",
            f"BUILD_NUMBER={build_number}",
            f"BUNDLE_ID={bundle_id}",
            f"COMMIT={commit}",
            "ARCH=arm64",
            f"MACOS_MIN={MIN_MACOS_MAJOR}.0",
            f"SIGNING={signing_mode}",
            f"NOTARIZED={'yes' if notarized else 'no'}",
            f"CHANNEL={'official-notarized' if (signing_mode == 'developer-id' and notarized) else 'adhoc-unnotarized'}",
            f"RELEASE_TITLE={release_title}",
            "",
        ]),
        encoding="utf-8",
    )
    release_notes = render_release_notes(
        version=version,
        commit=commit,
        build_number=build_number,
        signing_mode=signing_mode,
        notarized=notarized,
        checksums=checksums,
        changelog_section=changelog_section,
    )
    (out_dir / "RELEASE_NOTES.md").write_text(release_notes, encoding="utf-8")

    print(f"SpaceGuard {version.tag} 正式发版产物构建完成：{out_dir}")
    for name, digest in checksums:
        print(f"  - {name} (sha256: {digest[:16]}...)")
    return 0


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        description="SpaceGuard Apple Silicon 正式发行版打包与 Release Notes 生成工具"
    )
    parser.add_argument("--version", required=True, help="语义化版本号，例如 1.0.0 或 v1.0.0")
    parser.add_argument("--output-dir", required=True, help="输出目录路径（须不存在或为空目录）")
    parser.add_argument("--build-number", default=None, help="CFBundleVersion 构建号（默认使用 Git 提交总数）")
    parser.add_argument("--bundle-id", default=DEFAULT_BUNDLE_ID, help=f"CFBundleIdentifier（默认 {DEFAULT_BUNDLE_ID}）")
    parser.add_argument("--allow-dirty", action="store_true", help="允许存在未提交改动（仅本地调试使用）")
    parser.add_argument("--skip-dmg", action="store_true", help="仅生成 .zip 压缩包，跳过 .dmg 制作")
    parser.add_argument("--skip-notarize", action="store_true", help="跳过 Apple 公证步骤")
    parser.add_argument("--notes-only", action="store_true", help="仅生成 RELEASE_NOTES.md，不执行构建")
    return parser


def main(argv: list[str] | None = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    try:
        return build_release(args)
    except Exception as exc:  # noqa: BLE001
        sys.stderr.write(f"[release] 构建失败：{exc}\n")
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
