#!/usr/bin/env bash
# SpaceGuard 跨语言代码重复率本地棘轮门禁（对齐 RsPlayer 工程规范）。
#
# 配置见仓库根 `.jscpd.json`：threshold 为「棘轮」上限，只允许下调、严禁上调或扩大 ignore。
# 用法：
#   scripts/check_duplication.sh            # 门禁模式（控制台输出摘要）
#   scripts/check_duplication.sh --report   # 额外在 .build/jscpd 生成 HTML/JSON 明细报告
set -euo pipefail

MIN_NODE_MAJOR=22
MIN_NODE_MINOR=12
MIN_NODE_PATCH=0
MIN_NODE_VERSION="${MIN_NODE_MAJOR}.${MIN_NODE_MINOR}.${MIN_NODE_PATCH}"

JSCPD_VERSION="4.3.0"
COMMANDER_VERSION="15.1.0"
COLORS_VERSION="1.4.0"
FS_EXTRA_VERSION="11.4.1"

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root"

if ! command -v node >/dev/null 2>&1 || ! command -v npx >/dev/null 2>&1; then
  echo "[dup-check] 未找到 node 或 npx，请安装 Node.js >= ${MIN_NODE_VERSION}" >&2
  exit 2
fi

raw_node_ver="$(node -v 2>/dev/null || true)"
clean_node_ver="${raw_node_ver#v}"
clean_node_ver="${clean_node_ver%%[-+]*}"
IFS='.' read -r node_major node_minor node_patch _ <<< "${clean_node_ver}"
if [[ ! "${node_major:-}" =~ ^[0-9]+$ || ! "${node_minor:-}" =~ ^[0-9]+$ || ! "${node_patch:-}" =~ ^[0-9]+$ ]]; then
  echo "[dup-check] 无法解析 Node.js 版本 '${raw_node_ver}'，要求 Node.js >= ${MIN_NODE_VERSION}" >&2
  exit 2
fi

if (( node_major < MIN_NODE_MAJOR )) \
  || (( node_major == MIN_NODE_MAJOR && node_minor < MIN_NODE_MINOR )) \
  || (( node_major == MIN_NODE_MAJOR && node_minor == MIN_NODE_MINOR && node_patch < MIN_NODE_PATCH )); then
  echo "[dup-check] 当前 Node.js ${raw_node_ver} 低于最低要求 >= ${MIN_NODE_VERSION}" >&2
  exit 2
fi

extra_args=()
if (( $# > 1 )) || { (( $# == 1 )) && [[ "$1" != "--report" ]]; }; then
  echo "用法: scripts/check_duplication.sh [--report]" >&2
  exit 2
fi
if [[ "${1:-}" == "--report" ]]; then
  extra_args+=(--reporters "console,html,json" --output ".build/jscpd")
fi

npx --yes \
  --package="jscpd@${JSCPD_VERSION}" \
  --package="commander@${COMMANDER_VERSION}" \
  --package="colors@${COLORS_VERSION}" \
  --package="fs-extra@${FS_EXTRA_VERSION}" \
  jscpd --config .jscpd.json "${extra_args[@]+"${extra_args[@]}"}" .
