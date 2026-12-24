#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")"
app="开发工具箱.app"
binary="$app/Contents/MacOS/DeveloperToolbox"
scripts_dest="$app/Contents/Resources/Scripts"

mkdir -p "$app/Contents/MacOS" "$scripts_dest"

echo "正在打包内置脚本到 $scripts_dest..."
for script in \
    "Android Debug.command" \
    "鸿蒙 Debug.command" \
    "手机截图.command" \
    "清理项目构建产物.command" \
    "清理项目空间.command" \
    "清理 Gradle 缓存.command" \
    "upload_symbol.command" \
    "toolbox-config.sh"; do
    install -m 755 "$script" "$scripts_dest/$script"
done

if [[ -f ./build.local.sh && -x ./build.local.sh ]]; then
    exec ./build.local.sh
fi

echo "正在编译 Sources/*.swift..."
xcrun swiftc -target "$(uname -m)-apple-macos13.0" -O -whole-module-optimization Sources/*.swift -o "$binary"

echo "正在重签 $app..."
codesign --force --sign - "$app"

echo "正在运行自检..."
"$binary" --check

echo "构建与自检完成。"
