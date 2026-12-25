# 0098 — Forwarding never widens who can read an article

- **Status:** Accepted
- **Date:** 2026-12-25
- **Deciders:** Baudrate maintainers
- **Related:** [0095](0095-an-article-already-here-is-not-linked-into-a-wider-board.md)
  (the same rule for a timeline item or comment that is already an article),
  [0075](0075-moving-an-article-arrives-and-withdraws-only-what-changed.md) (moving)

## Context

ADR 0095 stopped a forwarded timeline item or comment from linking its article
into a wider board, but forwarding the article itself was not covered.
`forwardable` is on by default, and local articles are `public` whatever board
they are in, so any member who could read a members-only board could forward
somebody else's article from it to a public board. The whole thread went with
it, to guests and to other servers.

## Decision

`Content.forward_article_to_board/3` answers `{:error, :unauthorized}` when the
target board admits a lower role than the widest board the article is in now
(`Content.widens_audience?/2`). This holds for its author and for staff as well
as for other members. The forward picker does not offer such a board.

## Consequences

- An article reaches a wider board only by being moved, which needs rights on
  both boards, or by its author posting it there as a new article.
- Forwarding between boards of the same reach, or into a narrower one, is
  unchanged.

## Acceptance gate

`describe "linking an article that already exists into another board"` in
`test/baudrate_web/view_rights_test.exs`.

## Alternatives considered

- **Exempting the author.** The text is theirs, the comments under it are not:
  those members wrote for the board they were in.
- **Turning `forwardable` off by default in restricted boards.** An author's
  choice about their own text would still publish other members' comments.
