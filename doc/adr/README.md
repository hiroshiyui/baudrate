# Architecture Decision Records

This directory records the significant architectural decisions behind Baudrate:
what was decided, why, what was rejected, and what it costs to live with.

For the *what* rather than the *why* — every invariant with its enforcement
point and the test that proves it — see the conformance index at
[`doc/baudrate-spec.md`](../baudrate-spec.md).

`doc/development.md` documents **what** the system does. These ADRs document
**why** it does it that way — which is the part that is expensive to
reconstruct and easy to "simplify" away by accident.

See [ADR 0000](0000-use-architecture-decision-records.md) for the process,
template and conventions. ADRs 0001–0021 were written retroactively on
2026-08-09 from the code as of v1.12.0.

## Index

| # | Decision | Status |
|---|---|---|
| [0000](0000-use-architecture-decision-records.md) | Use Architecture Decision Records | Accepted |
| [0001](0001-elixir-phoenix-liveview-platform.md) | Elixir / Phoenix / LiveView on Bandit as the application platform | Accepted; `FeedWorker` renamed by [0041](0041-rss-and-atom-are-syndication.md) |
| [0002](0002-context-facades.md) | Context facades over focused sub-modules | Accepted; `Federation.Feed` renamed by [0039](0039-the-personal-stream-is-a-timeline.md) and [0041](0041-rss-and-atom-are-syndication.md); the no-sub-module rule amended by [0047](0047-the-facade-lists-every-way-a-context-changes-the-world.md) |
| [0003](0003-activitypub-federation.md) | Federate over ActivityPub, mapping boards to Group actors | Accepted |
| [0004](0004-federation-gate-for-non-public-boards.md) | A single federation gate for every inbound interaction | Accepted, except exception 2, superseded by [0083](0083-the-inbound-gate-is-the-outbound-gate.md); the outbound half is [0043](0043-the-outbound-federation-gate-and-withdrawals.md) |
| [0005](0005-rust-nifs-for-untrusted-parsing.md) | Rust NIFs (Rustler) for sanitizing and parsing untrusted input | Accepted; the NIF table is a 2026-08-09 snapshot and is now incomplete; amended by [0087](0087-the-feed-parser-nif-is-built-on-feed-rs.md) |
| [0006](0006-media-proxy-no-third-party-subresources.md) | No third-party subresources: proxy all remote media | Accepted; click-to-load embeds refined by [0045](0045-the-video-player-loads-on-a-click.md) |
| [0007](0007-single-ssrf-safe-http-client.md) | One SSRF-safe, DNS-pinned HTTP client for all outbound requests | Accepted; amended by [0089](0089-outbound-fetches-use-one-connection-per-request.md) |
| [0008](0008-server-side-dual-token-sessions.md) | Server-side sessions with dual rotating tokens | Accepted; amended by [0086](0086-a-session-ends-ninety-days-after-sign-in.md) |
| [0009](0009-mandatory-2fa-and-admin-sudo-mode.md) | Mandatory 2FA for privileged roles, plus admin sudo mode | Accepted; amended by [0093](0093-a-security-key-is-a-second-factor-on-its-own.md) |
| [0010](0010-encrypt-secrets-at-rest.md) | Encrypt TOTP secrets and federation private keys at rest | Accepted; amended by [0038](0038-encryption-keys-are-separate-and-rotatable.md); `send_accept`/`send_reject` queued by [0034](0034-federation-work-is-committed-before-it-is-acknowledged.md) |
| [0011](0011-role-levels-for-board-authorization.md) | Ordered role levels plus per-board minimums for authorization | Accepted, except the configurable-capabilities half, superseded by [0042](0042-roles-are-ordered-and-capabilities-are-not-configurable.md) |
| [0012](0012-rate-limiting-behaviour-and-failure-modes.md) | Hammer/ETS rate limiting behind a behaviour, with explicit failure modes | Accepted |
| [0013](0013-database-backed-delivery-queue.md) | A database-backed delivery queue instead of a job framework | Accepted |
| [0014](0014-ets-caches-for-settings-and-boards.md) | ETS caches for settings, boards and domain blocks | Accepted; amended by [0030](0030-domain-blocks-are-rows-and-hiding-is-reversible.md) |
| [0015](0015-soft-deletion.md) | Soft deletion via `deleted_at` | Accepted; tables renamed by [0039](0039-the-personal-stream-is-a-timeline.md); articles and comments purged after 90 days by [0040](0040-retention-deletes-what-nobody-touched.md), direct messages never |
| [0016](0016-authorization-at-the-context-boundary.md) | Enforce authorization at the context boundary, not in LiveViews | Accepted; tables renamed by [0039](0039-the-personal-stream-is-a-timeline.md) |
| [0017](0017-tailwind-daisyui-esbuild-asset-pipeline.md) | Tailwind + DaisyUI + esbuild, with no Node.js in the build | Accepted; amended by [0062](0062-a-draft-is-kept-in-two-places-on-purpose.md) |
| [0018](0018-semantic-ids-and-classes-for-accessibility.md) | Every meaningful element carries a semantic `id` / `class` | Accepted |
| [0019](0019-gettext-i18n-no-bare-strings.md) | All user-visible text goes through Gettext | Accepted |
| [0020](0020-testing-strategy.md) | Deterministic, partitioned tests with a stubbable rate limiter | Accepted |
| [0021](0021-setup-wizard-and-installation-key-gate.md) | First-run setup wizard gated by `INSTALLATION_KEY` | Accepted |
| [0022](0022-step-up-reauthentication-for-second-factor-changes.md) | Changing an account's second factors requires step-up re-authentication | Accepted; amended by [0093](0093-a-security-key-is-a-second-factor-on-its-own.md) |
| [0023](0023-data-export-threat-model.md) | Self-service data export is designed against data leakage first | Accepted; names renamed by [0039](0039-the-personal-stream-is-a-timeline.md); decision 18 amended by [0101](0101-archives-hold-files-other-sites-can-read.md) |
| [0024](0024-totp-codes-are-single-use-with-a-one-period-grace-window.md) | TOTP codes are single-use, with a one-period grace window | Accepted |
| [0025](0025-account-migration.md) | Account migration (ActivityPub Move) is gated, delayed and reversible | Accepted; tables renamed by [0039](0039-the-personal-stream-is-a-timeline.md) |
| [0026](0026-blocks-stop-interaction-locally.md) | A block stops interaction in both directions, enforced on this site only | Accepted; names renamed by [0039](0039-the-personal-stream-is-a-timeline.md) |
| [0027](0027-ci-runs-in-a-pinned-attested-image.md) | CI runs in a digest-pinned, attested image built from verified inputs | Accepted; amended by [0036](0036-production-runs-releases-built-and-attested-in-ci.md) |
| [0028](0028-backups-are-complete-folders-with-count-based-retention.md) | Backups are complete folders with count-based retention, pulled off-host | Accepted; amended by [0038](0038-encryption-keys-are-separate-and-rotatable.md) |
| [0029](0029-sanctions-are-rows-with-an-explicit-end.md) | Sanctions are rows with an explicit end, enforced by one gate | Accepted; names renamed by [0039](0039-the-personal-stream-is-a-timeline.md); amended by [0072](0072-a-deleted-account-leaves-a-tombstone.md) |
| [0030](0030-domain-blocks-are-rows-and-hiding-is-reversible.md) | Domain blocks are rows, and blocking hides content instead of deleting it | Accepted; amended by [0088](0088-a-domain-block-covers-its-subdomains.md) |
| [0031](0031-terms-acceptance-is-recorded-and-versioned.md) | Terms acceptance is recorded and versioned, and the pause runs through the interaction gate | Accepted; amended by [0032](0032-rules-are-records-and-retired-not-deleted.md) |
| [0032](0032-rules-are-records-and-retired-not-deleted.md) | Site rules are records, retired rather than deleted, and a report may cite one | Accepted |
| [0033](0033-baudrate-runs-on-one-node.md) | Baudrate runs on one node | Accepted; `FeedWorker` renamed by [0041](0041-rss-and-atom-are-syndication.md) |
| [0034](0034-federation-work-is-committed-before-it-is-acknowledged.md) | Federation work is committed before it is acknowledged | Accepted |
| [0035](0035-operational-visibility-stays-on-the-host.md) | Operational visibility stays on the host | Accepted, except decision 5 ("Baudrate does not notify"), amended by [0044](0044-the-instance-tells-its-admins-when-it-is-unwell.md); refined by [0074](0074-the-dashboard-reads-the-health-checks-behind-the-admin-session.md) |
| [0036](0036-production-runs-releases-built-and-attested-in-ci.md) | Production runs releases built and attested in CI | Accepted; decision 3 superseded by [0037](0037-the-deploy-builds-on-the-server-again.md); amended by [0077](0077-production-moves-to-debian-13-and-postgresql-17-by-codename.md) |
| [0037](0037-the-deploy-builds-on-the-server-again.md) | The deploy builds on the server again | Accepted |
| [0038](0038-encryption-keys-are-separate-and-rotatable.md) | Encryption keys are separate, and rotatable | Accepted |
| [0039](0039-the-personal-stream-is-a-timeline.md) | The personal stream is a timeline, not a feed | Accepted, except the RSS carve-out, superseded by [0041](0041-rss-and-atom-are-syndication.md) |
| [0040](0040-retention-deletes-what-nobody-touched.md) | Retention deletes what nobody touched | Accepted; `bot_feed_items` renamed by [0041](0041-rss-and-atom-are-syndication.md) |
| [0041](0041-rss-and-atom-are-syndication.md) | RSS and Atom are syndication, not feeds | Accepted |
| [0042](0042-roles-are-ordered-and-capabilities-are-not-configurable.md) | Roles are ordered, and capabilities are not configurable | Accepted |
| [0043](0043-the-outbound-federation-gate-and-withdrawals.md) | The outbound federation gate, and the withdrawals it must not touch | Accepted; refined by [0051](0051-a-mention-addresses-and-the-board-gate-still-decides.md) |
| [0044](0044-the-instance-tells-its-admins-when-it-is-unwell.md) | The instance tells its admins when it is unwell | Accepted |
| [0045](0045-the-video-player-loads-on-a-click.md) | The video player loads on a click, and nothing else is embedded | Accepted |
| [0046](0046-every-identity-claim-is-bound-to-the-host-that-can-prove-it.md) | Every identity claim is bound to the host that can prove it | Accepted; the actor comparison tightened to the exact URL by [0078](0078-a-fetched-document-is-believed-only-from-the-url-that-served-it.md) |
| [0047](0047-the-facade-lists-every-way-a-context-changes-the-world.md) | The facade lists every way a context changes the world | Accepted |
| [0048](0048-a-poll-records-who-voted-and-nothing-reads-it-back.md) | A poll records who voted, and nothing reads it back | Accepted; decision 1 amended by [0069](0069-a-voter-is-told-the-poll-closed-and-that-is-the-only-reader.md) |
| [0049](0049-user-facing-changesets-are-allow-lists.md) | User-facing changesets are allow-lists | Accepted |
| [0050](0050-a-comment-and-a-poll-are-objects-with-their-own-uri.md) | A comment and a poll are objects with their own URI | Accepted |
| [0051](0051-a-mention-addresses-and-the-board-gate-still-decides.md) | A mention addresses, and the board gate still decides | Accepted |
| [0052](0052-a-content-warning-is-a-field-not-a-prefix.md) | A content warning is a field, not a prefix | Accepted |
| [0053](0053-a-group-announce-is-a-carrier.md) | A group's Announce is a carrier, and the group speaks only for its own host | Accepted |
| [0054](0054-attention-follows-the-board-not-a-ranking.md) | Attention follows the board, not a ranking | Accepted, except decision 5's `/unanswered` bullet, amended by [0055](0055-unanswered-is-a-river-and-tags-is-a-ranking.md) |
| [0055](0055-unanswered-is-a-river-and-tags-is-a-ranking.md) | `/unanswered` is a river, `/tags` is a ranking | Accepted |
| [0056](0056-boring-but-friendly.md) | Boring but friendly | Accepted |
| [0057](0057-a-sitemap-invites-only-what-a-guest-sees.md) | A sitemap is an invitation, and it invites only what a guest sees | Accepted |
| [0058](0058-account-recovery-is-anchored-outside-the-instance.md) | Account recovery is anchored outside the instance | Accepted; refined by [0067](0067-the-instance-issues-the-challenge-the-admin-still-verifies-it.md); decision 4 amended by [0103](0103-exports-are-encrypted-to-the-members-verified-key.md) |
| [0059](0059-the-service-worker-caches-the-shell-and-never-content.md) | The service worker caches the shell and never content | Accepted |
| [0060](0060-an-edit-is-kept-and-the-history-is-public.md) | An edit is kept, and the history is public | Accepted |
| [0061](0061-an-image-description-is-not-a-form-field.md) | An image description is not a form field | Accepted |
| [0062](0062-a-draft-is-kept-in-two-places-on-purpose.md) | A draft is kept in two places, on purpose | Accepted |
| [0063](0063-the-door-is-defended-by-work-not-by-a-third-party.md) | The door is defended by work, not by a third party | Accepted |
| [0064](0064-a-new-account-is-slowed-down-not-shut-out.md) | A new account is slowed down, not shut out | Accepted |
| [0065](0065-what-waits-for-review-is-not-content-yet.md) | What waits for review is not content yet | Accepted, except decisions 8 and 13, amended by [0066](0066-a-filter-reads-what-is-stored-not-what-the-object-claims.md); who reviews what amended by [0097](0097-nobody-moderates-their-own-content.md) |
| [0066](0066-a-filter-reads-what-is-stored-not-what-the-object-claims.md) | A filter reads what is stored, not what the object claims | Accepted |
| [0067](0067-the-instance-issues-the-challenge-the-admin-still-verifies-it.md) | The instance issues the challenge; the admin still verifies it | Accepted |
| [0068](0068-a-profile-says-what-was-checked-not-that-someone-is-verified.md) | A profile says what was checked, not that someone is verified | Accepted |
| [0069](0069-a-voter-is-told-the-poll-closed-and-that-is-the-only-reader.md) | A voter is told the poll closed, and that is the only other reader | Accepted |
| [0070](0070-a-member-hears-about-what-they-chose.md) | A member hears about what they chose, and their followers are theirs | Accepted |
| [0071](0071-a-direct-message-stays-between-the-two-people-in-it.md) | A direct message stays between the two people in it | Accepted |
| [0072](0072-a-deleted-account-leaves-a-tombstone.md) | A deleted account leaves a tombstone, and its words stay unless the member takes them | Accepted; extended to bots by [0104](0104-a-deleted-bot-leaves-a-tombstone-too.md) |
| [0073](0073-privacy-settings-shape-what-a-member-sees-and-who-finds-them.md) | A member's privacy settings shape what they see and who finds them, never what others may read | Accepted |
| [0074](0074-the-dashboard-reads-the-health-checks-behind-the-admin-session.md) | The dashboard reads the health checks behind the admin session | Accepted; amended by [0106](0106-retrying-a-delivery-is-logged.md) |
| [0075](0075-moving-an-article-arrives-and-withdraws-only-what-changed.md) | Moving an article arrives where it goes, and withdraws only what stopped being public | Accepted |
| [0076](0076-a-moderation-notice-names-no-moderator-and-a-block-does-not-silence-it.md) | A moderation notice names no moderator, and a block does not silence it | Accepted |
| [0077](0077-production-moves-to-debian-13-and-postgresql-17-by-codename.md) | Production moves to Debian 13 and PostgreSQL 17, pinned by codename | Accepted |
| [0078](0078-a-fetched-document-is-believed-only-from-the-url-that-served-it.md) | A fetched document is believed only from the URL that served it, and an embedded one only from its own host | Accepted |
| [0079](0079-a-bound-is-checked-before-the-work-it-bounds.md) | A bound is checked before the work it bounds | Accepted |
| [0080](0080-a-revoked-session-s-pages-leave-by-redirect.md) | A revoked session's pages leave by redirect | Accepted |
| [0081](0081-a-syndicated-article-shows-its-lead-and-sends-readers-to-the-source.md) | A syndicated article shows its lead and sends readers to the source | Accepted |
| [0082](0082-federated-articles-may-be-quoted.md) | Federated articles may be quoted | Accepted |
| [0083](0083-the-inbound-gate-is-the-outbound-gate.md) | The inbound gate is the outbound gate | Accepted |
| [0084](0084-a-half-finished-sign-in-expires-and-is-bound-to-the-credentials.md) | A half-finished sign-in expires, and is bound to the credentials | Accepted |
| [0085](0085-a-members-comment-is-forwarded-by-others-only-from-a-thread-that-federates.md) | A member's comment is forwarded by others only from a thread that federates | Accepted |
| [0086](0086-a-session-ends-ninety-days-after-sign-in.md) | A session ends ninety days after sign-in | Accepted |
| [0087](0087-the-feed-parser-nif-is-built-on-feed-rs.md) | The feed parser NIF is built on feed-rs | Accepted |
| [0088](0088-a-domain-block-covers-its-subdomains.md) | A domain block covers its subdomains | Accepted |
| [0089](0089-outbound-fetches-use-one-connection-per-request.md) | Outbound fetches use one connection per request, never a per-host pool | Accepted |
| [0090](0090-sign-in-tokens-are-single-use.md) | Sign-in tokens are single-use | Accepted; amended by [0094](0094-sign-in-tokens-are-bound-to-the-credentials.md) |
| [0091](0091-guests-send-only-the-events-a-page-lists.md) | Guests send only the events a page lists | Accepted |
| [0092](0092-libvips-loads-four-formats.md) | libvips loads four formats | Accepted |
| [0093](0093-a-security-key-is-a-second-factor-on-its-own.md) | A security key is a second factor on its own | Accepted |
| [0094](0094-sign-in-tokens-are-bound-to-the-credentials.md) | Sign-in tokens are bound to the credentials they were minted with | Accepted |
| [0095](0095-an-article-already-here-is-not-linked-into-a-wider-board.md) | An article already here is not linked into a wider board | Accepted; extended to forwarding the article itself by [0098](0098-forwarding-never-widens-who-can-read-an-article.md) |
| [0096](0096-the-server-runs-only-pinned-toolchains.md) | The server runs only pinned toolchains | Accepted |
| [0097](0097-nobody-moderates-their-own-content.md) | Nobody moderates their own content | Accepted |
| [0098](0098-forwarding-never-widens-who-can-read-an-article.md) | Forwarding never widens who can read an article | Accepted |
| [0099](0099-a-push-subscription-belongs-to-its-session.md) | A push subscription belongs to the session that made it | Accepted |
| [0100](0100-a-page-shows-a-bounded-number-of-replies.md) | A page shows a bounded number of replies | Accepted |
| [0101](0101-archives-hold-files-other-sites-can-read.md) | Archives hold files other sites can read | Accepted |
| [0102](0102-an-import-only-adds-is-paced-and-keeps-no-file.md) | An import only adds, is paced, and keeps no file | Accepted |
| [0103](0103-exports-are-encrypted-to-the-members-verified-key.md) | Exports are encrypted to the member's verified key | Accepted |
| [0104](0104-a-deleted-bot-leaves-a-tombstone-too.md) | A deleted bot leaves a tombstone too | Accepted |
| [0105](0105-a-text-mode-interface-is-a-look-not-a-terminal.md) | A text-mode interface is a look, not a terminal | Accepted |
| [0106](0106-retrying-a-delivery-is-logged.md) | Retrying a delivery is logged | Accepted |

## Writing a new ADR

1. Copy the structure of an existing record; take the next free number.
2. Status starts at `Proposed`, becomes `Accepted` when merged.
3. To reverse a decision, write a **new** ADR and record the relationship in
   the old record's Status — never rewrite an accepted record. The Status
   keeps opening with `Accepted`: nothing here has ever been reversed whole,
   so a bare `Superseded by NNNN` would retire decisions that still hold, and
   `test/doc/adr_index_test.exs` fails a Status that opens with one. Rule 4
   has the form; *How records relate* below has the verbs.
4. When only part of a record is reversed, say which part, and leave the rest
   standing: [0036](0036-production-runs-releases-built-and-attested-in-ci.md)
   reads `Accepted, except decision 3 …, superseded by 0037`. Naming the
   decision matters more than the wording — a bare `Superseded by` would retire
   an ADR whose other decisions are still load-bearing.
5. Add a row to the index above. It may abbreviate a long Status line — the
   index is a table, and 0010's runs to six lines — but it must keep the
   relationship verb and **every ADR number the record's Status refers to**.
   The index is where a reader looks first; a row that drops the link to the
   record that changed this one sends them off with the superseded answer.
   `test/doc/adr_index_test.exs` enforces both halves.

## How records relate

Four verbs, used deliberately. The record's own Status line says which one
applies, and its index row repeats it:

| Verb | What it means |
|---|---|
| **superseded by** | the decision is reversed — [0011](0011-role-levels-for-board-authorization.md) → [0042](0042-roles-are-ordered-and-capabilities-are-not-configurable.md) |
| **amended by** | one decision inside it changed; the rest stands — [0035](0035-operational-visibility-stays-on-the-host.md) → [0044](0044-the-instance-tells-its-admins-when-it-is-unwell.md) |
| **refined by** | it stands, with a bounded exception — [0006](0006-media-proxy-no-third-party-subresources.md) → [0045](0045-the-video-player-loads-on-a-click.md) |
| **renamed by** | prose drift only: names used in the record predate a rename and the decision is untouched — [0040](0040-retention-deletes-what-nobody-touched.md) → [0041](0041-rss-and-atom-are-syndication.md) |

A record whose whole purpose is to change an older one also carries an
**Amends** / **Refines** header field naming it (see 0044 and 0045). That is
the forward pointer; the older record's Status line is the backward one, and
both have to be written — a reader arrives from either end.

Two statuses deliberately do **not** exist. Nothing is `Deprecated`: every
reversal here has a replacement, and a status value nothing ever takes is the
same false catalogue entry that
[0042](0042-roles-are-ordered-and-capabilities-are-not-configurable.md) is
about. Nothing is wholly `Superseded` either — every supersession is
partial, which is what rule 4 is defending.

That last point refines rule 1 of
[0000](0000-use-architecture-decision-records.md), which says to set a
superseded record's status to a bare `Superseded by NNNN`. Practice never did:
no record has ever carried that form, because each reversal left decisions
standing that a bare status would have retired. 0000 is accepted and not
rewritten, so this paragraph is where that lives.
