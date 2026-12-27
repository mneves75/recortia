---- MODULE EditorMaskingLifecycle ----
\* EditorModel's masking admission, auto-redaction, text-only redaction, deadline, screen lock,
\* export waiter, close retention (`isKeptOnClose`), and full-cover fallback lifecycle
\* (EditorModel+AutoRedaction.swift, EditorModel+TextRedaction.swift, EditorModel+Export.swift,
\* EditorModel+Recognition.swift).
\*
\* Per EditorModel+Recognition.swift, screen lock stops text-only redaction (keeping its full
\* cover) and cancels pending automatic exports, while automatic masking finishes locally so the
\* fresh capture stays protected (and nothing exports until the lock clears or masking succeeds).

\* Defects this spec must catch. The configuration plants none; verify-tla.py plants each one.
\* BUG exportWhileMasking breaks NeverExportUnmasked
\* BUG lockLeavesTextRedactionRunning breaks LockStopsTextRedaction
\* BUG keepFailedCaptureOnClose breaks KeptOnCloseMatchesMasking
\* BUG dropTextCoverOnFailure breaks TextRedactionCoversWholeArea
CONSTANT Bugs

VARIABLES
    mode,             \* idle, runningAuto, runningTextOnly, done, failed, closed
    screenLocked,     \* TRUE after lock/sleep interrupts pending masking
    exportWaiter,     \* none, waiting, admitted, refused
    keptAtClose,      \* none, kept, dropped
    lastOpenMode,     \* mode immediately before Close
    textCoverIntact   \* TRUE while a drawn text-only redaction retains full coverage
vars == <<mode, screenLocked, exportWaiter, keptAtClose, lastOpenMode, textCoverIntact>>

Init ==
    /\ mode = "idle"
    /\ screenLocked = FALSE
    /\ exportWaiter = "none"
    /\ keptAtClose = "none"
    /\ lastOpenMode = "idle"
    /\ textCoverIntact = TRUE

StartAuto ==
    /\ mode = "idle"
    /\ mode' = "runningAuto"
    /\ screenLocked' = FALSE
    /\ exportWaiter' = "none"
    /\ UNCHANGED <<keptAtClose, lastOpenMode, textCoverIntact>>

StartTextOnly ==
    /\ mode \in {"idle", "done"}
    /\ mode' = "runningTextOnly"
    /\ screenLocked' = FALSE
    /\ exportWaiter' = "none"
    /\ textCoverIntact' = TRUE
    /\ UNCHANGED <<keptAtClose, lastOpenMode>>

RequestExportWait ==
    /\ mode = "runningAuto" /\ exportWaiter = "none"
    /\ exportWaiter' = IF "exportWhileMasking" \in Bugs THEN "admitted" ELSE "waiting"
    /\ UNCHANGED <<mode, screenLocked, keptAtClose, lastOpenMode, textCoverIntact>>

RequestManualExport ==
    /\ mode \in {"idle", "runningAuto", "runningTextOnly", "done", "failed"}
    /\ exportWaiter' =
        IF mode \in {"runningAuto", "runningTextOnly"} /\ "exportWhileMasking" \notin Bugs
        THEN "refused"
        ELSE "admitted"
    /\ UNCHANGED <<mode, screenLocked, keptAtClose, lastOpenMode, textCoverIntact>>

AutoLanded ==
    /\ mode = "runningAuto"
    /\ mode' = "done"
    /\ exportWaiter' = IF exportWaiter = "waiting" THEN "admitted" ELSE exportWaiter
    /\ UNCHANGED <<screenLocked, keptAtClose, lastOpenMode, textCoverIntact>>

AutoFail ==
    /\ mode = "runningAuto"
    /\ mode' = "failed"
    /\ exportWaiter' = IF exportWaiter = "waiting" THEN "refused" ELSE exportWaiter
    /\ UNCHANGED <<screenLocked, keptAtClose, lastOpenMode, textCoverIntact>>

TextLinesLanded ==
    /\ mode = "runningTextOnly"
    /\ mode' = "done"
    /\ textCoverIntact' = TRUE
    /\ UNCHANGED <<screenLocked, exportWaiter, keptAtClose, lastOpenMode>>

TextKeepCover ==
    /\ mode = "runningTextOnly"
    /\ mode' = "done"
    /\ textCoverIntact' = IF "dropTextCoverOnFailure" \in Bugs THEN FALSE ELSE TRUE
    /\ UNCHANGED <<screenLocked, exportWaiter, keptAtClose, lastOpenMode>>

Lock ==
    /\ mode \in {"runningAuto", "runningTextOnly"}
    /\ screenLocked' = TRUE
    /\ mode' =
        IF mode = "runningTextOnly" /\ "lockLeavesTextRedactionRunning" \notin Bugs
        THEN "done"
        ELSE mode
    /\ exportWaiter' = IF exportWaiter = "waiting" THEN "refused" ELSE exportWaiter
    /\ textCoverIntact' =
        IF mode = "runningTextOnly" /\ "dropTextCoverOnFailure" \in Bugs THEN FALSE ELSE TRUE
    /\ UNCHANGED <<keptAtClose, lastOpenMode>>

Close ==
    /\ mode # "closed"
    /\ lastOpenMode' = mode
    /\ keptAtClose' =
        IF mode \in {"idle", "done"}
           \/ (mode = "failed" /\ "keepFailedCaptureOnClose" \in Bugs)
        THEN "kept"
        ELSE "dropped"
    /\ mode' = "closed"
    /\ exportWaiter' = IF exportWaiter = "waiting" THEN "refused" ELSE exportWaiter
    /\ textCoverIntact' = TRUE
    /\ UNCHANGED <<screenLocked>>

Again ==
    /\ mode = "closed"
    /\ mode' = "idle"
    /\ screenLocked' = FALSE
    /\ exportWaiter' = "none"
    /\ keptAtClose' = "none"
    /\ lastOpenMode' = "idle"
    /\ textCoverIntact' = TRUE

Next ==
    \/ StartAuto \/ StartTextOnly \/ RequestExportWait \/ RequestManualExport
    \/ AutoLanded \/ AutoFail \/ TextLinesLanded \/ TextKeepCover
    \/ Lock \/ Close \/ Again
    \/ UNCHANGED vars

Spec == Init /\ [][Next]_vars

NeverExportUnmasked ==
    exportWaiter = "admitted" => mode \in {"idle", "done", "failed", "closed"}

LockStopsTextRedaction ==
    screenLocked => mode # "runningTextOnly"

KeptOnCloseMatchesMasking ==
    keptAtClose = "kept" => lastOpenMode \in {"idle", "done"}

TextRedactionCoversWholeArea ==
    textCoverIntact = TRUE
====