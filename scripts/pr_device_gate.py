#!/usr/bin/env python3
"""在启动模型或创建 worktree 前，只读核验 PR 作者与返工设备。"""
import argparse
import json
import re
import socket
import subprocess
import sys

AGENTS = {"antigravity", "chatgpt-dot", "qoder", "dsh", "doubao-dot", "codex"}
SHA = re.compile(r"[a-f0-9]{40}")
DEVICE = re.compile(r"[a-z0-9][a-z0-9.-]{0,79}", re.IGNORECASE)
FIELD = re.compile(r"^<!--\s*(spaceguard-(?:agent|fix-device))\s*:\s*([^\r\n]*?)\s*-->$", re.MULTILINE)


def gh_json(path, paginate=False):
    args = ["gh", "api", path]
    if paginate:
        args += ["--paginate", "--slurp"]
    result = subprocess.run(args, check=True, capture_output=True, text=True, timeout=30)
    return json.loads(result.stdout)


def decide(mode, agent, device, expected_head, before, commits, after):
    """成功返回可开工原因；其他情况抛异常，禁止调用者继续。"""
    if mode not in {"review", "repair"} or agent not in AGENTS or not DEVICE.fullmatch(device):
        raise ValueError("未知 Agent、设备或操作")
    if not SHA.fullmatch(expected_head):
        raise ValueError("须提供完整、准确的待处理 HEAD")
    for pr in (before, after):
        if pr["state"] != "open" or pr.get("draft") or pr["head"]["sha"] != expected_head:
            raise ValueError("PR 未开放、为草稿或 HEAD 已变更")
    body = before.get("body") or ""
    if body != (after.get("body") or ""):
        raise ValueError("读取期间 PR 登记发生变化，重新检查")
    if not commits or len(commits) != before["commits"] or len(commits) != after["commits"]:
        raise ValueError("未能核对完整提交清单")
    if commits[-1]["sha"] != expected_head:
        raise ValueError("提交清单与待处理 HEAD 不一致")
    fields = {}
    for key, value in FIELD.findall(body):
        if key in fields:
            raise ValueError("设备或 Agent 登记重复")
        fields[key] = value.strip()
    authors = {(commit["commit"].get("author") or {}).get("name", "").strip().lower() for commit in commits}
    if len(authors) != 1 or not authors <= AGENTS:
        raise ValueError("提交作者无法唯一核对，须维护者确认")
    author = next(iter(authors))
    declared = fields.get("spaceguard-agent")
    if declared is not None and declared.lower() != author:
        raise ValueError("PR 登记与提交作者不一致")
    if mode == "review":
        if agent == author:
            raise ValueError("同 Agent 禁止自审，换电脑也不例外")
        return "不同 Agent；继续按独立审核和合并规则执行"
    owner = fields.get("spaceguard-fix-device", "")
    if author != agent:
        raise ValueError("返工须由原逻辑 Agent 处理")
    if declared is None or not DEVICE.fullmatch(owner):
        raise ValueError("返工设备未登记，须维护者明确交接")
    if owner.lower() != device.lower():
        raise ValueError("本机不是登记返工设备，仅观察")
    return "本机是登记返工设备；继续按该 HEAD 的未解决审核意见执行"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("mode", choices=("review", "repair"))
    parser.add_argument("--repo", default="Lorwy/SpaceGuard")
    parser.add_argument("--pr", type=int, required=True)
    parser.add_argument("--agent", required=True)
    parser.add_argument("--device", default=socket.gethostname().split(".")[0])
    parser.add_argument("--head", required=True, help="巡检已取得的 40 位完整 HEAD")
    args = parser.parse_args()
    if args.pr <= 0 or not re.fullmatch(r"[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+", args.repo):
        parser.error("仓库或 PR 编号无效")
    path = f"repos/{args.repo}/pulls/{args.pr}"
    try:
        before = gh_json(path)
        pages = gh_json(path + "/commits?per_page=100", paginate=True)
        after = gh_json(path)
        result = decide(args.mode, args.agent.lower(), args.device, args.head, before,
                        [commit for page in pages for commit in page], after)
    except (OSError, subprocess.SubprocessError, KeyError, TypeError, AttributeError, ValueError) as exc:
        # 不回显服务原文、凭据、路径或 PR 正文。
        message = str(exc) if type(exc) is ValueError else "无法核对 GitHub 状态"
        print(f"SKIP: {message}", file=sys.stderr)
        return 1
    print(f"ALLOW: {result}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
