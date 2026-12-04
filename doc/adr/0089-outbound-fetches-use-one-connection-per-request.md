# 0089 — Outbound fetches use one connection per request, never a per-host pool

- **Status:** Accepted
- **Date:** 2026-12-04
- **Deciders:** Baudrate maintainers
- **Amends** [0007](0007-single-ssrf-safe-http-client.md): one client, DNS
  pinning and the SSRF rules stand; how the pinned connection is made changes.

## Context

`HTTPClient` pins each request to the address it resolved and checked, and
presents the original hostname for TLS SNI. It did so by passing Req
per-request `connect_options` carrying `server_name_indication`. Given custom
`connect_options`, Req's Finch adapter starts a Finch instance under
`Req.FinchSupervisor`, named by an atom hashed from the options, for every
distinct value, and never stops it. Every hostname fetched therefore cost a
supervisor, a registry and about two dozen atoms for the life of the node.

Fetching is attacker-driven: an inbox delivery whose `keyId` names a fresh
subdomain is resolved before its signature is checked, and per-host limits
do not apply to hosts never seen before. Reproduced: 200 hostnames, 200 Finch
instances and about 4,800 atoms. A sender with wildcard DNS could walk the
atom table to its limit (about 1,000,000) and take the node down; ordinary
federation leaked the same way, slowly.

## Decision

`HTTPClient` never passes `connect_options` (or a per-request `:finch`).
Every request goes through `Federation.PinnedAdapter`, a Req adapter that
opens one Mint connection to the IP literal in the pinned URL, with
`hostname:` set to the original host (SNI, certificate verification and the
default `Host` header), sends one request, streams the body into the caller's
`into:` collector (so the size cap still halts mid-stream), enforces
`receive_timeout` per read and `request_timeout` over the whole exchange, and
closes. The adapter never resolves a name: a URL whose host is not an IP
literal is refused.

## Consequences

- Nothing outlives a request: no pool, process or atom per host.
- No connection reuse. Delivery to one inbox opens a connection per
  activity; at one node's volume the handshake cost is acceptable, and a
  reused connection would also have pinned an address beyond its TTL.
- HTTP/1.1 only. Every peer we talk to speaks it.
- Tests still inject `plug:` (`req_test_options`); the adapter has its own
  tests against a local Bandit server.

## Acceptance gate

`test/baudrate/federation/pinned_adapter_test.exs`: "distinct hostnames
start no Finch instance and leak no atoms", and "HTTPClient pins through the
adapter, never per-host connect_options".

## Alternatives considered

- **One shared Finch pool.** Finch takes transport options per pool, not
  per request, so SNI cannot vary without a pool per host — the leak.
- **Stopping each Finch instance after use.** Stops the processes but not
  the atoms, which are never collected.
- **Connecting to the hostname and letting Mint resolve.** Gives up DNS
  pinning: a second resolution can answer with a private address (rebinding).
