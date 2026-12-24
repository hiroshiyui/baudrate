# 0097 — Nobody moderates their own content

- **Status:** Accepted
- **Date:** 2026-12-25
- **Deciders:** Baudrate maintainers
- **Related:** amends who reviews a held post in
  [0065](0065-what-waits-for-review-is-not-content-yet.md);
  [0016](0016-authorization-at-the-context-boundary.md) (the context decides),
  [0076](0076-a-moderation-notice-names-no-moderator-and-a-block-does-not-silence-it.md)

## Context

A board moderator's queue is scoped by board, and nothing looked at whose
content it held. So they could approve their own held post, and read and
dismiss a report about their own comment, reporter's name included. A global
moderator could do the same everywhere, reports about their account included.

## Decision

- **Content by someone who moderates where it appears is for admins only.**
  For a board moderator that is any one of the content's boards; a global
  moderator or an admin moderates everywhere. Reports about a staff account, or
  a direct message from one, are for admins as well.
- **Fellow moderators are excluded too.** People who share a queue are not
  independent of each other.
- **It is out of sight, not only refused.** It is left out of the other
  moderators' queues, counts and the account page, and only admins are
  notified: a report says who complained.
- **Admins decide on everything, their own content included.** An instance may
  have a single admin, and there is nobody above them to ask.

`Baudrate.Moderation.Recusal` is the one rule; `resolve_report/3`,
`dismiss_report/2` and `HeldPosts` ask it themselves.

## Consequences

- An author may still delete their own post, as any member may. The report stays
  open for an admin.
- An admin who never looks leaves these waiting. The notice is always delivered
  for held posts, and the dashboard counts both.
- Assigning a board moderator moves the open reports about their posts there to
  the admins at once; removing them moves the reports back.

## Acceptance gate

`test/baudrate/moderation/recusal_test.exs`.

## Alternatives considered

- **Exclude only the author**, leaving fellow board moderators to decide. It
  asks colleagues to judge each other.
- **Let global moderators handle board moderators' content.** Simpler for a
  site with many moderators, but the operator wants to answer for the people
  they appointed.
