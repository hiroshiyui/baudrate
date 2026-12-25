# 0099 — A push subscription belongs to the session that made it

- **Status:** Accepted
- **Date:** 2026-12-25
- **Deciders:** Baudrate maintainers
- **Related:** [0008](0008-server-side-dual-token-sessions.md) and
  [0086](0086-a-session-ends-ninety-days-after-sign-in.md) (sessions),
  [0071](0071-a-direct-message-stays-between-the-two-people-in-it.md) (what a
  push may say), [0080](0080-a-revoked-session-s-pages-leave-by-redirect.md)

## Context

A push subscription named only its member. Anyone holding a session cookie
could register an address of their own, and it outlived everything done to get
rid of them: signing out everywhere, a password change, an administrator's
reset. They went on receiving who wrote to the member, who replied, and the
security notices about the recovery itself. On a shared browser, pushes for the
member who had signed out kept arriving.

There was also no limit on how many a member could register. Every direct
message made one request per row, so a member could aim our server at any host.

## Decision

- A subscription references the `user_sessions` row that made it, `ON DELETE
  CASCADE`. Every way a session ends (sign-out, revocation, expiry, eviction)
  ends its pushes, with no code to remember it.
- A session has **one** subscription, by a unique index: a session is one
  browser, and a browser has one. A new address replaces the old. A member can
  therefore have no more than they may have sessions.
- The browser hands its subscription over again after a sign-in
  (`assets/js/push_subscription.js`), but only for the account that turned push
  on there, remembered in `localStorage`. The next member on a shared browser is
  not subscribed by somebody else's choice.
- The migration deletes every existing row: none says which session made it.

## Consequences

- Push stops when the session does. A member who stays away until their session
  expires gets no more pushes until they sign in again.
- Everyone who used push before this release turns it on once more.

## Acceptance gate

`describe "a subscription belongs to the session that made it (ADR 0099)"` in
`test/baudrate_web/controllers/push_subscription_controller_test.exs`.

## Alternatives considered

- **Deleting a member's subscriptions wherever sessions are revoked.** Each new
  way to end a session would have to remember it; the foreign key cannot forget.
- **A list of subscribed devices to review.** It leaves the member to notice.
- **Only a cap per member.** It bounds the requests and not the eavesdropping.
