#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")"
version="${1:-$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' '开发工具箱.app/Contents/Info.plist')}"
app_name="DeveloperToolbox.app"
dist_dir="$PWD/dist"
stage_dir="$(mktemp -d)"
trap 'rm -rf "$stage_dir"' EXIT

mkdir -p "$dist_dir"

staged_app="$stage_dir/$app_name"
mkdir -p "$staged_app/Contents/MacOS" "$staged_app/Contents/Resources/Scripts"
cp "开发工具箱.app/Contents/Info.plist" "$staged_app/Contents/Info.plist"
cp "开发工具箱.app/Contents/Resources/Toolbox.icns" "$staged_app/Contents/Resources/Toolbox.icns"

for script in \
    "Android Debug.command" \
    "鸿蒙 Debug.command" \
    "手机截图.command" \
    "清理项目构建产物.command" \
    "清理 Gradle 缓存.command" \
    "upload_symbol.command" \
    "toolbox-config.sh"; do
    install -m 755 "$script" "$staged_app/Contents/Resources/Scripts/$script"
done

# 只编译公开源码，避免打包本地扩展文件。
sources=(
    Sources/main.swift
    Sources/L10n.swift
    Sources/Models.swift
    Sources/UI.swift
    Sources/ProcessRunner.swift
    Sources/LogController.swift
    Sources/Toolbox.swift
)

echo "正在编译 Universal Binary (arm64 + x86_64)..."
xcrun swiftc -target arm64-apple-macos13.0 -O "${sources[@]}" -o "$stage_dir/DeveloperToolbox-arm64"
xcrun swiftc -target x86_64-apple-macos13.0 -O "${sources[@]}" -o "$stage_dir/DeveloperToolbox-x86_64"
lipo -create -output "$staged_app/Contents/MacOS/DeveloperToolbox" \
    "$stage_dir/DeveloperToolbox-arm64" "$stage_dir/DeveloperToolbox-x86_64"

echo "正在签名 $app_name..."
codesign --force --sign - "$staged_app"
codesign --verify --strict "$staged_app"

zip_path="$dist_dir/DeveloperToolbox-${version}-macOS-universal.zip"
rm -f "$zip_path"
echo "正在生成 ZIP: $zip_path"
ditto -c -k --sequesterRsrc --keepParent "$staged_app" "$zip_path"

dmg_root="$stage_dir/dmg"
mkdir -p "$dmg_root"
ditto "$staged_app" "$dmg_root/$app_name"
ln -s /Applications "$dmg_root/Applications"

dmg_path="$dist_dir/DeveloperToolbox-${version}-macOS-universal.dmg"
rm -f "$dmg_path"
echo "正在生成 DMG: $dmg_path"
hdiutil create -volname "Developer Toolbox" -srcfolder "$dmg_root" -ov -format UDZO "$dmg_path" >/dev/null

echo "发布包已生成："
ls -lh "$zip_path" "$dmg_path"
