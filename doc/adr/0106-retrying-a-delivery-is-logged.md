# 0106 — Retrying a delivery is logged

- **Status:** Accepted
- **Date:** 2026-12-26
- **Deciders:** Baudrate maintainers
- **Related:** amends decision 4 of [0074](0074-the-dashboard-reads-the-health-checks-behind-the-admin-session.md)

## Context

[0074](0074-the-dashboard-reads-the-health-checks-behind-the-admin-session.md) logs abandoning a server's jobs and closing its circuit, and leaves
retrying out because it only moves a job earlier in its queue. The delivery page
has since come to log retries too, single and bulk, and a test holds it to that.
The record and the code disagreed.

## Decision

Every action on the delivery page is written to the moderation log: retrying
(`retry_deliveries`), abandoning (`abandon_deliveries`) and closing a circuit
(`close_delivery_circuit`), with the domain and the count. The rest of decision 4
stands.

## Alternatives considered

- **Stop logging retries.** A bulk retry sends traffic to another server on an
  admin's word. When that server asks why, the log should have the answer.

## Consequences

The log grows by one row per retry. Gate:
`test/baudrate_web/live/admin/delivery_live_test.exs`.
