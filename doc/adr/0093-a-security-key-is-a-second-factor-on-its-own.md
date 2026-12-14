# 0093 — A security key is a second factor on its own

- **Status:** Accepted
- **Date:** 2026-12-14
- **Deciders:** Baudrate maintainers
- **Related:** amends [0009](0009-mandatory-2fa-and-admin-sudo-mode.md) (which
  factors satisfy the second factor) and
  [0022](0022-step-up-reauthentication-for-second-factor-changes.md) (what
  step-up accepts); [0024](0024-totp-codes-are-single-use-with-a-one-period-grace-window.md)
  (single-use codes, mirrored by single-use challenges);
  [0084](0084-a-half-finished-sign-in-expires-and-is-bound-to-the-credentials.md)
  (the half-login binding).

## Context

ADR 0009 listed two second factors, TOTP and WebAuthn keys, but only TOTP
was ever asked for at sign-in. A key worked in admin sudo mode and nowhere
else: `login_next_step/1` routed on `totp_enabled` alone, so a member who
enrolled a key and no TOTP signed in with the password only, and an admin
with only a key was turned away from admin pages. Step-up re-authentication
(ADR 0022) likewise asked for password plus TOTP and ignored keys, so a
key-only account confirmed factor changes with its password alone.

Passkeys (discoverable WebAuthn credentials, synced or on a phone) make a key
the more likely choice for many members, and they resist phishing where a
six-digit code does not.

## Decision

**An account has a second factor when TOTP is enabled or at least one
security key or passkey is enrolled** (`Auth.has_second_factor?/1`). The key
is always used *with* the password, never instead of it: this is not
passwordless sign-in.

- **Sign-in.** `login_next_step/1` sends any account with a second factor to
  `/totp/verify`, which offers what it has: the code field, the key, or both.
  `POST /auth/webauthn-verify` checks the assertion through
  `Auth.verify_login_webauthn/3`, under the same row lock, per-account
  throttle, cookie attempt counter and route rate limit as the TOTP step.
  Failures are recorded as `login_attempts.factor = "webauthn"`; they send no
  `totp_login_failed` notice, since an assertion cannot be guessed.
- **One check per assertion.** `WebAuthn.verify_assertion/2` pops a challenge
  issued to that user for authentication: single-use, like a TOTP step under
  ADR 0024, and with the sign-count check against cloned keys.
- **Mandatory second factor.** A key satisfies the privileged roles' rule:
  `login_next_step/1` asks a key-only admin for the key, not TOTP setup, and
  admin sudo mode accepts it. The last key of an account whose role requires
  a second factor cannot be removed while TOTP is off
  (`{:error, :last_factor}`). First enrolment for a privileged role is still
  TOTP, because a key is registered from a signed-in session.
- **Step-up.** `Auth.verify_reauthentication/5` takes the second proof as a
  TOTP code or an assertion map. An account with both may give either; one
  with only keys must give an assertion. The assertion is verified in full
  even when the password is wrong, so response time does not say which was
  right. The forms get it through `BaudrateWeb.ReauthKeyHook`, one shared
  `AuthHooks` handler, which holds the browser's response for one submit and
  decides nothing itself. This covers the security page, password change,
  account deletion and TOTP enrolment or reset.
- **Recovery codes** stand in for a key as for TOTP: `recovery_verify/2`
  accepts one when the account has either factor.
- **Half-logins** are bound to the set of enrolled keys too, so adding or
  removing a key ends a half-login started before it (ADR 0084).
- **Registration** invites passkeys (`residentKey: "preferred"`) and excludes
  keys already enrolled, so one authenticator is not listed twice.

## Consequences

- A member can protect their account with a key alone, and a privileged role
  can keep a key as its only factor once enrolled.
- Data export and account moves still require TOTP itself, enabled for a
  minimum time (ADR 0023, 0025). A key does not satisfy them; that is a
  separate decision.
- A new step-up form renders `<.reauth_key>` beside its code field (the code
  field is then not `required`), passes `ReauthKeyHook.proof/2` to the
  context and calls `ReauthKeyHook.clear/1` after the attempt.
- Losing the last key of a key-only account leaves recovery codes, then the
  admin-assisted reset (ADR 0058), exactly as losing a TOTP phone does.

## Acceptance gate

`test/baudrate/auth/webauthn_second_factor_test.exs` (the factor rules, the
throttle and the step-up proofs, with real signed assertions from
`Baudrate.WebAuthnKeys`), `test/baudrate_web/controllers/session_controller_webauthn_login_test.exs`
(the sign-in step, replay, lockout, recovery codes and the half-login
binding), `test/baudrate_web/live/reauth_key_hook_test.exs` (each step-up
form and admin sudo mode), and the browser feature in
`test/baudrate_web/features/security_keys_test.exs` (a virtual authenticator
signs in and confirms a step-up).

## Alternatives considered

- **A key only as an alternative to an enrolled TOTP.** Smaller, but a key
  would still not protect an account by itself, which is what members using
  passkeys expect.
- **Passwordless sign-in with a discoverable passkey.** Changes what a stolen
  device is worth and how recovery works; not decided here.
- **Holding the password in the socket until the key answers.** Crash
  reports print sockets; the key is pressed first instead, and only its
  single-use response is held.
