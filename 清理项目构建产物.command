#!/bin/bash
script_dir="$(dirname -- "${BASH_SOURCE[0]}")"
support_config="$HOME/Library/Application Support/DeveloperToolbox/toolbox.local.plist"
if [[ -n "${TOOLBOX_CONFIG_PATH:-}" ]]; then
    config_path="$TOOLBOX_CONFIG_PATH"
elif [[ -f "$script_dir/toolbox.local.plist" ]]; then
    config_path="$script_dir/toolbox.local.plist"
elif [[ -f "$support_config" ]]; then
    config_path="$support_config"
else
    config_path="$script_dir/toolbox.local.plist"
fi
exec /usr/bin/env python3 - "$config_path" "$@" 3<&0 <<'PY'
import argparse
import hashlib
import os
import plistlib
import stat
import subprocess
import sys
import tempfile
import time
from pathlib import Path

ANDROID_LOG_ROOTS = (
    ".kotlin/errors",
    "build/reports/configuration-cache",
    "build/reports/problems",
    "build/reports/profile",
)
ANDROID_CONFIG_CACHE_ROOTS = (".gradle/configuration-cache",)
DEFAULT_PROJECT_DAYS = 21
HARMONY_CACHE_ROOTS = (".hvigor/cache", ".hvigor/project_caches")


def format_size(num_bytes):
    if num_bytes >= 1024 ** 3:
        return f"{num_bytes / (1024 ** 3):.2f} GiB"
    if num_bytes >= 1024 ** 2:
        return f"{num_bytes / (1024 ** 2):.1f} MiB"
    if num_bytes >= 1024:
        return f"{num_bytes / 1024:.1f} KiB"
    return f"{num_bytes} B"


def safe_is_dir(path):
    try:
        return path.is_dir()
    except OSError:
        return False


def configured_projects(path, mode, selected=None):
    if not path.is_file():
        return {}
    with path.open("rb") as config:
        values = plistlib.load(config)
    projects = {}
    for name in ("Android", "Harmony", "Extra"):
        location = values.get(f"{name}Project", "")
        if not location:
            continue
        project = Path(location).expanduser()
        if not project.is_absolute() or ".." in project.parts or project == Path(project.anchor):
            raise ValueError(f"{name}Project 必须指向具体项目的绝对路径。")

        if mode == "Cache":
            if selected in ("Android", "AndroidLogs"):
                if name == "Harmony":
                    continue
                if name == "Extra" and not any(safe_is_dir(project / r) for r in ANDROID_LOG_ROOTS):
                    continue
                roots = list(ANDROID_LOG_ROOTS)
            elif selected == "AndroidConfig":
                if name == "Harmony":
                    continue
                if name == "Extra" and not any(safe_is_dir(project / r) for r in ANDROID_CONFIG_CACHE_ROOTS):
                    continue
                roots = list(ANDROID_CONFIG_CACHE_ROOTS)
            elif selected == "Harmony":
                if name == "Android":
                    continue
                if name == "Extra" and not any(safe_is_dir(project / r) for r in HARMONY_CACHE_ROOTS):
                    continue
                roots = list(HARMONY_CACHE_ROOTS)
            else:
                if name == "Android":
                    roots = list(ANDROID_LOG_ROOTS)
                elif name == "Harmony":
                    roots = list(HARMONY_CACHE_ROOTS)
                else:
                    roots = [r for r in (*ANDROID_LOG_ROOTS, *HARMONY_CACHE_ROOTS) if safe_is_dir(project / r)]
        else:
            if selected and name != selected:
                continue
            roots = values.get(f"{name}{mode}Directories", [])

        if not roots:
            continue
        if not isinstance(roots, list) or any(
            not isinstance(root, str) or not Path(root).parts or Path(root).is_absolute()
            or any(part in (".", "..", ".git") for part in root.split("/"))
            for root in roots
        ):
            raise ValueError(f"{name}{mode}Directories 必须是项目内的相对目录列表。")
        projects[name] = (project, tuple(dict.fromkeys(roots)))
    return projects


def agent_caches(scope):
    home = Path.home()
    if scope == "opencode":
        cache_home = Path(os.environ.get("XDG_CACHE_HOME", ""))
        if not cache_home.is_absolute() or cache_home == Path(cache_home.anchor) or ".." in cache_home.parts:
            cache_home = home / ".cache"
        return {"OpenCode": (cache_home, ("opencode",))}
    if scope == "codex":
        root = home / "Library/Application Support/Codex"
        profiles = ["", "Default", "codex-browser-app"]
        partitions = root / "Default/Partitions"
        if safe_is_dir(partitions) and not partitions.is_symlink():
            try:
                with os.scandir(partitions) as it:
                    for entry in sorted(it, key=lambda e: e.name):
                        if entry.is_dir(follow_symlinks=False):
                            profiles.append(f"Default/Partitions/{entry.name}")
            except OSError:
                pass
        caches = ("Cache", "Code Cache", "GPUCache", "DawnGraphiteCache", "DawnWebGPUCache",
                  "GraphiteDawnCache", "GPUPersistentCache")
        roots = tuple(dict.fromkeys(str(Path(profile) / cache) for profile in profiles for cache in caches))
        return {"Codex": (root, roots)}
    return {}


def unignored_samples_by_root(project, roots):
    """反向检查 Git 跟踪或未忽略文件：正常全忽略目录返回空，避免把数万个忽略文件全量读入内存。"""
    root = subprocess.check_output(
        ["git", "-C", str(project), "rev-parse", "--show-toplevel"], text=True, timeout=10
    ).rstrip("\n")
    if Path(root).resolve() != project.resolve():
        raise ValueError(f"项目路径必须是 Git 工作树根目录：{project}")
    protected = {}
    for flags in (("--cached",), ("--others", "--exclude-standard")):
        names = subprocess.check_output([
            "git", "-C", str(project), "ls-files", "-z", *flags, "--", *roots,
        ], timeout=15)
        for raw_name in names.split(b"\0"):
            if not raw_name:
                continue
            rel = os.fsdecode(raw_name)
            for candidate in roots:
                prefix = candidate.rstrip("/") + "/"
                if rel == candidate or rel.startswith(prefix):
                    protected.setdefault(candidate, rel)
    return protected


def tree_state(project, relative, protected_sample, snapshot=True):
    """流式统计目录大小与最新时间，并用 blake2b 摘要替代全量文件字典复核，降低内存与 IO。"""
    root = project / relative
    if any(path.is_symlink() for path in (root, *root.parents)):
        return None, 0, 0, "路径包含符号链接"
    if not root.is_dir():
        return None, 0, 0, "目录不存在"
    if protected_sample is not None:
        return None, 0, 0, f"含未被 Git 忽略的文件（如 {protected_sample}）"
    digest = hashlib.blake2b(digest_size=32) if snapshot else None
    pending = [root]
    size_bytes = 0
    file_count = 0
    newest_mtime_ns = 0
    try:
        root_info = root.lstat()
        if digest is not None:
            digest.update(f"D:{root_info.st_dev}:{root_info.st_ino}:{root_info.st_mode}:{root_info.st_mtime_ns}\0".encode())
        while pending:
            current = pending.pop()
            with os.scandir(current) as it:
                entries = sorted(it, key=lambda e: e.name) if digest is not None else list(it)
            for entry in entries:
                info = entry.stat(follow_symlinks=False)
                mode = info.st_mode
                if stat.S_ISDIR(mode):
                    pending.append(Path(entry.path))
                elif stat.S_ISREG(mode) or stat.S_ISLNK(mode):
                    file_count += 1
                    if stat.S_ISREG(mode):
                        size_bytes += info.st_size
                    if info.st_mtime_ns > newest_mtime_ns:
                        newest_mtime_ns = info.st_mtime_ns
                else:
                    return None, size_bytes, newest_mtime_ns, "包含特殊设备/管道文件"
                if digest is not None:
                    rel_path = os.path.relpath(entry.path, root)
                    digest.update(
                        f"{rel_path}:{info.st_dev}:{info.st_ino}:{mode}:{info.st_size}:{info.st_mtime_ns}:{info.st_ctime_ns}\0".encode()
                    )
    except (FileNotFoundError, NotADirectoryError):
        return None, 0, 0, "扫描期间目录发生变化"
    if file_count == 0:
        return None, 0, 0, "目录为空"
    return (digest.digest() if digest is not None else True), size_bytes, newest_mtime_ns, None


def running_process_warning(scope):
    patterns = {
        "codex": ("Codex", "Codex"),
        "opencode": ("opencode", "OpenCode"),
        "android-config": ("GradleDaemon", "Gradle 守护进程"),
        "harmony": ("hvigor", "Hvigor 构建进程"),
    }
    target = patterns.get(scope)
    if not target:
        return None
    pattern, label = target
    try:
        result = subprocess.run(["/usr/bin/pgrep", "-f", pattern], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=5)
    except (OSError, subprocess.SubprocessError):
        return None
    if result.returncode == 0:
        return f"检测到 {label} 正在运行，建议先退出后再清理。"
    return None


def cache_candidates(project, roots, days, require_git, snapshot=True):
    existing = [root for root in roots if safe_is_dir(project / root)]
    if not existing:
        return {}, []
    protected = unignored_samples_by_root(project, existing) if require_git else {}
    now_ns = time.time_ns()
    cutoff = now_ns - days * 86400 * 10**9 if days > 0 else None
    candidates = {}
    skipped = []
    for relative in existing:
        state, size_bytes, newest_mtime_ns, reason = tree_state(project, relative, protected.get(relative), snapshot)
        if state is None:
            if reason != "目录为空":
                skipped.append((relative, size_bytes, reason))
            continue
        if cutoff is not None and newest_mtime_ns >= cutoff:
            age_days = max(0.0, (now_ns - newest_mtime_ns) / (86400 * 10**9))
            skipped.append((relative, size_bytes, f"{age_days:.1f} 天前修改，未满 {days} 天"))
            continue
        candidates[relative] = (state, size_bytes)
    return candidates, skipped


def preview_history(projects):
    for name, (project, roots) in projects.items():
        print(f"{name}  ·  {project}", flush=True)
        if not safe_is_dir(project):
            print("  项目目录不存在或无权访问。")
            continue
        found = False
        for relative in roots:
            root = project / relative
            if any(path.is_symlink() for path in (root, *root.parents)) or not root.is_dir():
                continue
            for item in sorted(root.iterdir()):
                if item.name.startswith(".") or item.is_symlink() or not (item.is_dir() or item.is_file()):
                    continue
                usage = subprocess.check_output(["/usr/bin/du", "-sk", str(item)])
                kib = int(usage.split(maxsplit=1)[0])
                if kib == 0:
                    continue
                print(f"  {format_size(kib * 1024):>12}  {item.relative_to(project)}")
                found = True
        if not found:
            print("  未发现占用磁盘空间的历史产物。")
    print("清单包含当前输出。核对对应版本的安装包、符号表及验收记录后再处理。")


def preview_all_caches(config, project_days):
    sections = [
        ("Codex 渲染缓存", agent_caches("codex"), False),
        ("OpenCode 缓存", agent_caches("opencode"), False),
        ("Android 编译错误与报告", configured_projects(config, "Cache", "AndroidLogs"), True),
    ]
    grand_total = 0
    grand_groups = 0
    for title, projects, require_git in sections:
        if not projects:
            print(f"{title}：未配置")
            continue
        section_bytes = 0
        section_groups = 0
        details = []
        for name, (project, roots) in projects.items():
            if not safe_is_dir(project):
                continue
            try:
                candidates, skipped = cache_candidates(project, roots, 0, require_git, snapshot=False)
            except (OSError, subprocess.CalledProcessError) as error:
                details.append(f"  无法扫描 {name}：{error}")
                continue
            for relative, (_, size) in candidates.items():
                label = f"{name}/{relative}" if len(projects) > 1 else relative
                details.append(f"  {format_size(size):>10}  {label}")
                section_bytes += size
                section_groups += 1
            for relative, size, reason in skipped:
                label = f"{name}/{relative}" if len(projects) > 1 else relative
                size_hint = f"（{format_size(size)}）" if size > 0 else ""
                details.append(f"  [跳过] {label}{size_hint}：{reason}")
        if section_groups == 0 and not details:
            print(f"{title}：无可清理缓存")
        else:
            print(f"{title}：{section_groups} 组，共 {format_size(section_bytes)}")
            for line in details:
                print(line)
        grand_total += section_bytes
        grand_groups += section_groups
    print(f"\n日常安全清理合计：{grand_groups} 组，预计可释放约 {format_size(grand_total)}。")
    print("构建速度保护：.gradle/configuration-cache、.hvigor/cache 及 Gradle 全局构建缓存已隔离，仅在磁盘告急时单独手动清理。")


def main():
    parser = argparse.ArgumentParser(description="清理已配置项目的可重建构建目录或缓存。")
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--preview", action="store_true", help="只预览，无交互")
    mode.add_argument("--confirm-stdin", action="store_true", help=argparse.SUPPRESS)
    mode.add_argument("--history", action="store_true", help="查看安装包、符号表和发布回归批次")
    parser.add_argument("--cache", choices=("all", "codex", "opencode", "android", "android-logs", "android-config", "harmony"))
    parser.add_argument("--days", type=int, default=None, help="仅清理超过指定天数未修改的目录（0 表示不限时间）")
    args = parser.parse_args(sys.argv[2:])
    if args.history and args.cache:
        parser.error("--history 和 --cache 不能一起使用")
    if args.days is not None and args.days < 0:
        parser.error("--days 不能为负数")
    config = Path(sys.argv[1])
    project_days = DEFAULT_PROJECT_DAYS if args.days is None else args.days
    if args.cache == "all":
        if not args.preview:
            parser.error("--cache all 仅支持 --preview 模式")
        preview_all_caches(config, project_days)
        return

    project_cache = {
        "android": "AndroidLogs",
        "android-logs": "AndroidLogs",
        "android-config": "AndroidConfig",
        "harmony": "Harmony",
    }.get(args.cache)
    agent_cache = args.cache and not project_cache
    if agent_cache:
        projects = agent_caches(args.cache)
    elif project_cache:
        projects = configured_projects(config, "Cache", project_cache)
    else:
        projects = configured_projects(config, "History" if args.history else "Cleanup")
    if not projects:
        if project_cache:
            print(f"请在 toolbox.local.plist 中配置 {project_cache}Project。")
        else:
            print("请在 toolbox.local.plist 中配置项目路径和对应的目录列表。")
        return
    if args.history:
        preview_history(projects)
        return

    days = 0 if (args.cache and args.days is None) else project_days
    plan = {}
    total_bytes = 0
    total_skipped_bytes = 0
    total_skipped_count = 0
    for name, (project, roots) in projects.items():
        if not safe_is_dir(project):
            print(f"找不到或无权访问项目，跳过 {name}。")
            continue
        try:
            candidates, skipped = cache_candidates(project, roots, days, not agent_cache)
        except (OSError, subprocess.SubprocessError) as error:
            print(f"无法扫描 {name}：{error}")
            continue
        print(f"{name}：{len(candidates)} 组" + (f" · {project}" if args.cache else ""))
        for relative, (state, size) in candidates.items():
            print(f"  {format_size(size):>10}  {relative}")
            total_bytes += size
            plan[(name, relative)] = state
        for relative, size, reason in skipped:
            size_hint = f"（{format_size(size)}）" if size > 0 else ""
            print(f"  [跳过] {relative}{size_hint}：{reason}")
            total_skipped_bytes += size
            total_skipped_count += 1
    if not plan:
        if total_skipped_count > 0:
            print(f"没有符合条件的目录（另有 {total_skipped_count} 组共 {format_size(total_skipped_bytes)} 因条件限制被跳过）。")
        else:
            print("没有符合条件的目录。")
        return
    print(f"共 {len(plan)} 组，文件大小约 {format_size(total_bytes)}。")
    if args.preview:
        return
    if warning := running_process_warning(args.cache):
        print(f"提示：{warning}")
    if agent_cache:
        print("请完全退出对应的 Agent 工具及其后台进程。下次启动可能需要重新生成或下载缓存。")
    else:
        print("请先结束相关项目正在运行的构建和 IDE 同步。移动后下次构建可能变慢。")
    try:
        terminal = os.fdopen(3, encoding="utf-8") if args.confirm_stdin else open("/dev/tty", encoding="utf-8")
    except OSError:
        print("没有交互终端，本次仅预览。")
        return
    with terminal:
        print("输入 CLEAN 移到废纸篓，直接回车取消：", end="\n" if args.confirm_stdin else "", flush=True)
        if terminal.readline().strip() != "CLEAN":
            print("已取消。")
            return

    trash = Path.home() / ".Trash"
    if trash.is_symlink() or not trash.is_dir():
        raise OSError(f"无法使用废纸篓：{trash}")
    batch = None
    moved = 0
    for name, (project, _) in projects.items():
        roots = [relative for candidate, relative in plan if candidate == name]
        if not roots:
            continue
        protected = {} if agent_cache else unignored_samples_by_root(project, roots)
        for relative in roots:
            source = project / relative
            current_state, _, _, _ = tree_state(project, relative, protected.get(relative))
            if current_state != plan[(name, relative)]:
                print(f"扫描后有变化，跳过 {name}/{relative}")
                continue
            if batch is None:
                prefix = f"{name}-缓存-" if args.cache else "项目构建产物-"
                batch = Path(tempfile.mkdtemp(prefix=prefix, dir=trash))
                print(f"废纸篓批次：{batch.name}。", flush=True)
            destination = batch / name / relative
            try:
                destination.parent.mkdir(parents=True, exist_ok=True)
                # 同卷重命名整组目录，失败时保留原目录。
                source.rename(destination)
                moved += 1
            except OSError as error:
                print(f"移动失败：{source}（{error}）")
    print(f"已移动 {moved}/{len(plan)} 组。清空对应的废纸篓批次后才会释放空间。")


try:
    main()
except (OSError, ValueError, subprocess.SubprocessError) as error:
    raise SystemExit(f"清理停止：{error}")
PY
