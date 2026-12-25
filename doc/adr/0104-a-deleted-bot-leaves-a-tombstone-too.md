# 0104 — A deleted bot leaves a tombstone too

- **Status:** Accepted
- **Date:** 2026-12-25
- **Deciders:** Baudrate maintainers
- **Related:** extends [0072](0072-a-deleted-account-leaves-a-tombstone.md),
  which left bots to "are deleted by an admin"

## Context

Deleting a bot deleted its `users` row. The foreign keys then took every article
it had posted, and with them the comments, likes and bookmarks other members had
left there. No `Delete` was sent, so other servers kept copies of articles that
answered 404 here. The confirmation named only the bot.

## Decision

`Bots.delete_bot/1` deletes the bot, reserves its handle and turns its account
into a tombstone, as a member's own deletion does. There is no waiting period,
since an admin asked and nobody signs in to the account. Its posts stay, under
"deleted account", and its followers are sent `Delete(Person)`.

## Consequences

- No path deletes a `users` row.
- An admin who wants the posts gone too deletes them as content.
- A tombstone that is interrupted is resumed by `AccountDeletion.sweep/0`.
