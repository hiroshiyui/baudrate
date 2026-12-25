---
name: compact-disk-usage
description: Free disk space in Baudrate by removing the project's own files that tools can rebuild - Rust build output, Elixir build output, temporary test files. Never touches other projects or shared folders. Always lists the files first and removes nothing until the user gives permission.
disable-model-invocation: true
argument-hint: "[rust | elixir | temp]"
---

Free disk space **in Baudrate only**: this git repository. Never list, measure for
removal, or remove anything outside it: no other project, no other worktree, no home
caches, no shared temp folders, no Claude session folders.

The order is fixed: **list, wait for permission, remove**. Use `scripts/compact.py` for
both steps, never a hand-written `rm` or `find -delete`. Run it from the repository root.

## 1. List (changes nothing)

```bash
python3 -B .claude/skills/compact-disk-usage/scripts/compact.py list --plan <scratchpad>/disk-plan.json
```

Add `--only rust,temp` when the user named categories. An argument only narrows the
list. It is never permission to remove.

| Category | What | If removed |
|---|---|---|
| `rust` | what Cargo made in `native/*/target` | the next build is a full one |
| `elixir` | `_build` and `.elixir_ls/build` | the next compile is a full one |
| `temp` | browser-test screenshots and downloads, `erl_crash.dump` | old failure screenshots are gone |

Only files that git ignores are listed. Build output is skipped while a server, test or
build of the project runs.

## 2. Show the list and wait

- Show the project, free space, and the removable items by category with sizes, plus the
  plan file's full path. Say what was skipped and why.
- Ask which categories to remove, naming them, and **end the turn**. Do not remove
  anything until the user has answered. Silence, an earlier permission, or permission for
  another list does not count.

## 3. Remove what was approved

```bash
python3 -B .claude/skills/compact-disk-usage/scripts/compact.py remove --plan <the same file> --categories rust,temp
```

Name only the approved categories, and pass `--exclude PATH` (repeatable) for anything the
user wants to keep. The script refuses a list made for another project or older than 24
hours, and skips an item that has changed or come into use since. Report free space before
and after, and any errors. If a call is blocked, say so and stop.

## Never

- Remove `priv/static/uploads/`: it holds the uploaded files of the dev database.
- Remove source, databases, backups, certificates (`priv/cert`), `priv/plts`,
  `priv/native`, `deps`, downloaded tools (`tmp/selenium`), or anything git tracks.
- Stop a program to free its files, use `sudo`, or follow a symlink.
