---
name: release-engineering
description: Run a release — pre-release docs/a11y/l10n audits, version decision, full tests, CHANGELOG and version bump, ff-merge to main, tag, GitHub release, release-build check.
---

0. **Start from `current`:** clean tree, pushed. If `git log current..main` shows
   anything, stop and ask.
   - **0a.** Run `docs-engineering` and commit its findings *before* deciding the
     version, so they land inside the tag (v1.27.0 shipped docs describing the release
     before it). A non-doc finding is a change like any other: it gets a CHANGELOG entry
     and may move the version.
   - **0b.** Run `a11y-engineering` over what the release changes; commit its fixes.
   - **0c.** Run `l10n-engineering`; commit its fixes.
   - **0d.** List everything any audit or review since the last release did **not**
     cover: files and line counts, not examples, and every finding still open. Show the
     whole list to the user and get their decision (finish first, or release with the
     gap) *before* the tag. An audit whose coverage is unknown counts as not covered.
     (v2.6.0 shipped with about 20,000 unread lines; a critical flaw in them forced
     v2.6.1.)
   - Re-check step 0 afterwards.
1. **Decide major / minor / patch** (SemVer) from the unreleased commits; confirm with
   the user.
2. **Run every test.** The partitioned suite and the browser suite (it is excluded
   by default; v1.33.0 shipped two stale browser tests that were never named), in
   parallel. The browser run takes partition 5: its own database (`baudrate_test5`)
   and port (4007), where unset it would share partition 1's port 4003. Build first
   so the five runs do not race on `_build/test`:
   ```bash
   rm -f priv/static/assets/{css,js}/*.gz priv/static/cache_manifest.json
   mix assets.build && MIX_ENV=test mix compile
   for p in 1 2 3 4; do MIX_TEST_PARTITION=$p mix test --partitions 4 --seed 9527 & done
   MIX_TEST_PARTITION=5 mix test --include feature test/baudrate_web/features/ &
   wait
   ```
   Stop on any failure.
3. **Bump** `version` in `mix.exs`.
4. **CHANGELOG.md:** a new entry at the top (Keep a Changelog: Added, Changed, Fixed,
   Removed, Security).
5. **Commit** `mix.exs` + `CHANGELOG.md` on `current` as `chore: release vX.Y.Z`; push.
   - **5a.** `git switch main && git merge --ff-only current && git push origin main && git switch current`.
     If it is not a fast-forward, stop and ask; never force-push or merge-commit `main`.
6. **Tag:** `git tag -a vX.Y.Z -m "vX.Y.Z"`; `git push --tags`.
7. **GitHub release:** `gh release create vX.Y.Z` with the CHANGELOG section as the body.
8. **Check the release build** (`release.yml`, ADR 0036): `gh run list --workflow
   release.yml`, then watch it. The deploy builds on the server (ADR 0037) so a
   failure does not block it, but read it before deploying. Rebuild = re-run that run.
   The deploy itself waits for `elixir.yml` on the release commit and needs the user's
   confirmation.
