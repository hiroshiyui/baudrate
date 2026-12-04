# 0088 — A domain block covers its subdomains

- **Status:** Accepted
- **Date:** 2026-12-04
- **Deciders:** Baudrate maintainers
- **Amends** [0030](0030-domain-blocks-are-rows-and-hiding-is-reversible.md): its
  rows, its query-time hiding and its follow severing stand; what a row matches
  widens from one host to that host and every host under it.

## Context

0030 matched a block against the exact host. Every route asks the one
predicate (`DomainBlockCache.domain_blocked?/1`): the inbox, the resolvers,
`HTTPClient`'s `refuse_blocked`, the reply-chain walk, the media proxy. So a
blocked operator who pointed wildcard DNS at `*.spam.example` and served a
wildcard certificate walked around the block with `a.spam.example`: its
signatures verified, its posts landed in open boards, and content already
stored under a subdomain stayed visible. Other fediverse servers' blocks
cover subdomains, so admins importing a blocklist expected it.

## Decision

In blocklist mode, a host is blocked when it or any parent domain has a
`domain_blocks` row: `a.b.spam.example` is covered by `b.spam.example`,
`spam.example` and `example`. The host is downcased and a trailing dot
dropped first. The same rule holds in all three places a block is matched:

- `DomainBlockCache.domain_blocked?/1` (every route's gate);
- `Content.Filters.hidden_actor_ids/0` (query-time hiding), as
  `db.domain = ANY(the actor domain's suffixes)` so the unique index on
  `domain_blocks.domain` serves each probe, however long an imported list is;
- `Follows.sever_domain_follows/1`, so blocking also severs follows with
  subdomain actors.

An allowlist entry stays exact: it admits only the host it names, so an
allowlist fails closed.

## Consequences

- Blocking a domain blocks every subdomain, including legitimate ones run by
  someone else (a shared hosting provider's customers). An admin who wants
  one subdomain only blocks that subdomain; one who wants the provider's
  customers back has to lift the parent.
- A lookalike that only ends in the same letters (`notspam.example`) is not
  covered: the match is on whole labels.
- No migration; existing rows simply match more.

## Acceptance gate

`describe "subdomains of a blocked domain"` in
`test/baudrate/federation/blocked_domain_hiding_test.exs`.

## Alternatives considered

- **An explicit "include subdomains" flag per row.** More control, but the
  default would have to be "include", and an admin who unticks it reopens the
  wildcard bypass for that operator.
- **A `LIKE '%.' || domain` join.** Correct, but an unindexed comparison of
  every remote actor against every block on every listing.
