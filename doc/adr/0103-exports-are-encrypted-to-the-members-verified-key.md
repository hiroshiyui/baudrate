# 0103 — Exports are encrypted to the member's verified key

- **Status:** Accepted
- **Date:** 2026-12-25
- **Deciders:** Baudrate maintainers
- **Related:** amends [0058](0058-account-recovery-is-anchored-outside-the-instance.md),
  decision 4 ("no OpenPGP library"); extends
  [0023](0023-data-export-threat-model.md)

## Context

An archive is everything a member wrote, in one file on whatever disk they
saved it to. Some members have an OpenPGP key an admin has verified, for
recovery (ADR 0058). That key says who may read the file.

ADR 0058 refused an OpenPGP library because this site should not judge
signatures. Encrypting judges nothing, and needs one.

## Decision

- **With a verified key, an export is encrypted by default.** The download is
  `.zip.pgp`. Every verified key of the account can open it. A pending key is
  never used.
- **It is decided when the export is requested**, not when it is downloaded, and
  the request's notice says when encryption was turned off. ADR 0023's 24 hours
  and its cancel button cover that choice too: a stolen session that asks for a
  plain file is announced a day before there is one.
- **It never falls back to a plain file.** If no key verified at the time of the
  download can be used, the download is refused.
- A key that is expired, revoked, unreadable or only signs is named as such, and
  the member may replace it or ask for a plain export.
- **The library only encrypts.** `native/baudrate_pgp` (the `pgp` crate) reads public
  keys and checks that an encryption subkey is bound to its own primary key, so
  nobody can slip one in. It has no function that checks a message's signature:
  who a key belongs to is still an admin's decision (ADR 0058, 0067).
- SysOp exports do the same; the operator may pass `encrypt: false`.

## Consequences

- A member who loses the private key cannot open that archive, and neither can
  we. The page says so before the request.
- One more crate reads input a member wrote. It runs as a `DirtyCpu` NIF on at
  most the 16 KB a contact may hold, and `cargo audit` covers it.

## Acceptance gate

`test/baudrate/data_portability/encryption_test.exs`, and
`cargo test` in `native/baudrate_pgp`

## Alternatives considered

- **Sending the archive by mail.** This site sends none (ADR 0058), and a mailbox
  keeps a copy for ever.
- **A password on the ZIP file.** Weak in the common format, and one more secret
  for the member to keep.
- **Calling `gpg`.** An outside program, its keyring and its agent, on the server.
