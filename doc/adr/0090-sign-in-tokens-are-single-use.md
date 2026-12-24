# 0090 — Sign-in tokens are single-use

- **Status:** Accepted; amended by [0094](0094-sign-in-tokens-are-bound-to-the-credentials.md): a token also carries a
  stamp of the credentials it was minted with
- **Date:** 2026-12-04
- **Deciders:** Baudrate maintainers
- **Related:** [0033](0033-baudrate-runs-on-one-node.md) (security state lives in
  the database); [0084](0084-a-half-finished-sign-in-expires-and-is-bound-to-the-credentials.md)
  (the half-login these tokens start).

## Context

A LiveView cannot write the session cookie, so `LoginLive`, `RegisterLive`
and `TotpResetLive` hand the browser a signed `Phoenix.Token`
(`"user_auth"`, `"totp_reset"`), which it POSTs to `SessionController` with
`phx-trigger-action`. The signature proved we issued the token; nothing
stopped it being redeemed again within its 60 seconds. A copy (a proxy log,
browser devtools) could start another sign-in, or replay a TOTP reset, which
signs the member out everywhere and disables a factor they had just enrolled.

## Decision

Each token carries a 32-byte random nonce. `Auth.SignInNonces.issue/2`
stores its SHA-256, tagged with the purpose, in `users.sign_in_nonce_hash`;
`consume/3` clears it in one conditional `UPDATE` and succeeds only if that
`UPDATE` changed the row. `SessionController.create/2` and `totp_reset/2`
refuse a token whose nonce does not redeem, and a token without one.

One nonce is outstanding per member: a newer one (a second tab) retires the
older, which then fails closed.

## Consequences

- A token works once; a replay is refused like an expired token.
- Signing in from two tabs at the same moment fails in the slower one, which
  signs in again.
- The column is cleared by the account tombstone, redacted from `inspect`,
  and kept out of the data export (its canary covers it).
- A deploy in the 60 seconds after a token was issued refuses it (it was
  minted without a nonce); the member signs in again.

## Acceptance gate

`describe "the sign-in token is single-use"` and "a token works once: a
replay neither signs out nor disables TOTP again" in
`test/baudrate_web/controllers/session_controller_test.exs`.

## Alternatives considered

- **An ETS nonce store, as the export download uses.** Fails closed, but
  ADR 0033 keeps security state in the database.
- **Binding the token to the browser's CSRF token.** The LiveView's session
  snapshot can predate the CSRF token, so the binding would fail on a first
  visit; single use already ends the replay.
