#!/usr/bin/env python3
"""release_guard.py 不可变制品门禁、标签一致性与 workflow 静态安全回归测试。"""

from __future__ import annotations

import re
import unittest
from pathlib import Path

from release_guard import (
    decide_release_publish,
    parse_build_info,
    parse_sha256sums,
    resolve_workflow_inputs,
    verify_channel_policy,
    verify_tag_commit_match,
)

SHA_A = "1" * 40
SHA_B = "2" * 40
SUM_DMG_1 = "a" * 64
SUM_ZIP_1 = "b" * 64
SUM_DMG_2 = "c" * 64


class ReleaseGuardTests(unittest.TestCase):
    def test_resolve_workflow_inputs_rejects_shell_injection_payloads(self) -> None:
        for payload in (
            "1.0.0; touch /tmp/pwn",
            "v1.0.0$(id)",
            "`uname -a`",
            "1.0.0\nversion=9.9.9",
            "\"1.0.0\"",
        ):
            with self.assertRaises(ValueError):
                resolve_workflow_inputs({
                    "GITHUB_EVENT_NAME": "workflow_dispatch",
                    "INPUT_VERSION": payload,
                })

        resolved = resolve_workflow_inputs({
            "GITHUB_EVENT_NAME": "workflow_dispatch",
            "INPUT_VERSION": "1.0.0",
            "INPUT_PRERELEASE": "false",
            "INPUT_DRAFT": "true",
            "INPUT_REQUIRE_NOTARIZED": "true",
        })
        self.assertEqual(resolved.tag, "v1.0.0")
        self.assertEqual(resolved.version, "1.0.0")
        self.assertFalse(resolved.prerelease)
        self.assertTrue(resolved.draft)
        self.assertTrue(resolved.require_notarized)

    def test_verify_tag_commit_match_rejects_mismatch_and_allows_match_or_new(self) -> None:
        self.assertFalse(
            verify_tag_commit_match(tag="v1.0.0", build_sha=SHA_A, resolved_tag_commit=None)
        )
        self.assertTrue(
            verify_tag_commit_match(tag="v1.0.0", build_sha=SHA_A, resolved_tag_commit=SHA_A)
        )
        with self.assertRaises(ValueError):
            verify_tag_commit_match(tag="v1.0.0", build_sha=SHA_A, resolved_tag_commit=SHA_B)

    def test_decide_release_publish_enforces_immutability_and_idempotency(self) -> None:
        local_sums = {
            "SpaceGuard-1.0.0-arm64.dmg": SUM_DMG_1,
            "SpaceGuard-1.0.0-arm64.zip": SUM_ZIP_1,
        }
        remote_sums_identical = (
            f"{SUM_DMG_1}  SpaceGuard-1.0.0-arm64.dmg\n"
            f"{SUM_ZIP_1}  SpaceGuard-1.0.0-arm64.zip\n"
        )
        remote_sums_different = (
            f"{SUM_DMG_2}  SpaceGuard-1.0.0-arm64.dmg\n"
            f"{SUM_ZIP_1}  SpaceGuard-1.0.0-arm64.zip\n"
        )
        full_assets = {
            "SpaceGuard-1.0.0-arm64.dmg",
            "SpaceGuard-1.0.0-arm64.zip",
            "SHA256SUMS.txt",
        }

        # 1. 首次创建允许
        first = decide_release_publish(
            tag="v1.0.0",
            build_sha=SHA_A,
            resolved_tag_commit=SHA_A,
            release_exists=False,
            local_checksums=local_sums,
        )
        self.assertEqual(first.action, "create")

        # 2. 已存在且提交与全部资产校验和完全一致 -> 幂等跳过
        identical = decide_release_publish(
            tag="v1.0.0",
            build_sha=SHA_A,
            resolved_tag_commit=SHA_A,
            release_exists=True,
            local_checksums=local_sums,
            remote_asset_names=full_assets,
            remote_checksums_text=remote_sums_identical,
        )
        self.assertEqual(identical.action, "skip_identical")

        # 3. 已存在但标签指向不同提交 -> 阻断
        with self.assertRaises(ValueError):
            decide_release_publish(
                tag="v1.0.0",
                build_sha=SHA_A,
                resolved_tag_commit=SHA_B,
                release_exists=True,
                local_checksums=local_sums,
                remote_asset_names=full_assets,
                remote_checksums_text=remote_sums_identical,
            )

        # 4. 已存在但校验和不同 -> 拒绝覆盖
        with self.assertRaises(ValueError):
            decide_release_publish(
                tag="v1.0.0",
                build_sha=SHA_A,
                resolved_tag_commit=SHA_A,
                release_exists=True,
                local_checksums=local_sums,
                remote_asset_names=full_assets,
                remote_checksums_text=remote_sums_different,
            )

        # 5. 已存在但缺少远端 SHA256SUMS.txt 或资产不全 -> 拒绝覆盖
        with self.assertRaises(ValueError):
            decide_release_publish(
                tag="v1.0.0",
                build_sha=SHA_A,
                resolved_tag_commit=SHA_A,
                release_exists=True,
                local_checksums=local_sums,
                remote_asset_names={"SpaceGuard-1.0.0-arm64.dmg"},
                remote_checksums_text=None,
            )

    def test_verify_channel_policy_and_parsers(self) -> None:
        adhoc_info = parse_build_info(
            "TAG=v1.0.0\nSIGNING=ad-hoc\nNOTARIZED=no\nCHANNEL=adhoc-unnotarized\n"
            "RELEASE_TITLE=SpaceGuard v1.0.0 (Ad-hoc / Unnotarized)\n"
        )
        channel, title = verify_channel_policy(adhoc_info, require_notarized=False)
        self.assertEqual(channel, "adhoc-unnotarized")
        self.assertIn("Ad-hoc / Unnotarized", title)
        with self.assertRaises(ValueError):
            verify_channel_policy(adhoc_info, require_notarized=True)

        official_info = parse_build_info(
            "TAG=v1.0.0\nSIGNING=developer-id\nNOTARIZED=yes\nCHANNEL=official-notarized\n"
            "RELEASE_TITLE=SpaceGuard v1.0.0\n"
        )
        channel2, title2 = verify_channel_policy(official_info, require_notarized=True)
        self.assertEqual(channel2, "official-notarized")
        self.assertEqual(title2, "SpaceGuard v1.0.0")

        parsed_sums = parse_sha256sums(f"{SUM_DMG_1}  SpaceGuard-1.0.0-arm64.dmg\n")
        self.assertEqual(parsed_sums, {"SpaceGuard-1.0.0-arm64.dmg": SUM_DMG_1})

    def test_release_workflow_static_security_invariants(self) -> None:
        repo_root = Path(__file__).resolve().parents[2]
        workflow_text = (repo_root / ".github/workflows/release.yml").read_text(encoding="utf-8")

        # 1. 禁止 --clobber 静默覆盖已发布资产
        self.assertNotIn("--clobber", workflow_text)

        # 2. concurrency group 必须按版本串行，不能裸用 github.ref
        self.assertNotIn("group: release-${{ github.ref }}", workflow_text)
        self.assertIn("inputs.version", workflow_text)

        # 3. 清理临时证书与钥匙串必须无条件 if: always()，不依赖前置输出
        self.assertIn("if: always()", workflow_text)
        self.assertNotIn("steps.signing.outputs.keychain_path", workflow_text)
        self.assertIn("trap 'rm -f \"${SIGNING_CERT_PATH}\"' EXIT", workflow_text)

        # 4. 静态扫描所有 `run: |` 脚本正文，禁止出现任何 `${{ ... }}` 表达式插值
        lines = workflow_text.splitlines()
        in_run_block = False
        run_indent = 0
        for line_no, line in enumerate(lines, start=1):
            stripped = line.lstrip(" ")
            indent = len(line) - len(stripped)
            if re.match(r"^run:\s*\|", stripped):
                in_run_block = True
                run_indent = indent
                continue
            if in_run_block:
                if stripped and indent <= run_indent:
                    in_run_block = False
                elif "${{" in line:
                    self.fail(
                        f".github/workflows/release.yml:{line_no} 在 run 脚本中直接插值了 GitHub 表达式：{line.strip()}"
                    )


if __name__ == "__main__":
    unittest.main()
