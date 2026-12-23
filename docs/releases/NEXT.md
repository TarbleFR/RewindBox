# RewindBox — next public release checklist

Updated 23 December 2026. Implementation tasks and their current evidence remain
in [AI_TASK_BOARD.md](../AI_TASK_BOARD.md).

## Published baseline

**[RewindBox 0.0.12](https://github.com/TarbleFR/RewindBox/releases/tag/0.0.12) ·
Build 968**, published 23 December 2026.
Compiled with Xcode 27.1 / iOS 27.1 SDK (`UIRequiresFullScreen = false`).
Trigger commit: `2b4ce1f45b397c6b03d7169088a300eae18aa38e` (CI run `51195054559`).
[Exact published notes](0.0.12.md) · [Delivery receipt](../evidence/rewind968/delivery.json).

Items announced in 0.0.12 are now archived in its release notes and must not be
presented as new again. The previous baseline remains in [0.0.11.md](0.0.11.md).

## Changes after Build 968 to carry forward

_(None yet.)_

## Carry-forward limits

- Physical iPhone and iPhone Duo gameplay, FPS, thermal, audio, and full-screen
  display validation remain unmeasured for Build 968.
- Switch 2 (`S2Arm+`), the MeloNX+ native Metal renderer, and the RPCS3+ native
  Metal 4 renderer remain experimental.
- First-use shader compilation and game-specific issues may occur; cheats and
  RetroAchievements depend on game, region/revision, and engine.

## Before the next public announcement

- [ ] Compare the final downloaded IPA and manifest against public Build 968.
- [ ] Confirm which rows are delivered, source-only, deferred or superseded.
- [ ] Preserve host/simulator/iPhone distinctions and known limits.
- [ ] Publish a concise English changelog with exact build, link, bytes and SHA-256.
- [ ] Archive the published notes and refresh this list, keeping every unannounced item.
