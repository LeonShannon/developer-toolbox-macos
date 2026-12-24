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

file_mtime() {
  /usr/bin/stat -f '%m' "$1" 2>/dev/null || echo 0
}

artifact_mtime() {
  local meta="$1"
  [ -f "$meta" ] || { echo 0; return; }
  local apk_name apk_path m_mtime a_mtime
  apk_name=$(/usr/bin/plutil -extract elements.0.outputFile raw -o - "$meta" 2>/dev/null || true)
  [ -n "$apk_name" ] || { echo 0; return; }
  apk_path="$(dirname -- "$meta")/$apk_name"
  [ -f "$apk_path" ] || { echo 0; return; }
  m_mtime=$(file_mtime "$meta")
  a_mtime=$(file_mtime "$apk_path")
  if [ "$a_mtime" -gt "$m_mtime" ]; then
    echo "$a_mtime"
  else
    echo "$m_mtime"
  fi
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
build_start_sec=$((t_build_start / 1000))
gradle_args=("$task" --parallel --build-cache)
if [[ "$build_mode" == release ]]; then
  if [[ -n "${ANDROID_RELEASE_JVMARGS:-}" ]]; then
    # 显式指定自定义堆参数时使用独立非驻留进程，避免派生第二个常驻 Daemon。
    gradle_args+=(--no-daemon "-Dorg.gradle.jvmargs=$ANDROID_RELEASE_JVMARGS")
  elif [[ "${TOOLBOX_MANAGED_REAPER:-0}" != "1" ]]; then
    gradle_args+=(--no-daemon)
  fi
else
  # Debug 模式安装到真机时按目标设备 ABI 定向打包；仅打包时可通过 ANDROID_DEBUG_PACKAGE_ABI 指定单架构提速。
  if [[ -z "$device_abi" && "${ANDROID_DISABLE_ABI_INJECTION:-0}" != "1" && -n "${ANDROID_DEBUG_PACKAGE_ABI:-}" ]]; then
    device_abi="$ANDROID_DEBUG_PACKAGE_ABI"
    echo "定向架构加速（仅打包）：仅打包指定 ABI ($device_abi)"
  fi
  if [[ -n "$device_abi" ]]; then
    gradle_args+=("-Pandroid.injected.build.abi=$device_abi")
  fi
fi
./gradlew "${gradle_args[@]}"
t_build_end=$(now_ms)
build_ms=$((t_build_end - t_build_start))

outputs_metadata="$project/$metadata"
intermediates_metadata="$outputs_metadata"
if [[ "$outputs_metadata" == *"/outputs/apk/"* ]]; then
  intermediates_metadata="${outputs_metadata/\/outputs\/apk\///intermediates/apk/}"
fi

selected_metadata="$outputs_metadata"
if [[ -n "$device_abi" && "$intermediates_metadata" != "$outputs_metadata" ]]; then
  # AGP 传入 -Pandroid.injected.build.abi 时会将 APK 与 output-metadata.json 输出到 intermediates/apk/ 而非 outputs/apk/。
  inter_mtime=$(artifact_mtime "$intermediates_metadata")
  out_mtime=$(artifact_mtime "$outputs_metadata")
  if [ "$inter_mtime" -ge "$build_start_sec" ] && [ "$inter_mtime" -ge "$out_mtime" ]; then
    selected_metadata="$intermediates_metadata"
  elif [ "$out_mtime" -ge "$build_start_sec" ]; then
    selected_metadata="$outputs_metadata"
  elif [ "$inter_mtime" -gt 0 ]; then
    selected_metadata="$intermediates_metadata"
  fi
fi
metadata="$selected_metadata"

[ -f "$metadata" ] || { echo "找不到构建元数据：$metadata"; exit 1; }
apk_count=$(/usr/bin/plutil -extract elements raw -o - "$metadata" 2>/dev/null || echo 0)
[ "$apk_count" = "1" ] || { echo "APK 数量不是一个（实际：$apk_count），请检查构建产物"; exit 1; }
apk_file=$(/usr/bin/plutil -extract elements.0.outputFile raw -o - "$metadata")
apk="$(dirname -- "$metadata")/$apk_file"
[ -f "$apk" ] || { echo "找不到 APK：$apk"; exit 1; }
apk_mtime=$(file_mtime "$apk")
apk_mtime_fmt=$(/usr/bin/stat -f '%Sm' -t '%Y-%m-%d %H:%M:%S' "$apk" 2>/dev/null || true)
echo "打包完成：$apk${apk_mtime_fmt:+（产物时间：$apk_mtime_fmt）}"
if [ "$apk_mtime" -lt "$build_start_sec" ]; then
  echo "提示：APK 修改时间早于本次构建（通常为 Gradle UP-TO-DATE 复用缓存），请确认改动已生效。"
fi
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
