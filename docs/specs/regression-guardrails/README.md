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
| Dangerous calls stay where they were reviewed: files, clipboard, links, time, waits, focus, fonts, other apps' windows, tasks without an owner, context menus | `SourceRuleTests` |
| Every kind of work survives a lock, sleep, close, edit, lost permission and a second start, at every wait | `InterruptionTests`, `WorkInventoryTests` |
| An answer that comes after the deadline is too late, whenever the timer wakes | `DeadlineTests` |
| Every failure of a service is told, or changes nothing, and stays told whatever else ends after it | `FailureTests` |
| What the settings ask of a capture happens, or its failure is told, also at a lock or a close | E2E `automatic-outcomes` |
| A command is offered exactly when it does something, and is one undo step | `AvailabilityTests`, `EditorHistoryPropertyTests` |
| No edit shows what a mask covers, and a gesture changes only what is under it | `EditorMaskPropertyTests`, `EditorPointerPropertyTests`, `MaskingAdmissionTests` |
| What leaves the editor is what the canvas shows, whole, in its own colors | `EditorOutputPropertyTests`, `RenderPropertyTests`, `FrameGeometryPropertyTests`, `RenderConcurrencyTests` |
| A save works in any folder or says why not, beside another program that acts at every step | `SaveConditionsTests`, `FileSinkAdversaryTests`, `SaveAdversaryTests` |
| The Library acts only on the files it showed, also while another program swaps them | `LibraryAdversaryTests`, `LibraryRaceTests` |
| An upload trusts no answer | `UploadAdversaryTests` |
| Private text is found however it is written, split or placed | `SensitiveTextPropertyTests` |
| Any image file is read right or refused | `ImageFilePropertyTests` |
| A render takes the memory it said it would | `RenderMemoryTests` |
| A setting does what it shows, and choosing it again changes nothing | `ShownStatePropertyTests`, `SettingsPropertyTests` |
| Settings and documents stay readable by the versions before and after | `StoredFormatTests` with [`stored-format.txt`](../stored-format.txt) |
| A scrolling capture shows its page, and says when a part is missing | `ScrollPagePropertyTests` |
| A region is what was dragged, on any display | `SelectionPropertyTests`, E2E `overlay-walk` |
| Links show where they lead; a shortcut works or says what is in its way | `LinkPropertyTests`, `ShortcutLifePropertyTests` |
| The state machines of `specs/tla` and the Swift classes agree | `*ConformanceTests` |
| Every control in every picture has a name, is whole and covers nothing; what the canvas shows is told to VoiceOver | `E2ELayoutAudit` |
| Every message and every enlarged capture has its room, in both languages, for any shape of picture | E2E `message-room` |
| What System Settings changes is read again each time the person comes back | `onEachVisit`, a source rule, E2E `settings` |
| Every editor a scenario opened is let go, also after a menu | `E2ERunner`, after each scenario; E2E `menus-let-go` |
| The E2E app uses no live service but the ones that only compute | `scripts/test-e2e-isolation.py` |
| Every gate fails when a tool, input or step of it does | `scripts/test-gate-faults.py`, `scripts/test-script-rules.py` |
| Every text exists in both languages, with its singular | `scripts/check-localization.py` |

Warnings are errors, deprecations too: `TOOLCHAIN.json` pins the SDK, so a new one appears only with a new Xcode.
Only the E2E app may use deprecated calls: the old accessibility interface is the one that reaches SwiftUI's
elements. An exception in an E2E run stops it at once and is printed with its stack.

## How much this stops

[`classify.txt`](classify.txt) has every fix since the first release, with its class and what happened when the bug
was put back into today's code:

- `+` a rule failed that knows nothing of this bug (**prevented**);
- `=` only the bug's own test failed (**would not come back**, but a similar one could);
- `-` nothing failed that was run;
- `?` not put back, counted as not prevented;
- `.` its code or its rule is gone, so it is not counted.

| | Bugs | Prevented |
| --- | --- | --- |
| All, without 72 rows that broke nothing and 5 whose code or rule is gone | 316 | 289 (91.5 %) |
| A sample of 30 nobody had looked at, before the checks were tuned on it | 30 | 9 (30 %) |
| The same 30 after tuning | 30 | 29 |

**The goal was 90 %. The first line reaches it, but read it with care:** the rules were written by someone who
knew these bugs. The second line is the only fair test of a bug nobody has thought of, and most rules came after
it. A second untouched sample was planned (`SPARE` in [`sample.txt`](sample.txt)), but 30 of its 40 rows had been
put back while the rules were written, so it proves nothing. The next real bugs will tell: add each one here as
stopped or not.

The first three came before these rules were merged. An independent review found them, and **no rule had stopped
one of them**. Two were new mistakes in how an automatic scrolling capture ends. One was old: a success took the
place of a failure that nobody had read yet. Now `ScrollPagePropertyTests` has pages that change all the time and
apps that are too busy to answer, and `FailureTests` runs two kinds of work at once. The three are not in the table.

Running 3,200 page simulations exposed two more ways to end a capture too early. Unchanged views counted even
after the page loaded more content or while a step was still in progress. CI runs 320 seeds plus four selected
cases. The seed controls whether the next view arrives before or after Resume, so a failure can be replayed.

The other 27 say where the rules are weak:

- **Only their own test failed (15).** Most are one wrong number or one wrong step inside a calculation: a budget
  that forgets the fill row, a tolerance that lets a mask go, an edge off by one float step. No rule about the
  product says what the number should be.
- **Not put back (10).** Among them: Quit with a scrolling capture in review, a text edit lost when the focus
  moves, faint lines with Increase Contrast.
- **Nothing failed (2).** A piece of private text that cannot be placed in the picture was skipped (`14a25598.2`),
  and a release did not check the signature and team of the disk image (`6c1d70f5.8`).
- **The app target** has no unit tests. Its logic is checked by source rules and E2E only.

## Known limits

- The E2E scenarios run on pull requests that touch the app, take about 20 minutes and are not a required check.
  On a Mac whose screen is locked, scenarios that need the foreground fail; that says nothing about the app.
- Hosted Macs run macOS 27.0.1. There the accessibility value of a text that changes in place can stay the old one,
  while the new one is drawn. Settings › Capture gives each answer a text of its own for that. Nobody has checked
  every other text, nor listened with VoiceOver.
- Core Graphics on macOS 27.4 beta (26D5036l) can give a shape the color of another picture that is drawn at the
  same moment. Exports and previews take one lock (`RenderRaster.withContext`). What AppKit draws on the main
  thread does not.
- A scrolling capture cannot tell a blinking cursor from a page that still moves. It asks three times.
- SwiftUI on macOS 27.4 beta never lets go of a context menu that was opened, nor of the views under it. Editors
  and pins are built around that. The Library still keeps the preview (at most 360 px) of each file whose menu was
  opened, until Recortia quits.
- Private text is masked only when the system's text recognition reads it.
- A task in the list of `SourceRuleTests` was reviewed, not proven. The rule stops new ones, not a wrong old one.
- A setting is still checked before a lease is given, not by the type of the lease. A token that only the settings
  can make would do that; it needs a change to every export and was left out.
