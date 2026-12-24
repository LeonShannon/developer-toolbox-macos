#!/bin/bash
# 清理项目空间：覆盖 清理项目构建产物.command 未涉及的大头
#   - .migbot 遥测上报队列（积压）
#   - spec/ 下 gitignore 的运行时产物
#   - release-regression 历史回归批次
#   - 构建产物与 hvigor 缓存
#
# 安全不变量：只动 git 判定为「已忽略且无未忽略例外」的路径，绝不碰 tracked 或未忽略文件。
# 默认预览；加 --apply 才执行，且一律移入废纸篓（支持 --restore 还原）。
set -euo pipefail

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
exec /usr/bin/env python3 - "$script_dir" "$@" 3<&0 <<'PY'
import argparse
import errno
import json
import os
import plistlib
import shutil
import subprocess
import sys
import tempfile
import time
from datetime import datetime, timezone
from pathlib import Path

SCRIPT_DIR = Path(sys.argv[1])
CONFIG_CANDIDATES = (
    SCRIPT_DIR / "toolbox.local.plist",
    Path.home() / "Library/Application Support/DeveloperToolbox/toolbox.local.plist",
)
LEDGER_PATH = Path.home() / "Library/Logs/DeveloperToolbox/space-cleanup.jsonl"


def resolve_days(days_override, category):
    """--days 显式给 0 也必须生效，不能被 or 的假值判断吞掉。"""
    return CATEGORY_DAYS[category] if days_override is None else days_override


# 各类目的默认保留天数。outbox 用文件名时间戳判定，其余用目录树最新 mtime。
CATEGORY_DAYS = {
    "migbot_outbox": 30,
    "spec_work": 30,
    "spec_screenshots": 30,
    "spec_cache": 14,
    "regression": 30,
    "build_products": 21,
    "hvigor_cache": 21,
}

# 默认仅清理零构建影响类目；构建产物与 hvigor 缓存需显式 --include-build-caches 或 --only 指定。
SAFE_DEFAULT_CATEGORIES = {
    "migbot_outbox",
    "spec_work",
    "spec_screenshots",
    "spec_cache",
    "regression",
}

CATEGORY_LABEL = {
    "migbot_outbox": "migbot 遥测队列",
    "spec_work": "spec/a2h/_work 运行时产物",
    "spec_screenshots": "spec 验证截图",
    "spec_cache": "spec/.cache 索引缓存",
    "regression": "release-regression 回归批次",
    "build_products": "构建产物",
    "hvigor_cache": "hvigor 缓存",
}

# 预览时打印的「这是什么 + 影响什么」说明。逐类讲清影响等级、来源、后果与恢复方式。
CATEGORY_EXPLAIN = {
    "migbot_outbox": [
        "影响等级：[几乎无影响 · 仅丢弃死信统计]",
        "来源内容：migbot 本地遥测上报队列（多为服务端 400/429 拒绝、重试 13 次放弃的积压 JSON），已发送记录 .sent 会保留。",
        "实际影响：不影响任何迁移、构建或开发功能；仅丢失本来也上传不了的历史度量统计。",
    ],
    "spec_work": [
        "影响等级：[不可再生 · 仅影响历史验收留档]",
        "来源内容：a2h 迁移工具各批次工作区，主要是 .hap 签名安装包与构建验证日志。",
        "实际影响：不影响当前代码与构建；但清空废纸篓后将丢失历史验收日志和当时的验证包（代码可重编，验收记录不可复原）。",
    ],
    "spec_screenshots": [
        "影响等级：[不可再生 · 仅影响历史视觉对比]",
        "来源内容：UI 视觉验证自动截取的 png/jpeg 截图及断言坐标 JSON。",
        "实际影响：不影响构建与后续新的视觉验证；但清空废纸篓后无法回溯旧批次的界面渲染证据。",
    ],
    "spec_cache": [
        "影响等级：[几乎无影响 · 仅影响旧轮次回溯]",
        "来源内容：迁移工具事实树索引的历史快照（tree_r*.json）；当前活跃索引 tree_now.json 已默认受保护不会被清理。",
        "实际影响：日常使用无感，不影响当前索引和构建；仅无法对比更早轮次的历史快照。",
    ],
    "regression": [
        "影响等级：[默认安全（保留 mapping）· 仅清历史安装包与日志]",
        "来源内容：Android 发版回归批次（原始 APK、调试 APK、回归日志、mapping.txt）。",
        "实际影响：默认保留所有 *mapping* 文件，不影响线上崩溃堆栈还原；仅丢失当时回归用的原始包和日志（切回 git tag 可重编）。",
        "特别提示：只有显式加 --include-mapping 才会一并删 mapping.txt（不可再生，除非已上传 Bugly 备份）。",
    ],
    "build_products": [
        "影响等级：[仅影响速度 · 可完全自动重建]",
        "来源内容：Gradle / hvigor 各模块的 intermediates、generated、kotlin、kspCaches、tmp、.transforms 等中间态（不含安装包/渠道包/符号表）。",
        "实际影响：下一次编译会退化为冷构建（Android 端需重跑 KSP/Kotlin/DEX，明显变慢几分钟）；IDE 打开后可能短暂重新索引，Sync/Build 一次即恢复。",
    ],
    "hvigor_cache": [
        "影响等级：[仅影响速度 · 首次构建可能需联网或重新 Sync]",
        "来源内容：项目根目录 .hvigor 及 .hvigor_user_home*（含 pnpm 工具副本、daemon 日志、sync 与构建缓存）。",
        "实际影响：下次构建会重新解压/下载工具依赖（断网可能卡住），命令行构建前可能需要先执行一次 hvigorw --sync 或在 DevEco Studio 中重新 Sync。",
    ],
}

# 绝不允许作为清理目标的路径片段（相对项目根）
FORBIDDEN_PARTS = {".git", "src", "Sources", "oh_modules", "node_modules"}


def format_size(num_bytes):
    if num_bytes >= 1024 ** 3:
        return f"{num_bytes / (1024 ** 3):.2f} GiB"
    if num_bytes >= 1024 ** 2:
        return f"{num_bytes / (1024 ** 2):.1f} MiB"
    if num_bytes >= 1024:
        return f"{num_bytes / 1024:.1f} KiB"
    return f"{num_bytes} B"


def load_config():
    # 开发工具箱 App 通过 TOOLBOX_CONFIG_PATH 注入配置。设了就必须认它，
    # 不能在路径无效时静默回退到仓库里的 plist——那会让脚本清理另一个项目。
    env_path = os.environ.get("TOOLBOX_CONFIG_PATH", "").strip()
    if env_path:
        candidate = Path(env_path).expanduser()
        if not candidate.is_file():
            raise ValueError(f"TOOLBOX_CONFIG_PATH 指向的配置文件不存在：{candidate}")
        with candidate.open("rb") as handle:
            return candidate, plistlib.load(handle)
    for candidate in CONFIG_CANDIDATES:
        if candidate.is_file():
            with candidate.open("rb") as handle:
                return candidate, plistlib.load(handle)
    return None, {}


def git_toplevel(path):
    """返回 path 所属 git 工作树根；不是 git 仓库则返回 None。"""
    try:
        out = subprocess.run(
            ["git", "-C", str(path), "rev-parse", "--show-toplevel"],
            capture_output=True, text=True, check=True, timeout=10,
        ).stdout.strip()
    except (OSError, subprocess.CalledProcessError, subprocess.TimeoutExpired):
        return None
    return Path(out) if out else None


def is_ignored(project, relative):
    """git 判定该相对路径是否被忽略。"""
    try:
        result = subprocess.run(
            ["git", "-C", str(project), "check-ignore", "-q", "--", relative],
            capture_output=True, timeout=10,
        )
    except (OSError, subprocess.TimeoutExpired):
        return False
    return result.returncode == 0


def unignored_samples_batch(project, relatives):
    """单次批量检查多个相对目录是否存在 tracked 或未忽略文件，避免逐目录起子进程。"""
    if not relatives:
        return {}
    protected = {}
    for flags in (("--cached",), ("--others", "--exclude-standard")):
        try:
            out = subprocess.run(
                ["git", "-C", str(project), "ls-files", "-z", *flags, "--", *relatives],
                capture_output=True, check=True, timeout=15,
            ).stdout
        except (OSError, subprocess.CalledProcessError, subprocess.TimeoutExpired):
            return {rel: "<无法判定 git 状态>" for rel in relatives}
        for raw in out.split(b"\0"):
            if not raw:
                continue
            found = os.fsdecode(raw)
            for cand in relatives:
                prefix = cand.rstrip("/") + "/"
                if found == cand or found.startswith(prefix):
                    protected.setdefault(cand, found)
    return protected


def unignored_sample(project, relative):
    """检查单个路径下是否存在 tracked 或未忽略文件。"""
    return unignored_samples_batch(project, [relative]).get(relative)


def tracked_set(project, relative):
    """一次性取回该路径下所有 tracked 文件的相对路径集合。"""
    try:
        out = subprocess.run(
            ["git", "-C", str(project), "ls-files", "-z", "--", relative],
            capture_output=True, check=True, timeout=15,
        ).stdout
    except (OSError, subprocess.SubprocessError):
        return None  # None 表示判定失败，调用方须保守跳过
    return {os.fsdecode(raw) for raw in out.split(b"\0") if raw}


def ignored_set(project, relatives):
    """批量判定哪些相对路径被 gitignore。用 --stdin 避免逐文件起进程。"""
    if not relatives:
        return set()
    payload = "\0".join(relatives).encode() + b"\0"
    try:
        result = subprocess.run(
            ["git", "-C", str(project), "check-ignore", "--stdin", "-z"],
            input=payload, capture_output=True, timeout=15,
        )
    except (OSError, subprocess.SubprocessError):
        return set()
    if result.returncode not in (0, 1):
        return set()
    return {os.fsdecode(raw) for raw in result.stdout.split(b"\0") if raw}


def safe_relative(relative):
    parts = Path(relative).parts
    if not parts or Path(relative).is_absolute():
        return False
    if any(part in ("..", ".") for part in parts):
        return False
    return not (set(parts) & FORBIDDEN_PARTS)


def no_symlink_chain(project, relative):
    current = project
    for part in Path(relative).parts:
        current = current / part
        if current.is_symlink():
            return False
    return True


def dir_stats(path):
    """递归统计目录总大小与目录树内最新文件的 mtime（而非仅看顶层目录 mtime）。"""
    total = 0
    newest_mtime = 0.0
    file_count = 0
    pending = [path]
    try:
        root_mtime = path.lstat().st_mtime
        while pending:
            current = pending.pop()
            with os.scandir(current) as it:
                for entry in it:
                    if entry.is_symlink():
                        continue
                    try:
                        info = entry.stat(follow_symlinks=False)
                    except OSError:
                        continue
                    if entry.is_dir(follow_symlinks=False):
                        pending.append(Path(entry.path))
                    elif entry.is_file(follow_symlinks=False):
                        file_count += 1
                        total += info.st_size
                        if info.st_mtime > newest_mtime:
                            newest_mtime = info.st_mtime
        if file_count == 0:
            newest_mtime = root_mtime
    except OSError:
        return 0, time.time(), 0
    return total, newest_mtime, file_count


def parse_outbox_timestamp(name):
    """outbox 文件名形如 20260917T072056.863333000Z-...，优先解析到秒，其次回退到天。"""
    if len(name) >= 15 and name[8] == "T":
        head_sec = name[:15]
        try:
            return datetime.strptime(head_sec, "%Y%m%dT%H%M%S").replace(tzinfo=timezone.utc)
        except ValueError:
            pass
    head = name[:8]
    if len(head) == 8 and head.isdigit():
        try:
            return datetime.strptime(head, "%Y%m%d").replace(tzinfo=timezone.utc)
        except ValueError:
            return None
    return None


def scan_outbox(project, days):
    """遥测队列：按文件名时间戳筛选，跳过 .sent 与隐藏文件。"""
    relative = ".migbot/metrics/outbox"
    outbox = project / relative
    if not outbox.is_dir() or outbox.is_symlink():
        return [], []
    if not safe_relative(relative) or not no_symlink_chain(project, relative):
        return [], [(relative, "路径不安全")]
    protected = unignored_sample(project, relative)
    if protected is not None:
        return [], [(relative, f"含受保护或未忽略文件（如 {protected}），拒绝清理")]
    if not is_ignored(project, relative):
        return [], [(relative, "未被 git 忽略，拒绝清理")]

    cutoff = time.time() - days * 86400
    items, skipped = [], []
    try:
        with os.scandir(outbox) as it:
            for entry in it:
                if entry.name.startswith(".") or not entry.is_file(follow_symlinks=False):
                    continue
                stamp = parse_outbox_timestamp(entry.name)
                if stamp is None:
                    skipped.append((entry.path, "文件名无时间戳"))
                    continue
                if stamp.timestamp() >= cutoff:
                    continue
                try:
                    size = entry.stat(follow_symlinks=False).st_size
                except OSError:
                    continue
                items.append((Path(entry.path), size))
    except OSError as error:
        return [], [(str(outbox), f"无法读取：{error}")]
    return items, skipped


def scan_ignored_files(project, relative, days, recursive=True, protected_names=()):
    """扫描该目录下「未被 git 跟踪且被 gitignore」的文件。

    目录里混有 tracked 源码时不整体拒绝，改为文件级白名单：
    只有同时满足「非 tracked」且「被 ignore」的文件才进入清理清单。
    """
    target = project / relative
    if not target.is_dir() or target.is_symlink():
        return [], []
    if not safe_relative(relative) or not no_symlink_chain(project, relative):
        return [], [(relative, "路径不安全")]

    tracked = tracked_set(project, relative)
    if tracked is None:
        return [], [(relative, "无法判定 git 跟踪状态，保守跳过")]

    protected_set = set(protected_names)
    cutoff = time.time() - days * 86400
    candidates = []
    skipped = []
    pending = [target]
    try:
        while pending:
            current = pending.pop()
            with os.scandir(current) as it:
                for entry in it:
                    if entry.is_symlink():
                        continue
                    if entry.is_dir(follow_symlinks=False):
                        if recursive:
                            pending.append(Path(entry.path))
                        continue
                    if not entry.is_file(follow_symlinks=False):
                        continue
                    if entry.name in protected_set:
                        skipped.append((os.path.relpath(entry.path, project), "当前活跃索引，默认保护"))
                        continue
                    rel = os.path.relpath(entry.path, project)
                    if rel in tracked:
                        continue  # 源码/入库资产，绝不触碰
                    info = entry.stat(follow_symlinks=False)
                    if info.st_mtime >= cutoff:
                        continue
                    candidates.append((rel, Path(entry.path), info.st_size))
    except OSError as error:
        return [], [(relative, f"扫描中断：{error}")]

    if not candidates:
        return [], skipped

    ignored = ignored_set(project, [rel for rel, _, _ in candidates])
    items = []
    for rel, path, size in candidates:
        if rel in ignored:
            items.append((path, size))
        else:
            skipped.append((rel, "未被 git 忽略"))
    if tracked:
        skipped.append((relative, f"目录内 {len(tracked)} 个 tracked 文件已保护"))
    return items, skipped


def scan_regression(project, days, keep_mapping=True):
    """release-regression 批次：保留近期；默认保留所有 *mapping*（崩溃符号化必需）。

    keep_mapping=False 时整目录移走（需显式传 --include-mapping）。
    """
    relative = "build/release-regression"
    root = project / relative
    if not root.is_dir() or root.is_symlink():
        return [], []
    if not safe_relative(relative) or not no_symlink_chain(project, relative):
        return [], [(relative, "路径不安全")]
    protected = unignored_sample(project, relative)
    if protected is not None:
        return [], [(relative, f"含受保护或未忽略文件（如 {protected}），拒绝清理")]
    if not is_ignored(project, relative):
        return [], [(relative, "未被 git 忽略")]

    cutoff = time.time() - days * 86400
    items, skipped = [], []
    kept_mapping = 0
    try:
        with os.scandir(root) as it:
            for entry in it:
                if entry.name.startswith(".") or entry.is_symlink():
                    continue
                if not entry.is_dir(follow_symlinks=False):
                    continue
                batch = Path(entry.path)
                total_size, newest_mtime, _ = dir_stats(batch)
                if newest_mtime >= cutoff:
                    age = max(0.0, (time.time() - newest_mtime) / 86400)
                    skipped.append((entry.name, f"{age:.1f} 天前修改，未满 {days} 天"))
                    continue
                if not keep_mapping:
                    items.append((batch, total_size))
                    continue
                # 默认保留 mapping：逐文件挑出可重建内容
                pending = [batch]
                while pending:
                    current = pending.pop()
                    with os.scandir(current) as inner:
                        for sub in inner:
                            if sub.is_symlink():
                                continue
                            if sub.is_dir(follow_symlinks=False):
                                pending.append(Path(sub.path))
                                continue
                            if not sub.is_file(follow_symlinks=False):
                                continue
                            if "mapping" in sub.name.lower():
                                kept_mapping += 1
                                continue
                            items.append((Path(sub.path), sub.stat(follow_symlinks=False).st_size))
    except OSError as error:
        return [], [(relative, f"无法读取：{error}")]
    if kept_mapping:
        skipped.append(("mapping 文件", f"已保留 {kept_mapping} 个崩溃符号化映射"))
    return items, skipped


def scan_build_products(project, config, prefix, days):
    """复用 toolbox.local.plist 里已配置的清理目录列表。

    以「目录」为单位返回，但用目录树内最新文件的 mtime 判断活跃度，避免误删或半删活跃构建缓存。
    """
    roots = config.get(f"{prefix}CleanupDirectories", [])
    if not isinstance(roots, list):
        return [], []
    items, skipped = [], []
    cutoff = time.time() - days * 86400
    valid_relatives = []
    for relative in dict.fromkeys(roots):
        if not isinstance(relative, str) or not safe_relative(relative):
            continue
        target = project / relative
        if not target.is_dir() or target.is_symlink():
            continue
        if not no_symlink_chain(project, relative):
            skipped.append((relative, "路径含符号链接"))
            continue
        valid_relatives.append(relative)
    if not valid_relatives:
        return items, skipped
    protected_map = unignored_samples_batch(project, valid_relatives)
    ignored_map = ignored_set(project, valid_relatives)
    for relative in valid_relatives:
        protected = protected_map.get(relative)
        if protected is not None:
            skipped.append((relative, f"含受保护或未忽略文件（如 {protected}），拒绝清理"))
            continue
        if relative not in ignored_map:
            skipped.append((relative, "未被 git 忽略"))
            continue
        target = project / relative
        total_size, newest_mtime, file_count = dir_stats(target)
        if file_count == 0:
            continue
        if newest_mtime >= cutoff:
            age = max(0.0, (time.time() - newest_mtime) / 86400)
            skipped.append((relative, f"{age:.1f} 天前修改，未满 {days} 天"))
            continue
        items.append((target, total_size))
    return items, skipped


def scan_hvigor(project, days):
    """hvigor 缓存：以目录为单位整目录移动，按目录树内最新文件 mtime 判定。"""
    items, skipped = [], []
    try:
        entries = list(os.scandir(project))
    except OSError:
        return items, skipped
    cutoff = time.time() - days * 86400
    for entry in entries:
        if not entry.is_dir(follow_symlinks=False) or entry.is_symlink():
            continue
        if not (entry.name == ".hvigor" or entry.name.startswith(".hvigor_user_home")):
            continue
        relative = entry.name
        if not safe_relative(relative) or not no_symlink_chain(project, relative):
            skipped.append((relative, "路径不安全"))
            continue
        protected = unignored_sample(project, relative)
        if protected is not None:
            skipped.append((relative, f"含受保护或未忽略文件（如 {protected}），拒绝清理"))
            continue
        if not is_ignored(project, relative):
            skipped.append((relative, "未被 git 忽略"))
            continue
        target = project / relative
        total_size, newest_mtime, file_count = dir_stats(target)
        if file_count == 0:
            continue
        if newest_mtime >= cutoff:
            age = max(0.0, (time.time() - newest_mtime) / 86400)
            skipped.append((relative, f"{age:.1f} 天前修改，未满 {days} 天"))
            continue
        items.append((target, total_size))
    return items, skipped


def running_process_warning(categories):
    """只对真正有冲突风险的类目做检查，并排除当前清理脚本自身及父进程，防止自拦截。"""
    checks = []
    if categories & {"build_products", "hvigor_cache"}:
        checks.append((("GradleDaemon", "hvigor"), "Gradle / hvigor 构建进程"))
    if "migbot_outbox" in categories:
        checks.append((("migbot", "codex"), "migbot / Codex 进程"))

    own_pids = {os.getpid(), os.getppid()}
    script_marker = "清理项目空间.command"
    for patterns, label in checks:
        for pattern in patterns:
            try:
                result = subprocess.run(
                    ["/usr/bin/pgrep", "-fl", pattern],
                    capture_output=True, text=True, timeout=5,
                )
            except (OSError, subprocess.SubprocessError):
                continue
            if result.returncode != 0:
                continue
            for line in result.stdout.splitlines():
                parts = line.strip().split(None, 1)
                if not parts or not parts[0].isdigit():
                    continue
                pid = int(parts[0])
                cmdline = parts[1] if len(parts) > 1 else ""
                if pid in own_pids or script_marker in cmdline:
                    continue
                return f"检测到 {label} 正在运行（PID {pid}）。"
    return None


def prune_empty_dirs(root):
    """自底向上移除逐文件清理后残留的空子目录，保留 root 本身。"""
    if not root.is_dir() or root.is_symlink():
        return 0
    removed = 0
    for dirpath, dirnames, filenames in os.walk(root, topdown=False, followlinks=False):
        current = Path(dirpath)
        if current == root or current.is_symlink():
            continue
        try:
            if not any(os.scandir(current)):
                current.rmdir()
                removed += 1
        except OSError:
            pass
    return removed


def write_ledger(entries, mode, total_bytes, batch_name=None):
    LEDGER_PATH.parent.mkdir(parents=True, exist_ok=True)
    record = {
        "time": datetime.now().astimezone().isoformat(timespec="seconds"),
        "mode": mode,
        "batch": batch_name,
        "total_bytes": total_bytes,
        "total_human": format_size(total_bytes),
        "count": len(entries),
        "entries": entries,
    }
    with LEDGER_PATH.open("a", encoding="utf-8") as handle:
        handle.write(json.dumps(record, ensure_ascii=False) + "\n")
    return LEDGER_PATH


def handle_restore(batch_ref, apply):
    """根据 space-cleanup.jsonl 账本，将指定批次（或 latest）从废纸篓还原回原路径。"""
    if not LEDGER_PATH.is_file():
        print(f"找不到清理账本：{LEDGER_PATH}")
        return
    records = []
    with LEDGER_PATH.open("r", encoding="utf-8") as handle:
        for line in handle:
            line = line.strip()
            if not line:
                continue
            try:
                rec = json.loads(line)
            except json.JSONDecodeError:
                continue
            if rec.get("mode") == "apply" and rec.get("entries"):
                records.append(rec)
    if not records:
        print("账本中没有可还原的清理记录。")
        return

    target_rec = None
    if batch_ref == "latest":
        target_rec = records[-1]
    else:
        for rec in reversed(records):
            if rec.get("batch") == batch_ref:
                target_rec = rec
                break
            first_trash = rec["entries"][0].get("trash", "")
            if batch_ref in first_trash:
                target_rec = rec
                break
    if target_rec is None:
        print(f"账本中找不到批次：{batch_ref}")
        recent = [r.get("batch") or Path(r["entries"][0].get("trash", "")).parent.name for r in records[-5:]]
        print("最近批次：" + ", ".join(recent))
        return

    entries = target_rec["entries"]
    batch_name = target_rec.get("batch") or "(未记录批次名)"
    print(f"还原批次：{batch_name}（时间：{target_rec.get('time')}，共 {len(entries)} 项）")

    restorable = []
    skipped = []
    for entry in entries:
        src = Path(entry.get("trash", ""))
        dst = Path(entry.get("path", ""))
        if not src.exists():
            skipped.append((str(dst), "废纸篓中已不存在（可能已清空或已还原）"))
            continue
        if dst.exists():
            skipped.append((str(dst), "原路径已存在文件或目录，拒绝覆盖"))
            continue
        restorable.append((src, dst, entry.get("bytes", 0)))

    total_bytes = sum(size for _, _, size in restorable)
    print(f"可还原：{len(restorable)} 项（{format_size(total_bytes)}），跳过：{len(skipped)} 项。")
    for _, dst, size in restorable[:8]:
        print(f"  {format_size(size):>10}  {dst}")
    if len(restorable) > 8:
        print(f"  {'':>10}  … 另有 {len(restorable) - 8} 项")
    for path, reason in skipped[:6]:
        print(f"  [跳过] {path}：{reason}")

    if not restorable:
        return
    if not apply:
        print("\n这是还原预览。确认无误后加 --apply 执行还原。")
        return

    restored = 0
    failed = []
    for src, dst, _ in restorable:
        try:
            dst.parent.mkdir(parents=True, exist_ok=True)
            src.rename(dst)
            restored += 1
        except OSError as error:
            failed.append((str(dst), str(error)))
    print(f"已还原 {restored}/{len(restorable)} 项。")
    if failed:
        print(f"还原失败 {len(failed)} 项：")
        for path, reason in failed[:10]:
            print(f"  {path}：{reason}")


def safe_is_dir(path):
    try:
        return path.is_dir()
    except OSError:
        return False


def build_plan(config, days_override, only, keep_mapping=True):
    """返回 {category: [(project_label, project_path, items, skipped), ...]}"""
    plan = {}
    targets = []
    for label in ("Harmony", "Android", "Extra"):
        location = config.get(f"{label}Project", "")
        if location:
            targets.append((label, Path(location).expanduser()))

    def want(category):
        return only is None or category in only

    for label, project in targets:
        if not safe_is_dir(project):
            print(f"[跳过] {label}：{project} 不存在或无权访问")
            continue
        top = git_toplevel(project)
        if top is None or top.resolve() != project.resolve():
            print(f"[跳过] {label}：{project} 不是 git 工作树根目录")
            continue

        if want("migbot_outbox"):
            items, skipped = scan_outbox(project, resolve_days(days_override, "migbot_outbox"))
            if items or skipped:
                plan.setdefault("migbot_outbox", []).append((label, project, items, skipped))

        for category, relative, protected_names in (
            ("spec_work", "spec/a2h/_work", ()),
            ("spec_screenshots", "spec/visual-verify/screenshots", ()),
            ("spec_cache", "spec/.cache", ("tree_now.json",)),
        ):
            if not want(category):
                continue
            if not (project / relative).is_dir():
                continue
            items, skipped = scan_ignored_files(
                project, relative, resolve_days(days_override, category),
                protected_names=protected_names,
            )
            if items or skipped:
                plan.setdefault(category, []).append((label, project, items, skipped))

        if want("regression"):
            items, skipped = scan_regression(
                project, resolve_days(days_override, "regression"), keep_mapping)
            if items or skipped:
                plan.setdefault("regression", []).append((label, project, items, skipped))

        if want("build_products"):
            items, skipped = scan_build_products(
                project, config, label, resolve_days(days_override, "build_products"))
            if items or skipped:
                plan.setdefault("build_products", []).append((label, project, items, skipped))

        if want("hvigor_cache"):
            items, skipped = scan_hvigor(project, resolve_days(days_override, "hvigor_cache"))
            if items or skipped:
                plan.setdefault("hvigor_cache", []).append((label, project, items, skipped))

    return plan


def main():
    parser = argparse.ArgumentParser(
        description="清理项目空间。只动 git 忽略的路径，默认预览，移入废纸篓。")
    parser.add_argument("--preview", action="store_true", help="仅预览（与默认行为一致）")
    parser.add_argument("--confirm-stdin", action="store_true", help=argparse.SUPPRESS)
    parser.add_argument("--apply", action="store_true", help="执行清理或还原（清理一律移入废纸篓）")
    parser.add_argument("--days", type=int, default=None, help="统一覆盖保留天数")
    parser.add_argument("--only", default=None,
                        help="只处理指定类目，逗号分隔：" + ",".join(CATEGORY_DAYS))
    parser.add_argument("--exclude", default=None,
                        help="排除指定类目，逗号分隔：" + ",".join(CATEGORY_DAYS))
    parser.add_argument("--list-categories", action="store_true", help="列出类目与默认保留天数")
    parser.add_argument("--no-explain", action="store_true", help="不打印各类目说明")
    parser.add_argument("--include-build-caches", action="store_true",
                        help="一并扫描构建中间态与 hvigor 缓存（默认仅扫零构建影响类目，保护构建速度）")
    parser.add_argument("--include-mapping", action="store_true",
                        help="回归批次连同 mapping 映射文件一起清理（不可再生，默认保留）")
    parser.add_argument("--keep-mapping", action="store_true", help=argparse.SUPPRESS)
    parser.add_argument("--restore", metavar="BATCH", default=None,
                        help="从废纸篓还原指定批次（传 latest 还原最近一次），配合 --apply 执行")
    parser.add_argument("--force", action="store_true",
                        help="检测到构建进程时仍然执行（可能导致正在进行的构建失败）")
    args = parser.parse_args(sys.argv[2:])

    if args.list_categories:
        for key, days in CATEGORY_DAYS.items():
            print(f"{key:20} {days:>3} 天   {CATEGORY_LABEL[key]}")
        return

    if args.restore:
        handle_restore(args.restore, args.apply)
        return

    if args.days is not None and args.days < 0:
        parser.error("--days 不能为负数")
    if args.only and args.exclude:
        parser.error("--only 和 --exclude 不能同时使用")
    if args.include_mapping and args.keep_mapping:
        parser.error("--include-mapping 和 --keep-mapping 不能同时使用")

    keep_mapping = not args.include_mapping

    only = None
    if args.only:
        only = {part.strip() for part in args.only.split(",") if part.strip()}
        unknown = only - set(CATEGORY_DAYS)
        if unknown:
            parser.error(f"未知类目：{', '.join(sorted(unknown))}")
    elif args.exclude:
        excluded = {part.strip() for part in args.exclude.split(",") if part.strip()}
        unknown = excluded - set(CATEGORY_DAYS)
        if unknown:
            parser.error(f"未知类目：{', '.join(sorted(unknown))}")
        base = set(CATEGORY_DAYS) if args.include_build_caches else set(SAFE_DEFAULT_CATEGORIES)
        only = base - excluded
        print(f"已排除：{', '.join(sorted(excluded))}")
    elif not args.include_build_caches:
        only = set(SAFE_DEFAULT_CATEGORIES)

    config_path, config = load_config()
    if config_path is None:
        print("找不到 toolbox.local.plist，无法定位项目。")
        return
    print(f"配置：{config_path}")

    plan = build_plan(config, args.days, only, keep_mapping)
    if not plan:
        print("\n没有符合条件的可清理项。")
        return

    grand_bytes = 0
    grand_count = 0
    ledger = []
    prune_roots = set()
    for category, groups in plan.items():
        cat_bytes = sum(size for _, _, items, _ in groups for _, size in items)
        cat_count = sum(len(items) for _, _, items, _ in groups)
        print(f"\n{'=' * 56}")
        print(f"■ {CATEGORY_LABEL[category]}：{cat_count} 项，{format_size(cat_bytes)}")
        print(f"{'=' * 56}")
        if not args.no_explain:
            for line in CATEGORY_EXPLAIN.get(category, []):
                print(f"  {line}")
            print()
        for label, project, items, skipped in groups:
            if items:
                items_sorted = sorted(items, key=lambda pair: -pair[1])
                shown = items_sorted[:8]
                for path, size in shown:
                    try:
                        rel = path.relative_to(project)
                    except ValueError:
                        rel = path
                    print(f"    {format_size(size):>10}  {label}/{rel}")
                if len(items_sorted) > len(shown):
                    rest = sum(size for _, size in items_sorted[len(shown):])
                    print(f"    {'':>10}  … 另有 {len(items_sorted) - len(shown)} 项，{format_size(rest)}")
            for name, reason in skipped[:6]:
                print(f"    [跳过] {name}：{reason}")
            if len(skipped) > 6:
                print(f"    [跳过] … 另有 {len(skipped) - 6} 项被跳过")
        if category == "regression" and cat_count > 0 and not keep_mapping:
            print()
            print("  ⚠️  注意：已启用 --include-mapping，本次将一并移走 mapping.txt。")
            print("      若对应版本仍在线上运行且需解析崩溃堆栈，清空废纸篓后将无法符号化。")
        grand_bytes += cat_bytes
        grand_count += cat_count
        for label, project, items, _ in groups:
            if items:
                if category == "spec_work":
                    prune_roots.add(project / "spec/a2h/_work")
                elif category == "spec_screenshots":
                    prune_roots.add(project / "spec/visual-verify/screenshots")
                elif category == "regression" and keep_mapping:
                    prune_roots.add(project / "build/release-regression")
            for path, size in items:
                try:
                    rel = str(path.relative_to(project))
                except ValueError:
                    rel = path.name
                ledger.append({
                    "category": category,
                    "project": label,
                    "path": str(path),
                    "relative": rel,
                    "bytes": size,
                    "is_dir": path.is_dir(),
                })

    print(f"\n{'=' * 56}")
    print(f"合计 {grand_count} 项，预计可释放 {format_size(grand_bytes)}。")
    if grand_count == 0:
        print("没有需要清理的内容。")
        return

    if args.preview or (not args.apply and not args.confirm_stdin):
        print("\n这是预览。所有清理项移入废纸篓前均可取消，清空废纸篓前可用 --restore latest --apply 一键还原。")
        print("确认无误后加 --apply 执行（移入废纸篓）；清空废纸篓后才真正释放空间。")
        return

    warning = running_process_warning({e["category"] for e in ledger})
    if warning:
        if not args.force:
            print(f"\n已中止：{warning}")
            print("构建进行中移走中间产物会让构建失败。退出相关进程后重试，")
            print("或确认风险后加 --force 强制执行。")
            return
        print(f"\n⚠️ 强制执行：{warning}")

    if args.confirm_stdin and not args.apply:
        print("\n提示：清理将移入废纸篓（清空前可用 --restore latest --apply 还原）。")
        try:
            terminal = os.fdopen(3, encoding="utf-8")
        except OSError:
            print("没有交互通道，本次仅预览。")
            return
        with terminal:
            print("输入 CLEAN 移到废纸篓，直接回车取消：", flush=True)
            if terminal.readline().strip() != "CLEAN":
                print("已取消。")
                return

    trash = Path.home() / ".Trash"
    if trash.is_symlink() or not trash.is_dir():
        print(f"无法使用废纸篓：{trash}")
        return

    batch = Path(tempfile.mkdtemp(prefix="项目空间清理-", dir=trash))
    print(f"\n废纸篓批次：{batch}")
    moved = 0
    moved_bytes = 0
    failed = []

    # 批量通道：outbox 是扁平目录、文件数可达百万级，逐文件 rename 只有约 50 个/秒。
    # 整目录 rename 只需一次系统调用，但它会把「未超期、本该保留」的文件或其他隐藏项一并带走，
    # 因此只在本次选中了 outbox 的全部非隐藏文件且目录内无额外未知子项时才启用；否则退回逐文件路径。
    bulk_done = set()
    for entry_key in sorted({(e["project"], e["category"]) for e in ledger}):
        proj_label, category = entry_key
        if category != "migbot_outbox":
            continue
        candidates = [Path(e["path"]) for e in ledger
                      if e["project"] == proj_label and e["category"] == category]
        if not candidates:
            continue
        outbox = None
        for parent in candidates[0].parents:
            if parent.name == "outbox" and parent.parent.name == "metrics":
                outbox = parent
                break
        if outbox is None or not outbox.is_dir() or outbox.is_symlink():
            continue

        try:
            total_files = 0
            has_extra_entries = False
            with os.scandir(outbox) as it:
                for e in it:
                    if e.name in (".sent", ".flush.lock"):
                        continue
                    if not e.name.startswith(".") and e.is_file(follow_symlinks=False):
                        total_files += 1
                    else:
                        has_extra_entries = True
        except OSError as error:
            failed.append((str(outbox), f"无法统计队列文件数：{error}"))
            continue
        if has_extra_entries or total_files != len(candidates):
            print(f"  {proj_label}/{category}：队列共 {total_files} 个文件，"
                  f"本次选中 {len(candidates)} 个 → 逐文件处理，未超期与其他项保留")
            continue

        dest = batch / proj_label / category
        dest.mkdir(parents=True, exist_ok=True)
        target = dest / "outbox"
        if target.exists():
            continue

        staging = outbox.parent / f".outbox-new-{os.getpid()}"
        if staging.exists():
            shutil.rmtree(staging, ignore_errors=True)
        sent_relocated = False
        try:
            # 1) 先建好新目录与锁文件占位
            staging.mkdir(mode=0o755)
            (staging / ".flush.lock").touch()
            # 2) 原 outbox 整目录移入废纸篓
            outbox.rename(target)
        except OSError as error:
            reason = "跨卷无法直接 rename，请确保项目与废纸篓在同一磁盘" if error.errno == errno.EXDEV else str(error)
            failed.append((str(outbox), f"批量移动失败：{reason}"))
            shutil.rmtree(staging, ignore_errors=True)
            continue

        try:
            # 3) 把 .sent 搬回新目录；若原目录无 .sent 则新建空目录
            old_sent = target / ".sent"
            new_sent = staging / ".sent"
            if old_sent.is_dir() and not old_sent.is_symlink():
                old_sent.rename(new_sent)
                sent_relocated = True
            else:
                new_sent.mkdir(mode=0o755)
            # 4) 新目录就位
            staging.rename(outbox)
        except OSError as error:
            failed.append((str(outbox), f"批量移动中断，正在回滚：{error}"))
            if sent_relocated:
                try:
                    (staging / ".sent").rename(target / ".sent")
                    sent_relocated = False
                except OSError as rollback_error:
                    failed.append((str(outbox), f"回滚 .sent 失败，"
                                                f"请手动从 {staging} 恢复：{rollback_error}"))
            if not outbox.exists() and target.exists():
                try:
                    target.rename(outbox)
                except OSError as rollback_error:
                    failed.append((str(outbox), f"回滚目录失败，"
                                                f"请手动从 {target} 恢复：{rollback_error}"))
            if not sent_relocated:
                shutil.rmtree(staging, ignore_errors=True)
            continue

        bulk_done.add(entry_key)
        moved += len(candidates)
        for e in ledger:
            if e["project"] == proj_label and e["category"] == category:
                e["trash"] = str(target / Path(e["path"]).name)
                moved_bytes += e["bytes"]
        print(f"  批量移动 {proj_label}/{category}：{len(candidates)} 项（整目录 rename）")

    made_dirs = set()
    for entry in ledger:
        if (entry["project"], entry["category"]) in bulk_done:
            continue
        source = Path(entry["path"])
        if not source.exists() or source.is_symlink():
            failed.append((str(source), "源已变化"))
            continue
        # 保留项目内相对路径结构，避免不同目录的同名文件互相覆盖。
        destination = batch / entry["project"] / entry["category"] / entry["relative"]
        parent = destination.parent
        try:
            if parent not in made_dirs:
                parent.mkdir(parents=True, exist_ok=True)
                made_dirs.add(parent)
            if destination.exists():
                destination = destination.with_name(f"{destination.name}-{moved}")
            source.rename(destination)
            entry["trash"] = str(destination)
            moved += 1
            moved_bytes += entry["bytes"]
        except OSError as error:
            reason = "跨卷无法直接 rename，请确保项目与废纸篓在同一磁盘" if error.errno == errno.EXDEV else str(error)
            failed.append((str(source), reason))
            continue

    pruned = sum(prune_empty_dirs(root) for root in prune_roots)
    log_path = write_ledger([e for e in ledger if "trash" in e], "apply", moved_bytes, batch_name=batch.name)
    print(f"已移动 {moved}/{len(ledger)} 项，{format_size(moved_bytes)}。")
    if pruned:
        print(f"顺手清理了 {pruned} 个已变空的子目录。")
    if failed:
        print(f"失败 {len(failed)} 项：")
        for path, reason in failed[:10]:
            print(f"  {path}：{reason}")
    print(f"账本：{log_path}")
    print(f"如需还原：./清理项目空间.command --restore {batch.name} --apply")
    print(f"\n清空废纸篓批次 {batch.name} 后才会真正释放 {format_size(moved_bytes)}。")


try:
    main()
except (OSError, ValueError, subprocess.CalledProcessError) as error:
    raise SystemExit(f"清理停止：{error}")
PY
