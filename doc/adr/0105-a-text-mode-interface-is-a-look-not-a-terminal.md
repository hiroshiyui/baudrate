# 0105 — A text-mode interface is a look, not a terminal

- **Status:** Accepted. The pair was the default in 3.0.0 only; the Aqua pair is the default again since
  2026-12-26, and the rest stands
- **Date:** 2026-12-25
- **Deciders:** Baudrate maintainers
- **Related:** applies [0056](0056-boring-but-friendly.md) and
  [0018](0018-semantic-ids-and-classes-for-accessibility.md); builds on the
  themes of [0017](0017-tailwind-daisyui-esbuild-asset-pipeline.md)

## Context

Version 3.0.0 is to look and work like a 1990s BBS or DOS program. Copied
literally, that style shuts people out: a screen reader reads box-drawing
characters aloud, columns made of spaces break with Chinese and Japanese text,
the original colours are too faint in places, and single-key commands clash with
assistive software. It also brings habits 0056 refuses, such as a count of who
is online.

## Decision

1. **Colours, frames and the font belong to a theme pair**, `textmode` and
   `textmodedark`. Layout and keyboard control belong to the shared templates,
   so every theme has them. Other themes stay selectable.
2. **Frames are CSS borders and columns are CSS grid**, never characters.
3. **The palette is VGA, moved as far as WCAG AA needs.** Text colours reach
   4.5:1 on every base surface.
4. **Keys only move focus and follow links.** They act in the browser and send
   the server no event. They are ignored in text fields, in menus and during IME
   input, and a reader can turn them off (WCAG 2.1.4). F-keys stay with the
   browser. Everything a key does can also be done without it.
5. **No nostalgia that 0056 refuses:** no "users online", post counts, blinking
   text or simulated modem speed.

The work lands in stages that can each be released. The pair becomes the default
only in the last one.

## Consequences

- A site that saved its theme settings keeps its theme when the default changes.
- The dark theme's menus and dialogs are grey, so its stylesheet states the
  light palette twice. The gate compares the two.
- Letters and CJK characters share one grid: a letter is half an em wide and a
  CJK character one em. The Latin font is self-hosted because few fixed-width
  fonts have that proportion. CJK glyphs come from the reader's own fonts, since
  a CJK webfont would be too large to download.

## Acceptance gate

`test/baudrate_web/text_mode_theme_test.exs` for the palettes, and
`test/baudrate_web/features/layout_test.exs` for the pages in both themes. The
keyboard rules are held by `test/baudrate_web/features/keyboard_test.exs`.
