# After 0.28.0: plan and scope

Work since `v0.28.0` (`2df8a8f`). The previous round is `docs/specs/hillclimb-2026-12-21/`; what it
ruled out (TLA-ts and UI SDK, mobile and Electron skills, staging teardown) still does not apply.
One change, one measurement, keep or revert. Every attempt is a row in `decision.tsv`.

## Pull requests

| PR | Contents | Done when |
|---|---|---|
| A | Sparkle 2.11.1; faster hosted CI; pinned Everystate; specs and Swift traces checked in every gate; a check of each published release on hosted Macs | hosted CI passes and is faster warm; a broken spec fails the gate |
| B | The nine races found by the state-machine audit and the 0.28.0 review | each has a test that failed before its fix |
| C | Smaller gate tooling: one test runner, no provenance bookkeeping | the same checks run; the script regressions take less time |
| D | Site: layout shifts and page weight | shifts and bytes measured before and after |
| Release | version, documents, tag, notarized build, both Macs | the hosted check of the published build passes |

## Metrics

| Metric | Baseline | How measured |
|---|---|---|
| Hosted CI, warm pull request | 159 s; longest job package tests, 143 s | run 51117668514 |
| Hosted CI, cold main | 422 s | run 51119337002 |
| Script regressions, hosted | 61 s | same run, step time |
| Races with a known failing schedule | 9 | list below |

## Races found by reading, to be proven by a failing test

1. Automatic scrolling can stop for good when a frame arrives while Resume prepares its first step.
2. Pause then Resume before the stream starts ends the session as a lost target.
3. A drag's file can still be written after its chip was closed.
4. A drag closed while its file is being written is reported as canceled.
5. A new capture started during a drag inherits that selection.
6. A scrolling capture requested just before the screen locks still starts.
7. Text recognition in an editor finishes after the screen locks (PERM-02).
8. A Library copy is lost when its capture is dismissed before the copy reads the pixels.
9. A revoked Library copy can leave an empty folder named after the app.
