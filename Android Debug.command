#!/bin/bash
set -euo pipefail
if [ "${1:-}" = --list-devices ]; then
  "$HOME/Library/Android/sdk/platform-tools/adb" devices -l | /usr/bin/awk '$2=="device" {print $1 "\t" $0}'
  exit
fi
trap 'status=$?; echo; if [ "$status" -ne 0 ]; then echo "执行失败（${status}），请查看上面的信息。"; fi; if [ -t 0 ] && [ -t 1 ]; then read -r -n 1 -s -p "按任意键关闭窗口..." _ || true; echo; fi' EXIT

now_ms() {
  /usr/bin/python3 -c 'import time; print(int(time.time() * 1000))' 2>/dev/null || echo $(( $(date +%s) * 1000 ))
}

format_ms() {
  local ms=$1
  /usr/bin/awk -v ms="$ms" 'BEGIN { printf "%.1fs", ms / 1000.0 }'
}

build_mode=debug
if [[ "${1:-}" == --release ]]; then
  build_mode=release
  shift
  case "${1:-}" in 1|2) ;; *) echo '请选择 Release 打包操作。'; exit 2 ;; esac
fi

source "$(dirname -- "${BASH_SOURCE[0]}")/toolbox-config.sh"
project=$(toolbox_project AndroidProject)
adb="$HOME/Library/Android/sdk/platform-tools/adb"
export JAVA_HOME="${JAVA_HOME:-$(/usr/libexec/java_home -v 21)}"
export PATH="$JAVA_HOME/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
cd "$project"
if [[ "${1:-}" == --rebuild-channel ]]; then
  channel_task=$(toolbox_require AndroidChannelTask)
  echo "Android 渠道重打包：当前分支 $(git branch --show-current)"
  if [[ "${TOOLBOX_MANAGED_REAPER:-0}" == "1" ]]; then
    exec ./gradlew "$channel_task" --no-configuration-cache
  else
    exec ./gradlew "$channel_task" --no-configuration-cache --no-daemon
  fi
fi
echo "Android ${build_mode}：当前分支 $(git branch --show-current)"
if [ "$#" -gt 0 ]; then
  choice=$1
else
  echo '1. 仅打包   2. 打包、安装并启动   其他键退出'
  read -r -p '请选择：' choice
fi
case "$choice" in 1|2) ;; *) exit 0 ;; esac

device_abi=""
if [ "$choice" = 2 ]; then
  package=$(toolbox_require AndroidPackage)
  device_list=$("$adb" devices | awk 'NR>1 && $2=="device" {print $1}')
  devices=()
  while IFS= read -r serial; do
    [ -z "$serial" ] || devices+=("$serial")
  done <<< "$device_list"
  if [ "${#devices[@]}" -eq 0 ]; then
    echo '没有找到已授权的 Android 设备。'
    "$adb" devices
    exit 1
  fi
  if [ "$#" -gt 0 ]; then
    device=${2:-}
    if [ -z "$device" ] || ! printf '%s\n' "${devices[@]}" | /usr/bin/grep -Fxq -- "$device"; then
      echo '所选 Android 设备已断开或未授权。'
      exit 1
    fi
  elif [ "${#devices[@]}" -eq 1 ]; then
    device="${devices[0]}"
  else
    echo '请选择要安装的设备：'
    labels=()
    for serial in "${devices[@]}"; do
      model=$("$adb" -s "$serial" shell getprop ro.product.model 2>/dev/null | tr -d '\r' || true)
      labels+=("${model:-型号未知} ($serial)")
    done
    PS3='输入设备编号：'
    select label in "${labels[@]}" '取消'; do
      if [ "$label" = '取消' ]; then exit 0; fi
      if [ -n "$label" ]; then
        for ((i=0; i<${#labels[@]}; i++)); do
          if [ "$label" = "${labels[i]}" ]; then device="${devices[i]}"; break; fi
        done
        break
      fi
      echo '请输入列表中的编号。'
    done
    [ -n "${device:-}" ] || exit 1
  fi
  echo "目标设备：$device"
  if [[ "$build_mode" == debug && "${ANDROID_DISABLE_ABI_INJECTION:-0}" != "1" ]]; then
    device_abi=$("$adb" -s "$device" shell getprop ro.product.cpu.abi 2>/dev/null | tr -d '\r\n' || true)
    case "$device_abi" in
      arm64-v8a|armeabi-v7a|x86_64|x86)
        echo "定向架构加速：仅打包目标真机 ABI ($device_abi)"
        ;;
      *)
        device_abi=""
        ;;
    esac
  fi
fi

profile=Debug
if [[ "$build_mode" == release ]]; then profile=Release; fi
task=$(toolbox_require "Android${profile}Task")
metadata=$(toolbox_require "Android${profile}Metadata")

t_build_start=$(now_ms)
gradle_args=("$task")
if [[ "$build_mode" == release ]]; then
  if [[ -n "${ANDROID_RELEASE_JVMARGS:-}" ]]; then
    # 显式指定自定义堆参数时使用独立非驻留进程，避免派生第二个常驻 Daemon。
    gradle_args+=(--no-daemon "-Dorg.gradle.jvmargs=$ANDROID_RELEASE_JVMARGS")
  elif [[ "${TOOLBOX_MANAGED_REAPER:-0}" != "1" ]]; then
    gradle_args+=(--no-daemon)
  fi
else
  # Debug 模式启用并行与构建缓存；安装到真机时按目标设备 ABI 定向打包以大幅提速。
  gradle_args+=(--parallel --build-cache)
  if [[ -n "$device_abi" ]]; then
    gradle_args+=("-Pandroid.injected.build.abi=$device_abi")
  fi
fi
./gradlew "${gradle_args[@]}"
t_build_end=$(now_ms)
build_ms=$((t_build_end - t_build_start))

metadata="$project/$metadata"
[ -f "$metadata" ] || { echo "找不到构建元数据：$metadata"; exit 1; }
apk_count=$(/usr/bin/plutil -extract elements raw -o - "$metadata" 2>/dev/null || echo 0)
[ "$apk_count" = "1" ] || { echo "APK 数量不是一个（实际：$apk_count），请检查构建产物"; exit 1; }
apk_file=$(/usr/bin/plutil -extract elements.0.outputFile raw -o - "$metadata")
apk="$(dirname -- "$metadata")/$apk_file"
[ -f "$apk" ] || { echo "找不到 APK：$apk"; exit 1; }
echo "打包完成：$apk"
if [[ "$choice" = 1 ]]; then
  echo "[阶段耗时] 编译 $(format_ms "$build_ms")"
  open -R "$apk"
fi
if [ "$choice" = 2 ]; then
  t_install_start=$(now_ms)
  "$adb" -s "$device" install -r -t "$apk"
  t_install_end=$(now_ms)
  install_ms=$((t_install_end - t_install_start))

  t_launch_start=$(now_ms)
  launcher_component=$("$adb" -s "$device" shell cmd package resolve-activity --brief "$package" 2>/dev/null | tr -d '\r' | tail -n 1 || true)
  if [[ "$launcher_component" == */* && "$launcher_component" != *"No activity"* ]]; then
    "$adb" -s "$device" shell am start -W -n "$launcher_component" >/dev/null 2>&1 || \
      "$adb" -s "$device" shell monkey -p "$package" -c android.intent.category.LAUNCHER 1
  else
    "$adb" -s "$device" shell monkey -p "$package" -c android.intent.category.LAUNCHER 1
  fi
  t_launch_end=$(now_ms)
  launch_ms=$((t_launch_end - t_launch_start))
  echo "[阶段耗时] 编译 $(format_ms "$build_ms") · 安装 $(format_ms "$install_ms") · 启动 $(format_ms "$launch_ms")"
  echo '已发送启动请求，请在设备上确认应用运行。'
fi
