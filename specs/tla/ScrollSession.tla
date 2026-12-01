---- MODULE ScrollSession ----
EXTENDS Naturals

CONSTANTS MaxEpoch

VARIABLES
    state,
    pauseReason,
    failureReason,
    pauseEpoch,
    autoStepInFlight,
    stepStartedEpoch,
    accepting,
    appendInFlight,
    pendingFinish,
    autoScrollEnabled,
    screenLocked,
    sleeping,
    acceptedFrames,
    previewReady,
    assemblyFailed,
    acceptCount,
    spuriousTargetLost,
    invalidScrollPosted,
    doubleAccept,
    discardDuringAccept

vars == <<
    state,
    pauseReason,
    failureReason,
    pauseEpoch,
    autoStepInFlight,
    stepStartedEpoch,
    accepting,
    appendInFlight,
    pendingFinish,
    autoScrollEnabled,
    screenLocked,
    sleeping,
    acceptedFrames,
    previewReady,
    assemblyFailed,
    acceptCount,
    spuriousTargetLost,
    invalidScrollPosted,
    doubleAccept,
    discardDuringAccept
>>

ActiveStates == {"selecting", "armed", "collecting", "paused", "reviewing"}
StreamStates == {"collecting", "paused"}
InterruptibleStates == {"selecting", "armed", "collecting", "paused"}
TerminalStates == {"accepted", "canceled", "failed"}

Init ==
    /\ state = "idle"
    /\ pauseReason = "none"
    /\ failureReason = "none"
    /\ pauseEpoch = 0
    /\ autoStepInFlight = FALSE
    /\ stepStartedEpoch = 0
    /\ accepting = FALSE
    /\ appendInFlight = FALSE
    /\ pendingFinish = "none"
    /\ autoScrollEnabled = FALSE
    /\ screenLocked = FALSE
    /\ sleeping = FALSE
    /\ acceptedFrames = 0
    /\ previewReady = FALSE
    /\ assemblyFailed = FALSE
    /\ acceptCount = 0
    /\ spuriousTargetLost = FALSE
    /\ invalidScrollPosted = FALSE
    /\ doubleAccept = FALSE
    /\ discardDuringAccept = FALSE

TypeOK ==
    /\ state \in {"idle", "selecting", "armed", "collecting", "paused", "reviewing", "accepted", "canceled", "failed"}
    /\ pauseReason \in {"none", "userPaused", "ambiguousMatch"}
    /\ failureReason \in {"none", "targetLost", "screenLocked", "noFrames"}
    /\ pauseEpoch \in 0..MaxEpoch
    /\ autoStepInFlight \in BOOLEAN
    /\ stepStartedEpoch \in 0..MaxEpoch
    /\ accepting \in BOOLEAN
    /\ appendInFlight \in BOOLEAN
    /\ pendingFinish \in {"none", "stop", "limit"}
    /\ autoScrollEnabled \in BOOLEAN
    /\ screenLocked \in BOOLEAN
    /\ sleeping \in BOOLEAN
    /\ acceptedFrames \in 0..2
    /\ previewReady \in BOOLEAN
    /\ assemblyFailed \in BOOLEAN
    /\ acceptCount \in 0..2
    /\ spuriousTargetLost \in BOOLEAN
    /\ invalidScrollPosted \in BOOLEAN
    /\ doubleAccept \in BOOLEAN
    /\ discardDuringAccept \in BOOLEAN

CompleteFinish(kind) ==
    /\ pendingFinish' = "none"
    /\ pauseReason' = "none"
    /\ IF acceptedFrames = 0
       THEN /\ state' = "failed"
            /\ failureReason' = "noFrames"
       ELSE /\ state' = "reviewing"
            /\ failureReason' = "none"

Begin ==
    /\ state = "idle"
    /\ ~screenLocked
    /\ ~sleeping
    /\ state' = "selecting"
    /\ pauseReason' = "none"
    /\ failureReason' = "none"
    /\ pauseEpoch' = 0
    /\ acceptedFrames' = 0
    /\ previewReady' = FALSE
    /\ assemblyFailed' = FALSE
    /\ acceptCount' = 0
    /\ UNCHANGED <<autoStepInFlight, stepStartedEpoch, accepting, appendInFlight, pendingFinish, autoScrollEnabled, screenLocked, sleeping, spuriousTargetLost, invalidScrollPosted, doubleAccept, discardDuringAccept>>

ChooseTarget(autoOn) ==
    /\ state = "selecting"
    /\ autoOn \in BOOLEAN
    /\ state' = "armed"
    /\ autoScrollEnabled' = autoOn
    /\ UNCHANGED <<pauseReason, failureReason, pauseEpoch, autoStepInFlight, stepStartedEpoch, accepting, appendInFlight, pendingFinish, screenLocked, sleeping, acceptedFrames, previewReady, assemblyFailed, acceptCount, spuriousTargetLost, invalidScrollPosted, doubleAccept, discardDuringAccept>>

Start ==
    /\ state = "armed"
    /\ state' = "collecting"
    /\ UNCHANGED <<pauseReason, failureReason, pauseEpoch, autoStepInFlight, stepStartedEpoch, accepting, appendInFlight, pendingFinish, autoScrollEnabled, screenLocked, sleeping, acceptedFrames, previewReady, assemblyFailed, acceptCount, spuriousTargetLost, invalidScrollPosted, doubleAccept, discardDuringAccept>>

DisableAutoScroll ==
    /\ autoScrollEnabled = TRUE
    /\ autoScrollEnabled' = FALSE
    /\ UNCHANGED <<state, pauseReason, failureReason, pauseEpoch, autoStepInFlight, stepStartedEpoch, accepting, appendInFlight, pendingFinish, screenLocked, sleeping, acceptedFrames, previewReady, assemblyFailed, acceptCount, spuriousTargetLost, invalidScrollPosted, doubleAccept, discardDuringAccept>>

FrameArrives ==
    /\ state = "collecting"
    /\ ~appendInFlight
    /\ pendingFinish = "none"
    /\ appendInFlight' = TRUE
    /\ UNCHANGED <<state, pauseReason, failureReason, pauseEpoch, autoStepInFlight, stepStartedEpoch, accepting, pendingFinish, autoScrollEnabled, screenLocked, sleeping, acceptedFrames, previewReady, assemblyFailed, acceptCount, spuriousTargetLost, invalidScrollPosted, doubleAccept, discardDuringAccept>>

FinishAppendAccepted ==
    /\ appendInFlight
    /\ appendInFlight' = FALSE
    /\ LET nextFrames == IF acceptedFrames < 2 THEN acceptedFrames + 1 ELSE 2 IN
       /\ acceptedFrames' = nextFrames
       /\ IF pendingFinish /= "none"
          THEN /\ pendingFinish' = "none"
               /\ pauseReason' = "none"
               /\ state' = "reviewing"
               /\ failureReason' = "none"
          ELSE UNCHANGED <<state, pauseReason, failureReason, pendingFinish>>
    /\ UNCHANGED <<pauseEpoch, autoStepInFlight, stepStartedEpoch, accepting, autoScrollEnabled, screenLocked, sleeping, previewReady, assemblyFailed, acceptCount, spuriousTargetLost, invalidScrollPosted, doubleAccept, discardDuringAccept>>

FinishAppendAmbiguous ==
    /\ appendInFlight
    /\ appendInFlight' = FALSE
    /\ IF pendingFinish /= "none"
       THEN CompleteFinish(pendingFinish)
       ELSE IF state = "collecting"
            THEN /\ state' = "paused"
                 /\ pauseReason' = "ambiguousMatch"
                 /\ UNCHANGED <<failureReason, pendingFinish>>
            ELSE UNCHANGED <<state, pauseReason, failureReason, pendingFinish>>
    /\ UNCHANGED <<pauseEpoch, autoStepInFlight, stepStartedEpoch, accepting, autoScrollEnabled, screenLocked, sleeping, acceptedFrames, previewReady, assemblyFailed, acceptCount, spuriousTargetLost, invalidScrollPosted, doubleAccept, discardDuringAccept>>

FinishAppendLimit ==
    /\ appendInFlight
    /\ appendInFlight' = FALSE
    /\ IF pendingFinish /= "none"
       THEN CompleteFinish(pendingFinish)
       ELSE IF state = "collecting"
            THEN CompleteFinish("limit")
            ELSE UNCHANGED <<state, pauseReason, failureReason, pendingFinish>>
    /\ UNCHANGED <<pauseEpoch, autoStepInFlight, stepStartedEpoch, accepting, autoScrollEnabled, screenLocked, sleeping, acceptedFrames, previewReady, assemblyFailed, acceptCount, spuriousTargetLost, invalidScrollPosted, doubleAccept, discardDuringAccept>>

StartAutoStep ==
    /\ state = "collecting"
    /\ pendingFinish = "none"
    /\ ~autoStepInFlight
    /\ autoScrollEnabled
    /\ ~screenLocked
    /\ ~sleeping
    /\ autoStepInFlight' = TRUE
    /\ stepStartedEpoch' = pauseEpoch
    /\ invalidScrollPosted' = invalidScrollPosted \/ (~autoScrollEnabled \/ state /= "collecting" \/ screenLocked \/ sleeping)
    /\ UNCHANGED <<state, pauseReason, failureReason, pauseEpoch, accepting, appendInFlight, pendingFinish, autoScrollEnabled, screenLocked, sleeping, acceptedFrames, previewReady, assemblyFailed, acceptCount, spuriousTargetLost, doubleAccept, discardDuringAccept>>

FinishAutoStep(outcome) ==
    /\ autoStepInFlight
    /\ outcome \in {"scrolled", "reachedEnd", "targetLost"}
    /\ autoStepInFlight' = FALSE
    /\ IF state /= "collecting" \/ pendingFinish /= "none" \/ ~autoScrollEnabled
       THEN UNCHANGED <<state, pauseReason, failureReason, pendingFinish, appendInFlight, spuriousTargetLost>>
       ELSE IF pauseEpoch /= stepStartedEpoch
            THEN \* Pause/Resume raced with pre-pause step: ignore targetLost, never spuriously fail.
                 /\ spuriousTargetLost' = spuriousTargetLost
                 /\ UNCHANGED <<state, pauseReason, failureReason, pendingFinish, appendInFlight>>
            ELSE IF outcome = "reachedEnd"
                 THEN /\ spuriousTargetLost' = spuriousTargetLost
                      /\ IF appendInFlight
                         THEN /\ pendingFinish' = "stop"
                              /\ UNCHANGED <<state, pauseReason, failureReason, appendInFlight>>
                         ELSE /\ CompleteFinish("stop")
                              /\ UNCHANGED appendInFlight
                 ELSE IF outcome = "targetLost"
                      THEN /\ state' = "failed"
                           /\ failureReason' = "targetLost"
                           /\ pauseReason' = "none"
                           /\ pendingFinish' = "none"
                           /\ appendInFlight' = FALSE
                           /\ spuriousTargetLost' = spuriousTargetLost
                      ELSE UNCHANGED <<state, pauseReason, failureReason, pendingFinish, appendInFlight, spuriousTargetLost>>
    /\ UNCHANGED <<pauseEpoch, stepStartedEpoch, accepting, autoScrollEnabled, screenLocked, sleeping, acceptedFrames, previewReady, assemblyFailed, acceptCount, invalidScrollPosted, doubleAccept, discardDuringAccept>>

Pause ==
    /\ state = "collecting"
    /\ pendingFinish = "none"
    /\ pauseEpoch < MaxEpoch
    /\ pauseEpoch' = pauseEpoch + 1
    /\ state' = "paused"
    /\ pauseReason' = "userPaused"
    /\ UNCHANGED <<failureReason, autoStepInFlight, stepStartedEpoch, accepting, appendInFlight, pendingFinish, autoScrollEnabled, screenLocked, sleeping, acceptedFrames, previewReady, assemblyFailed, acceptCount, spuriousTargetLost, invalidScrollPosted, doubleAccept, discardDuringAccept>>

Resume ==
    /\ state = "paused"
    /\ pendingFinish = "none"
    /\ pauseEpoch < MaxEpoch
    /\ pauseEpoch' = pauseEpoch + 1
    /\ state' = "collecting"
    /\ pauseReason' = "none"
    /\ UNCHANGED <<failureReason, autoStepInFlight, stepStartedEpoch, accepting, appendInFlight, pendingFinish, autoScrollEnabled, screenLocked, sleeping, acceptedFrames, previewReady, assemblyFailed, acceptCount, spuriousTargetLost, invalidScrollPosted, doubleAccept, discardDuringAccept>>

Stop ==
    /\ state \in StreamStates
    /\ pendingFinish = "none"
    /\ IF appendInFlight
       THEN /\ pendingFinish' = "stop"
            /\ UNCHANGED <<state, pauseReason, failureReason>>
       ELSE CompleteFinish("stop")
    /\ UNCHANGED <<pauseEpoch, autoStepInFlight, stepStartedEpoch, accepting, appendInFlight, autoScrollEnabled, screenLocked, sleeping, acceptedFrames, previewReady, assemblyFailed, acceptCount, spuriousTargetLost, invalidScrollPosted, doubleAccept, discardDuringAccept>>

ScreenLock ==
    /\ ~screenLocked
    /\ screenLocked' = TRUE
    /\ IF state \in InterruptibleStates
       THEN /\ state' = "failed"
            /\ failureReason' = "screenLocked"
            /\ pauseReason' = "none"
            /\ pendingFinish' = "none"
            /\ appendInFlight' = FALSE
       ELSE UNCHANGED <<state, pauseReason, failureReason, pendingFinish, appendInFlight>>
    /\ UNCHANGED <<pauseEpoch, autoStepInFlight, stepStartedEpoch, accepting, autoScrollEnabled, sleeping, acceptedFrames, previewReady, assemblyFailed, acceptCount, spuriousTargetLost, invalidScrollPosted, doubleAccept, discardDuringAccept>>

Sleep ==
    /\ ~sleeping
    /\ sleeping' = TRUE
    /\ IF state \in InterruptibleStates
       THEN /\ state' = "canceled"
            /\ pauseReason' = "none"
            /\ failureReason' = "none"
            /\ pendingFinish' = "none"
            /\ appendInFlight' = FALSE
       ELSE UNCHANGED <<state, pauseReason, failureReason, pendingFinish, appendInFlight>>
    /\ UNCHANGED <<pauseEpoch, autoStepInFlight, stepStartedEpoch, accepting, autoScrollEnabled, screenLocked, acceptedFrames, previewReady, assemblyFailed, acceptCount, spuriousTargetLost, invalidScrollPosted, doubleAccept, discardDuringAccept>>

WakeUnlock ==
    /\ (screenLocked \/ sleeping)
    /\ state \notin InterruptibleStates
    /\ screenLocked' = FALSE
    /\ sleeping' = FALSE
    /\ UNCHANGED <<state, pauseReason, failureReason, pauseEpoch, autoStepInFlight, stepStartedEpoch, accepting, appendInFlight, pendingFinish, autoScrollEnabled, acceptedFrames, previewReady, assemblyFailed, acceptCount, spuriousTargetLost, invalidScrollPosted, doubleAccept, discardDuringAccept>>

PreviewReady ==
    /\ state = "reviewing"
    /\ ~previewReady
    /\ ~assemblyFailed
    /\ previewReady' = TRUE
    /\ UNCHANGED <<state, pauseReason, failureReason, pauseEpoch, autoStepInFlight, stepStartedEpoch, accepting, appendInFlight, pendingFinish, autoScrollEnabled, screenLocked, sleeping, acceptedFrames, assemblyFailed, acceptCount, spuriousTargetLost, invalidScrollPosted, doubleAccept, discardDuringAccept>>

StartAccept ==
    /\ state = "reviewing"
    /\ previewReady
    /\ ~accepting
    /\ ~assemblyFailed
    /\ accepting' = TRUE
    /\ doubleAccept' = doubleAccept \/ (acceptCount > 0)
    /\ UNCHANGED <<state, pauseReason, failureReason, pauseEpoch, autoStepInFlight, stepStartedEpoch, appendInFlight, pendingFinish, autoScrollEnabled, screenLocked, sleeping, acceptedFrames, previewReady, assemblyFailed, acceptCount, spuriousTargetLost, invalidScrollPosted, discardDuringAccept>>

FinishAccept(ok) ==
    /\ accepting
    /\ ok \in BOOLEAN
    /\ accepting' = FALSE
    /\ IF state = "reviewing"
       THEN IF ok
            THEN /\ state' = "accepted"
                 /\ acceptCount' = IF acceptCount < 2 THEN acceptCount + 1 ELSE 2
                 /\ previewReady' = FALSE
                 /\ UNCHANGED assemblyFailed
            ELSE /\ assemblyFailed' = TRUE
                 /\ UNCHANGED <<state, acceptCount, previewReady>>
       ELSE UNCHANGED <<state, acceptCount, previewReady, assemblyFailed>>
    /\ UNCHANGED <<pauseReason, failureReason, pauseEpoch, autoStepInFlight, stepStartedEpoch, appendInFlight, pendingFinish, autoScrollEnabled, screenLocked, sleeping, acceptedFrames, spuriousTargetLost, invalidScrollPosted, doubleAccept, discardDuringAccept>>

Discard ==
    /\ state \in ActiveStates
    /\ ~accepting
    /\ state' = "canceled"
    /\ pauseReason' = "none"
    /\ failureReason' = "none"
    /\ pendingFinish' = "none"
    /\ appendInFlight' = FALSE
    /\ previewReady' = FALSE
    /\ discardDuringAccept' = discardDuringAccept \/ accepting
    /\ UNCHANGED <<pauseEpoch, autoStepInFlight, stepStartedEpoch, accepting, autoScrollEnabled, screenLocked, sleeping, acceptedFrames, assemblyFailed, acceptCount, spuriousTargetLost, invalidScrollPosted, doubleAccept>>

Reset ==
    /\ state \in TerminalStates
    /\ ~accepting
    /\ ~autoStepInFlight
    /\ state' = "idle"
    /\ pauseReason' = "none"
    /\ failureReason' = "none"
    /\ pauseEpoch' = 0
    /\ acceptedFrames' = 0
    /\ previewReady' = FALSE
    /\ assemblyFailed' = FALSE
    /\ acceptCount' = 0
    /\ UNCHANGED <<autoStepInFlight, stepStartedEpoch, accepting, appendInFlight, pendingFinish, autoScrollEnabled, screenLocked, sleeping, spuriousTargetLost, invalidScrollPosted, doubleAccept, discardDuringAccept>>

Next ==
    \/ Begin
    \/ \E a \in BOOLEAN : ChooseTarget(a)
    \/ Start
    \/ DisableAutoScroll
    \/ FrameArrives
    \/ FinishAppendAccepted
    \/ FinishAppendAmbiguous
    \/ FinishAppendLimit
    \/ StartAutoStep
    \/ \E o \in {"scrolled", "reachedEnd", "targetLost"} : FinishAutoStep(o)
    \/ Pause
    \/ Resume
    \/ Stop
    \/ ScreenLock
    \/ Sleep
    \/ WakeUnlock
    \/ PreviewReady
    \/ StartAccept
    \/ \E ok \in BOOLEAN : FinishAccept(ok)
    \/ Discard
    \/ Reset

\* Safety invariants
NoScrollPostedInvalidly == ~invalidScrollPosted
NoDoubleAccept == ~doubleAccept /\ acceptCount <= 1
NoDiscardWhileAccepting == ~discardDuringAccept
PauseResumeNeverSpuriousTargetLost == ~spuriousTargetLost
PendingFinishImpliesAppending == (pendingFinish /= "none") => appendInFlight
ReviewAndTerminalClean ==
    (state \in {"reviewing", "accepted", "canceled", "failed"}) => (~appendInFlight /\ pendingFinish = "none")
ReviewRequiresFrames ==
    (state = "reviewing") => (acceptedFrames > 0)

\* Liveness
Fairness ==
    /\ WF_vars(FinishAppendAccepted \/ FinishAppendAmbiguous \/ FinishAppendLimit)
    /\ WF_vars(FinishAutoStep("scrolled") \/ FinishAutoStep("reachedEnd") \/ FinishAutoStep("targetLost"))
    /\ WF_vars(FinishAccept(TRUE) \/ FinishAccept(FALSE))

Spec == Init /\ [][Next]_vars /\ Fairness

PendingFinishResolves ==
    (pendingFinish /= "none") ~> (pendingFinish = "none")

AcceptEventuallySettles ==
    accepting ~> ~accepting

====
