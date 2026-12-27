# Recortia 0.30.0 — Hillclimb & Overhaul Plan (2026-12-27)

## Baseline (`4979ded` on `t3/4ed84bf9` == `origin/main`)

- Stack: Native macOS 26.0+ Swift 6 app (`Packages/RecortiaKit` + `RecortiaApp/`), Xcode `27.3 (27C47)` (`stable_xcode_baseline`), Swift `6.4.4`, `everystate 0.4.14`, `cccc 1.8.0`.
- Dependencies verified at latest stable via `gh api` (2026-12-27): `Sparkle 2.11.1`, `KeyboardShortcuts 3.1.0`, `everystate v0.4.14`, `XcodeGen 2.49.1`, `actions/checkout v7.0.1`, `actions/cache v6.1.0`, `actions/upload-artifact v7.0.2`.
- Explicitly N/A template items (0 files in repo): `bun.com/docs/compiler/aot`, `tla-ts`, `UISDK`, Electron, mobile (`aiforui.dev/polish`), Cloudflare/staging teardown, `cargo clean`. Static `origin/gh-pages` site already optimized (1.74 MB, `CLS = 0.0000`, links `/releases/latest`, PRs #72/#89/#91).
- Measured baseline:
  - `verify-tla.py`: 13/13 specs PASS, 1,051,510 distinct states, 66 planted bugs caught, `11.36s` wall.
  - `test-packages.sh`: `1,315/1,315` PASS (`415.17s` test sum: `FeaturesTests` 300.48s, `ImagingTests` 52.48s, `MacPlatformTests` 34.63s, `DomainTests` 27.57s).
  - Hosted CI run `51955495752` (`4979ded`): `package-tests` `4m39s` (`198s` build + `52s` test, critical path), `app-debug` `2m03s`, `app-release` `1m51s`, `scripts-and-lint` `1m25s` (`Script tests` `53s`).
  - Script tests: `test-doctor.py` `86.52s`, `test-space-probe.py` `39.69s`, `test-release-contract.py` `19.33s`, `test-project-freshness.py` `12.76s`.
  - `cccc 1.8.0 --no-cache --min 1`: 245 files, 6,524 functions, cognitive sum 9,058, max `49` (with 761 Swift 6.2/6.4 `unsafe`/typed-throws parse errors across 40 files — tracked honestly).
  - Proven leak (`origin/probe/window-release` `3f1c187`, run `52148208516`): 12/12 closed editors leaked (`controller ALIVE, window ALIVE, model ALIVE, content gone`). Installed `/Applications/Recortia.app` (PID 13108) sat at 229.3 MB RSS (left untouched during work).

## Four Deep-Task Framing Points

1. **Beyond the prompt:** Fix the proven 100% closed-editor retain cycle first with a permanent E2E regression gate; close unmodeled formal verification gaps (`LibraryArchive`/`LibraryThumbnail` conformance + new `EditorMaskingLifecycle.tla` for Recortia's #1 privacy state machine) and audit the unreviewed `0.29.1` (`a3acda9` / `e6b915f`) delta; eliminate >100x Library thumbnail and 6–10x stitch peak RAM spikes while keeping 100% `SEC-43` checks; reject non-applicable template stacks on evidence.
2. **Rawest material:** Raw Swift sources, `origin/probe/window-release` probe & CI run logs, per-test `swift test` profiles, hosted CI job logs (`51955495752`), `cccc` diagnostics, TLA+ specs, live `gh api` upstream release tags.
3. **Methods & tools:** Paired A/B `ab.py` + `decision.tsv` keep/revert ledger, `everystate` TLC + `SpecTrace` with planted-bug controls, SplitMix64 property tests, `cccc` + `mneves-prune-tests`, bilingual real-app E2E, fresh cross-model `gpt-6.3-astra` review & `mneves-security` deploy gate.
4. **External proof, falsifiability & 5-year hindsight:** Permanent `window-release` E2E failing before fix and passing after; `ab.py` RSS/time wins with identical SHA-256 outputs & `SEC-43` negative controls; 14/14 TLA+ specs passing + all planted bugs caught; hosted CI wall-time drop; fresh cross-model security gate verdict; `published-app.yml` notarized DMG check. Residual limits & 5-year hindsight: replace `cccc` with a SwiftSyntax-based complexity lint in CI, add continuous CI RSS/latency regression gates, and validate releases on the baseline stable macOS release as well as beta hosts.

## Track Checklist

- [x] Track 0: Preflight, handoff, SIM history, hillclimb ledger
- [x] Track 1: Window retain cycle & leak fixes + permanent `window-release` E2E (red-first -> green; 15 leaks -> 0)
- [x] Track 2: Streaming direct PNG thumbnails (actual: 50.4× delta `phys_footprint` / 206× pixel buffer on 5K metadata-free PNG, 11.4× EXIF fallback vs. >100× stretch goal), streaming 2-pass pinned-FD stitch (actual: -28.4% peak RAM on 12×1440p + single-file streaming ≤64 MiB read buffer with at most one transient chunk-strip copy when ancillary chunks are removed + `size`/`mtime`/`ctime` stamp check; standalone `ab.py` scenarios not added to frozen `docs/specs/performance-2026-11/ab.py`), per-page PDF `autoreleasepool`
- [x] Track 3: Hosted CI SPM cache, static regex scan speedups (actual: 31.0s -> 1.82s, 17.0× vs. <0.5s stretch goal), Python script test speedups (86.52s -> 14.68s, 5.9×)
- [x] Track 4: `LibraryConformanceTests` (`SpecTrace.explore`), `EditorMaskingLifecycle.tla` + conformance, `0.29.1` audit + regressions, 4×200-seed SplitMix64 property tests (800 cases)
- [x] Track 5: `cccc` hotspot decomposition (sum 9194->9064, max 49->39), `EditorInspectorView.swift` split (2105 LOC -> 5 files, max 812), `mneves-prune-tests`, two-way deterministic-vs-LLM audit
- [ ] Track 6: Round 1 review fixes, full local check, release build, signed dry run, version bump `0.30.0` (49) + docs, Round 2 `gpt-6.3-astra` review, `mneves-security` gate
- [ ] Track 7: PR, hosted CI + bilingual hosted E2E (`e2e.yml`), merge, `v0.30.0` tag & notarized release (if eligible), cleanup, `relembra`, `fleet-lessons`, `self-learning-agent`, Feynman report + OpenBot
