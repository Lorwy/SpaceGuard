#!/usr/bin/env python3
"""SpaceGuard 发版安全门禁与不可变制品发布守护脚本。

负责：
1. 从环境变量解析与校验发版参数，杜绝在 GitHub Actions shell 中直接插值外部输入；
2. 强制校验目标标签解引用后的最终 commit 与当前构建 SHA 一致；
3. 校验发行渠道策略（正式签名公证 vs 未公证试用）；
4. 强制执行不可变制品契约：已存在 Release 仅在校验和与资产完全一致时幂等跳过，
   默认严禁任何不同内容覆盖已发布版本（完全不使用 `--clobber`）。
"""

from __future__ import annotations

import argparse
import json
import os
import re
import subprocess
import sys
import tempfile
from dataclasses import dataclass
from pathlib import Path

from package_release import parse_release_version, sha256_file

SHA40_PATTERN = re.compile(r"^[0-9a-f]{40}$")
SHA256_LINE_PATTERN = re.compile(r"^([0-9a-f]{64})\s+\*?(.+?)\s*$")


@dataclass(frozen=True)
class ResolvedInputs:
    version: str
    tag: str
    prerelease: bool
    draft: bool
    require_notarized: bool


@dataclass(frozen=True)
class PublishDecision:
    action: str  # "create" | "skip_identical"
    reason: str


def parse_bool_env(raw: str | None, *, default: bool = False) -> bool:
    if raw is None or not raw.strip():
        return default
    lowered = raw.strip().lower()
    if lowered in {"true", "1", "yes"}:
        return True
    if lowered in {"false", "0", "no"}:
        return False
    raise ValueError(f"无效布尔值：'{raw}'")


def resolve_workflow_inputs(env: dict[str, str]) -> ResolvedInputs:
    """从环境变量解析并严格校验发版输入，禁止 shell 表达式拼接。"""
    event_name = env.get("GITHUB_EVENT_NAME", "").strip()
    if event_name == "workflow_dispatch":
        raw_version = env.get("INPUT_VERSION", "")
        force_prerelease = parse_bool_env(env.get("INPUT_PRERELEASE"), default=False)
        draft = parse_bool_env(env.get("INPUT_DRAFT"), default=False)
        require_notarized = parse_bool_env(env.get("INPUT_REQUIRE_NOTARIZED"), default=False)
    else:
        raw_version = env.get("GITHUB_REF_NAME", "")
        force_prerelease = False
        draft = False
        require_notarized = parse_bool_env(env.get("REQUIRE_NOTARIZED"), default=False)

    parsed = parse_release_version(raw_version)
    return ResolvedInputs(
        version=parsed.display,
        tag=parsed.tag,
        prerelease=force_prerelease or parsed.is_prerelease,
        draft=draft,
        require_notarized=require_notarized,
    )


def parse_sha256sums(text: str) -> dict[str, str]:
    """解析标准 SHA256SUMS.txt 文本为 {filename: sha256}。"""
    result: dict[str, str] = {}
    for line in text.splitlines():
        stripped = line.strip()
        if not stripped:
            continue
        match = SHA256_LINE_PATTERN.match(stripped)
        if not match:
            raise ValueError(f"无法解析 SHA256SUMS 行：'{line}'")
        digest, filename = match.group(1), match.group(2)
        if filename in result:
            raise ValueError(f"SHA256SUMS 包含重复文件名：'{filename}'")
        result[filename] = digest
    if not result:
        raise ValueError("SHA256SUMS 内容为空。")
    return result


def parse_build_info(text: str) -> dict[str, str]:
    """解析 build-info.txt 的 KEY=VALUE 清单。"""
    info: dict[str, str] = {}
    for line in text.splitlines():
        if "=" in line:
            key, value = line.split("=", 1)
            info[key.strip()] = value.strip()
    return info


def verify_tag_commit_match(
    *,
    tag: str,
    build_sha: str,
    resolved_tag_commit: str | None,
) -> bool:
    """校验标签最终 commit 与构建 SHA 是否一致。

    返回 True 表示标签已存在且一致，False 表示标签尚不存在；
    若标签存在但指向不同 commit，直接抛出 ValueError 阻断发布。
    """
    normalized_build = build_sha.strip().lower()
    if not SHA40_PATTERN.match(normalized_build):
        raise ValueError(f"构建提交 SHA 非法：'{build_sha}'")
    if resolved_tag_commit is None:
        return False
    normalized_tag_commit = resolved_tag_commit.strip().lower()
    if not SHA40_PATTERN.match(normalized_tag_commit):
        raise ValueError(f"标签 {tag} 解析到的提交 SHA 非法：'{resolved_tag_commit}'")
    if normalized_tag_commit != normalized_build:
        raise ValueError(
            f"不可变发布门禁拦截：标签 {tag} 已指向提交 {normalized_tag_commit}，"
            f"与当前构建提交 {normalized_build} 不一致，拒绝写入或覆盖 Release。"
        )
    return True


def verify_channel_policy(build_info: dict[str, str], *, require_notarized: bool) -> tuple[str, str]:
    """校验签名/公证渠道策略并返回 (channel, release_title)。"""
    channel = build_info.get("CHANNEL", "adhoc-unnotarized")
    signing = build_info.get("SIGNING", "ad-hoc")
    notarized = build_info.get("NOTARIZED", "no")
    release_title = build_info.get("RELEASE_TITLE", "").strip()
    if not release_title:
        tag = build_info.get("TAG", "v0.0.0")
        release_title = f"SpaceGuard {tag}" if channel == "official-notarized" else f"SpaceGuard {tag} (Ad-hoc / Unnotarized)"

    if require_notarized and not (signing == "developer-id" and notarized == "yes"):
        raise ValueError(
            f"当前要求发布正式签名公证版本，但实际产物为 signing={signing}, notarized={notarized}，已中止发布。"
        )
    return channel, release_title


def _require_regular_file(path: Path, label: str) -> None:
    """确认路径存在、非符号链接且为普通文件。"""
    if path.is_symlink():
        raise ValueError(f"安全门禁拦截：{label} 不能是符号链接（{path.name}）。")
    if not path.is_file():
        raise ValueError(f"缺少待发布{label}：{path}")


def expected_release_asset_names(version_display: str) -> set[str]:
    """正式 GitHub Release 交付契约要求的完整发行制品集合（DMG + ZIP）。"""
    return {
        f"SpaceGuard-{version_display}-arm64.dmg",
        f"SpaceGuard-{version_display}-arm64.zip",
    }


def verify_release_artifacts(
    release_dir: Path,
    *,
    expected_tag: str,
    expected_commit: str,
) -> tuple[dict[str, str], dict[str, str], list[Path]]:
    """发布前强制核验全部构建元数据、完整交付集合与待上传资产的真实 SHA-256 哈希。

    校验内容：
    1. `build-info.txt`、`SHA256SUMS.txt`、`RELEASE_NOTES.md` 均为普通非符号链接文件；
    2. `build-info.txt` 中 `COMMIT`、`TAG`、`VERSION` 均非空且与目标发布严格一致；
    3. `SHA256SUMS.txt` 声明的资产集合严格等于 `SpaceGuard-<version>-arm64.dmg` 与 `.zip`（拒绝缺项、错名或多余资产）；
    4. 重新计算每个本地待上传资产的真实 SHA-256，与 `SHA256SUMS.txt` 逐字节一致。
    """
    parsed_ver = parse_release_version(expected_tag)
    normalized_commit = expected_commit.strip().lower()
    if not SHA40_PATTERN.match(normalized_commit):
        raise ValueError(f"目标发布提交 SHA 非法：'{expected_commit}'")

    out_dir = release_dir.resolve()
    build_info_path = out_dir / "build-info.txt"
    checksums_path = out_dir / "SHA256SUMS.txt"
    notes_path = out_dir / "RELEASE_NOTES.md"

    _require_regular_file(build_info_path, "构建元数据 build-info.txt")
    _require_regular_file(checksums_path, "校验清单 SHA256SUMS.txt")
    _require_regular_file(notes_path, "发布说明 RELEASE_NOTES.md")
    if notes_path.stat().st_size == 0:
        raise ValueError("RELEASE_NOTES.md 内容为空，拒绝发布。")

    build_info = parse_build_info(build_info_path.read_text(encoding="utf-8"))
    built_commit = build_info.get("COMMIT", "").strip().lower()
    if built_commit != normalized_commit:
        raise ValueError(
            f"制品构建提交 ({built_commit}) 与目标发布提交 ({normalized_commit}) 不一致，拒绝发布。"
        )
    built_tag = build_info.get("TAG", "").strip()
    if built_tag != parsed_ver.tag:
        raise ValueError(
            f"制品构建标签 ({built_tag}) 与目标发布标签 ({parsed_ver.tag}) 不一致，拒绝发布。"
        )
    built_version = build_info.get("VERSION", "").strip()
    if not built_version or built_version != parsed_ver.display:
        raise ValueError(
            f"制品元数据缺少合法 VERSION 或与目标版本号 ({parsed_ver.display}) 不一致（实际：'{built_version}'），拒绝发布。"
        )

    declared_checksums = parse_sha256sums(checksums_path.read_text(encoding="utf-8"))
    expected_names = expected_release_asset_names(parsed_ver.display)
    declared_names = set(declared_checksums.keys())
    if declared_names != expected_names:
        missing = sorted(expected_names - declared_names)
        unexpected = sorted(declared_names - expected_names)
        raise ValueError(
            "正式发布制品集合不符合 DMG+ZIP 完整交付契约"
            f"（缺失：{missing or '无'}；多余或文件名不匹配：{unexpected or '无'}），拒绝发布。"
        )

    verified_checksums: dict[str, str] = {}
    asset_paths: list[Path] = []
    for filename in sorted(expected_names):
        declared_digest = declared_checksums[filename]
        if Path(filename).name != filename or "/" in filename or "\\" in filename or filename in {".", ".."}:
            raise ValueError(f"安全门禁拦截：SHA256SUMS.txt 包含非法路径文件名 '{filename}'。")
        asset_path = out_dir / filename
        _require_regular_file(asset_path, f"发行资产 {filename}")
        if asset_path.resolve().parent != out_dir:
            raise ValueError(f"安全门禁拦截：发行资产路径逃逸出构建目录 '{filename}'。")
        if asset_path.stat().st_size == 0:
            raise ValueError(f"发行资产为空文件，拒绝发布：{filename}")

        actual_digest = sha256_file(asset_path)
        if actual_digest != declared_digest:
            raise ValueError(
                f"发布前真实文件哈希校验失败：{filename} 实际 SHA-256 为 {actual_digest}，"
                f"与 SHA256SUMS.txt 声明值 {declared_digest} 不一致，拒绝发布。"
            )
        verified_checksums[filename] = actual_digest
        asset_paths.append(asset_path)

    asset_paths.append(checksums_path)
    return build_info, verified_checksums, asset_paths


def decide_release_publish(
    *,
    tag: str,
    build_sha: str,
    resolved_tag_commit: str | None,
    release_exists: bool,
    local_checksums: dict[str, str],
    remote_asset_names: set[str] | None = None,
    remote_checksums_text: str | None = None,
    remote_asset_digests: dict[str, str] | None = None,
) -> PublishDecision:
    """不可变制品发布决策：严格比对资产集合与全部真实 SHA-256，绝不把未知当一致，拒绝覆写不同内容。"""
    verify_tag_commit_match(
        tag=tag,
        build_sha=build_sha,
        resolved_tag_commit=resolved_tag_commit,
    )
    if not release_exists:
        return PublishDecision(action="create", reason=f"Release {tag} 尚不存在，允许首次创建。")

    if resolved_tag_commit is None:
        raise ValueError(
            f"不可变发布门禁拦截：Release {tag} 已存在但无法核实其标签指向提交，拒绝修改。"
        )
    if remote_checksums_text is None:
        raise ValueError(
            f"不可变发布门禁拦截：Release {tag} 已存在且缺少可比对的 SHA256SUMS.txt，拒绝覆盖已发布资产。"
        )

    remote_checksums = parse_sha256sums(remote_checksums_text)
    expected_assets = set(local_checksums.keys()) | {"SHA256SUMS.txt"}
    actual_assets = set(remote_asset_names or ())

    if remote_checksums != local_checksums or actual_assets != expected_assets:
        raise ValueError(
            f"不可变发布门禁拦截：Release {tag} 已存在且远端资产集合或校验和与本次构建不完全一致，"
            "拒绝覆盖已发布版本；请递增语义化版本号后重新发布。"
        )

    if not remote_asset_digests:
        raise ValueError(
            f"不可变发布门禁拦截：Release {tag} 已存在但无法获取远端资产真实 SHA-256 摘要，拒绝将未知状态视为一致。"
        )

    for filename, local_digest in local_checksums.items():
        raw_remote = remote_asset_digests.get(filename, "").strip().lower()
        normalized_remote = raw_remote.removeprefix("sha256:")
        if not re.fullmatch(r"[0-9a-f]{64}", normalized_remote):
            raise ValueError(
                f"不可变发布门禁拦截：远端资产 {filename} 缺少合法 SHA-256 摘要，拒绝将未知状态视为一致。"
            )
        if normalized_remote != local_digest:
            raise ValueError(
                f"不可变发布门禁拦截：远端已发布资产 {filename} 真实摘要 ({normalized_remote}) "
                f"与本地构建摘要 ({local_digest}) 不一致，拒绝跳过或覆盖。"
            )

    return PublishDecision(
        action="skip_identical",
        reason=f"Release {tag} 已存在且标签提交、资产集合及全部资产真实 SHA-256 完全一致，按不可变契约幂等跳过。",
    )


def resolve_remote_tag_commit(repo_root: Path, tag: str) -> str | None:
    """查询远端 origin 上指定标签解引用后的最终 commit SHA；不存在返回 None。"""
    ref_direct = f"refs/tags/{tag}"
    ref_peeled = f"refs/tags/{tag}^{{}}"
    proc = subprocess.run(
        ["/usr/bin/git", "-C", str(repo_root), "ls-remote", "--tags", "origin", ref_direct, ref_peeled],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        check=False,
    )
    if proc.returncode != 0:
        raise RuntimeError(f"查询远端标签失败：{proc.stderr.strip()}")
    direct_sha: str | None = None
    peeled_sha: str | None = None
    for line in proc.stdout.splitlines():
        parts = line.strip().split()
        if len(parts) != 2:
            continue
        sha, ref = parts
        if ref == ref_peeled:
            peeled_sha = sha
        elif ref == ref_direct:
            direct_sha = sha
    return peeled_sha or direct_sha


def write_github_output(output_file: Path, values: dict[str, str]) -> None:
    with output_file.open("a", encoding="utf-8") as handle:
        for key, value in values.items():
            if "\n" in value or "\r" in value:
                raise ValueError(f"GITHUB_OUTPUT 字段 '{key}' 包含非法换行符。")
            handle.write(f"{key}={value}\n")


def cmd_resolve_inputs(_: argparse.Namespace) -> int:
    resolved = resolve_workflow_inputs(dict(os.environ))
    github_output = os.environ.get("GITHUB_OUTPUT", "").strip()
    payload = {
        "version": resolved.version,
        "tag": resolved.tag,
        "prerelease": "true" if resolved.prerelease else "false",
        "draft": "true" if resolved.draft else "false",
        "require_notarized": "true" if resolved.require_notarized else "false",
    }
    if github_output:
        write_github_output(Path(github_output), payload)
    print(
        f"目标版本：{resolved.tag} "
        f"(prerelease={payload['prerelease']}, draft={payload['draft']}, "
        f"require_notarized={payload['require_notarized']})"
    )
    return 0


def cmd_verify_tag(args: argparse.Namespace) -> int:
    tag = parse_release_version(args.tag).tag
    build_sha = args.commit.strip()
    repo_root = Path(args.repo).resolve()
    remote_commit = resolve_remote_tag_commit(repo_root, tag)
    exists = verify_tag_commit_match(
        tag=tag,
        build_sha=build_sha,
        resolved_tag_commit=remote_commit,
    )
    status = f"已存在且匹配 {remote_commit[:7]}" if exists and remote_commit else "尚不存在（允许新版本创建）"
    print(f"标签校验通过：{tag} -> {status}")
    return 0


def cmd_publish(args: argparse.Namespace) -> int:
    tag = parse_release_version(args.tag).tag
    build_sha = args.commit.strip()
    out_dir = Path(args.release_dir).resolve()
    repo_root = Path(args.repo).resolve()

    build_info, local_checksums, asset_paths = verify_release_artifacts(
        out_dir,
        expected_tag=tag,
        expected_commit=build_sha,
    )

    require_notarized = parse_bool_env(args.require_notarized, default=False)
    channel, release_title = verify_channel_policy(build_info, require_notarized=require_notarized)
    notes_path = out_dir / "RELEASE_NOTES.md"

    remote_tag_commit = resolve_remote_tag_commit(repo_root, tag)

    view_proc = subprocess.run(
        ["gh", "release", "view", tag, "--json", "tagName,assets"],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        check=False,
    )
    release_exists = view_proc.returncode == 0
    remote_asset_names: set[str] | None = None
    remote_checksums_text: str | None = None
    remote_asset_digests: dict[str, str] = {}

    if release_exists:
        release_meta = json.loads(view_proc.stdout)
        assets_list = release_meta.get("assets", [])
        remote_asset_names = {asset["name"] for asset in assets_list}
        for asset in assets_list:
            digest = asset.get("digest")
            if isinstance(digest, str) and digest:
                remote_asset_digests[asset["name"]] = digest
        if "SHA256SUMS.txt" in remote_asset_names:
            with tempfile.TemporaryDirectory(prefix="sg-remote-sums-") as tmp_dir:
                dl_proc = subprocess.run(
                    ["gh", "release", "download", tag, "--pattern", "SHA256SUMS.txt", "--dir", tmp_dir],
                    stdout=subprocess.PIPE,
                    stderr=subprocess.PIPE,
                    text=True,
                    check=False,
                )
                if dl_proc.returncode == 0:
                    remote_sums_file = Path(tmp_dir) / "SHA256SUMS.txt"
                    if remote_sums_file.is_file():
                        remote_checksums_text = remote_sums_file.read_text(encoding="utf-8")

                # 若 GitHub API 未返回某远端资产的 digest，实机下载并计算真实 SHA-256，绝不把未知视为一致
                for filename in local_checksums.keys():
                    if filename not in remote_asset_digests and filename in remote_asset_names:
                        asset_dl = subprocess.run(
                            ["gh", "release", "download", tag, "--pattern", filename, "--dir", tmp_dir],
                            stdout=subprocess.PIPE,
                            stderr=subprocess.PIPE,
                            text=True,
                            check=False,
                        )
                        downloaded = Path(tmp_dir) / filename
                        if asset_dl.returncode == 0 and downloaded.is_file() and not downloaded.is_symlink():
                            remote_asset_digests[filename] = f"sha256:{sha256_file(downloaded)}"

    decision = decide_release_publish(
        tag=tag,
        build_sha=build_sha,
        resolved_tag_commit=remote_tag_commit,
        release_exists=release_exists,
        local_checksums=local_checksums,
        remote_asset_names=remote_asset_names,
        remote_checksums_text=remote_checksums_text,
        remote_asset_digests=remote_asset_digests,
    )
    print(f"[release-guard] {decision.reason} (channel={channel})")
    if decision.action == "skip_identical":
        return 0

    cmd = [
        "gh",
        "release",
        "create",
        tag,
        *(str(path) for path in asset_paths),
        "--target",
        build_sha,
        "--title",
        release_title,
        "--notes-file",
        str(notes_path),
    ]
    if parse_bool_env(args.prerelease, default=False):
        cmd.append("--prerelease")
    if parse_bool_env(args.draft, default=False):
        cmd.append("--draft")

    create_proc = subprocess.run(cmd, text=True, check=False)
    if create_proc.returncode != 0:
        raise RuntimeError(f"gh release create 失败（退出码 {create_proc.returncode}）。")
    return 0


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description="SpaceGuard 发版参数校验与不可变制品门禁工具")
    subparsers = parser.add_subparsers(dest="subcommand", required=True)

    resolve_p = subparsers.add_parser("resolve-inputs", help="从环境变量安全解析发版输入")
    resolve_p.set_defaults(func=cmd_resolve_inputs)

    verify_p = subparsers.add_parser("verify-tag", help="校验远端标签提交与当前构建提交一致")
    verify_p.add_argument("--tag", required=True)
    verify_p.add_argument("--commit", required=True)
    verify_p.add_argument("--repo", default=".")
    verify_p.set_defaults(func=cmd_verify_tag)

    publish_p = subparsers.add_parser("publish", help="按不可变契约发布 GitHub Release（绝不使用 --clobber）")
    publish_p.add_argument("--tag", required=True)
    publish_p.add_argument("--commit", required=True)
    publish_p.add_argument("--release-dir", required=True)
    publish_p.add_argument("--repo", default=".")
    publish_p.add_argument("--prerelease", default="false")
    publish_p.add_argument("--draft", default="false")
    publish_p.add_argument("--require-notarized", default="false")
    publish_p.set_defaults(func=cmd_publish)
    return parser


def main(argv: list[str] | None = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    try:
        return args.func(args)
    except Exception as exc:  # noqa: BLE001
        sys.stderr.write(f"[release-guard] 错误：{exc}\n")
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
