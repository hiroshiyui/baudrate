# 0102 — An import only adds, is paced, and keeps no file

- **Status:** Accepted
- **Date:** 2026-12-25
- **Deciders:** Baudrate maintainers
- **Related:** [0023](0023-data-export-threat-model.md),
  [0025](0025-account-migration.md), [0029](0029-sanctions-are-rows-with-an-explicit-end.md),
  [0101](0101-archives-hold-files-other-sites-can-read.md)

## Context

A member who arrives from another site brings lists of whom they follow, block
and mute, and what they bookmarked. One file of these can aim this server at
two thousand others, and a wrong one could undo years of choices.

## Decision

- **It only adds.** There is no "overwrite". Blocking ends a follow, so an
  account the member follows is skipped, not blocked, and the result says so.
- **No file is kept.** It is read in memory and dropped. Only addresses that pass
  the strict patterns of ADR 0101 become rows, deleted seven days after the
  import ends and at once with the account.
- **Every row passes the checks a click would**: blocks, blocked servers, view
  rights, moved accounts. `Auth.ensure_can_interact/2` is asked in each run, so
  a sanction stops an import where it is.
- **It is paced by the worker, not by the interactive limits.** One import at a time
  and five in seven days; 1 MB and 2,000 rows; one entry per member every 30
  seconds that needs another server; one per server and five in all in a run; three tries, ten minutes
  apart. A row that must wait waits and does not fail.
- **It needs no password.** It reveals nothing and removes nothing.

## Consequences

- A member can follow more accounts in an hour through an import (120) than by
  hand (10). The hourly limit stops scripted bursts at one server; imports
  together ask one server about at most one account in ten seconds.
- A long list takes hours, and the page says so before it starts.
- `ImportWorker` is a sixth periodic worker in the health report.

## Acceptance gate

`test/baudrate/data_portability/import_test.exs` and
`test/baudrate/data_portability/import/parser_test.exs`

## Alternatives considered

- **Mastodon's "overwrite" mode.** One wrong file would remove every follow.
- **Importing posts.** Neither Mastodon nor Lemmy does. Posts from elsewhere
  under a local name are claims nobody can check (ADR 0046).
- **Keeping the file until the import ends.** The rows are enough, and a stored
  file is one more copy of who a person avoids.
