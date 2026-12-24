---- MODULE ExportLifecycle ----
\* ExportCoordinator: one export at a time, from the request to what Recortia reports about it, and
\* whoever waits for its turn. A drag-out has its own spec (DragOffer.tla).

\* Defects that shipped or nearly did. The configuration plants none; verify-tla.py plants each one.
\* BUG canceledStillCommits breaks CanceledWritesNothing
\* BUG cancelDuringCommitReadsCanceled breaks ReportIsTrue
\* BUG canceledBatchGoesOn breaks CanceledBatchStartsNothing
\* BUG wakesOnlyOne breaks NobodySleepsBesideAFreeSlot
CONSTANTS Waiters, Bugs

VARIABLES
    phase,    \* free, preparing, asking (a dialog is open), committing or ended
    cancel,   \* the person canceled, or the editor closed
    written,  \* the file, the clipboard or the upload has the image
    outcome,  \* what the person reads
    batch,    \* a capture's automatic exports, one after another: none, running or canceled
    asleep    \* jobs that wait for the slot: another batch, a Quick Action
op == <<phase, cancel, written, outcome>>
vars == <<op, batch, asleep>>

Free == phase = "free" /\ cancel = FALSE /\ written = FALSE /\ outcome = "none"
Init == Free /\ batch = "none" /\ asleep = {}

Request ==
    /\ phase = "free"
    /\ batch # "canceled" \/ "canceledBatchGoesOn" \in Bugs
    /\ phase' = "preparing"
    /\ UNCHANGED <<cancel, written, outcome, batch, asleep>>
\* Where to save, or whether to replace the file that is already there.
Ask ==
    /\ phase = "preparing" /\ ~cancel
    /\ phase' = "asking"
    /\ UNCHANGED <<cancel, written, outcome, batch, asleep>>
Answer(yes) ==
    /\ phase = "asking"
    /\ phase' = "preparing" /\ cancel' = (cancel \/ ~yes)
    /\ UNCHANGED <<written, outcome, batch, asleep>>
Commit ==
    /\ phase = "preparing" /\ (~cancel \/ "canceledStillCommits" \in Bugs)
    /\ phase' = "committing"
    /\ UNCHANGED <<cancel, written, outcome, batch, asleep>>
\* The name is taken: nothing was written, so ask.
Collide ==
    /\ phase = "committing"
    /\ phase' = "preparing"
    /\ UNCHANGED <<cancel, written, outcome, batch, asleep>>
\* A commit cannot be taken back. A cancel that comes too late reads as "already done".
Finish(ok) ==
    /\ phase = "committing"
    /\ phase' = "ended" /\ written' = ok
    /\ outcome' = IF cancel /\ "cancelDuringCommitReadsCanceled" \in Bugs THEN "canceled"
                  ELSE IF ~ok THEN "failed" ELSE IF cancel THEN "already done" ELSE "done"
    /\ UNCHANGED <<cancel, batch, asleep>>
Fail ==
    /\ phase = "preparing"
    /\ phase' = "ended" /\ outcome' = IF cancel THEN "canceled" ELSE "failed"
    /\ UNCHANGED <<cancel, written, batch, asleep>>
Cancel ==
    /\ phase \notin {"free", "ended"} /\ ~cancel
    /\ cancel' = TRUE
    /\ batch' = IF batch = "running" THEN "canceled" ELSE batch
    /\ UNCHANGED <<phase, written, outcome, asleep>>
\* The slot is free: whoever waits for it looks again.
Leave ==
    /\ phase = "ended"
    /\ phase' = "free" /\ cancel' = FALSE /\ written' = FALSE /\ outcome' = "none"
    /\ IF "wakesOnlyOne" \in Bugs /\ asleep # {}
       THEN \E job \in asleep : asleep' = asleep \ {job}
       ELSE asleep' = {}
    /\ UNCHANGED batch

BeginBatch ==
    /\ phase = "free" /\ batch = "none"
    /\ batch' = "running" /\ UNCHANGED <<op, asleep>>
EndBatch ==
    /\ phase = "free" /\ batch # "none"
    /\ batch' = "none" /\ UNCHANGED <<op, asleep>>
Wait(job) ==
    /\ phase # "free" /\ job \notin asleep
    /\ asleep' = asleep \cup {job} /\ UNCHANGED <<op, batch>>

Next ==
    \/ Request \/ Ask \/ Commit \/ Collide \/ Fail \/ Cancel \/ Leave \/ BeginBatch \/ EndBatch
    \/ \E yes \in BOOLEAN : Answer(yes) \/ Finish(yes)
    \/ \E job \in Waiters : Wait(job)
Spec == Init /\ [][Next]_vars

\* Nothing is written once it was canceled, unless the write had already begun.
CanceledWritesNothing == [][cancel /\ phase # "committing" => phase' # "committing"]_vars
ReportIsTrue == phase = "ended" => written = (outcome \in {"done", "already done"})
CanceledBatchStartsNothing == [][batch = "canceled" => ~Request]_vars
NobodySleepsBesideAFreeSlot == phase = "free" => asleep = {}
====
