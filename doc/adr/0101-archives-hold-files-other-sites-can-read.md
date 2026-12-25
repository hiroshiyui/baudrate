# 0101 — Archives hold files other sites can read

- **Status:** Accepted
- **Date:** 2026-12-25
- **Deciders:** Baudrate maintainers
- **Related:** amends [0023](0023-data-export-threat-model.md), decision 18
  ("JSON only")

## Context

ADR 0023 kept CSV and HTML out of the archive: a spreadsheet runs a cell that
starts with `=` as a formula, and an HTML file opened from disk runs scripts.
The archive was safe and nothing could read it. Mastodon moves follows, blocks,
mutes and bookmarks as CSV, Lemmy as one JSON file, and people read their own
writing as text.

## Decision

The archive gains `mastodon/*.csv`, `lemmy/settings.json`,
`activitystreams/actor.json` and `outbox.json`, and `posts/**/*.md`, all made
from the same documents the JSON files are, so nothing new leaves the site.

- **A CSV cell is an address, a domain or an `https://` address**, matched
  strictly (`Portable.cell?/2`), and nothing else: it cannot start a formula or
  need quoting. What does not match is left out and counted in `README.txt`;
  the JSON files still have it. Free text never goes into a CSV.
- **Markdown is allowed, as the member wrote it.** HTML files still are not.
- **Only what a guest could read is addressed to the public** in the ActivityStreams
  files. A post from a board that needs an account is addressed to nobody.
- Entries are still named by record id.

## Consequences

- A new file format in the archive follows these rules or amends them.
- We match Mastodon's and Lemmy's published formats. No test here proves that
  either accepts our files.

## Acceptance gate

`test/baudrate/data_portability/portable_test.exs`

## Alternatives considered

- **Escaping cells with a leading quote mark.** Mastodon would import the mark as
  part of the name, and spreadsheets disagree about it.
- **HTML pages of a member's posts.** What ADR 0023 refused, for its reason.
