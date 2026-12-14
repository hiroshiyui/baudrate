# 0092 — libvips loads four formats

- **Status:** Accepted
- **Date:** 2026-12-14
- **Deciders:** Baudrate maintainers
- **Related:** [0079](0079-a-bound-is-checked-before-the-work-it-bounds.md)
  (the pixel-count gate in front of the same decodes).

## Context

Every image Baudrate stores is decoded by libvips: member uploads, avatars,
remote attachments, the media proxy, link-preview images and bot favicons.
libvips chooses a loader by sniffing the bytes, and the system libvips (8.18 in
development, Debian 13's in production) carries loaders for SVG, CSV, matrix,
TIFF, HEIF, raw, UltraHDR and its own `.v` format besides the four we accept.
Several are marked untrusted by libvips itself: not hardened against hostile
input.

The only thing keeping hostile bytes from those loaders was the magic-byte
check each pipeline runs before decoding. That is one layer, written four
times. The `image` package set `VIPS_BLOCK_UNTRUSTED` at start-up, which looked
like a second layer, but libvips reads that variable when it initialises,
before the application set it, so it never took effect; `image` 1.0 stopped
setting it.

## Decision

`Baudrate.Media.ImageLoaders.install!/0`, called first thing in
`Baudrate.Application.start/2`, blocks every libvips loader and unblocks JPEG,
PNG, GIF and WebP (`Vix.Vips.allow_loaders/1`). WebP is on the list because
every stored image is WebP we wrote and read back. If libvips refuses the
block, `install!/0` raises and the node does not start.

Savers are unaffected: the block covers `VipsForeignLoad` only.

## Consequences

- A sniffing mistake or a pipeline that forgets its magic-byte check reaches a
  decoder for one of four formats, never SVG, TIFF or the rest.
- Accepting a new format means adding it to the allowlist **and** the
  magic-byte checks, and arguing for its loader here.
- A libvips without operation blocking (before 8.13) cannot run Baudrate.
  Debian 13 ships a newer one.
- The block is process-global: tests read it and never lift it.

## Acceptance gate

`test/baudrate/media/image_loaders_test.exs`: the allowlist is exactly the four
formats; each decodes to a pixel; TIFF (which libvips writes, so its loader is
present), SVG, CSV and matrix input are refused.

## Alternatives considered

- **`Vix.Vips.block_untrusted_set(true)`.** Blocks only what libvips marks
  untrusted; TIFF, HEIF, raw and the rest stay reachable, though we never
  accept them.
- **`VIPS_BLOCK_UNTRUSTED` in the service environment.** The same narrower
  block, and kept outside the code, where nothing tests it.
- **Logging and booting on failure.** Decoding hostile input with every loader
  open is the condition this exists to prevent; failing to boot is visible.
