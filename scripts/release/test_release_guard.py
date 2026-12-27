#!/usr/bin/env python3
"""release_guard.py 不可变制品门禁、发布前真实文件哈希校验与 workflow 上下文合规回归测试。"""

from __future__ import annotations

import hashlib
import json
import os
import re
import subprocess
import tempfile
import unittest
from pathlib import Path

from release_guard import (
    decide_release_publish,
    parse_build_info,
    parse_sha256sums,
    resolve_workflow_inputs,
    verify_channel_policy,
    verify_release_artifacts,
    verify_tag_commit_match,
)

SHA_A = "1" * 40
SHA_B = "2" * 40
SUM_DMG_1 = "a" * 64
SUM_ZIP_1 = "b" * 64
SUM_DMG_2 = "c" * 64


class ReleaseGuardTests(unittest.TestCase):
    def _create_valid_release_dir(self, root: Path) -> tuple[str, str]:
        dmg_bytes = b"fake-dmg-content-v1.0.2"
        zip_bytes = b"fake-zip-content-v1.0.2"
        dmg_sum = hashlib.sha256(dmg_bytes).hexdigest()
        zip_sum = hashlib.sha256(zip_bytes).hexdigest()
        (root / "SpaceGuard-1.0.2-arm64.dmg").write_bytes(dmg_bytes)
        (root / "SpaceGuard-1.0.2-arm64.zip").write_bytes(zip_bytes)
        (root / "SHA256SUMS.txt").write_text(
            f"{dmg_sum}  SpaceGuard-1.0.2-arm64.dmg\n{zip_sum}  SpaceGuard-1.0.2-arm64.zip\n",
            encoding="utf-8",
        )
        (root / "RELEASE_NOTES.md").write_text("# SpaceGuard v1.0.2\n", encoding="utf-8")
        (root / "build-info.txt").write_text(
            "\n".join([
                "VERSION=1.0.2",
                "TAG=v1.0.2",
                "BUILD_NUMBER=50",
                f"COMMIT={SHA_A}",
                "SIGNING=ad-hoc",
                "NOTARIZED=no",
                "CHANNEL=adhoc-unnotarized",
                "RELEASE_TITLE=SpaceGuard v1.0.2 (Ad-hoc / Unnotarized)",
                "",
            ]),
            encoding="utf-8",
        )
        return dmg_sum, zip_sum

    def test_verify_release_artifacts_validates_real_file_hashes_and_blocks_tampering(self) -> None:
        with tempfile.TemporaryDirectory(prefix="sg-verify-artifacts-") as tmp:
            out_dir = Path(tmp)
            dmg_sum, zip_sum = self._create_valid_release_dir(out_dir)

            build_info, verified, paths = verify_release_artifacts(
                out_dir,
                expected_tag="v1.0.2",
                expected_commit=SHA_A,
            )
            self.assertEqual(build_info["TAG"], "v1.0.2")
            self.assertEqual(
                verified,
                {
                    "SpaceGuard-1.0.2-arm64.dmg": dmg_sum,
                    "SpaceGuard-1.0.2-arm64.zip": zip_sum,
                },
            )
            self.assertEqual(len(paths), 3)

            # 1. 篡改本地 DMG 文件 1 字节但未改 SHA256SUMS.txt -> 必须阻断发布
            (out_dir / "SpaceGuard-1.0.2-arm64.dmg").write_bytes(b"tampered-dmg-content")
            with self.assertRaises(ValueError) as ctx:
                verify_release_artifacts(out_dir, expected_tag="v1.0.2", expected_commit=SHA_A)
            self.assertIn("真实文件哈希校验失败", str(ctx.exception))

        # 2. 资产为符号链接 -> 必须阻断
        with tempfile.TemporaryDirectory(prefix="sg-verify-symlink-") as tmp:
            out_dir = Path(tmp)
            self._create_valid_release_dir(out_dir)
            real_target = out_dir / "real-dmg.bin"
            (out_dir / "SpaceGuard-1.0.2-arm64.dmg").rename(real_target)
            os.symlink(real_target, out_dir / "SpaceGuard-1.0.2-arm64.dmg")
            with self.assertRaises(ValueError):
                verify_release_artifacts(out_dir, expected_tag="v1.0.2", expected_commit=SHA_A)

        # 3. SHA256SUMS.txt 含路径穿越 -> 必须阻断
        with tempfile.TemporaryDirectory(prefix="sg-verify-escape-") as tmp:
            out_dir = Path(tmp)
            self._create_valid_release_dir(out_dir)
            (out_dir / "SHA256SUMS.txt").write_text(f"{SUM_DMG_1}  ../escape.dmg\n", encoding="utf-8")
            with self.assertRaises(ValueError):
                verify_release_artifacts(out_dir, expected_tag="v1.0.2", expected_commit=SHA_A)

        # 4. TAG、VERSION 或 COMMIT 缺失/不一致 -> 必须阻断
        with tempfile.TemporaryDirectory(prefix="sg-verify-mismatch-") as tmp:
            out_dir = Path(tmp)
            self._create_valid_release_dir(out_dir)
            with self.assertRaises(ValueError):
                verify_release_artifacts(out_dir, expected_tag="v1.0.3", expected_commit=SHA_A)
            with self.assertRaises(ValueError):
                verify_release_artifacts(out_dir, expected_tag="v1.0.2", expected_commit=SHA_B)

            # 缺失 VERSION 字段必须被拒绝
            info_without_version = "\n".join([
                "TAG=v1.0.2",
                f"COMMIT={SHA_A}",
                "SIGNING=ad-hoc",
                "NOTARIZED=no",
                "",
            ])
            (out_dir / "build-info.txt").write_text(info_without_version, encoding="utf-8")
            with self.assertRaises(ValueError):
                verify_release_artifacts(out_dir, expected_tag="v1.0.2", expected_commit=SHA_A)

            # VERSION 与目标版本号不一致必须被拒绝
            (out_dir / "build-info.txt").write_text(
                f"VERSION=1.0.9\nTAG=v1.0.2\nCOMMIT={SHA_A}\n",
                encoding="utf-8",
            )
            with self.assertRaises(ValueError):
                verify_release_artifacts(out_dir, expected_tag="v1.0.2", expected_commit=SHA_A)

        # 5. 缺少 DMG、缺少 ZIP、错名资产或多余资产 -> 必须全部阻断
        with tempfile.TemporaryDirectory(prefix="sg-verify-missing-dmg-") as tmp:
            out_dir = Path(tmp)
            _, zip_sum = self._create_valid_release_dir(out_dir)
            (out_dir / "SpaceGuard-1.0.2-arm64.dmg").unlink()
            (out_dir / "SHA256SUMS.txt").write_text(
                f"{zip_sum}  SpaceGuard-1.0.2-arm64.zip\n",
                encoding="utf-8",
            )
            with self.assertRaises(ValueError):
                verify_release_artifacts(out_dir, expected_tag="v1.0.2", expected_commit=SHA_A)

        with tempfile.TemporaryDirectory(prefix="sg-verify-missing-zip-") as tmp:
            out_dir = Path(tmp)
            dmg_sum, _ = self._create_valid_release_dir(out_dir)
            (out_dir / "SpaceGuard-1.0.2-arm64.zip").unlink()
            (out_dir / "SHA256SUMS.txt").write_text(
                f"{dmg_sum}  SpaceGuard-1.0.2-arm64.dmg\n",
                encoding="utf-8",
            )
            with self.assertRaises(ValueError):
                verify_release_artifacts(out_dir, expected_tag="v1.0.2", expected_commit=SHA_A)

        with tempfile.TemporaryDirectory(prefix="sg-verify-extra-asset-") as tmp:
            out_dir = Path(tmp)
            dmg_sum, zip_sum = self._create_valid_release_dir(out_dir)
            extra_bytes = b"unexpected-extra-file"
            extra_sum = hashlib.sha256(extra_bytes).hexdigest()
            (out_dir / "extra.bin").write_bytes(extra_bytes)
            (out_dir / "SHA256SUMS.txt").write_text(
                f"{dmg_sum}  SpaceGuard-1.0.2-arm64.dmg\n"
                f"{zip_sum}  SpaceGuard-1.0.2-arm64.zip\n"
                f"{extra_sum}  extra.bin\n",
                encoding="utf-8",
            )
            with self.assertRaises(ValueError):
                verify_release_artifacts(out_dir, expected_tag="v1.0.2", expected_commit=SHA_A)

        with tempfile.TemporaryDirectory(prefix="sg-verify-wrong-name-") as tmp:
            out_dir = Path(tmp)
            dmg_sum, zip_sum = self._create_valid_release_dir(out_dir)
            (out_dir / "SpaceGuard-1.0.2-arm64.dmg").rename(out_dir / "SpaceGuard-9.9.9-arm64.dmg")
            (out_dir / "SHA256SUMS.txt").write_text(
                f"{dmg_sum}  SpaceGuard-9.9.9-arm64.dmg\n"
                f"{zip_sum}  SpaceGuard-1.0.2-arm64.zip\n",
                encoding="utf-8",
            )
            with self.assertRaises(ValueError):
                verify_release_artifacts(out_dir, expected_tag="v1.0.2", expected_commit=SHA_A)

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
        matching_digests = {
            "SpaceGuard-1.0.0-arm64.dmg": f"sha256:{SUM_DMG_1}",
            "SpaceGuard-1.0.0-arm64.zip": f"sha256:{SUM_ZIP_1}",
        }

        first = decide_release_publish(
            tag="v1.0.0",
            build_sha=SHA_A,
            resolved_tag_commit=SHA_A,
            release_exists=False,
            local_checksums=local_sums,
        )
        self.assertEqual(first.action, "create")

        identical = decide_release_publish(
            tag="v1.0.0",
            build_sha=SHA_A,
            resolved_tag_commit=SHA_A,
            release_exists=True,
            local_checksums=local_sums,
            remote_asset_names=full_assets,
            remote_checksums_text=remote_sums_identical,
            remote_asset_digests=matching_digests,
        )
        self.assertEqual(identical.action, "skip_identical")

        # 远端资产集合多出未声明资产 -> 拒绝跳过或覆盖
        with self.assertRaises(ValueError):
            decide_release_publish(
                tag="v1.0.0",
                build_sha=SHA_A,
                resolved_tag_commit=SHA_A,
                release_exists=True,
                local_checksums=local_sums,
                remote_asset_names=full_assets | {"unexpected.bin"},
                remote_checksums_text=remote_sums_identical,
                remote_asset_digests=matching_digests,
            )

        # 缺失远端真实 digest（或仅缺其中一项）-> 绝不把未知视为一致，必须阻断
        with self.assertRaises(ValueError):
            decide_release_publish(
                tag="v1.0.0",
                build_sha=SHA_A,
                resolved_tag_commit=SHA_A,
                release_exists=True,
                local_checksums=local_sums,
                remote_asset_names=full_assets,
                remote_checksums_text=remote_sums_identical,
                remote_asset_digests=None,
            )
        with self.assertRaises(ValueError):
            decide_release_publish(
                tag="v1.0.0",
                build_sha=SHA_A,
                resolved_tag_commit=SHA_A,
                release_exists=True,
                local_checksums=local_sums,
                remote_asset_names=full_assets,
                remote_checksums_text=remote_sums_identical,
                remote_asset_digests={"SpaceGuard-1.0.0-arm64.dmg": f"sha256:{SUM_DMG_1}"},
            )

        # 远端服务端报告的资产真实 digest 与 SHA256SUMS 不一致 -> 必须阻断
        with self.assertRaises(ValueError):
            decide_release_publish(
                tag="v1.0.0",
                build_sha=SHA_A,
                resolved_tag_commit=SHA_A,
                release_exists=True,
                local_checksums=local_sums,
                remote_asset_names=full_assets,
                remote_checksums_text=remote_sums_identical,
                remote_asset_digests={"SpaceGuard-1.0.0-arm64.dmg": f"sha256:{SUM_DMG_2}"},
            )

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

    def test_workflows_static_context_and_security_invariants(self) -> None:
        repo_root = Path(__file__).resolve().parents[2]
        workflows_dir = repo_root / ".github/workflows"
        release_text = (workflows_dir / "release.yml").read_text(encoding="utf-8")
        ci_text = (workflows_dir / "ci.yml").read_text(encoding="utf-8")

        # 1. CI 必须包含 actionlint 门禁
        self.assertIn("actionlint", ci_text)

        # 2. release.yml 禁止 --clobber，按版本串行，且无条件清理临时证书
        self.assertNotIn("--clobber", release_text)
        self.assertNotIn("group: release-${{ github.ref }}", release_text)
        self.assertIn("inputs.version", release_text)
        self.assertIn("if: always()", release_text)
        self.assertNotIn("steps.signing.outputs.keychain_path", release_text)
        self.assertIn("trap 'rm -f \"${SIGNING_CERT_PATH}\"' EXIT", release_text)

        # 3. 通过 YAML 解析校验全部工作流的 GitHub Context Availability 规则
        forbidden_job_env_contexts = ("runner.", "steps.", "secrets.", "job.")
        for wf_path in sorted(workflows_dir.glob("*.yml")):
            parsed = json.loads(
                subprocess.check_output(
                    [
                        "/usr/bin/ruby",
                        "-ryaml",
                        "-rjson",
                        "-e",
                        "puts JSON.generate(YAML.load_file(ARGV[0]))",
                        str(wf_path),
                    ],
                    text=True,
                )
            )
            jobs = parsed.get("jobs", {})
            for job_id, job_cfg in jobs.items():
                job_env = job_cfg.get("env") or {}
                for env_key, env_val in job_env.items():
                    val_str = str(env_val)
                    for forbidden in forbidden_job_env_contexts:
                        self.assertNotIn(
                            forbidden,
                            val_str,
                            f"{wf_path.name} job '{job_id}' 的 job 级 env '{env_key}' 不允许引用上下文 {forbidden}",
                        )
                for step in job_cfg.get("steps", []):
                    step_if = str(step.get("if") or "")
                    step_env = step.get("env") or {}
                    for env_key in step_env.keys():
                        self.assertNotIn(
                            f"env.{env_key}",
                            step_if,
                            f"{wf_path.name} step '{step.get('name')}' 的 if 不允许引用本 step 的 env.{env_key}",
                        )
                    step_run = str(step.get("run") or "")
                    if wf_path.name == "release.yml":
                        self.assertNotIn(
                            "${{",
                            step_run,
                            f"release.yml step '{step.get('name')}' 的 run 脚本禁止直接插值 GitHub 表达式",
                        )


if __name__ == "__main__":
    unittest.main()
