#!/usr/bin/env python3
"""List files of the current project that tools can rebuild, and remove the approved part.

The project is the git repository of the working directory. Nothing outside it is listed or
removed. `list` changes nothing except the plan file it writes. `remove` acts only on
entries of that plan, in the categories named. See ../SKILL.md.
"""
import argparse
import json
import os
import shutil
import stat
import subprocess
import sys
import time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

HOME = Path.home().resolve()
UID = os.getuid()
CATEGORIES = ["rust", "elixir", "temp"]
PLAN_HOURS = 24
# virtualenv and other tools write a CACHEDIR.TAG too, so the author matters.
CARGO_TAG = b"created by cargo"
CARGO_NAMES = {
    "debug", "release", "doc", "package", "tmp", "build", "deps", "examples", "incremental",
    ".fingerprint", ".cargo-lock", ".rustc_info.json", ".rustdoc_fingerprint.json",
}
PRUNE = {".git", "node_modules", "deps", "_build", ".elixir_ls"}
# Next to a mix.exs. Everything in them is made by running mix again.
ELIXIR = ["_build", ".elixir_ls/build"]
TEMP = ["tmp/wallaby_screenshots", "tmp/wallaby_downloads", "erl_crash.dump"]
BUILD_TOOLS = {"beam.smp", "cargo", "rustc", "mix"}


def find_project():
    out = subprocess.run(["git", "rev-parse", "--show-toplevel"], capture_output=True, text=True)
    if out.returncode != 0:
        sys.exit("Not in a git repository, so there is no project to look in.")
    project = Path(out.stdout.strip()).resolve()
    if project == HOME or project in HOME.parents:
        sys.exit(f"{project} is more than one project. Run this inside a single one.")
    return project


def paths_in_use():
    """Every path that a process of ours works in, runs from or has open."""
    used = set()
    for proc in Path("/proc").glob("[0-9]*"):
        links = [proc / "cwd", proc / "exe"]
        try:
            links += list((proc / "fd").iterdir())
        except OSError:
            pass
        for link in links:
            try:
                target = os.readlink(link)
            except OSError:
                continue
            if target.startswith("/"):
                used.add(target.removesuffix(" (deleted)"))
    return used


def in_use(path, used):
    prefix = f"{path}/"
    return any(u == str(path) or u.startswith(prefix) for u in used)


def build_running(project):
    """True when a server, test or build of this project runs."""
    for proc in Path("/proc").glob("[0-9]*"):
        try:
            name = (proc / "comm").read_text().strip()
            folder = Path(os.readlink(proc / "cwd"))
        except OSError:
            continue
        if name in BUILD_TOOLS and (folder == project or project in folder.parents):
            return True
    return False


def changed_since(path, limit):
    """True when anything inside is newer than `limit`, or cannot be looked at."""
    stack = [path]
    while stack:
        current = stack.pop()
        try:
            info = os.lstat(current)
            if info.st_mtime > limit:
                return True
            if stat.S_ISDIR(info.st_mode):
                stack += [entry.path for entry in os.scandir(current)]
        except OSError:
            return True
    return False


def size(path):
    out = subprocess.run(["du", "-sxk", "--", str(path)], capture_output=True, text=True)
    return int(out.stdout.split()[0]) * 1024 if out.stdout else 0


def human(n):
    for unit in ("B", "KB", "MB", "GB"):
        if n < 1024:
            return f"{n:.0f} {unit}" if unit in ("B", "KB") else f"{n:.1f} {unit}"
        n /= 1024
    return f"{n:.1f} TB"


def is_cargo_dir(path):
    tag = path / "CACHEDIR.TAG"
    try:
        return not tag.is_symlink() and CARGO_TAG in tag.read_bytes()[:400]
    except OSError:
        return False


def cargo_parts(target):
    """Splits a target folder into what cargo made and what was put there by others."""
    made, kept = [], []
    for child in sorted(target.iterdir()):
        plain_dir = child.is_dir() and not child.is_symlink()
        if child.is_symlink():
            kept.append(child)
        elif child.name == "CACHEDIR.TAG":
            continue  # it marks the folder for the next run
        elif plain_dir and (
            is_cargo_dir(child)
            or any((child / p / ".fingerprint").is_dir() for p in ("debug", "release"))
        ):
            inner_made, inner_kept = cargo_parts(child)  # a nested target or a target triple
            made += inner_made
            kept += inner_kept
        elif (
            child.name in CARGO_NAMES
            or child.name.startswith("flycheck")
            or (plain_dir and (child / ".fingerprint").is_dir())  # a custom profile
        ):
            made.append(child)
        else:
            kept.append(child)
    return made, kept


def only_ignored(project, path):
    """True when git ignores the path and tracks nothing in it."""
    git = ["git", "-C", str(project)]
    tracked = subprocess.run([*git, "ls-files", "--", str(path)], capture_output=True)
    ignored = subprocess.run([*git, "check-ignore", "-q", "--", str(path)], capture_output=True)
    return tracked.returncode == 0 and not tracked.stdout.strip() and ignored.returncode == 0


def folders(project):
    """Every folder of the project itself: no other repository, worktree or submodule."""
    for root, dirs, files in os.walk(project):
        yield Path(root), files
        if "CACHEDIR.TAG" in files:
            dirs[:] = []
        dirs[:] = [d for d in dirs if d not in PRUNE
                   and not os.path.lexists(os.path.join(root, d, ".git"))]


def collect(category, project, used):
    found, skipped, groups = [], [], []
    for folder, files in folders(project):
        if category == "rust" and "CACHEDIR.TAG" in files and is_cargo_dir(folder):
            made, kept = cargo_parts(folder)
            skipped += [(k, "not made by cargo, kept") for k in kept]
            groups += made
        elif category != "rust" and "mix.exs" in files:
            names = ELIXIR if category == "elixir" else TEMP
            groups += [folder / n for n in names if os.path.lexists(folder / n)]

    busy = category != "temp" and groups and build_running(project)
    for path in groups:
        if path.resolve() != path or project not in path.parents:
            skipped.append((path, "is or is behind a symlink"))
        elif not only_ignored(project, path):
            skipped.append((path, "not ignored by git, or holds tracked files"))
        elif busy or in_use(path, used):
            skipped.append((path, "a server, test or build of this project is running"))
        else:
            found.append(path)
    return found, skipped


def make_list(args):
    names = categories(args.only or ",".join(CATEGORIES))
    project = find_project()
    used, entries = paths_in_use(), []
    print(f"Project: {project}\nFree space: {human(shutil.disk_usage(project).free)}")
    for name in names:
        found, skipped = collect(name, project, used)
        with ThreadPoolExecutor(4) as pool:
            rows = sorted(zip(pool.map(size, found), found), key=lambda r: (-r[0], str(r[1])))
        print(f"\n== {name}: {human(sum(n for n, _ in rows))}, {len(rows)} item(s)")
        for n, path in rows[: args.top]:
            print(f"  {human(n):>9}  {path}")
        if len(rows) > args.top:
            rest = sum(n for n, _ in rows[args.top:])
            print(f"  {human(rest):>9}  in {len(rows) - args.top} more, all in the plan file")
        for path, why in skipped[: args.top]:
            print(f"    skipped  {path} ({why})")
        if len(skipped) > args.top:
            print(f"    skipped  {len(skipped) - args.top} more")
        for n, path in rows:
            info = path.lstat()
            entries.append({"category": name, "path": str(path), "bytes": n,
                            "dev": info.st_dev, "ino": info.st_ino})
    plan = {"project": str(project), "made": time.time(), "entries": entries}
    Path(args.plan).write_text(json.dumps(plan, indent=1, ensure_ascii=False))
    print(f"\nNothing was removed. Complete list: {Path(args.plan).resolve()}")
    return 0


def remove_path(path):
    def make_writable(func, failed, _error):  # some tools leave read-only folders behind
        for p in (os.path.dirname(failed), failed):
            if not os.path.islink(p):
                os.chmod(p, os.stat(p).st_mode | stat.S_IRWXU)
        func(failed)

    if path.is_dir() and not path.is_symlink():
        handler = {"onexc" if sys.version_info >= (3, 12) else "onerror": make_writable}
        shutil.rmtree(path, **handler)
    else:
        path.unlink()


def remove_listed(args):
    plan = json.loads(Path(args.plan).read_text())
    project = find_project()
    if plan.get("project") != str(project) or time.time() - plan["made"] > PLAN_HOURS * 3600:
        sys.exit("This list is too old or for another project. Make a new one.")
    names = categories(args.categories)
    keep = [Path(e).expanduser().resolve() for e in args.exclude]
    before, used, errors, removed = shutil.disk_usage(project).free, paths_in_use(), [], 0
    busy = build_running(project)
    for entry in plan["entries"]:
        path = Path(entry["path"])
        if entry["category"] not in names:
            continue
        if any(path == k or k in path.parents or path in k.parents for k in keep):
            print(f"  kept     {path}")
            continue
        try:
            info = path.lstat()
        except FileNotFoundError:
            continue
        reason = None
        if (info.st_dev, info.st_ino) != (entry["dev"], entry["ino"]) or info.st_uid != UID:
            reason = "is not the item that was listed"
        elif path.resolve() != path or project not in path.parents:
            reason = "is not inside this project"
        elif not only_ignored(project, path):
            reason = "not ignored by git, or holds tracked files"
        elif in_use(path, used) or (busy and entry["category"] != "temp"):
            reason = "in use now"
        elif changed_since(path, plan["made"]):
            reason = "changed since the list was made"
        if reason:
            print(f"  skipped  {path} ({reason})")
            continue
        try:
            remove_path(path)
            removed += 1
        except OSError as error:
            errors.append(f"{path}: {error.strerror or error}")
    after = shutil.disk_usage(project).free
    print(f"Removed {removed} item(s). Free space: {human(after)}, was {human(before)}.")
    for error in errors[:20]:
        print("  error   ", error)
    if len(errors) > 20:
        print(f"  {len(errors) - 20} more errors")
    return 1 if errors else 0


def categories(text):
    names = [n.strip() for n in text.split(",") if n.strip()]
    if not names or set(names) - set(CATEGORIES):
        sys.exit("Categories are: " + ", ".join(CATEGORIES))
    return names


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    lister = commands.add_parser("list", help="show what could go; removes nothing")
    lister.add_argument("--plan", required=True, metavar="FILE")
    lister.add_argument("--only", metavar="CATEGORIES")
    lister.add_argument("--top", type=int, default=15)
    lister.set_defaults(run=make_list)
    remover = commands.add_parser("remove", help="remove approved categories of a list")
    remover.add_argument("--plan", required=True, metavar="FILE")
    remover.add_argument("--categories", required=True)
    remover.add_argument("--exclude", action="append", default=[], metavar="PATH")
    remover.set_defaults(run=remove_listed)
    args = parser.parse_args()
    return args.run(args)


if __name__ == "__main__":
    sys.exit(main())
