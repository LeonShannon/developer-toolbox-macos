#!/bin/bash
set -euo pipefail
if [ "${1:-}" = --list-devices ]; then
  /Applications/DevEco-Studio.app/Contents/sdk/default/openharmony/toolchains/hdc list targets |
    /usr/bin/awk 'NF == 1 && $1 != "[Empty]" {print $1 "\t" $1}'
  exit
fi
trap 'status=$?; echo; if [ "$status" -ne 0 ]; then echo "执行失败（${status}），请查看上面的信息。"; fi; if [ -t 0 ] && [ -t 1 ]; then read -r -p "按回车关闭窗口..." _ || true; fi' EXIT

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
project=$(toolbox_project HarmonyProject)
studio=/Applications/DevEco-Studio.app/Contents
hdc="$studio/sdk/default/openharmony/toolchains/hdc"
export DEVECO_SDK_HOME="$studio/sdk"
export HVIGOR_USER_HOME="$project/.hvigor_user_home"
export PATH="$studio/tools/node/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
cd "$project"
echo "鸿蒙 ${build_mode}：当前分支 $(git branch --show-current)"
if [ "$#" -gt 0 ]; then
  choice=$1
else
  echo '1. 仅打包   2. 打包、安装并启动   其他键退出'
  read -r -p '请选择：' choice
fi
case "$choice" in 1|2) ;; *) exit 0 ;; esac

if [ "$choice" = 2 ]; then
  package=$(toolbox_require HarmonyPackage)
  ability=$(toolbox_require HarmonyAbility)
  devices=$("$hdc" list targets | sed '/^\[Empty\]$/d; /^$/d')
  count=$(printf '%s\n' "$devices" | awk 'NF {n++} END {print n+0}')
  if [ "$#" -gt 0 ]; then
    if [ -z "${2:-}" ] || ! printf '%s\n' "$devices" | /usr/bin/grep -Fxq -- "$2"; then
      echo '所选鸿蒙设备已断开或未授权。'
      exit 1
    fi
    devices=$2
  elif [ "$count" -ne 1 ]; then
    echo "请只连接并授权一台鸿蒙设备，当前可用设备数：$count"
    "$hdc" list targets
    exit 1
  fi
  device="$devices"
  echo "目标设备：$device"
fi

profile=Debug
is_release_app=0
# Release 单独出包打 .app（上架格式）；安装到真机调试仍使用调试签名 .hap。
if [[ "$build_mode" == release && "$choice" == 1 ]]; then
  profile=Release
  is_release_app=1
fi
product=$(toolbox_require "Harmony${profile}Product")
if [[ "$is_release_app" == 1 ]]; then
  hvigor_args=(
    assembleApp
    --mode project
    -p "product=$product"
    -p "buildMode=$build_mode"
    --analyze=false
    --parallel
    --incremental
  )
else
  module=$(toolbox_require HarmonyModule)
  hap=$(toolbox_require "Harmony${profile}Hap")
  hvigor_args=(
    assembleHap
    --mode module
    -p "product=$product"
    -p "buildMode=$build_mode"
    -p "module=$module"
    --analyze=false
    --parallel
    --incremental
  )
fi
if [[ "$build_mode" == release ]]; then
  # 工具箱托管时复用热态 Hvigor Daemon 提速（Release 结束后 3 分钟由回收器自动释放内存）；独立执行时保持非驻留。
  if [[ "${TOOLBOX_MANAGED_REAPER:-0}" != "1" ]]; then
    hvigor_args+=(
      --no-daemon
      -c properties.hvigor.enableMemoryCache=false
      -c properties.hvigor.pool.cache.capacity=0
    )
  fi
  node_options="${HARMONY_RELEASE_NODE_OPTIONS:---max-old-space-size=6144}"
else
  # Debug 高频构建：工具箱托管时启用守护进程与内存缓存以提速，空闲后由工具箱定时回收；独立执行时仍保持非驻留。
  if [[ "${TOOLBOX_MANAGED_REAPER:-0}" != "1" ]]; then
    hvigor_args+=(
      --no-daemon
      -c properties.hvigor.enableMemoryCache=false
      -c properties.hvigor.pool.cache.capacity=0
    )
  fi
  node_options="${HARMONY_DEBUG_NODE_OPTIONS:---max-old-space-size=4096}"
fi

t_build_start=$(now_ms)
NODE_OPTIONS="${NODE_OPTIONS:+$NODE_OPTIONS }$node_options" \
  "$studio/tools/hvigor/bin/hvigorw" "${hvigor_args[@]}"
t_build_end=$(now_ms)
build_ms=$((t_build_end - t_build_start))

if [[ "$is_release_app" == 1 ]]; then
  app_rel=$(toolbox_get HarmonyReleaseApp || true)
  if [[ -n "$app_rel" ]]; then
    artifact="$project/$app_rel"
  else
    output_dir="$project/build/outputs/$product"
    artifact=""
    latest_mtime=0
    while IFS= read -r -d '' candidate; do
      mtime=$(/usr/bin/stat -f '%m' "$candidate" 2>/dev/null || echo 0)
      if [[ "$mtime" -ge "$latest_mtime" ]]; then
        latest_mtime="$mtime"
        artifact="$candidate"
      fi
    done < <(/usr/bin/find "$output_dir" -maxdepth 2 -type f -name '*-signed.app' -print0 2>/dev/null)
  fi
  if [[ -z "$artifact" || ! -f "$artifact" ]]; then
    if [[ -n "$app_rel" ]]; then
      echo "找不到已签名 APP：$artifact"
    else
      echo "找不到已签名 APP，请检查 $output_dir 或在配置中设置 HarmonyReleaseApp。"
    fi
    exit 1
  fi
  echo "打包完成：$artifact"
  echo "[阶段耗时] 编译 $(format_ms "$build_ms")"
  open -R "$artifact"
else
  hap="$project/$hap"
  [ -f "$hap" ] || { echo "找不到已签名 HAP：$hap"; exit 1; }
  echo "打包完成：$hap"
  if [[ "$choice" = 1 ]]; then
    echo "[阶段耗时] 编译 $(format_ms "$build_ms")"
    open -R "$hap"
  fi
  if [ "$choice" = 2 ]; then
    t_install_start=$(now_ms)
    result=$("$hdc" -t "$device" install -r "$hap" 2>&1) || {
      echo "$result"
      if [[ "$result" == *"9568322"* || "$result" == *"9568289"* || "$result" == *"signature"* ]]; then
        echo "提示：检测到签名或版本冲突，可先在设备上卸载旧版应用，或执行：hdc -t $device uninstall $package"
      fi
      exit 1
    }
    t_install_end=$(now_ms)
    install_ms=$((t_install_end - t_install_start))
    echo "$result"
    if [[ "$result" != *"install bundle successfully"* ]]; then
      if [[ "$result" == *"9568322"* || "$result" == *"9568289"* || "$result" == *"signature"* ]]; then
        echo "提示：检测到签名或版本冲突，可先在设备上卸载旧版应用，或执行：hdc -t $device uninstall $package"
      fi
      echo '安装未确认成功，请检查上方输出。'
      exit 1
    fi
    t_launch_start=$(now_ms)
    result=$("$hdc" -t "$device" shell aa start -a "$ability" -b "$package" 2>&1) || { echo "$result"; exit 1; }
    t_launch_end=$(now_ms)
    launch_ms=$((t_launch_end - t_launch_start))
    echo "$result"
    [[ "$result" == *"start ability successfully"* ]] || { echo '启动未确认成功，请检查上方输出。'; exit 1; }
    echo "[阶段耗时] 编译 $(format_ms "$build_ms") · 安装 $(format_ms "$install_ms") · 启动 $(format_ms "$launch_ms")"
    echo '已发送启动请求，请在设备上确认应用运行。'
  fi
fi
