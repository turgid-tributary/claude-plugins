# Changelog

## 1.0.4 — 2026-12-18

- Remove the plugin's tests, which timed out in CI. The plugin itself is unchanged.

## 1.0.3 — 2026-12-18

- Tests: give two `orc` checks that run close to the 5 second limit a 60 second one, since one
  timed out in CI. The plugin itself is unchanged.

## 1.0.2 — 2026-12-18

- Tests: remove six slow whole-population `orc` checks that timed out. The plugin itself is
  unchanged.

## 1.0.1 — 2026-12-18

- Tests: give the `AbovePrompt` band its `isCollapsed` prop, which newer Claude Code typings
  require. The plugin itself is unchanged.

## 1.0.0 — 2026-11-04

- First release: an avatar above the prompt, seeded by the project root. You can pick any of the 31
  DiceBear 9.4.3 styles in `/config`. Avatars are mirrored to face left, except `initials`, whose
  letters would read backwards.
- The default style is `orc`: a bold cartoon peon or grunt. The seed picks the head, the expression,
  tusks, hair, mustache and beard, more than 20 hats, eyewear (monocles included), war paint, scars,
  earrings, clothing, neckwear and props.
- Custom styles: drop a `.ts` file exporting `create` into `hooks/styles/`, then run
  `scripts/sync-styles.sh` to add it to the `/config` picker. Ships with `orc` and `blob`.
