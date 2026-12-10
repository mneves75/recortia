---- MODULE ExportLifecycle ----

VARIABLES
    opActive,
    phase,
    canceledAfterCommit,
    opCancelRequested,
    awaitingDrag,
    hasPendingDrag,
    hasDialog,
    batchActive

vars == <<opActive, phase, canceledAfterCommit, opCancelRequested,
          awaitingDrag, hasPendingDrag, hasDialog, batchActive>>

PreCommitPhases == {"requested", "snapshotting", "sanitizing", "rendering", "encoding"}
TerminalPhases == {"succeeded", "canceled", "failed"}
AllPhases == {"none"} \cup PreCommitPhases \cup {"committing"} \cup TerminalPhases

Init ==
    /\ opActive = FALSE
    /\ phase = "none"
    /\ canceledAfterCommit = FALSE
    /\ opCancelRequested = FALSE
    /\ awaitingDrag = FALSE
    /\ hasPendingDrag = FALSE
    /\ hasDialog = FALSE
    /\ batchActive = FALSE

BeginBatch ==
    /\ ~batchActive
    /\ ~opActive
    /\ batchActive' = TRUE
    /\ UNCHANGED <<opActive, phase, canceledAfterCommit, opCancelRequested,
                   awaitingDrag, hasPendingDrag, hasDialog>>

EndBatch ==
    /\ batchActive
    /\ ~opActive
    /\ batchActive' = FALSE
    /\ UNCHANGED <<opActive, phase, canceledAfterCommit, opCancelRequested,
                   awaitingDrag, hasPendingDrag, hasDialog>>

BeginOperation ==
    /\ ~opActive
    /\ opActive' = TRUE
    /\ phase' = "requested"
    /\ canceledAfterCommit' = FALSE
    /\ opCancelRequested' = FALSE
    /\ awaitingDrag' = FALSE
    /\ hasDialog' = FALSE
    /\ UNCHANGED <<hasPendingDrag, batchActive>>

AdvanceSnapshot ==
    /\ opActive /\ phase = "requested" /\ ~opCancelRequested
    /\ phase' = "snapshotting"
    /\ UNCHANGED <<opActive, canceledAfterCommit, opCancelRequested,
                   awaitingDrag, hasPendingDrag, hasDialog, batchActive>>

AdvanceSanitize ==
    /\ opActive /\ phase = "snapshotting" /\ ~opCancelRequested
    /\ phase' = "sanitizing"
    /\ UNCHANGED <<opActive, canceledAfterCommit, opCancelRequested,
                   awaitingDrag, hasPendingDrag, hasDialog, batchActive>>

AdvanceRender ==
    /\ opActive /\ phase = "sanitizing" /\ ~opCancelRequested
    /\ phase' = "rendering"
    /\ UNCHANGED <<opActive, canceledAfterCommit, opCancelRequested,
                   awaitingDrag, hasPendingDrag, hasDialog, batchActive>>

AdvanceEncode ==
    /\ opActive /\ phase = "rendering" /\ ~opCancelRequested
    /\ phase' = "encoding"
    /\ UNCHANGED <<opActive, canceledAfterCommit, opCancelRequested,
                   awaitingDrag, hasPendingDrag, hasDialog, batchActive>>

OpenDialog ==
    /\ opActive /\ phase = "encoding" /\ ~hasDialog /\ ~awaitingDrag /\ ~opCancelRequested
    /\ hasDialog' = TRUE
    /\ UNCHANGED <<opActive, phase, canceledAfterCommit, opCancelRequested,
                   awaitingDrag, hasPendingDrag, batchActive>>

CloseDialog ==
    /\ opActive /\ hasDialog
    /\ hasDialog' = FALSE
    /\ UNCHANGED <<opActive, phase, canceledAfterCommit, opCancelRequested,
                   awaitingDrag, hasPendingDrag, batchActive>>

BeginDragOffer ==
    /\ opActive /\ phase = "encoding" /\ ~awaitingDrag /\ ~hasDialog /\ ~opCancelRequested
    /\ awaitingDrag' = TRUE
    /\ hasPendingDrag' = TRUE
    /\ UNCHANGED <<opActive, phase, canceledAfterCommit, opCancelRequested,
                   hasDialog, batchActive>>

ClaimDragAndCommit ==
    /\ opActive /\ phase = "encoding" /\ awaitingDrag
    /\ awaitingDrag' = FALSE
    /\ hasPendingDrag' = FALSE
    /\ phase' = "committing"
    /\ UNCHANGED <<opActive, canceledAfterCommit, opCancelRequested, hasDialog, batchActive>>

ResolveDragCanceledOrStale ==
    /\ opActive /\ phase = "encoding" /\ awaitingDrag
    /\ awaitingDrag' = FALSE
    /\ hasPendingDrag' = FALSE
    /\ phase' = IF opCancelRequested THEN "canceled" ELSE "failed"
    /\ UNCHANGED <<opActive, canceledAfterCommit, opCancelRequested, hasDialog, batchActive>>

RevokeIdlePendingDrag ==
    /\ ~awaitingDrag /\ hasPendingDrag
    /\ hasPendingDrag' = FALSE
    /\ UNCHANGED <<opActive, phase, canceledAfterCommit, opCancelRequested,
                   awaitingDrag, hasDialog, batchActive>>

BeginCommit ==
    /\ opActive /\ phase = "encoding" /\ ~hasDialog /\ ~awaitingDrag /\ ~opCancelRequested
    /\ phase' = "committing"
    /\ UNCHANGED <<opActive, canceledAfterCommit, opCancelRequested,
                   awaitingDrag, hasPendingDrag, hasDialog, batchActive>>

DestinationCollision ==
    /\ opActive /\ phase = "committing" /\ ~awaitingDrag
    /\ phase' = "encoding"
    /\ UNCHANGED <<opActive, canceledAfterCommit, opCancelRequested,
                   awaitingDrag, hasPendingDrag, hasDialog, batchActive>>

CompleteCommit ==
    /\ opActive /\ phase = "committing" /\ ~awaitingDrag
    /\ phase' = "succeeded"
    /\ canceledAfterCommit' = opCancelRequested
    /\ UNCHANGED <<opActive, opCancelRequested, awaitingDrag, hasPendingDrag, hasDialog, batchActive>>

RequestCancel ==
    /\ opActive
    /\ opCancelRequested' = TRUE
    /\ IF phase \in PreCommitPhases /\ ~awaitingDrag THEN
          /\ phase' = "canceled"
          /\ hasDialog' = FALSE
       ELSE
          /\ UNCHANGED <<phase, hasDialog>>
    /\ UNCHANGED <<opActive, canceledAfterCommit, awaitingDrag, hasPendingDrag, batchActive>>

FailOperation ==
    /\ opActive
    /\ phase \in (PreCommitPhases \cup {"committing"})
    /\ ~awaitingDrag
    /\ phase' = "failed"
    /\ hasDialog' = FALSE
    /\ UNCHANGED <<opActive, canceledAfterCommit, opCancelRequested, awaitingDrag, hasPendingDrag, batchActive>>

FinishOperation ==
    /\ opActive
    /\ phase \in TerminalPhases
    /\ ~awaitingDrag
    /\ ~hasDialog
    /\ opActive' = FALSE
    /\ opCancelRequested' = FALSE
    /\ UNCHANGED <<phase, canceledAfterCommit, awaitingDrag, hasPendingDrag, hasDialog, batchActive>>

Next ==
    \/ BeginBatch
    \/ EndBatch
    \/ BeginOperation
    \/ AdvanceSnapshot
    \/ AdvanceSanitize
    \/ AdvanceRender
    \/ AdvanceEncode
    \/ OpenDialog
    \/ CloseDialog
    \/ BeginDragOffer
    \/ ClaimDragAndCommit
    \/ ResolveDragCanceledOrStale
    \/ RevokeIdlePendingDrag
    \/ BeginCommit
    \/ DestinationCollision
    \/ CompleteCommit
    \/ RequestCancel
    \/ FailOperation
    \/ FinishOperation

Spec ==
    /\ Init
    /\ [][Next]_vars

TypeOK ==
    /\ opActive \in BOOLEAN
    /\ phase \in AllPhases
    /\ canceledAfterCommit \in BOOLEAN
    /\ opCancelRequested \in BOOLEAN
    /\ awaitingDrag \in BOOLEAN
    /\ hasPendingDrag \in BOOLEAN
    /\ hasDialog \in BOOLEAN
    /\ batchActive \in BOOLEAN

IdleOperationClean ==
    ~opActive => (~opCancelRequested /\ ~awaitingDrag /\ ~hasDialog)

DialogRequiresEncoding ==
    hasDialog => (opActive /\ phase = "encoding")

DragReceiverRequiresEncoding ==
    awaitingDrag => (opActive /\ phase = "encoding" /\ hasPendingDrag)

CanceledAfterCommitOnlyInSucceeded ==
    canceledAfterCommit => phase = "succeeded"

====
