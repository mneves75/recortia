# Test suite pruning audit (2026-12-27)

Executed under `mneves-prune-tests` across `Packages/RecortiaKit/Tests` (`1,143` `@Test` functions across `DomainTests`, `ImagingTests`, `MacPlatformTests`, `FeaturesTests`).

## Baseline & scan findings

| Check | Result |
|---|---|
| Total `@Test` declarations matched | `1,143` |
| Disabled / skipped tests (`.disabled(...)`) | `0` |
| Legacy `XCTest` / `XCTAssert` usages | `0` |
| Exact duplicate `@Test` bodies (SHA-256 normalized) | `0` |
| Trivial `expect(true)` / legacy-absence tests | `0` |
| Same-name `@Test` functions across files | `14` generic method names (`everyMoveFollowsTheSpec` across 7 distinct TLA+ conformance suites, `offByDefault` across 4 distinct features, `plantedControls` across 2 distinct static scans, etc.) — **each guards a distinct target/spec** |

## Categories reviewed

- **The past (removed code):** `0` candidates. Absence guards in `ArchitectureBoundaryScanTests`, `DiagnosticsSourceScanTests`, and `SparkleImportScanTests` are standing architecture/security rules required by `AGENTS.md` and `THREAT_MODEL.md`.
- **Nothing (no behavior guarded):** `0` candidates. Short tests checked (e.g., `DocumentSessionTests`, `ExportLeaseTests`, `FilenameTemplateTests`, `FramingTests`, `GeometryTests`, `MenuBarIconTests`, `ColorFormatTests`) each assert explicit failure modes, overflows, consent invariants, or offline/no-E2E unit guards documented in their suite headers.
- **The implementation:** `0` deleted. `ColorFormatTests` compares against fixed C-style strings and Ottosson's published reference table; `EditorWindowSizingTests` checks contract bounds (`<= 0.92 * visibleFrame`, finite, respects min when room exists).
- **Security / `RED-*` / `SEC-*` / concurrency / TLA+ / property tests:** Protected and retained intact.

## Deleted / rewritten tests

**0 deleted, 0 rewritten.** Recortia's test suite is already failure-mode-driven with zero skipped, duplicate, or legacy tests. Removing any existing test would drop unique regression coverage without a verified replacement.

## Verification

Full package test suite (`scripts/test-packages.sh`) and `./init.sh check --unsigned` run in Track 6 confirm baseline parity (`100%` pass).
