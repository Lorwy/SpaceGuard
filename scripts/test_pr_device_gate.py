import contextlib
import io
import subprocess
import unittest
from unittest.mock import patch

from pr_device_gate import decide, main

HEAD = "a" * 40
BODY = "<!-- spaceguard-agent: antigravity -->\n<!-- spaceguard-fix-device: Lorwy-mbp -->"


class DeviceGateTests(unittest.TestCase):
    def setUp(self):
        self.pr = {"state": "open", "draft": False, "head": {"sha": HEAD},
                   "body": BODY, "commits": 1}
        self.commits = [{"sha": HEAD, "commit": {"author": {"name": "antigravity"}}}]

    def check(self, mode, agent="antigravity", device="Lorwy-mbp", **changed):
        return decide(mode, agent, device, HEAD, self.pr, self.commits, self.pr | changed)

    def test_codex_is_bound_to_registered_device_and_never_self_reviews(self):
        self.pr["body"] = BODY.replace("antigravity", "codex")
        self.commits[0]["commit"]["author"]["name"] = "codex"
        self.assertIn("登记返工设备", self.check("repair", "codex"))
        with self.assertRaisesRegex(ValueError, "禁止自审"):
            self.check("review", "codex")
        with self.assertRaisesRegex(ValueError, "仅观察"):
            self.check("repair", "codex", "other")

    def test_devices_do_not_change_reviewer_identity(self):
        for device in ("Lorwy-mbp", "Lorwy-m4"):
            with self.assertRaisesRegex(ValueError, "禁止自审"):
                self.check("review", device=device)
        self.assertIn("不同 Agent", self.check("review", agent="chatgpt-dot"))

    def test_only_registered_device_can_repair(self):
        self.assertIn("登记返工设备", self.check("repair", device="lorwy-MBP"))
        with self.assertRaisesRegex(ValueError, "仅观察"):
            self.check("repair", device="Lorwy-m4")
        with self.assertRaisesRegex(ValueError, "原逻辑 Agent"):
            self.check("repair", agent="chatgpt-dot")

    def test_handoff_and_stale_reads(self):
        new = BODY.replace("Lorwy-mbp", "Lorwy-m4")
        with self.assertRaisesRegex(ValueError, "登记发生变化"):
            self.check("repair", body=new)
        self.pr["body"] = new
        with self.assertRaisesRegex(ValueError, "仅观察"):
            self.check("repair")
        self.assertIn("登记返工设备", self.check("repair", device="Lorwy-m4"))
        with self.assertRaisesRegex(ValueError, "HEAD 已变更"):
            self.check("repair", head={"sha": "b" * 40})

    def test_legacy_is_reviewable_but_repair_requires_registration(self):
        self.pr["body"] = None
        self.assertIn("不同 Agent", self.check("review", agent="chatgpt-dot"))
        with self.assertRaisesRegex(ValueError, "未登记"):
            self.check("repair")

    def test_unknown_mixed_mismatched_or_incomplete_authors_stop(self):
        for name in ("Lorwy", None, "chatgpt-dot"):
            self.commits[0]["commit"]["author"] = {"name": name or ""}
            with self.assertRaises(ValueError):
                self.check("review", agent="chatgpt-dot")
        self.commits[0]["commit"]["author"] = {"name": "antigravity"}
        self.pr["commits"] = 2
        with self.assertRaisesRegex(ValueError, "完整提交"):
            self.check("repair")
        self.commits.insert(0, {"sha": "c" * 40, "commit": {"author": {"name": "qoder"}}})
        with self.assertRaisesRegex(ValueError, "无法唯一核对"):
            self.check("repair")

    def test_closed_draft_duplicate_metadata_stop(self):
        for change in ({"state": "closed"}, {"draft": True}):
            with self.assertRaises(ValueError):
                self.check("review", agent="chatgpt-dot", **change)
        self.pr["body"] += "\n<!-- spaceguard-fix-device: Lorwy-m4 -->"
        with self.assertRaisesRegex(ValueError, "登记重复"):
            self.check("repair")


    def test_cli_reads_both_pr_snapshots_and_paginated_commits(self):
        args = ["gate", "repair", "--pr", "313", "--agent", "antigravity",
                "--device", "Lorwy-mbp", "--head", HEAD]
        with patch("sys.argv", args), patch("pr_device_gate.gh_json", side_effect=[
            self.pr, [self.commits], self.pr
        ]) as query, contextlib.redirect_stdout(io.StringIO()) as out:
            self.assertEqual(main(), 0)
        self.assertTrue(out.getvalue().startswith("ALLOW:"))
        self.assertEqual(query.call_count, 3)
        self.assertEqual(query.call_args_list[1].kwargs, {"paginate": True})

    def test_cli_network_failure_does_not_pass_or_leak_response(self):
        args = ["gate", "review", "--pr", "313", "--agent", "chatgpt-dot", "--head", HEAD]
        with patch("sys.argv", args), patch("pr_device_gate.gh_json", side_effect=
                subprocess.CalledProcessError(1, ["gh"], stderr="fake-private-value")
        ), contextlib.redirect_stderr(io.StringIO()) as out:
            self.assertEqual(main(), 1)
        self.assertTrue(out.getvalue().startswith("SKIP:"))
        self.assertNotIn("fake-private-value", out.getvalue())


if __name__ == "__main__":
    unittest.main()
