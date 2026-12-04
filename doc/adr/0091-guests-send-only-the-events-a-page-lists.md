# 0091 — Guests send only the events a page lists

- **Status:** Accepted
- **Date:** 2026-12-04
- **Deciders:** Baudrate maintainers
- **Related:** [0016](0016-authorization-at-the-context-boundary.md) (contexts
  authorize; this is the web layer's half).

## Context

The pages guests browse (`live_session :public_browsable`: articles, boards,
profiles, search, tags, policies, histories) are written mostly for members.
A LiveView answers any event a client sends, whatever the template rendered,
and these handlers read `current_user.id`. A guest sending `toggle_like`,
`submit_comment` or `delete_comment` by hand crashed the page process:
`ArticleLive` alone had seven handlers with no guest clause. Contexts refuse
the action (ADR 0016), but a crash is a crash, and adding a `current_user: nil`
clause to every handler is a rule each new handler has to remember.

## Decision

`BaudrateWeb.GuestEventGuard`, an `on_mount` hook on `:public_browsable`
after `:optional_auth`, halts every event from a guest that the page does not
list in the guard's `@guest_events`, with a sign-in flash. A page not listed
allows a guest no events. The shared hooks `AuthHooks` attaches (notices,
Markdown preview, autocomplete) run before it and keep answering guests.

## Consequences

- A new event a guest should send (pagination, search, a revision picker) is
  added to the list; forgetting it shows a sign-in flash, never a crash.
- A member's events are untouched.
- The handlers' own guest clauses are now redundant but harmless.

## Acceptance gate

`test/baudrate_web/live/guest_event_guard_test.exs`: reads each page's
`handle_event/3` clauses and checks every unlisted one refuses a guest, and
that every route in the live session mounts the guard.

## Alternatives considered

- **A `current_user: nil` clause per handler.** What was there, incompletely;
  it fails open whenever a new handler forgets.
- **Moving member-only events to `:require_auth` pages.** The actions belong on
  the page being read.
