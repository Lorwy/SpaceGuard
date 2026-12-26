#!/bin/bash
# 将当前干净提交离线封装为仅内部使用的 Apple Silicon 验收包。
set -euo pipefail
umask 077
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
export GIT_OPTIONAL_LOCKS=0

die() { printf '%s\n' "$*" >&2; exit 1; }
usage() { printf '用法：%s --output-dir /private/tmp/SpaceGuard-acceptance-UNIQUE\n' "$0"; }

if [[ $# -eq 1 && "$1" == --help ]]; then usage; exit 0; fi
[[ $# -eq 2 && "$1" == --output-dir && "$2" == /* && "$2" != */ ]] || { usage >&2; exit 2; }
[[ "$(uname -s)" == Darwin && "$(uname -m)" == arm64 ]] || die '需要 Apple Silicon macOS。'
version="$(sw_vers -productVersion)"
major="${version%%.*}"
[[ "$major" =~ ^[0-9]+$ && "$major" -ge 14 ]] || die '需要 macOS 14 或更新版本。'

script_dir="$(cd -P -- "$(dirname -- "$0")" && pwd)"
root="$(git -C "$script_dir" rev-parse --show-toplevel)"
git -C "$root" diff --quiet HEAD -- || die '请从跟踪文件干净的提交打包。'
head="$(git -C "$root" rev-parse --verify 'HEAD^{commit}')"
[[ "$head" =~ ^[a-f0-9]{40}$ ]] || die '无法确认当前 Git 提交。'
swift="$(xcrun --find swift)" || die '需要本地 Xcode Swift 工具链。'
swiftc="$(xcrun --find swiftc)" || die '需要本地 Swift 编译器。'
sdk="$(xcrun --sdk macosx --show-sdk-path)" || die '需要本地 macOS SDK。'
swift_version="$("$swift" --version)"
[[ "$swift_version" == *'Swift version 6.'* ]] || die '需要 Swift 6.x。'

name="$(basename -- "$2")"
[[ "$name" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,79}$ ]] || die '输出目录名须使用 1–80 个字母、数字、点、下划线或短横线。'
parent="$(cd -P -- "$(dirname -- "$2")" && pwd)" || die '输出目录的父目录必须已存在。'
system_tmp="$(cd -P -- "$(getconf DARWIN_USER_TEMP_DIR)" && pwd)" || die '无法确认系统临时目录。'
case "$parent/" in
    /private/tmp/*|"$system_tmp/"*) ;;
    *) die '只允许输出至 /private/tmp 或当前用户的系统临时目录。' ;;
esac
out="$parent/$name"
# 原子创建，仅操作这个新目录；已存在文件、目录及符号链接都不能覆盖。
mkdir -m 700 -- "$out" || die '拒绝覆盖：请指定全新的输出目录。'
scratch="$(mktemp -d "$out/.work.XXXXXXXX")"
trap 'rm -rf -- "$scratch"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
mkdir -p "$scratch/"{source,home,tmp,cache,config,security,stage,unpacked,probe}

# 从本地 Git 快照构建，彻底隔离原 checkout、编译缓存与默认用户路径。
git -C "$root" archive --format=tar "$head" | tar -xf - -C "$scratch/source"
export HOME="$scratch/home" CFFIXED_USER_HOME="$scratch/home" TMPDIR="$scratch/tmp/"
export CLANG_MODULE_CACHE_PATH="$scratch/cache/clang"
source_root="$scratch/source"
swift_scratch="$scratch/build"
spm=(--package-path "$source_root" --scratch-path "$swift_scratch"
     --cache-path "$scratch/cache" --config-path "$scratch/config" --security-path "$scratch/security"
     --disable-automatic-resolution)
"$swift" package "${spm[@]}" dump-package > "$scratch/manifest.json"
/usr/bin/python3 - "$scratch/manifest.json" <<'PY'
import json, sys
with open(sys.argv[1], encoding="utf-8") as handle:
    manifest = json.load(handle)
if manifest.get("dependencies") != []:
    raise SystemExit("验收封包仅接受没有外部依赖的本地 SwiftPM 清单。")
PY

# 封包需要 native SwiftPM 生成的 release.yaml 与资源访问器。
# Swift 6.4 的默认后端不保证这种布局；构建和路径查询必须使用同一套参数。
release_build=("${spm[@]}" --build-system native -c release --arch arm64 -Xswiftc -warnings-as-errors)
printf '构建 %s（arm64，release，SwiftPM native）\n' "$head"
"$swift" build "${release_build[@]}" > "$out/build.log" 2>&1 ||
    { tail -80 "$out/build.log" >&2; die 'SwiftPM native 严格构建失败；请确认所用 Swift 6 工具链仍支持 native 后端。'; }
bin_path="$("$swift" build "${release_build[@]}" --show-bin-path 2>> "$out/build.log")" ||
    die '无法取得 SwiftPM native 产物路径，请检查 build.log。'
app="$scratch/stage/SpaceGuard.app"

# 仅调整临时 SwiftPM 衍生访问器。使用该工具链生成的编译/链接参数，格式变化时明确停止。
/usr/bin/python3 - "$swift_scratch" "$bin_path" "$app" "$scratch" "$head" > "$out/package.log" 2>&1 <<'PY' ||
import json, plistlib, shutil, subprocess, sys
from pathlib import Path

build, binary, app, scratch = map(Path, sys.argv[1:5])
commit = sys.argv[5]
bundle_name = "SpaceGuard_SpaceGuardApp.bundle"
original_resources = binary / bundle_name
accessor = binary / "SpaceGuardApp.build/DerivedSources/resource_bundle_accessor.swift"
manifest = build / "release.yaml"
has_localization = (
    (original_resources / "Localizable.xcstrings").is_file()
    or (
        (original_resources / "zh-Hans.lproj/Localizable.strings").is_file()
        and (original_resources / "en.lproj/Localizable.strings").is_file()
    )
)
if not (has_localization and all(item.is_file() for item in (
    original_resources / "Info.plist", accessor, manifest
))):
    raise SystemExit("当前 SwiftPM 未生成预期资源、访问器或编译描述，未生成可分发包。")
if not accessor.resolve().is_relative_to(build.resolve()):
    raise SystemExit("资源访问器不在独立构建目录。")
contents = app / "Contents"
exe = contents / "MacOS/SpaceGuard"
exe.parent.mkdir(parents=True)
resources = contents / "Resources"
resources.mkdir()
shutil.copytree(original_resources, resources / bundle_name)
app_icon_src = original_resources / "AppIcon.icns"
if app_icon_src.is_file():
    shutil.copy2(app_icon_src, resources / "AppIcon.icns")
info_plist = {
    "CFBundleIdentifier": "local.spaceguard.acceptance",
    "CFBundleName": "SpaceGuard",
    "CFBundleDisplayName": "SpaceGuard",
    "CFBundleExecutable": "SpaceGuard",
    "CFBundleVersion": "1",
    "CFBundleShortVersionString": "1.0",
    "CFBundleInfoDictionaryVersion": "6.0",
    "CFBundlePackageType": "APPL",
    "LSMinimumSystemVersion": "14.0",
    "SpaceGuardGitCommit": commit,
}
if (resources / "AppIcon.icns").is_file():
    info_plist["CFBundleIconFile"] = "AppIcon"
with (contents / "Info.plist").open("wb") as handle:
    plistlib.dump(info_plist, handle)

commands = []
try:
    for line in manifest.read_text(encoding="utf-8").splitlines():
        if line.startswith("    args: ["):
            command = json.loads(line.split("args: ", 1)[1])
            if "-module-name" in command and command[command.index("-module-name") + 1] == "SpaceGuardApp":
                commands.append(command)
    compile_app, = [c for c in commands if "-emit-dependencies" in c]
    link_app, = [c for c in commands if "-emit-dependencies" not in c and "-o" in c]
    expected_source_list = binary / "SpaceGuardApp.build/sources"
    if str(accessor) not in expected_source_list.read_text(encoding="utf-8"):
        raise ValueError("编译清单未包含衍生资源访问器")
    if Path(link_app[link_app.index("-o") + 1]) != binary / "SpaceGuardApp":
        raise ValueError("编译描述的链接输出目标异常")
except (OSError, IndexError, ValueError) as error:
    raise SystemExit(f"当前 SwiftPM 编译描述不兼容，停止打包：{error}")
link_app[link_app.index("-o") + 1] = str(exe)
standalone_accessor = """import Foundation

extension Foundation.Bundle {
    static let module: Bundle = {
        guard let url = Bundle.main.resourceURL,
              let bundle = Bundle(url: url.appendingPathComponent("SpaceGuard_SpaceGuardApp.bundle")) else {
            Swift.fatalError("Bundled SpaceGuard resources are unavailable.")
        }
        return bundle
    }()
}
"""
(scratch / "resource_bundle_accessor.swift").write_text(standalone_accessor, encoding="utf-8")
original = accessor.read_bytes()
try:
    accessor.write_text(standalone_accessor, encoding="utf-8")
    subprocess.run(compile_app, check=True)
    subprocess.run(link_app, check=True)
finally:
    accessor.write_bytes(original)
PY
    { tail -60 "$out/package.log" >&2; die '资源封装编译失败。'; }

verify_app() {
    local bundle="$1"
    plutil -lint "$bundle/Contents/Info.plist"
    [[ "$(lipo -archs "$bundle/Contents/MacOS/SpaceGuard")" == arm64 ]] || die '应用并非仅 arm64。'
    [[ "$(/usr/libexec/PlistBuddy -c 'Print :SpaceGuardGitCommit' "$bundle/Contents/Info.plist")" == "$head" ]] ||
        die '应用提交标记与仓库不一致。'
    codesign --verify --deep --strict "$bundle"
}
codesign_target="$app"
if [[ -d "$app/Contents/MacOS/SpaceGuard.dSYM" ]]; then
    mv -- "$app/Contents/MacOS/SpaceGuard.dSYM" "$out/SpaceGuard.dSYM"
fi
strip -x "$app/Contents/MacOS/SpaceGuard" >> "$out/package.log" 2>&1
codesign --force --sign - "$codesign_target" >> "$out/package.log" 2>&1
verify_app "$app" >> "$out/package.log" 2>&1
archive="$scratch/stage/SpaceGuard-acceptance-arm64-${head:0:7}.zip"
ditto -c -k --sequesterRsrc --keepParent "$app" "$archive"
ditto -x -k "$archive" "$scratch/unpacked"
verify_app "$scratch/unpacked/SpaceGuard.app" >> "$out/package.log" 2>&1

# 只在解包副本替换入口为无 GUI 探针；成品保持已验签且从不启动。
probe="$scratch/probe/SpaceGuard.app"
ditto "$scratch/unpacked/SpaceGuard.app" "$probe"
"$swiftc" -sdk "$sdk" -target arm64-apple-macosx14.0 -warnings-as-errors "$scratch/resource_bundle_accessor.swift" \
    "$source_root/Sources/SpaceGuardApp/App/AppLocalization.swift" \
    "$source_root/scripts/acceptance_resource_probe.swift" -o "$probe/Contents/MacOS/SpaceGuard"
(cd "$scratch/probe" && "$probe/Contents/MacOS/SpaceGuard") | tee "$out/resource-probe.log"
mv -- "$app" "$archive" "$out/"
(cd "$out" && shasum -a 256 "$(basename -- "$archive")" > SHA256SUMS)
printf 'COMMIT=%s\nARCH=arm64\nMACOS_MIN=14.0\nSIGNING=ad-hoc\n' "$head" > "$out/build-info.txt"
printf '仅内部验收产物完成：%s\n' "$out"
