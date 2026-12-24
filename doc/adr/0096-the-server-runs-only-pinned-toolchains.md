# 0096 — The server runs only pinned toolchains

- **Status:** Accepted
- **Date:** 2026-12-25
- **Deciders:** Baudrate maintainers
- **Related:** [0027](0027-ci-runs-in-a-pinned-attested-image.md) (pinned,
  checksum-verified tools in CI),
  [0037](0037-the-deploy-builds-on-the-server-again.md) (the deploy builds on
  the server, so its toolchain is what production is built with)

## Context

The server compiles what production runs, so its compilers matter as much as
CI's. They were managed in three places that disagreed. The inventory carried
its own copy of the Erlang and Elixir versions. The rust role ran `rustup
update`, which installs whatever is current that day and which nothing uses.
asdf was downloaded without a checksum. Nothing ever removed an old version,
and a Rust bump left the previously compiled NIFs in place.

## Decision

- **One pin.** `.tool-versions` and `rust-toolchain.toml` decide. The inventory
  reads them; it holds no version of its own.
- **Exact versions only.** One role, `toolchain`, installs Erlang, Elixir and
  Rust, for provisioning, the deploy, the toolchain upgrade and the Debian
  upgrade. It refuses a channel name and asks each installed program for its
  version. `rustup update` and `rustup self update` are not used; asdf and
  rustup themselves are pinned with a SHA-256.
- **An upgrade installs beside, never in place**, and does not touch the
  running site. A release carries its own runtime, so a new version reaches
  production only with a deploy, which wipes the build when Erlang, Elixir or
  Rust differs from the last one.
- **Old versions are removed only when asked** (`toolchain_prune=yes`), and
  never one that the pins or the last deployed source name.

## Consequences

- A version changes in one commit (`pin-toolchain.yml` writes it, with
  upstream's checksums), and CI must pass on it before the server gets it.
- The playbooks read the checkout they run from: run them from the commit
  whose pins you want.
- The Erlang source and the Elixir build that asdf fetches on the server are
  still checked only by asdf's plugins, not against the Dockerfile's SHA-256.

## Acceptance gate

`test/ops/ansible_toolchain_test.exs`.

## Alternatives considered

- **Keep the inventory's copies and check them in CI**, as before. It works for
  two values and fails late; reading the file cannot drift.
- **Prune on every deploy.** It saves about a gigabyte per version, and would
  make returning to an older tag a compile of Erlang without anyone choosing
  that.
