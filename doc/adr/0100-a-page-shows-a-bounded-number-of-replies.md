# 0100 — A page shows a bounded number of replies

- **Status:** Accepted
- **Date:** 2026-12-25
- **Deciders:** Baudrate maintainers
- **Related:** [0004](0004-federation-gate-for-non-public-boards.md) (who may
  reply from elsewhere), [0056](0056-boring-but-friendly.md)

## Context

Root comments are paged, twenty at a time, but every reply under them was
loaded and rendered with them. Any member and any other server may reply, so
one busy or hostile thread could make a public page as large as it liked, for
guests too, and each new comment rendered it again on every page open on it.

Replies deeper than five levels, which only other servers can send, were not
shown at all, and nothing said so.

## Decision

- A page of comments loads at most **300 replies**, and at most **100 under any
  one comment**. Level by level, the comments of a level take turns, one reply
  each, so a flood under one of them leaves the others theirs.
- What is left out is announced, with **Show more replies**: each step adds as
  much again, up to four (`?replies=4`). It is a link, so it works for a guest,
  in a new tab and without a new event.
- Replies are followed twenty levels deep. The page indents five and keeps
  deeper ones at the fifth level's indent.

## Consequences

- A comment page has a fixed largest size: 20 roots and 1,200 replies.
- A reply past the last step is not on the page. A link to it leads to its
  thread's page. The ActivityPub `/replies` collection pages through them all.
- Oldest replies are kept first, as the thread reads.

## Acceptance gate

`test/baudrate/content/reply_limit_test.exs`

## Alternatives considered

- **Paging the replies of each comment.** A pager in every thread, and an
  address for each, for threads that almost never need one.
- **Paging by comment instead of by root.** A page break in the middle of a
  thread separates replies from what they answer.
- **Refusing replies past a count.** It lets whoever floods a thread close it.
