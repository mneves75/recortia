# Rules or a model: where each belongs

Two questions, asked of the app and of its tooling. Where do we keep elaborate rules for something a
language model would do better? Where does an agent do by hand what code should do?

## Rules that a model could replace

| Code | Size | Verdict | Why |
|---|---|---|---|
| `SensitiveText.swift`: finds emails, phones, cards and credentials to mask before an export | 1,387 lines | keep the rules | The mask decides what leaves the Mac. The same pixels must always give the same mask, a test must be able to prove it, and it must work offline with Apple Intelligence turned off. A model that misses one address fails silently. |
| The same file, for names and street addresses | not covered | possible addition, not built | No pattern describes a name. A model could propose masks for the person to confirm. It could never be the only check. This is a product decision. |
| `ScrollMatcher.swift`, `ScrollStitcher.swift`: join two frames of a page | 1,144 lines | keep the rules | The answer is an exact pixel offset, and a wrong one is visible. |
| `ElementSnapping.swift`: edges to snap a selection to | 1 file | keep the rules | It runs on each move of the pointer. |
| `FilenameTemplate.swift`: names a saved file | 1 file | keep the rules | People sort and search by the pattern they chose. |
| Text recognition | Apple Vision | already a model | QR codes stay with the exact decoder. |

## Work done by hand or by an agent that code now does

| Before | Now |
|---|---|
| An agent ran the TLA+ checker when it remembered to | every gate and hosted run checks every spec (#92) |
| Someone opened each published release on two Macs | `published-app.yml` downloads, verifies, opens and quits it (#92) |
| An agent kept a copy of each state machine in step with the class | the tests drive the class (#94) |
| Documents repeated how many specs and states there are, and were wrong | the checker prints the numbers |

## Tooling with more rules than the problem has

| Code | Verdict | Why |
|---|---|---|
| `scripts/tests-report.py` and its tests, 1,095 lines | replaced by two scripts, 66 lines | It parsed local logs to decide whether a past run counted for a commit. Hosted CI already records that. The list of tests is now the files named `test-*.py`. |
| `scripts/release.sh` and its tests, 704 lines | keep | A release cannot be taken back. Each refusal in it stands for a way to publish the wrong build. |
| `scripts/test-doctor.py`, 567 lines | keep | It covers the choice of the compiler that signs releases. |
