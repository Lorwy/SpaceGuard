#!/usr/bin/env bash
# SpaceGuard 正式发行版构建入口脚本（供本地发版与 GitHub Actions 共同调用）。
#
# 示例：
#   ./scripts/build_release.sh --version 1.0.0 --output-dir /private/tmp/SpaceGuard-Release-1.0.0
set -euo pipefail

script_dir="$(cd -P -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
exec /usr/bin/python3 "${script_dir}/release/package_release.py" "$@"
