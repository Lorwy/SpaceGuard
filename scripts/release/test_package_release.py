#!/usr/bin/env python3
"""package_release.py 纯逻辑与凭据脱敏日志隔离单元测试。"""

from __future__ import annotations

import contextlib
import io
import sys
import tempfile
import unittest
from pathlib import Path

from package_release import (
    build_notary_command,
    extract_changelog_section,
    parse_release_version,
    redact_secrets,
    release_title_for,
    render_release_notes,
    run_cmd,
    sanitize_command,
    validate_bundle_id,
)


class PackageReleaseTests(unittest.TestCase):
    def test_parse_release_version_accepts_stable_and_prerelease(self) -> None:
        stable = parse_release_version("v1.0.0")
        self.assertEqual(stable.tag, "v1.0.0")
        self.assertEqual(stable.display, "1.0.0")
        self.assertEqual(stable.short_bundle_version, "1.0.0")
        self.assertFalse(stable.is_prerelease)

        rc = parse_release_version("1.2.3-rc.1")
        self.assertEqual(rc.tag, "v1.2.3-rc.1")
        self.assertEqual(rc.display, "1.2.3-rc.1")
        self.assertEqual(rc.short_bundle_version, "1.2.3")
        self.assertTrue(rc.is_prerelease)

    def test_parse_release_version_rejects_invalid_strings(self) -> None:
        for invalid in (
            "1.0",
            "release-1",
            "v01.0.0",
            "1.0.0/evil",
            "1.0.0; echo pwned",
            "$(whoami)",
            "v1.0.0`id`",
        ):
            with self.assertRaises(ValueError):
                parse_release_version(invalid)

    def test_validate_bundle_id(self) -> None:
        self.assertEqual(validate_bundle_id("com.lorwy.spaceguard"), "com.lorwy.spaceguard")
        with self.assertRaises(ValueError):
            validate_bundle_id("com..invalid")

    def test_extract_changelog_section_matches_exact_version(self) -> None:
        sample = """# Changelog

## [Unreleased]

- Draft

## [v1.0.0] - 2026-12-27

### Highlights
- First public release

## [v0.9.0] - 2026-12-01

- Beta
"""
        section = extract_changelog_section(sample, parse_release_version("1.0.0"))
        self.assertIsNotNone(section)
        assert section is not None
        self.assertIn("First public release", section)
        self.assertNotIn("Beta", section)

    def test_render_release_notes_distinguishes_adhoc_and_official_channels(self) -> None:
        ver = parse_release_version("1.0.0")
        adhoc_notes = render_release_notes(
            version=ver,
            commit="1f5dcb142506caf9dfd040b19011090d2a549942",
            build_number="42",
            signing_mode="ad-hoc",
            notarized=False,
            checksums=[
                ("SpaceGuard-1.0.0-arm64.dmg", "a" * 64),
                ("SpaceGuard-1.0.0-arm64.zip", "b" * 64),
            ],
            changelog_section="### Highlights\n- Initial release",
        )
        self.assertIn("# SpaceGuard v1.0.0 (Ad-hoc / Unnotarized)", adhoc_notes)
        self.assertIn("Unnotarized / Ad-hoc Preview Build", adhoc_notes)
        self.assertIn("SpaceGuard-1.0.0-arm64.dmg", adhoc_notes)
        self.assertIn("xattr -cr /Applications/SpaceGuard.app", adhoc_notes)
        self.assertIn("1f5dcb1", adhoc_notes)

        official_notes = render_release_notes(
            version=ver,
            commit="1f5dcb142506caf9dfd040b19011090d2a549942",
            build_number="42",
            signing_mode="developer-id",
            notarized=True,
            checksums=[("SpaceGuard-1.0.0-arm64.dmg", "a" * 64)],
            changelog_section=None,
        )
        self.assertEqual(
            release_title_for(ver, signing_mode="developer-id", notarized=True),
            "SpaceGuard v1.0.0",
        )
        self.assertIn("Signed with Apple Developer ID & Notarized by Apple", official_notes)
        self.assertNotIn("xattr -cr", official_notes)

    def test_build_notary_command_prefers_keychain_profile_and_marks_password_secret(self) -> None:
        fake_password = "FAKE-NOTARY-APP-PASSWORD-9999"
        target = Path("/tmp/fake.zip")

        profile_built = build_notary_command(
            target,
            env={
                "APPLE_NOTARY_KEYCHAIN_PROFILE": "spaceguard-profile",
                "APPLE_ID": "dev@example.com",
                "APPLE_APP_SPECIFIC_PASSWORD": fake_password,
                "APPLE_TEAM_ID": "TEAM123456",
            },
        )
        self.assertIsNotNone(profile_built)
        assert profile_built is not None
        self.assertIn("--keychain-profile", profile_built[0])
        self.assertNotIn(fake_password, profile_built[0])

        pw_built = build_notary_command(
            target,
            env={
                "APPLE_ID": "dev@example.com",
                "APPLE_APP_SPECIFIC_PASSWORD": fake_password,
                "APPLE_TEAM_ID": "TEAM123456",
            },
        )
        self.assertIsNotNone(pw_built)
        assert pw_built is not None
        cmd, secrets = pw_built
        self.assertEqual(secrets, (fake_password,))
        sanitized = sanitize_command(cmd, secrets)
        self.assertNotIn(fake_password, sanitized)
        self.assertIn("--password ***", sanitized)

    def test_run_cmd_redacts_fake_credentials_from_log_stderr_and_exception(self) -> None:
        fake_password = "DUMMY-SECRET-ABCD-EFGH-1234"
        with tempfile.TemporaryDirectory(prefix="sg-redact-test-") as tmp_dir:
            log_file = Path(tmp_dir) / "package.log"
            script = (
                "import sys; "
                f"print('echoed secret={fake_password}'); "
                f"sys.stderr.write('err secret={fake_password}\\n'); "
                "sys.exit(2)"
            )
            fake_cmd = [sys.executable, "-c", script, "--password", fake_password]
            stderr_buf = io.StringIO()
            with contextlib.redirect_stderr(stderr_buf):
                with self.assertRaises(RuntimeError) as ctx:
                    run_cmd(fake_cmd, log_file=log_file, redact_values=(fake_password,))

            log_content = log_file.read_text(encoding="utf-8")
            stderr_content = stderr_buf.getvalue()
            error_message = str(ctx.exception)

            for output_text in (log_content, stderr_content, error_message):
                self.assertNotIn(fake_password, output_text)
                self.assertIn("***", output_text)

            self.assertEqual(redact_secrets(f"token={fake_password}", (fake_password,)), "token=***")


if __name__ == "__main__":
    unittest.main()
