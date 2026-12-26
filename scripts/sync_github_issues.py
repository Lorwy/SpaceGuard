#!/usr/bin/env python3
"""
SpaceGuard GitHub Labels / Milestones / 18-Card Issues 同步脚本（对齐 RsPlayer 协作流程）。
默认以 --dry-run 模式运行；传入 --apply 才会实际调用 gh CLI 写入 Lorwy/SpaceGuard。

用法:
  python3 scripts/sync_github_issues.py --dry-run
  python3 scripts/sync_github_issues.py --apply
"""

from __future__ import annotations

import argparse
import json
import re
import subprocess
import sys
from pathlib import Path

REPO = "Lorwy/SpaceGuard"
ISSUES_DOC = Path(__file__).resolve().parent.parent / "docs" / "03-implementation-plan-and-issues.md"

LABELS = [
    ("phase:0-insight", "0E8A16", "Phase 0: 只读全盘洞察底座"),
    ("phase:1-clean", "1D76DB", "Phase 1: 安全清理, AI/Dev 专项, OTA 与雷达"),
    ("phase:2-uninstall", "5319E7", "Phase 2: 软件完整卸载与残留扫描"),
    ("phase:3-dedupe-ai", "FBCA04", "Phase 3: 精确去重与端内 AI Protocol v1"),
    ("phase:4-advanced", "B60205", "Phase 4: 性能调优与系统级扩展"),
    ("priority:P0", "D93F0B", "最高优先级"),
    ("priority:P1", "E99695", "高优先级"),
    ("priority:P2", "FEF2C0", "中优先级"),
    ("status:blocked", "B60205", "前置依赖未合并，禁止认领"),
    ("status:ready", "0E8A16", "依赖已满足，开放认领"),
    ("status:in-progress", "1D76DB", "已被 Agent 认领开发中"),
    ("status:in-review", "5319E7", "已提 PR，等待异构交叉审查"),
    ("status:approved-wait-merge", "0075CA", "交叉审查通过，等待 Lorwy 合并"),
    ("agent:antigravity", "C5DEF5", "Agent: antigravity"),
    ("agent:chatgpt-dot", "C5DEF5", "Agent: chatgpt-dot"),
    ("agent:qoder", "C5DEF5", "Agent: qoder"),
    ("agent:dsh", "C5DEF5", "Agent: dsh"),
]

MILESTONES = [
    ("Phase 0: 只读全盘洞察底座", "ISSUE-01 ~ ISSUE-06：核心契约、SQLite WAL、只读扫盘、App壳层、Treemap、快照Diff"),
    ("Phase 1: 安全清理、OTA 与写入雷达", "ISSUE-07 ~ ISSUE-11：TOCTOU删除、动态规则、Ed25519 OTA、FSEvents+libproc、PhotoHarbor联动"),
    ("Phase 2: 软件完整卸载与残留扫描", "ISSUE-12 ~ ISSUE-14：多信号身份图、废纸篓 Sentinel、卸载与残留界面"),
    ("Phase 3: 精确去重与端内 AI Protocol v1", "ISSUE-15 ~ ISSUE-16：SHA-256 精确去重与可选端内 AI 解释器"),
    ("Phase 4: 性能调优与系统级扩展", "ISSUE-17 ~ ISSUE-18：getattrlistbulk 并发升级与最小白名单 XPC / NL-to-SQL"),
]

PHASE_TO_MILESTONE = {
    "phase:0-insight": MILESTONES[0][0],
    "phase:1-clean": MILESTONES[1][0],
    "phase:2-uninstall": MILESTONES[2][0],
    "phase:3-dedupe-ai": MILESTONES[3][0],
    "phase:4-advanced": MILESTONES[4][0],
}


def run_gh(args: list[str], apply: bool) -> str:
    if not apply:
        print("[DRY-RUN] gh " + " ".join(args))
        return ""
    res = subprocess.run(["gh", *args], capture_output=True, text=True, check=False)
    if res.returncode != 0:
        raise RuntimeError(f"gh {' '.join(args)} failed: {res.stderr.strip()}")
    return res.stdout.strip()


def parse_issues(md_text: str) -> list[dict]:
    pattern = re.compile(r"^### (ISSUE-\d{2})：(.+)$", re.MULTILINE)
    matches = list(pattern.finditer(md_text))
    issues = []
    for idx, m in enumerate(matches):
        start = m.end()
        end = matches[idx + 1].start() if idx + 1 < len(matches) else len(md_text)
        raw_body = md_text[start:end]
        body = re.split(r"\n+(?:---\s*\n+)?##\s+", raw_body, maxsplit=1)[0].strip()
        issue_id = m.group(1)
        title = f"[{issue_id}] {m.group(2).strip()}"

        phase_match = re.search(r"`(phase:[^`]+)`", body)
        prio_match = re.search(r"`(priority:[^`]+)`", body)
        phase = phase_match.group(1) if phase_match else "phase:0-insight"
        prio = prio_match.group(1) if prio_match else "priority:P0"
        status = "status:ready" if issue_id == "ISSUE-01" else "status:blocked"

        issues.append(
            {
                "id": issue_id,
                "title": title,
                "body": body,
                "labels": [phase, prio, status],
                "milestone": PHASE_TO_MILESTONE.get(phase, MILESTONES[0][0]),
            }
        )
    return issues


def main() -> int:
    parser = argparse.ArgumentParser(description="Sync SpaceGuard labels, milestones, and issues to GitHub.")
    group = parser.add_mutually_exclusive_group()
    group.add_argument("--dry-run", action="store_true", help="Print gh commands without executing (default).")
    group.add_argument("--apply", action="store_true", help="Execute gh commands against Lorwy/SpaceGuard.")
    args = parser.parse_args()
    apply = bool(args.apply)

    if not ISSUES_DOC.exists():
        print(f"未找到拆卡文档: {ISSUES_DOC}", file=sys.stderr)
        return 1

    issues = parse_issues(ISSUES_DOC.read_text(encoding="utf-8"))
    print(f"解析到 {len(issues)} 张 Issue 卡片。")

    # 1. Sync Labels
    for name, color, desc in LABELS:
        run_gh(["label", "create", name, "--repo", REPO, "--color", color, "--description", desc, "--force"], apply)

    # 2. Sync Milestones
    existing_milestones: set[str] = set()
    if apply:
        out = run_gh(["api", f"repos/{REPO}/milestones?state=all"], True)
        for item in json.loads(out or "[]"):
            existing_milestones.add(item["title"])

    for m_title, m_desc in MILESTONES:
        if m_title not in existing_milestones:
            run_gh(
                ["api", f"repos/{REPO}/milestones", "-f", f"title={m_title}", "-f", f"description={m_desc}"],
                apply,
            )

    # 3. Sync Issues (idempotent by title check)
    existing_titles: set[str] = set()
    if apply:
        out = run_gh(["issue", "list", "--repo", REPO, "--state", "all", "--limit", "100", "--json", "title"], True)
        for item in json.loads(out or "[]"):
            existing_titles.add(item["title"])

    for iss in issues:
        if iss["title"] in existing_titles:
            print(f"[SKIP] 已存在: {iss['title']}")
            continue
        cmd = [
            "issue",
            "create",
            "--repo",
            REPO,
            "--title",
            iss["title"],
            "--body",
            iss["body"],
            "--milestone",
            iss["milestone"],
        ]
        for lbl in iss["labels"]:
            cmd.extend(["--label", lbl])
        run_gh(cmd, apply)

    return 0


if __name__ == "__main__":
    raise SystemExit(main())
