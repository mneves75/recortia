---- MODULE EditorMaskingLifecycle ----
\* EditorModel's masking admission, auto-redaction, text-only redaction, deadline, screen lock,
\* export waiter, close retention (`isKeptOnClose`), and full-cover fallback lifecycle
\* (EditorModel+AutoRedaction.swift, EditorModel+TextRedaction.swift, EditorModel+Export.swift,
\* EditorModel+Recognition.swift).
\*
\* Automatic redaction (`autoState`) and text-only redaction (`textRunning`) are tracked separately
\* so text-only redaction can start after automatic masking fails while closing still drops a failed
\* capture. Screen lock stops text-only redaction (keeping its full cover) and cancels pending
\* automatic exports, while automatic masking finishes locally so the fresh capture stays protected.

\* Defects this spec must catch. The configuration plants none; verify-tla.py plants each one.
\* BUG exportWhileMasking breaks NeverExportUnmasked
\* BUG lockLeavesTextRedactionRunning breaks LockStopsTextRedaction
\* BUG keepFailedCaptureOnClose breaks KeptOnCloseMatchesMasking
\* BUG dropTextCoverOnFailure breaks TextRedactionCoversWholeArea
CONSTANT Bugs

VARIABLES
    autoState,          \* none, running, done, failed
    textRunning,        \* TRUE while a drawn text-only redaction waits for recognition
    closed,             \* TRUE after Close until Again
    screenLocked,       \* TRUE after lock/sleep interrupts pending masking
    exportWaiter,       \* none, waiting, admitted, refused
    keptAtClose,        \* none, kept, dropped
    closedAuto,         \* autoState immediately before Close
    closedTextRunning,  \* textRunning immediately before Close
    textCoverIntact     \* TRUE while a drawn text-only redaction retains full coverage
vars == <<autoState, textRunning, closed, screenLocked, exportWaiter, keptAtClose, closedAuto, closedTextRunning, textCoverIntact>>

IsPending == autoState = "running" \/ textRunning

Init ==
    /\ autoState = "none"
    /\ textRunning = FALSE
    /\ closed = FALSE
    /\ screenLocked = FALSE
    /\ exportWaiter = "none"
    /\ keptAtClose = "none"
    /\ closedAuto = "none"
    /\ closedTextRunning = FALSE
    /\ textCoverIntact = TRUE

StartAuto ==
    /\ ~closed /\ autoState = "none" /\ ~textRunning
    /\ autoState' = "running"
    /\ screenLocked' = FALSE
    /\ exportWaiter' = "none"
    /\ UNCHANGED <<textRunning, closed, keptAtClose, closedAuto, closedTextRunning, textCoverIntact>>

\* Allowed from none, done, and failed (matching EditorModel+TextRedaction.swift).
StartTextOnly ==
    /\ ~closed /\ ~IsPending
    /\ textRunning' = TRUE
    /\ screenLocked' = FALSE
    /\ exportWaiter' = "none"
    /\ textCoverIntact' = TRUE
    /\ UNCHANGED <<autoState, closed, keptAtClose, closedAuto, closedTextRunning>>

RequestExportWait ==
    /\ ~closed /\ autoState = "running" /\ exportWaiter = "none"
    /\ exportWaiter' = IF "exportWhileMasking" \in Bugs THEN "admitted" ELSE "waiting"
    /\ UNCHANGED <<autoState, textRunning, closed, screenLocked, keptAtClose, closedAuto, closedTextRunning, textCoverIntact>>

RequestManualExport ==
    /\ ~closed
    /\ exportWaiter' =
        IF IsPending /\ "exportWhileMasking" \notin Bugs
        THEN "refused"
        ELSE "admitted"
    /\ UNCHANGED <<autoState, textRunning, closed, screenLocked, keptAtClose, closedAuto, closedTextRunning, textCoverIntact>>

AutoLanded ==
    /\ ~closed /\ autoState = "running" /\ ~textRunning
    /\ autoState' = "done"
    /\ exportWaiter' = IF exportWaiter = "waiting" THEN "admitted" ELSE exportWaiter
    /\ UNCHANGED <<textRunning, closed, screenLocked, keptAtClose, closedAuto, closedTextRunning, textCoverIntact>>

AutoFail ==
    /\ ~closed /\ autoState = "running" /\ ~textRunning
    /\ autoState' = "failed"
    /\ exportWaiter' = IF exportWaiter = "waiting" THEN "refused" ELSE exportWaiter
    /\ UNCHANGED <<textRunning, closed, screenLocked, keptAtClose, closedAuto, closedTextRunning, textCoverIntact>>

TextLinesLanded ==
    /\ ~closed /\ textRunning
    /\ textRunning' = FALSE
    /\ textCoverIntact' = TRUE
    /\ UNCHANGED <<autoState, closed, screenLocked, exportWaiter, keptAtClose, closedAuto, closedTextRunning>>

TextKeepCover ==
    /\ ~closed /\ textRunning
    /\ textRunning' = FALSE
    /\ textCoverIntact' = IF "dropTextCoverOnFailure" \in Bugs THEN FALSE ELSE TRUE
    /\ UNCHANGED <<autoState, closed, screenLocked, exportWaiter, keptAtClose, closedAuto, closedTextRunning>>

Lock ==
    /\ ~closed /\ IsPending
    /\ screenLocked' = TRUE
    /\ textRunning' =
        IF textRunning /\ "lockLeavesTextRedactionRunning" \notin Bugs
        THEN FALSE
        ELSE textRunning
    /\ exportWaiter' = IF exportWaiter = "waiting" THEN "refused" ELSE exportWaiter
    /\ textCoverIntact' =
        IF textRunning /\ "dropTextCoverOnFailure" \in Bugs THEN FALSE ELSE textCoverIntact
    /\ UNCHANGED <<autoState, closed, keptAtClose, closedAuto, closedTextRunning>>

Close ==
    /\ ~closed
    /\ closedAuto' = autoState
    /\ closedTextRunning' = textRunning
    /\ keptAtClose' =
        IF ~IsPending /\ (autoState # "failed" \/ "keepFailedCaptureOnClose" \in Bugs)
        THEN "kept"
        ELSE "dropped"
    /\ closed' = TRUE
    /\ autoState' = IF autoState = "running" THEN "failed" ELSE autoState
    /\ textRunning' = FALSE
    /\ exportWaiter' = IF exportWaiter = "waiting" THEN "refused" ELSE exportWaiter
    /\ textCoverIntact' = TRUE
    /\ UNCHANGED <<screenLocked>>

Again ==
    /\ closed
    /\ autoState' = "none"
    /\ textRunning' = FALSE
    /\ closed' = FALSE
    /\ screenLocked' = FALSE
    /\ exportWaiter' = "none"
    /\ keptAtClose' = "none"
    /\ closedAuto' = "none"
    /\ closedTextRunning' = FALSE
    /\ textCoverIntact' = TRUE

Next ==
    \/ StartAuto \/ StartTextOnly \/ RequestExportWait \/ RequestManualExport
    \/ AutoLanded \/ AutoFail \/ TextLinesLanded \/ TextKeepCover
    \/ Lock \/ Close \/ Again
    \/ UNCHANGED vars

Spec == Init /\ [][Next]_vars

NeverExportUnmasked ==
    exportWaiter = "admitted" => (closed \/ ~IsPending)

LockStopsTextRedaction ==
    screenLocked => ~textRunning

KeptOnCloseMatchesMasking ==
    keptAtClose = "kept" => (~closedTextRunning /\ closedAuto \in {"none", "done"})

TextRedactionCoversWholeArea ==
    textCoverIntact = TRUE
====