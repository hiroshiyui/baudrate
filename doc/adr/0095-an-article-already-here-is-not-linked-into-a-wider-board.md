# 0095 — An article already here is not linked into a wider board

- **Status:** Accepted; extended to forwarding the article itself by [0098](0098-forwarding-never-widens-who-can-read-an-article.md)
- **Date:** 2026-12-25
- **Deciders:** Baudrate maintainers
- **Related:** [0016](0016-authorization-at-the-context-boundary.md) (the
  context decides), [0075](0075-moving-an-article-arrives-and-withdraws-only-what-changed.md)
  (moving, which staff do on purpose),
  [0085](0085-a-members-comment-is-forwarded-by-others-only-from-a-thread-that-federates.md)

## Context

A remote post is stored once. Forwarding a timeline item, or a comment, whose
post is already an article links that article into the chosen board, and so
does another delivery of the same post. The checks looked at the timeline item
or the comment, not at the article. But the article has a life of its own
here: staff may have moved it to a private board to discuss, and its comments
are theirs. Any member who followed the author could then publish that whole
thread by forwarding the public post.

## Decision

- **Forwarding** an item or a comment that is already an article requires that
  the member may see that article, and that the target board is not open to a
  lower role than the widest board it is in. Otherwise `{:error,
  :unauthorized}`, for staff too. A deleted article is `{:error, :not_found}`.
- **`Articles.cross_post_article/2`**, the inbox's path, links nothing when the
  article is deleted, or is in boards none of which a guest can read.
- An article in no board is public already, so linking it widens nothing.

## Consequences

- Taking an article to a private board keeps it there. Publishing it again is
  a deliberate act: moving it (ADR 0075), which needs rights on both boards.
- A member learns that a post they can read elsewhere cannot be forwarded, and
  not why. The refusal is the ordinary one.

## Acceptance gate

`describe "linking an article that already exists into another board"` in
`test/baudrate_web/view_rights_test.exs`.

## Alternatives considered

- **A second copy for the new board.** `ap_id` is unique, and two threads for
  one post is what storing it once avoids.
- **Letting staff widen it by forwarding.** A forward names the post, not the
  staff thread it would publish; the move says what it does.
