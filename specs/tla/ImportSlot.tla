---- MODULE ImportSlot ----
EXTENDS Naturals

CONSTANTS MaxId

TASKS == {"t1", "t2"}

VARIABLES
    slotKind,
    slotId,
    nextId,
    taskPhase,
    taskId,
    taskCancelled,
    ownsBuffers,
    releasedAfterCancel,
    deliveredAsset

vars == <<
    slotKind,
    slotId,
    nextId,
    taskPhase,
    taskId,
    taskCancelled,
    ownsBuffers,
    releasedAfterCancel,
    deliveredAsset
>>

Init ==
    /\ slotKind = "idle"
    /\ slotId = 0
    /\ nextId = 1
    /\ taskPhase = [t \in TASKS |-> "idle"]
    /\ taskId = [t \in TASKS |-> 0]
    /\ taskCancelled = [t \in TASKS |-> FALSE]
    /\ ownsBuffers = [t \in TASKS |-> FALSE]
    /\ releasedAfterCancel = [t \in TASKS |-> FALSE]
    /\ deliveredAsset = [t \in TASKS |-> FALSE]

TypeOK ==
    /\ slotKind \in {"idle", "admitted", "importing"}
    /\ slotId \in 0..MaxId
    /\ nextId \in 1..(MaxId + 1)
    /\ taskPhase \in [TASKS -> {"idle", "admitted", "reading", "decoding", "done"}]
    /\ taskId \in [TASKS -> 0..MaxId]
    /\ taskCancelled \in [TASKS -> BOOLEAN]
    /\ ownsBuffers \in [TASKS -> BOOLEAN]
    /\ releasedAfterCancel \in [TASKS -> BOOLEAN]
    /\ deliveredAsset \in [TASKS -> BOOLEAN]

\* Synchronous admit + readSource() succeeds.
AdmitOk(t) ==
    /\ taskPhase[t] = "idle"
    /\ nextId <= MaxId
    /\ ~taskCancelled[t]
    /\ slotKind = "idle"
    /\ slotKind' = "admitted"
    /\ slotId' = nextId
    /\ nextId' = nextId + 1
    /\ taskPhase' = [taskPhase EXCEPT ![t] = "admitted"]
    /\ taskId' = [taskId EXCEPT ![t] = nextId]
    /\ UNCHANGED <<taskCancelled, ownsBuffers, releasedAfterCancel, deliveredAsset>>

\* Synchronous admit + readSource() fails: slot returns to idle.
AdmitReadFail(t) ==
    /\ taskPhase[t] = "idle"
    /\ nextId <= MaxId
    /\ ~taskCancelled[t]
    /\ slotKind = "idle"
    /\ nextId' = nextId + 1
    /\ taskPhase' = [taskPhase EXCEPT ![t] = "done"]
    /\ UNCHANGED <<slotKind, slotId, taskId, taskCancelled, ownsBuffers, releasedAfterCancel, deliveredAsset>>

\* Admission rejected because slot is busy or task already cancelled.
AdmitRejected(t) ==
    /\ taskPhase[t] = "idle"
    /\ (slotKind /= "idle" \/ taskCancelled[t])
    /\ taskPhase' = [taskPhase EXCEPT ![t] = "done"]
    /\ UNCHANGED <<slotKind, slotId, nextId, taskId, taskCancelled, ownsBuffers, releasedAfterCancel, deliveredAsset>>

\* Release an unused admission by ID (including stale/duplicate/in-flight attempts).
ReleaseById(id) ==
    /\ id \in 1..MaxId
    /\ IF slotKind = "admitted" /\ slotId = id
       THEN /\ slotKind' = "idle"
            /\ slotId' = 0
       ELSE UNCHANGED <<slotKind, slotId>>
    /\ UNCHANGED <<nextId, taskPhase, taskId, taskCancelled, ownsBuffers, releasedAfterCancel, deliveredAsset>>

\* Begin importing with task's admission ID; fails closed if stale/busy or pre-cancelled.
BeginImport(t) ==
    /\ taskPhase[t] = "admitted"
    /\ taskId[t] /= 0
    /\ IF slotKind = "admitted" /\ slotId = taskId[t]
       THEN IF taskCancelled[t]
            THEN /\ slotKind' = "idle"
                 /\ slotId' = 0
                 /\ taskPhase' = [taskPhase EXCEPT ![t] = "done"]
                 /\ UNCHANGED <<nextId, taskId, taskCancelled, ownsBuffers, releasedAfterCancel, deliveredAsset>>
            ELSE /\ slotKind' = "importing"
                 /\ taskPhase' = [taskPhase EXCEPT ![t] = "reading"]
                 /\ ownsBuffers' = [ownsBuffers EXCEPT ![t] = TRUE]
                 /\ UNCHANGED <<slotId, nextId, taskId, taskCancelled, releasedAfterCancel, deliveredAsset>>
       ELSE \* Stale or busy admission fails closed without touching slot.
            /\ taskPhase' = [taskPhase EXCEPT ![t] = "done"]
            /\ UNCHANGED <<slotKind, slotId, nextId, taskId, taskCancelled, ownsBuffers, releasedAfterCancel, deliveredAsset>>

\* Transition from reading bytes to async decoding; cancels cleanly before decoder starts if cancelled.
StartDecode(t) ==
    /\ taskPhase[t] = "reading"
    /\ IF taskCancelled[t]
       THEN /\ ownsBuffers' = [ownsBuffers EXCEPT ![t] = FALSE]
            /\ slotKind' = IF slotKind = "importing" /\ slotId = taskId[t] THEN "idle" ELSE slotKind
            /\ slotId' = IF slotKind = "importing" /\ slotId = taskId[t] THEN 0 ELSE slotId
            /\ taskPhase' = [taskPhase EXCEPT ![t] = "done"]
            /\ UNCHANGED <<nextId, taskId, taskCancelled, releasedAfterCancel, deliveredAsset>>
       ELSE /\ taskPhase' = [taskPhase EXCEPT ![t] = "decoding"]
            /\ UNCHANGED <<slotKind, slotId, nextId, taskId, taskCancelled, ownsBuffers, releasedAfterCancel, deliveredAsset>>

\* Asynchronous cancellation may arrive at any point; never frees an in-flight buffer slot prematurely.
CancelTask(t) ==
    /\ taskPhase[t] \in {"idle", "admitted", "reading", "decoding"}
    /\ ~taskCancelled[t]
    /\ taskCancelled' = [taskCancelled EXCEPT ![t] = TRUE]
    /\ UNCHANGED <<slotKind, slotId, nextId, taskPhase, taskId, ownsBuffers, releasedAfterCancel, deliveredAsset>>

\* Decoder finishes with a decoded asset; if cancelled meanwhile, releases asset before freeing slot.
FinishDecodeSuccess(t) ==
    /\ taskPhase[t] = "decoding"
    /\ ownsBuffers' = [ownsBuffers EXCEPT ![t] = FALSE]
    /\ slotKind' = IF slotKind = "importing" /\ slotId = taskId[t] THEN "idle" ELSE slotKind
    /\ slotId' = IF slotKind = "importing" /\ slotId = taskId[t] THEN 0 ELSE slotId
    /\ taskPhase' = [taskPhase EXCEPT ![t] = "done"]
    /\ IF taskCancelled[t]
       THEN /\ releasedAfterCancel' = [releasedAfterCancel EXCEPT ![t] = TRUE]
            /\ UNCHANGED deliveredAsset
       ELSE /\ deliveredAsset' = [deliveredAsset EXCEPT ![t] = TRUE]
            /\ UNCHANGED releasedAfterCancel
    /\ UNCHANGED <<nextId, taskId, taskCancelled>>

\* Decoder fails; frees slot without delivering or leaking an asset.
FinishDecodeFail(t) ==
    /\ taskPhase[t] = "decoding"
    /\ ownsBuffers' = [ownsBuffers EXCEPT ![t] = FALSE]
    /\ slotKind' = IF slotKind = "importing" /\ slotId = taskId[t] THEN "idle" ELSE slotKind
    /\ slotId' = IF slotKind = "importing" /\ slotId = taskId[t] THEN 0 ELSE slotId
    /\ taskPhase' = [taskPhase EXCEPT ![t] = "done"]
    /\ UNCHANGED <<nextId, taskId, taskCancelled, releasedAfterCancel, deliveredAsset>>

\* Reuse task worker after completion to explore sequential reuse.
ResetTask(t) ==
    /\ taskPhase[t] = "done"
    /\ taskPhase' = [taskPhase EXCEPT ![t] = "idle"]
    /\ taskId' = [taskId EXCEPT ![t] = 0]
    /\ taskCancelled' = [taskCancelled EXCEPT ![t] = FALSE]
    /\ releasedAfterCancel' = [releasedAfterCancel EXCEPT ![t] = FALSE]
    /\ deliveredAsset' = [deliveredAsset EXCEPT ![t] = FALSE]
    /\ UNCHANGED <<slotKind, slotId, nextId, ownsBuffers>>

Next ==
    \/ \E t \in TASKS :
        \/ AdmitOk(t)
        \/ AdmitReadFail(t)
        \/ AdmitRejected(t)
        \/ BeginImport(t)
        \/ StartDecode(t)
        \/ CancelTask(t)
        \/ FinishDecodeSuccess(t)
        \/ FinishDecodeFail(t)
        \/ ResetTask(t)
    \/ \E id \in 1..MaxId : ReleaseById(id)

\* Safety Invariants

\* At most one task owns reader/decoder buffers at any instant.
SingleBufferOwner ==
    \A t1, t2 \in TASKS :
        (ownsBuffers[t1] /\ ownsBuffers[t2]) => t1 = t2

\* Cancellation while reader/decoder owns buffers never frees the slot prematurely.
BufferOwnerHoldsSlot ==
    \A t \in TASKS :
        ownsBuffers[t] => (slotKind = "importing" /\ slotId = taskId[t] /\ taskId[t] /= 0)

\* Idle slot implies no task owns buffers.
IdleMeansNoBuffers ==
    (slotKind = "idle") => (slotId = 0 /\ \A t \in TASKS : ~ownsBuffers[t])

\* A cancelled task never delivers an asset to the caller.
CancelledNeverDelivers ==
    \A t \in TASKS :
        (taskCancelled[t] /\ taskPhase[t] = "done") => ~deliveredAsset[t]

\* Liveness: every task owning buffers eventually finishes and releases its buffers.
Fairness ==
    /\ \A t \in TASKS : WF_vars(StartDecode(t))
    /\ \A t \in TASKS : WF_vars(FinishDecodeSuccess(t) \/ FinishDecodeFail(t))

Spec == Init /\ [][Next]_vars /\ Fairness

BuffersEventuallyReleased ==
    \A t \in TASKS : ownsBuffers[t] ~> ~ownsBuffers[t]

====
