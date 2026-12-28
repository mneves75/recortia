# Regression guardrails

Recortia broke in 321 known ways between its first release and 0.29.2. This folder lists them, and says
which checks would have stopped them. The checks are rules about every feature, also about one nobody has
written yet. A test that knows only one old mistake is the last resort.

## After a bug, add a rule

Ask which rule would have stopped every bug like it. Take the first that fits:

1. **A type.** The wrong code no longer compiles. Example: a capture window's answer carries the capture it was
   shown for (`CaptureCoordinator.commitRegion(_:on:for:)`), and `AppModel` has no defaults for anything that
   reaches the person's Mac.
2. **A line in `SourceRuleTests`.** For a call that compiles and is wrong only sometimes. The rule says where the
   call may stand and what to use instead.
3. **A property.** Random input against a sentence about the product, such as "a save works, or says what is in
   its way". Prefer adding a case to a suite below over a new suite.
4. **An inventory.** The test reads the sources and fails for something new that nobody decided about.
5. **A test of that one bug**, only when none of these can be stated.

Then put the bug back and watch the rule fail. A rule that was never seen failing proves nothing.

## What holds what

| What must hold | Where |
| --- | --- |
| Dangerous calls stay where they were reviewed: files, clipboard, links, time, waits, focus, fonts, other apps' windows, tasks without an owner | `SourceRuleTests` |
| Every kind of work survives a lock, sleep, close, edit, lost permission and a second start, at every wait | `InterruptionTests`, `WorkInventoryTests` |
| Every failure of a service is told, or changes nothing | `FailureTests` |
| A command is offered exactly when it does something, and is one undo step | `AvailabilityTests`, `EditorHistoryPropertyTests` |
| No edit shows what a mask covers, and a gesture changes only what is under it | `EditorMaskPropertyTests`, `EditorPointerPropertyTests`, `MaskingAdmissionTests` |
| What leaves the editor is what the canvas shows, whole, in its own colors | `EditorOutputPropertyTests`, `RenderPropertyTests`, `FrameGeometryPropertyTests`, `RenderConcurrencyTests` |
| A save works in any folder or says why not, beside another program that acts at every step | `SaveConditionsTests`, `FileSinkAdversaryTests`, `SaveAdversaryTests` |
| The Library acts only on the files it showed | `LibraryAdversaryTests` |
| An upload trusts no answer | `UploadAdversaryTests` |
| Private text is found however it is written, split or placed | `SensitiveTextPropertyTests` |
| Any image file is read right or refused | `ImageFilePropertyTests` |
| Settings and documents stay readable by the versions before and after | `StoredFormatTests` with [`stored-format.txt`](../stored-format.txt) |
| A scrolling capture shows its page, and says when a part is missing | `ScrollPagePropertyTests` |
| A region is what was dragged, on any display | `SelectionPropertyTests`, E2E `overlay-walk` |
| Links show where they lead; a shortcut works or says what is in its way | `LinkPropertyTests`, `ShortcutLifePropertyTests` |
| The state machines of `specs/tla` and the Swift classes agree | `*ConformanceTests` |
| Every control in every picture has a name, is whole and covers nothing | `E2ELayoutAudit` |
| Every gate fails when a tool, input or step of it does | `scripts/test-gate-faults.py` |
| Every text exists in both languages, with its singular | `scripts/check-localization.py` |

Warnings are errors, but for deprecations: a new SDK would stop every build. An exception in an E2E run stops
it at once and is printed with its stack.

## How much this stops

[`classify.txt`](classify.txt) has every fix since the first release, with its class and what happened when the bug
was put back into today's code:

- `+` a rule failed that knows nothing of this bug (**prevented**);
- `=` only the bug's own test failed (**would not come back**, but a similar one could);
- `-` nothing failed that was run;
- `?` not put back, counted as not prevented.

| | Bugs | Prevented |
| --- | --- | --- |
| All, without 72 rows that broke nothing and 5 whose code or rule is gone | 316 | @PREV@ (@PCT@ %) |
| A sample of 30 nobody had looked at, before the checks were tuned on it | 30 | 9 (30 %) |
| The same 30 after tuning | 30 | @HELD@ |

**The goal was 90 %, and it was not reached.** Read the first line with care: the rules were written by
someone who knew these bugs. The second line is the only fair test of a bug nobody has thought of, and more
rules came after it. A second untouched sample was planned (`SPARE` in
[`sample.txt`](sample.txt)), but 30 of its 40 rows had been put back while the rules were written, so it proves
nothing. The next real bugs will tell: mark each one here as stopped or not.

Strong: files, scripts, masks, stale answers, revoked permission, consent, export parity (over 80 % each).
Weak, and why:

- **Layout (6 of 19).** The audit sees names, cuts and overlaps. It cannot see that a picture is too small, a
  panel took the focus, or a line is faint.
- **Silent results (11 of 23).** `FailureTests` covers the feature models. What `AppModel` then tells the person
  is checked by single E2E scenarios.
- **Memory (1 of 6).** The renderer's budget is an estimate. No test compares it with what was allocated.
- **Settings that change meaning (4 of 8).** The format test sees a changed file, not a changed default.
- **The app target** has no unit tests. Its logic is checked by source rules and E2E only.

## Known limits

- The E2E scenarios run on pull requests that touch the app, take about 20 minutes and are not a required check.
  On a Mac whose screen is locked, scenarios that need the foreground fail; that says nothing about the app.
- Core Graphics on macOS 27.4 beta (26D5036l) can give a shape the color of another picture that is drawn at the
  same moment. Exports and previews take one lock (`RenderRaster.withContext`). What AppKit draws on the main
  thread does not.
- A scrolling capture cannot tell a blinking cursor from a page that still moves. It asks three times.
- Private text is masked only when the system's text recognition reads it.
- A task in the list of `SourceRuleTests` was reviewed, not proven. The rule stops new ones, not a wrong old one.
- A setting is still checked before a lease is given, not by the type of the lease. A token that only the settings
  can make would do that; it needs a change to every export and was left out.
