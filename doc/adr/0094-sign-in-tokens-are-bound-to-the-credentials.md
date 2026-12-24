# 0094 — Sign-in tokens are bound to the credentials they were minted with

- **Status:** Accepted
- **Date:** 2026-12-25
- **Deciders:** Baudrate maintainers
- **Amends:** [0090](0090-sign-in-tokens-are-single-use.md) (what a token must
  carry to be redeemed).
- **Related:** [0084](0084-a-half-finished-sign-in-expires-and-is-bound-to-the-credentials.md)
  (the same binding, one step later).

## Context

A `user_auth` token says "this browser gave the right password"; a
`totp_reset` token says the same and re-authentication. ADR 0090 made each
redeemable once, within 60 seconds, but nothing tied it to the password it
stood for. Someone who knew the old password could submit the login form,
hold the token back instead of posting it, and redeem it after the member had
changed the password: every session is revoked by the change, and then a new
one opens. For an account without a second factor that is a full sign-in.
ADR 0084 closed this for the half-login; the token comes one step before it.

## Decision

Both tokens carry `HalfLogin.stamp/1`: the HMAC, under the endpoint secret,
over the user id, the password hash and the TOTP enrolment that a half-login
already uses. It is taken from the struct whose password was verified, never
from a reload. `SessionController` compares it in constant time with the
account as it is when the token is posted, and refuses a token whose stamp
differs or is missing.

## Consequences

- A password change or reset, or a change of TOTP, retires every token minted
  before it, as it does every half-login.
- The registration token stands for the password just chosen, so its stamp is
  taken at registration, and the acknowledgement mints one token, once.
- A deploy in the 60 seconds after a token was issued refuses it; the member
  signs in again.

## Acceptance gate

"a token held back over a password change is refused", its TOTP-reset twin and
"a token without the credential stamp is refused" in
`test/baudrate_web/controllers/session_controller_test.exs`.

## Alternatives considered

- **Clearing `sign_in_nonce_hash` when a credential changes.** Works only while
  every path that changes one remembers to; the stamp needs none of them.
- **A shorter lifetime.** Narrows the window without closing it.
