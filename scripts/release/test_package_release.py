#!/usr/bin/env python3
"""package_release.py 纯逻辑单元测试（验证版本解析、Changelog 提取与 Release Notes 渲染）。"""

from __future__ import annotations

import unittest

from package_release import (
    extract_changelog_section,
    parse_release_version,
    render_release_notes,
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
        for invalid in ("1.0", "release-1", "v01.0.0", "1.0.0/evil"):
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

    def test_render_release_notes_includes_checksums_and_adhoc_guidance(self) -> None:
        notes = render_release_notes(
            version=parse_release_version("1.0.0"),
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
        self.assertIn("# SpaceGuard v1.0.0", notes)
        self.assertIn("SpaceGuard-1.0.0-arm64.dmg", notes)
        self.assertIn("xattr -cr /Applications/SpaceGuard.app", notes)
        self.assertIn("1f5dcb1", notes)


if __name__ == "__main__":
    unittest.main()
