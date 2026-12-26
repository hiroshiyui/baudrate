# Baudrate — Ansible Playbooks

Ansible automation for provisioning Baudrate servers.

## Prerequisites

- **Ansible 2.14+** on the control machine
- **[SOPS](https://github.com/getsops/sops)** for secrets management
- **GPG key** for encrypting/decrypting secrets
- **Ansible collections:**
  ```bash
  ansible-galaxy collection install ansible.posix community.general community.postgresql community.sops
  ```
- **Target server:** Debian 13 (Trixie, `debian_version`) with SSH access; see
  [Upgrading the Debian release](#upgrading-the-debian-release) to move on
- **DNS:** domain pointed at the server's IP (required for Let's Encrypt)

## Quick Start

1. **Configure inventory** — edit `inventory/hosts.yml` with your server:

   ```yaml
   all:
     children:
       production:
         hosts:
           forum.example.com:
             ansible_user: root
   ```

2. **Configure SOPS** — edit `.sops.yaml` with your GPG fingerprint:

   ```bash
   # Find your fingerprint
   gpg --list-keys --keyid-format long

   # Edit .sops.yaml and replace the placeholder
   ```

   For multiple operators, list all fingerprints comma-separated. Each
   operator can decrypt with their own private key.

3. **Set up secrets:**

   ```bash
   cd ansible
   cp inventory/group_vars/all.sops.yml.example inventory/group_vars/all.sops.yml
   sops --encrypt --in-place inventory/group_vars/all.sops.yml
   sops inventory/group_vars/all.sops.yml
   ```

   The second command opens your `$EDITOR` with the decrypted file. Replace every
   `CHANGE_ME`, or delete the `secret_key_base` and `installation_key` lines to have
   them generated: a value left as `CHANGE_ME` counts as set, and is public. Set
   `postgres_db_password` to a strong value, save, and exit. SOPS
   encrypts it automatically on save.

   If you skip this step, the playbook will auto-generate a password and
   pause so you can save it before continuing.

4. **Run the playbook:**

   ```bash
   ansible-playbook playbooks/setup-server.yml
   ```

   No `--ask-vault-pass` needed — SOPS decrypts via your GPG key
   (unlocked by `gpg-agent`).

   You will be prompted for:
   - **Site domain** (or set `BAUDRATE_DOMAIN` env var)
   - **Let's Encrypt email** (or set `BAUDRATE_CERTBOT_EMAIL` env var)

## What `setup-server.yml` Does

Provisions infrastructure only — does **not** deploy the application.

| Role | Tag | Purpose |
|------|-----|---------|
| `common` | `common` | System packages, `baudrate` user, UFW firewall, SSH hardening, fail2ban, NTP |
| `postgresql` | `postgresql` | PostgreSQL `postgres_version` (17), database + user, `pg_trgm` extension |
| `elixir` | `elixir` | asdf + the Erlang and Elixir `.tool-versions` pins + Hex/Rebar |
| `rust` | `rust` | rustup + the Rust `rust-toolchain.toml` pins (for the Rust NIFs) |
| `nginx` | `nginx` | nginx, Let's Encrypt SSL via certbot, reverse proxy config |

## Deploying Baudrate

After provisioning with `setup-server.yml`, deploy the application:

```bash
ansible-playbook playbooks/deploy-baudrate.yml
```

You will be prompted for:
- **Site domain** (or set `BAUDRATE_DOMAIN` env var)
- **Release tag** — a git tag like `v1.0.0` (required, no default)
- **Git repository** — defaults to the upstream repo; override for forks

The deploy builds the tag on the server (ADR 0037). CI also builds,
smoke-tests and attests the release and attaches
`baudrate-<version>-debian13-x86_64.tar.gz` to the GitHub release; that
tarball is for installing by hand (`doc/sysop.md`), not for this playbook.

If `secret_key_base` is not in your SOPS secrets file, the playbook
auto-generates one and pauses so you can save it.

If `installation_key` is not defined, the playbook auto-generates a 32-character
random key and pauses so you can save it. This key is required to complete the
setup wizard at `/setup` after the first deploy — it prevents unauthorized users
from running the wizard. **The instance will refuse to serve any browser page
(503) until this key is set and setup is finished.** The key can be removed from
the env file once setup is complete.

Set `trusted_proxies` (a list of IPs or CIDR ranges) if nginx does not run on
the same host as the app; it is rendered into `BAUDRATE_TRUSTED_PROXIES`.
Without it the app believes `X-Forwarded-For` only from loopback, so all
requests would share one rate-limit bucket.

### What `deploy-baudrate.yml` Does

The `backup` role runs first, as root: it keeps the nightly backup timer and
the backup directories in place (see [Backups](#backups)). The `deploy` role's
tasks run as the `baudrate` system user by default (set at the role level).
Only systemd operations (service install, enable, reload, restart) escalate to
root.

| Phase | Description |
|-------|-------------|
| Pre-flight | Verify the `baudrate` user and asdf exist and that the host runs Debian `debian_version` on x86_64 (ADR 0036 decision 1); warn if deploying an older version |
| Directories | Create `releases/`, `shared/uploads/`, `env/` |
| Source | Clone repo and checkout the prompted release tag |
| Build | Install the tag's Erlang, Elixir and Rust if missing, and stop unless each reports exactly the tag's pin → wipe `_build/prod` if any of the three differs from the last build → `mix deps.get` → `mix compile` → `mix assets.deploy` → clean stale rel → `mix release` |
| Install | Copy release to `releases/<timestamp>/`, symlink shared uploads |
| Env file | Generate this server's Erlang cookie once (`env/release_cookie`), then template `baudrate.env` with `DATABASE_URL`, `SECRET_KEY_BASE`, `RELEASE_COOKIE`, `HEALTH_DETAIL_PORT` (`health_detail_port`, default 4001), `BAUDRATE_BACKUP_DIR`, `LOG_FORMAT` when `log_format` is set, and `BAUDRATE_AUTH_KEYS` / `BAUDRATE_SIGNING_KEYS` when `auth_keys` / `signing_keys` are set (ADR 0038) |
| Systemd | Install and enable `baudrate.service` |
| Pre-deploy dump | Dump the database with the new release into `/var/backups/baudrate/predeploy/`, keeping `backup_keep_predeploy` (3); a failure stops the deploy |
| Migrate | Run `bin/migrate` from the new release |
| Activate | Atomic symlink swap: `current` → new release |
| Health check | Poll `/health` until 200 (up to 60 seconds) |
| Cleanup | Remove old releases, keep `keep_releases` most recent (default: 5) |

### Server Directory Layout

```
/opt/baudrate/
  src/                                      # Git checkout (build workspace)
  releases/
    20260302_150000/                        # Timestamped release
      bin/server, bin/migrate, bin/baudrate
      lib/baudrate-1.0.0/priv/static/
        uploads -> /opt/baudrate/shared/uploads
  current -> releases/20260302_150000       # Symlink to active release
  static -> current/lib/baudrate-*/priv/static  # Stable path for nginx
  shared/
    uploads/                                # Persistent across deploys
      avatars/
      article_images/
  env/                                      # mode 0700
    baudrate.env                            # The app's environment (mode 0600), read as the service user
    release_cookie                          # This server's Erlang cookie (mode 0600)

/var/backups/baudrate/                      # baudrate:baudrate-backup, mode 2750
  daily/20260916T203000Z/                   # Nightly backup: db.dump, uploads/, MANIFEST.json
  predeploy/20260916T101500Z-v1.19.5.dump   # Dump taken before a deploy's migrations
```

### Backups

The `backup` role (ADR 0028, `doc/sysop.md` → Backup & Restore) installs
`baudrate-backup.timer`, which runs `Baudrate.Release.snapshot_backup/2` every
night at `backup_schedule` and keeps `backup_keep_daily` (7) complete backups.
The backup checks free space first and removes old backups only after a new
one succeeded. To change its settings or enable pull access
(`backup_pull_public_key`) without deploying, run only the role:

```bash
ansible-playbook playbooks/deploy-baudrate.yml --tags backup -e release_tag=<deployed tag>
```

### Rollback

`rollback-baudrate.yml` points `current` (and `static`) back at a release that
is still on the server, restarts the service and waits for `/health`. The
deploy keeps `keep_releases` (5) releases, each with its own Erlang runtime, so
nothing is downloaded or built:

```bash
# The release before the active one
ansible-playbook playbooks/rollback-baudrate.yml

# A particular kept release, by tag or directory name
ansible-playbook playbooks/rollback-baudrate.yml -e rollback_to=v1.24.0

# Only check: which release, and whether the schema allows it
ansible-playbook playbooks/rollback-baudrate.yml --check
```

It **refuses** when the database has migrations the target release does not
contain, and lists them. Rolling back code does not roll back the schema, and
the older code may fail against it or write data the newer schema expects in
another shape. Fix forward with a new release, or restore the pre-deploy dump
taken before those migrations and then roll back (`doc/sysop.md`, "Rolling
back a deploy"). `-e force=true` rolls back anyway, once you have checked the
older code works with the newer schema.

Re-deploying an older tag with `deploy-baudrate.yml` also works, but it rebuilds
that tag from source with the Erlang, Elixir and Rust *that tag* pins
(installing them if the server lacks them), and it runs its
migrations step; prefer the rollback playbook for a release still on the
server.

### Upgrading the Debian release

`upgrade-debian.yml` moves the host one Debian major (bookworm → trixie, …) and
its PostgreSQL cluster to the majors the inventory pins. Sources stay pinned by
codename, never by the `stable` channel: the release carries an Erlang runtime
and Rust NIFs built against the host's glibc and OpenSSL, the deploy refuses a
host that is not `debian_version` (ADR 0036 decision 1), and a channel pin
would move the host under the running release at Debian's next transition.

The target is the inventory, so the order is:

1. In one commit on `current`, bump `debian_version` and `postgres_version` in
   `inventory/group_vars/all.yml` together with the CI image and the
   PostgreSQL service images (`ci/image/README.md`, "PostgreSQL" and
   "Debian"); let CI pass on the new base.
2. Run the playbook. It confirms, takes a backup, stops the site, upgrades the
   current release fully, rewrites the sources to the new codename, runs the
   minimal then full upgrade, reboots, installs the new PostgreSQL major and
   runs `pg_upgradecluster -m upgrade` (a copy, so the old cluster stays a
   rollback), rebuilds Erlang against the new libraries, wipes `_build/prod`,
   switches off a cloud-init the new release broke (Vultr's, built for the
   old Python), and starts the existing release again so the site is up
   meanwhile.
3. Deploy a tag that carries the new pins right away (`deploy-baudrate.yml`).
4. Once satisfied, drop the old PostgreSQL cluster and its packages by hand, on
   the server. (The playbook cannot be re-run for it: the host is no longer one
   release behind. `-e drop_old_cluster=true` on the first run drops it at once,
   and with it the rollback.)

   ```bash
   sudo pg_lsclusters                      # the old major is "down"
   sudo pg_dropcluster 15 main
   sudo apt purge 'postgresql*-15'
   ```

```bash
ansible-playbook playbooks/upgrade-debian.yml                     # interactive confirmation
ansible-playbook playbooks/upgrade-debian.yml -e confirm=yes
ansible-playbook playbooks/upgrade-debian.yml -e confirm=yes -e resume=yes   # after a failure past the sources switch
```

A run that fails after the sources were switched (a package's configure step
refusing, say) leaves the host reporting the new release. Fix the cause by
hand, then re-run with `-e resume=yes`: the backup, sources rewrite and
minimal upgrade are skipped, `dpkg --configure -a` finishes what was
interrupted, and the full upgrade, reboot, PostgreSQL move, Erlang rebuild and
restart run again, each idempotent (a cluster already on the new major is left
alone, and so is the Erlang the first run built; `-e rebuild_erlang=yes` forces
a rebuild).

It refuses a host that is not exactly one major behind `debian_version`,
sources that name a channel (`stable`, `oldstable`, `testing`), any
repository outside debian.org and `apt_hosts_allowed` (Vultr's mirror and
cloud-init repository by default), more than one PostgreSQL cluster, too little
free space for the cluster copy, a default-route interface with no ifupdown
stanza, and a stanza on a legacy `eth*` name that a new kernel could rename (switch to the predictable name, or pin `net.ifnames=0`
in GRUB first). The confirmation asks you to take a whole-disk snapshot at the
provider (Vultr: Snapshots) and to keep the web console open for the reboot;
`-e confirm=yes` skips both questions. Expect the site to be down for over an
hour.

### Upgrading Erlang, Elixir and Rust

`.tool-versions` and `rust-toolchain.toml` pin the versions; the inventory reads
them (ADR 0096). To move to a new one:

1. **Pin it**, on your machine. This writes both files and the CI image's
   Dockerfile, with the checksums upstream publishes, and commits nothing:

   ```bash
   ansible-playbook playbooks/pin-toolchain.yml -e erlang=29.2.1 -e rust=1.101.0
   ansible-playbook playbooks/pin-toolchain.yml -e elixir=1.20.5 --check --diff   # preview
   ```

   Name only what changes. Elixir takes no `-otp-NN`: it follows from Erlang.
2. **Test and push** to `current`. The push rebuilds the CI images; CI fails
   until their new digests are merged (`ci/image/README.md`).
3. **Install it on the server**, from the same checkout:

   ```bash
   ansible-playbook playbooks/upgrade-toolchain.yml --check   # what is installed, needed, missing, unused
   ansible-playbook playbooks/upgrade-toolchain.yml
   ```

   The new versions go beside the old ones and the site keeps running
   unchanged. Erlang compiles for several minutes at low priority. This step is
   optional: the deploy installs what its tag pins, and only takes longer.
4. **Deploy** a tag that carries the pins. That is when production changes.

Old versions stay until you remove them, at about a gigabyte each in all:

```bash
ansible-playbook playbooks/upgrade-toolchain.yml -e toolchain_prune=yes
```

It keeps what the pins and the last deployed source name. Releases kept for a
rollback carry their own runtime and need no toolchain. Going back is step 1
with the older version, or deploying an older tag. asdf and rustup themselves
are pinned with checksums (`asdf_version` in the inventory, `rustup_version` in
`roles/toolchain/defaults/main.yml`).

### Rebuilding Erlang on demand

`upgrade-debian.yml` rebuilds Erlang on its first run. To do the same at any other
time (a toolchain that was built on a different system, say), run the elixir role
with the switch; it removes every installed Erlang build, kerl's cache and
`_build/prod` before installing the pinned version again, and the next deploy
rebuilds the release on it:

```bash
ansible-playbook playbooks/setup-server.yml --tags elixir -e rebuild_erlang=yes
```

## Selective Execution

Run specific roles using tags:

```bash
# Only PostgreSQL
ansible-playbook playbooks/setup-server.yml --tags postgresql

# Only nginx (e.g., to update config)
ansible-playbook playbooks/setup-server.yml --tags nginx
```

The nginx role runs `nginx -t` after writing the site config and, if the
render is invalid, restores the previous file and fails the play without
reloading. `template`'s own `validate:` cannot do this — it checks the
rendered temporary file, and the template is a bare `server { … }` block,
which is only valid once nginx.conf includes it. Left unchecked the failure
is silent in the worst way: the reload refuses the broken config, nginx keeps
serving the one it has, and nothing looks wrong until the next restart finds
no working config to start from.

```bash
# Multiple tags
ansible-playbook playbooks/setup-server.yml --tags "common,postgresql"
```

## Verification

```bash
# Syntax check (no server needed)
ansible-playbook playbooks/setup-server.yml --syntax-check
ansible-playbook playbooks/deploy-baudrate.yml --syntax-check
ansible-playbook playbooks/rollback-baudrate.yml --syntax-check
ansible-playbook playbooks/upgrade-debian.yml --syntax-check
ansible-playbook playbooks/upgrade-toolchain.yml --syntax-check
ansible-playbook playbooks/pin-toolchain.yml --syntax-check

# Dry run (connects to server, shows what would change)
ansible-playbook playbooks/setup-server.yml --check --diff
ansible-playbook playbooks/deploy-baudrate.yml --check --diff
```

## Secrets Management

Secrets are managed with [SOPS](https://github.com/getsops/sops) and
encrypted with your OpenPGP key. No shared passphrase is needed — each
operator uses their own GPG private key.

SOPS encrypts only the **values** in YAML, not the keys. This means
`git diff` shows meaningful changes:

```yaml
# What git sees (keys readable, values encrypted)
postgres_db_password: ENC[AES256_GCM,data:abc123...,type:str]
```

The `community.sops.sops` vars plugin (enabled in `ansible.cfg`)
auto-decrypts `*.sops.yml` files in `group_vars/` and `host_vars/`
(files must be named after a group or host, e.g. `all.sops.yml`).

### Common SOPS Commands

```bash
# Edit secrets (decrypts → opens $EDITOR → re-encrypts on save)
sops inventory/group_vars/all.sops.yml

# Add a new operator's GPG key
# 1. Edit .sops.yaml to add their fingerprint
# 2. Re-encrypt with all keys:
sops updatekeys inventory/group_vars/all.sops.yml

# Rotate the data encryption key
sops --rotate --in-place inventory/group_vars/all.sops.yml
```

### Adding Team Members

1. Import their public GPG key: `gpg --import teammate.pub`
2. Add their fingerprint to `.sops.yaml` (comma-separated)
3. Run `sops updatekeys inventory/group_vars/all.sops.yml`

Now both operators can decrypt with their own private keys.

## Environment Variables

These can be set to skip interactive prompts:

| Variable | Purpose |
|----------|---------|
| `BAUDRATE_DOMAIN` | Default value for the domain prompt (both playbooks) |
| `BAUDRATE_CERTBOT_EMAIL` | Default value for the certbot email prompt (setup-server) |

## Directory Structure

```
ansible/
  .sops.yaml                               # SOPS config (GPG fingerprints)
  ansible.cfg                              # Ansible configuration
  README.md                                # This file
  inventory/
    hosts.yml                              # Server inventory
    group_vars/
      all.yml                              # Shared variables
      production.yml                       # Production overrides
      all.sops.yml.example             # Secrets template (copy → encrypt → all.sops.yml)
  playbooks/
    setup-server.yml                       # Server provisioning playbook
    deploy-baudrate.yml                    # Application deployment playbook
    rollback-baudrate.yml                  # Return to a release kept on the server
    upgrade-debian.yml                     # Move the host one Debian major (and PostgreSQL)
    pin-toolchain.yml                      # Change the pinned Erlang/Elixir/Rust (local, edits files)
    upgrade-toolchain.yml                  # Install the pinned Erlang/Elixir/Rust on the server
  roles/
    common/                                # System packages, firewall, SSH
    postgresql/                            # PostgreSQL setup (postgres_version)
    toolchain/                             # Install, check, report and prune Erlang/Elixir/Rust
    elixir/                                # asdf, then toolchain's Erlang/Elixir
    rust/                                  # toolchain's rustup and Rust
    nginx/                                 # nginx + Let's Encrypt SSL
    deploy/                                # Build, release, and activate Baudrate
    rollback/                              # Point current back at a kept release
    debian_upgrade/                        # Debian release + PostgreSQL major upgrade
    backup/                                # Nightly backup timer, backup dirs, pull access
```
