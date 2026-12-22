# Hillclimb 0.28.0: plan and scope

Branch `t3/hillclimb-deps-ci-formal-verification` from `main` `84fd47b` (0.27.0). One change, one
measurement, keep or revert. Every attempt is a row in `decision.tsv`, kept or not.

## Metrics and stop rules

| Metric | Baseline | Stop when |
|---|---|---|
| Hosted CI wall time | 6 to 8 min (runs 48994153487, 49681010217, 49682607584) | the longest job is no longer a build we can cache |
| Package tests, test time only | 49.0 s, 251 CPU s, 1,323 tests | no test spends time on anything but its subject |
| App download (DMG) | 3,908,669 bytes | the remaining bytes are code and Sparkle |
| Landing page launch video | 3,421,858 bytes (en) | at least 50% less at equal SSIM |
| App latency and idle work | `docs/specs/performance-2026-12/results.md` | no unfixed main-thread stall found by the audit |

## In scope

1. Toolchain: stable Xcode 27.3 (27C47) for local gates, releases and hosted CI.
2. CI: compile caching keyed by content, fewer duplicate builds, optimized tests.
3. Download and page weight.
4. Hot-path and implicit-state audit, each bug fixed with a failing check first.
5. Dead code and tests that guard nothing.

## Not applicable, and why

- TLA-ts and UI SDK: this repository has no TypeScript or web components. The Swift state machines
  use TLA+ through Everystate and TLC.
- Mobile and Electron skills: this is a native macOS app.
- Staging teardown: there is no Cloudflare or other staging environment.
- Dependency updates: Sparkle 2.11.0, KeyboardShortcuts 3.1.0, XcodeGen 2.49.1, `actions/checkout`
  7.0.1 and `actions/cache` 6.1.0 were already the latest releases on 2026-12-21.

## Limits accepted up front

- "100x" and "half the codebase" are directions, not acceptance criteria. Security, privacy and
  redaction tests are never deleted to reach a number.
- The hotkey fix on `t3/fix-hotkeys-after-fullscreen-capture` waits for the owner's test on a
  physical keyboard and is not included here.
- This host runs a macOS beta. ADR-001 wants signed-release evidence from a stable-OS host.
