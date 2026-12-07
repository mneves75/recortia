---- MODULE CaptureFreeze ----
EXTENDS Naturals

CONSTANTS MaxReqId, MaxGen, MaxDispId, MaxTime, Lifetime

VARIABLES
    selecting,
    canFreeze,
    activeReq,
    phase,
    activeGen,
    nextGen,
    freezeReq,
    freezeDisp,
    deadline,
    readInFlight,
    committed,
    now,
    permissionGranted,
    liveDisplay,
    notice,
    staleFrameAccepted,
    expiredFrameCommitted

vars == <<
    selecting,
    canFreeze,
    activeReq,
    phase,
    activeGen,
    nextGen,
    freezeReq,
    freezeDisp,
    deadline,
    readInFlight,
    committed,
    now,
    permissionGranted,
    liveDisplay,
    notice,
    staleFrameAccepted,
    expiredFrameCommitted
>>

Reqs == 1..MaxReqId
Disps == 1..MaxDispId

Init ==
    /\ selecting = TRUE
    /\ canFreeze = TRUE
    /\ activeReq = 1
    /\ phase = "live"
    /\ activeGen = 0
    /\ nextGen = 0
    /\ freezeReq = 0
    /\ freezeDisp = 0
    /\ deadline = 0
    /\ readInFlight = FALSE
    /\ committed = FALSE
    /\ now = 0
    /\ permissionGranted = TRUE
    /\ liveDisplay = 1
    /\ notice = "none"
    /\ staleFrameAccepted = FALSE
    /\ expiredFrameCommitted = FALSE

TypeOK ==
    /\ selecting \in BOOLEAN
    /\ canFreeze \in BOOLEAN
    /\ activeReq \in 0..MaxReqId
    /\ phase \in {"live", "preparing", "frozen"}
    /\ activeGen \in 0..MaxGen
    /\ nextGen \in 0..MaxGen
    /\ freezeReq \in 0..MaxReqId
    /\ freezeDisp \in 0..MaxDispId
    /\ deadline \in 0..(MaxTime + Lifetime)
    /\ readInFlight \in BOOLEAN
    /\ committed \in BOOLEAN
    /\ now \in 0..MaxTime
    /\ permissionGranted \in BOOLEAN
    /\ liveDisplay \in Disps
    /\ notice \in {"none", "freezeBusy", "freezeExpired", "freezeUnavailable"}
    /\ staleFrameAccepted \in BOOLEAN
    /\ expiredFrameCommitted \in BOOLEAN

DiscardActiveVars ==
    /\ phase' = "live"
    /\ activeGen' = 0
    /\ freezeReq' = 0
    /\ freezeDisp' = 0
    /\ deadline' = 0

\* Toggle region freeze on/off.
ToggleFreeze(d) ==
    /\ selecting
    /\ canFreeze
    /\ d \in Disps
    /\ IF phase /= "live"
       THEN /\ DiscardActiveVars
            /\ UNCHANGED <<selecting, canFreeze, activeReq, nextGen, readInFlight, committed, now, permissionGranted, liveDisplay, notice, staleFrameAccepted, expiredFrameCommitted>>
       ELSE IF readInFlight
       THEN /\ notice' = "freezeBusy"
            /\ UNCHANGED <<selecting, canFreeze, activeReq, phase, activeGen, nextGen, freezeReq, freezeDisp, deadline, readInFlight, committed, now, permissionGranted, liveDisplay, staleFrameAccepted, expiredFrameCommitted>>
       ELSE IF d /= liveDisplay
       THEN UNCHANGED vars
       ELSE IF ~permissionGranted
       THEN /\ selecting' = FALSE
            /\ canFreeze' = FALSE
            /\ DiscardActiveVars
            /\ committed' = FALSE
            /\ UNCHANGED <<activeReq, nextGen, readInFlight, now, permissionGranted, liveDisplay, notice, staleFrameAccepted, expiredFrameCommitted>>
       ELSE /\ nextGen < MaxGen
            /\ nextGen' = nextGen + 1
            /\ activeGen' = nextGen + 1
            /\ phase' = "preparing"
            /\ freezeReq' = activeReq
            /\ freezeDisp' = d
            /\ deadline' = now + Lifetime
            /\ readInFlight' = TRUE
            /\ notice' = "none"
            /\ UNCHANGED <<selecting, canFreeze, activeReq, committed, now, permissionGranted, liveDisplay, staleFrameAccepted, expiredFrameCommitted>>

\* Async display capture returns (either matching current preparing generation or stale/unwound).
AcquireFrameFinish(ok) ==
    /\ readInFlight
    /\ ok \in BOOLEAN
    /\ readInFlight' = FALSE
    /\ IF phase = "preparing" /\ freezeReq = activeReq /\ activeGen /= 0
       THEN IF ~ok
            THEN /\ DiscardActiveVars
                 /\ notice' = "freezeUnavailable"
                 /\ UNCHANGED <<selecting, canFreeze, activeReq, nextGen, committed, now, permissionGranted, liveDisplay, staleFrameAccepted, expiredFrameCommitted>>
            ELSE IF now >= deadline
            THEN /\ DiscardActiveVars
                 /\ IF permissionGranted /\ freezeDisp = liveDisplay
                    THEN /\ notice' = "freezeExpired"
                         /\ UNCHANGED <<selecting, canFreeze>>
                    ELSE /\ selecting' = FALSE
                         /\ canFreeze' = FALSE
                         /\ UNCHANGED notice
                 /\ UNCHANGED <<activeReq, nextGen, committed, now, permissionGranted, liveDisplay, staleFrameAccepted, expiredFrameCommitted>>
            ELSE IF ~permissionGranted \/ freezeDisp /= liveDisplay
            THEN /\ selecting' = FALSE
                 /\ canFreeze' = FALSE
                 /\ DiscardActiveVars
                 /\ UNCHANGED <<activeReq, nextGen, committed, now, permissionGranted, liveDisplay, notice, staleFrameAccepted, expiredFrameCommitted>>
            ELSE /\ phase' = "frozen"
                 /\ staleFrameAccepted' = staleFrameAccepted \/ (freezeReq /= activeReq \/ now >= deadline)
                 /\ UNCHANGED <<selecting, canFreeze, activeReq, activeGen, nextGen, freezeReq, freezeDisp, deadline, committed, now, permissionGranted, liveDisplay, notice, expiredFrameCommitted>>
       ELSE \* Stale read ignored on unwind.
            UNCHANGED <<selecting, canFreeze, activeReq, phase, activeGen, nextGen, freezeReq, freezeDisp, deadline, committed, now, permissionGranted, liveDisplay, notice, staleFrameAccepted, expiredFrameCommitted>>

\* Expiry check / timer wakeup.
ExpireFreeze ==
    /\ phase /= "live"
    /\ now >= deadline
    /\ DiscardActiveVars
    /\ IF permissionGranted /\ freezeDisp = liveDisplay
       THEN /\ notice' = "freezeExpired"
            /\ UNCHANGED <<selecting, canFreeze>>
       ELSE /\ selecting' = FALSE
            /\ canFreeze' = FALSE
            /\ UNCHANGED notice
    /\ UNCHANGED <<activeReq, nextGen, readInFlight, committed, now, permissionGranted, liveDisplay, staleFrameAccepted, expiredFrameCommitted>>

\* Commit region selection (live or frozen).
CommitRegion(d) ==
    /\ selecting
    /\ d \in Disps
    /\ IF phase /= "live" /\ now >= deadline
       THEN /\ DiscardActiveVars
            /\ notice' = "freezeExpired"
            /\ UNCHANGED <<selecting, canFreeze, activeReq, nextGen, readInFlight, committed, now, permissionGranted, liveDisplay, staleFrameAccepted, expiredFrameCommitted>>
       ELSE IF phase = "preparing"
       THEN UNCHANGED vars
       ELSE IF phase = "frozen"
       THEN IF d /= freezeDisp
            THEN UNCHANGED vars
            ELSE IF ~permissionGranted \/ freezeDisp /= liveDisplay
            THEN /\ selecting' = FALSE
                 /\ canFreeze' = FALSE
                 /\ DiscardActiveVars
                 /\ committed' = FALSE
                 /\ UNCHANGED <<activeReq, nextGen, readInFlight, now, permissionGranted, liveDisplay, notice, staleFrameAccepted, expiredFrameCommitted>>
            ELSE /\ expiredFrameCommitted' = expiredFrameCommitted \/ (now >= deadline)
                 /\ selecting' = FALSE
                 /\ canFreeze' = FALSE
                 /\ DiscardActiveVars
                 /\ committed' = TRUE
                 /\ UNCHANGED <<activeReq, nextGen, readInFlight, now, permissionGranted, liveDisplay, notice, staleFrameAccepted>>
       ELSE /\ selecting' = FALSE
            /\ canFreeze' = FALSE
            /\ committed' = FALSE
            /\ UNCHANGED <<activeReq, phase, activeGen, nextGen, freezeReq, freezeDisp, deadline, readInFlight, now, permissionGranted, liveDisplay, notice, staleFrameAccepted, expiredFrameCommitted>>

\* Replace / start a new capture request while selecting.
ReplaceCapture ==
    /\ activeReq < MaxReqId
    /\ selecting' = TRUE
    /\ canFreeze' = TRUE
    /\ activeReq' = activeReq + 1
    /\ DiscardActiveVars
    /\ committed' = FALSE
    /\ notice' = "none"
    /\ UNCHANGED <<nextGen, readInFlight, now, permissionGranted, liveDisplay, staleFrameAccepted, expiredFrameCommitted>>

\* External display change or permission revocation.
ChangeDisplay(d) ==
    /\ d \in Disps
    /\ d /= liveDisplay
    /\ liveDisplay' = d
    /\ selecting' = FALSE
    /\ canFreeze' = FALSE
    /\ DiscardActiveVars
    /\ committed' = FALSE
    /\ UNCHANGED <<activeReq, nextGen, readInFlight, now, permissionGranted, notice, staleFrameAccepted, expiredFrameCommitted>>

RevokePermission ==
    /\ permissionGranted
    /\ permissionGranted' = FALSE
    /\ selecting' = FALSE
    /\ canFreeze' = FALSE
    /\ DiscardActiveVars
    /\ committed' = FALSE
    /\ UNCHANGED <<activeReq, nextGen, readInFlight, now, liveDisplay, notice, staleFrameAccepted, expiredFrameCommitted>>

AdvanceClock ==
    /\ now < MaxTime
    /\ now' = now + 1
    /\ UNCHANGED <<selecting, canFreeze, activeReq, phase, activeGen, nextGen, freezeReq, freezeDisp, deadline, readInFlight, committed, permissionGranted, liveDisplay, notice, staleFrameAccepted, expiredFrameCommitted>>

TerminalQuiescence ==
    /\ ~readInFlight
    /\ phase = "live"
    /\ (~selecting \/ now = MaxTime)
    /\ UNCHANGED vars

Next ==
    \/ \E d \in Disps : ToggleFreeze(d)
    \/ \E ok \in BOOLEAN : AcquireFrameFinish(ok)
    \/ ExpireFreeze
    \/ \E d \in Disps : CommitRegion(d)
    \/ ReplaceCapture
    \/ \E d \in Disps : ChangeDisplay(d)
    \/ RevokePermission
    \/ AdvanceClock
    \/ TerminalQuiescence

\* Safety Invariants
NoStaleFrameAccepted == ~staleFrameAccepted
NoExpiredFrameCommitted == ~expiredFrameCommitted

LiveMeansClearedState ==
    (phase = "live") => (activeGen = 0 /\ freezeReq = 0 /\ freezeDisp = 0 /\ deadline = 0)

FrozenRequiresValidRequestAndDisplay ==
    (phase = "frozen") => (freezeDisp = liveDisplay /\ permissionGranted /\ freezeReq = activeReq)

Fairness ==
    /\ WF_vars(AcquireFrameFinish(TRUE) \/ AcquireFrameFinish(FALSE))
    /\ WF_vars(ExpireFreeze)

Spec == Init /\ [][Next]_vars /\ Fairness

ReadEventuallyUnwinds ==
    readInFlight ~> ~readInFlight

ExpiredFreezeEventuallyClears ==
    (phase /= "live" /\ now >= deadline) ~> (phase = "live")

====
