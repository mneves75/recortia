---- MODULE ClosedCaptureSlot ----
EXTENDS Naturals

CONSTANTS MaxDocId, MaxGen, MaxTime, Lifetime

VARIABLES
    slotOccupied,
    slotDoc,
    slotGen,
    slotDeadline,
    nextGen,
    now,
    timerArmed,
    timerGen,
    assetState,
    reopenedExpired,
    reopenedUnkept

vars == <<
    slotOccupied,
    slotDoc,
    slotGen,
    slotDeadline,
    nextGen,
    now,
    timerArmed,
    timerGen,
    assetState,
    reopenedExpired,
    reopenedUnkept
>>

Docs == 1..MaxDocId

Init ==
    /\ slotOccupied = FALSE
    /\ slotDoc = 0
    /\ slotGen = 0
    /\ slotDeadline = 0
    /\ nextGen = 0
    /\ now = 0
    /\ timerArmed = FALSE
    /\ timerGen = 0
    /\ assetState = [d \in Docs |-> "editor"]
    /\ reopenedExpired = FALSE
    /\ reopenedUnkept = FALSE

TypeOK ==
    /\ slotOccupied \in BOOLEAN
    /\ slotDoc \in 0..MaxDocId
    /\ slotGen \in 0..MaxGen
    /\ slotDeadline \in 0..(MaxTime + Lifetime)
    /\ nextGen \in 0..MaxGen
    /\ now \in 0..MaxTime
    /\ timerArmed \in BOOLEAN
    /\ timerGen \in 0..MaxGen
    /\ assetState \in [Docs -> {"editor", "slot", "reopened", "released"}]
    /\ reopenedExpired \in BOOLEAN
    /\ reopenedUnkept \in BOOLEAN

\* Close an editor with document `doc`. If `keeps` is FALSE (masking pending/failed), the
\* previous kept document is still cleared & released and the slot remains empty.
Close(doc, keeps) ==
    /\ doc \in Docs
    /\ assetState[doc] = "editor"
    /\ keeps \in BOOLEAN
    /\ IF keeps
       THEN /\ nextGen < MaxGen
            /\ nextGen' = nextGen + 1
            /\ slotOccupied' = TRUE
            /\ slotDoc' = doc
            /\ slotGen' = nextGen + 1
            /\ slotDeadline' = now + Lifetime
            /\ timerArmed' = TRUE
            /\ timerGen' = nextGen + 1
            /\ assetState' = [d \in Docs |->
                IF d = doc THEN "slot"
                ELSE IF slotOccupied /\ d = slotDoc THEN "released"
                ELSE assetState[d]]
       ELSE /\ slotOccupied' = FALSE
            /\ slotDoc' = 0
            /\ slotGen' = 0
            /\ slotDeadline' = 0
            /\ timerArmed' = FALSE
            /\ timerGen' = 0
            /\ nextGen' = nextGen
            /\ assetState' = [d \in Docs |->
                IF d = doc \/ (slotOccupied /\ d = slotDoc) THEN "released"
                ELSE assetState[d]]
    /\ UNCHANGED <<now, reopenedExpired, reopenedUnkept>>

\* Take the kept document for Reopen Closed Capture; checks monotonic deadline even if timer ran late.
Take ==
    /\ slotOccupied
    /\ IF now >= slotDeadline
       THEN /\ slotOccupied' = FALSE
            /\ slotDoc' = 0
            /\ slotGen' = 0
            /\ slotDeadline' = 0
            /\ timerArmed' = FALSE
            /\ timerGen' = 0
            /\ assetState' = [assetState EXCEPT ![slotDoc] = "released"]
            /\ UNCHANGED reopenedExpired
       ELSE /\ slotOccupied' = FALSE
            /\ slotDoc' = 0
            /\ slotGen' = 0
            /\ slotDeadline' = 0
            /\ timerArmed' = FALSE
            /\ timerGen' = 0
            /\ assetState' = [assetState EXCEPT ![slotDoc] = "reopened"]
            /\ reopenedExpired' = reopenedExpired \/ (now >= slotDeadline)
    /\ UNCHANGED <<nextGen, now, reopenedUnkept>>

\* Expiry task wakes up on or after deadline, or after replacement (stale generation).
TimerWakeup ==
    /\ timerArmed
    /\ IF slotOccupied /\ slotGen = timerGen
       THEN /\ now >= slotDeadline
            /\ slotOccupied' = FALSE
            /\ slotDoc' = 0
            /\ slotGen' = 0
            /\ slotDeadline' = 0
            /\ timerArmed' = FALSE
            /\ timerGen' = 0
            /\ assetState' = [assetState EXCEPT ![slotDoc] = "released"]
       ELSE \* Stale generation or already empty: disarm without touching current slot.
            /\ timerArmed' = FALSE
            /\ timerGen' = 0
            /\ UNCHANGED <<slotOccupied, slotDoc, slotGen, slotDeadline, assetState>>
    /\ UNCHANGED <<nextGen, now, reopenedExpired, reopenedUnkept>>

\* Spurious early timer wakeup before deadline: re-sleeps without releasing anything.
EarlyTimerWakeup ==
    /\ timerArmed
    /\ slotOccupied
    /\ slotGen = timerGen
    /\ now < slotDeadline
    /\ UNCHANGED vars

\* Explicit clear (e.g., applicationWillTerminate).
Clear ==
    /\ slotOccupied
    /\ slotOccupied' = FALSE
    /\ slotDoc' = 0
    /\ slotGen' = 0
    /\ slotDeadline' = 0
    /\ timerArmed' = FALSE
    /\ timerGen' = 0
    /\ assetState' = [assetState EXCEPT ![slotDoc] = "released"]
    /\ UNCHANGED <<nextGen, now, reopenedExpired, reopenedUnkept>>

\* Monotonic clock ticks forward.
AdvanceClock ==
    /\ now < MaxTime
    /\ now' = now + 1
    /\ UNCHANGED <<slotOccupied, slotDoc, slotGen, slotDeadline, nextGen, timerArmed, timerGen, assetState, reopenedExpired, reopenedUnkept>>

\* Clean terminal quiescence at the bounded model horizon once slot & timer are idle.
TerminalQuiescence ==
    /\ ~slotOccupied
    /\ ~timerArmed
    /\ (\A d \in Docs : assetState[d] \in {"released", "reopened"}) \/ now = MaxTime
    /\ UNCHANGED vars

Next ==
    \/ \E d \in Docs, k \in BOOLEAN : Close(d, k)
    \/ Take
    \/ TimerWakeup
    \/ EarlyTimerWakeup
    \/ Clear
    \/ AdvanceClock
    \/ TerminalQuiescence

\* Safety Invariants
NoExpiredReopen ==
    ~reopenedExpired

NoUnkeptReopen ==
    ~reopenedUnkept

SingleSlotAssetOwnership ==
    /\ (slotOccupied => (slotDoc \in Docs /\ assetState[slotDoc] = "slot"))
    /\ (~slotOccupied => (slotDoc = 0 /\ \A d \in Docs : assetState[d] /= "slot"))
    /\ (\A d1, d2 \in Docs : (assetState[d1] = "slot" /\ assetState[d2] = "slot") => d1 = d2)

EarlyWakeupNeverExpiresBeforeDeadline ==
    (slotOccupied /\ now < slotDeadline) => (assetState[slotDoc] = "slot")

\* Liveness: once past deadline with armed timer, that slot generation eventually clears or is replaced.
Fairness ==
    /\ WF_vars(TimerWakeup)

Spec == Init /\ [][Next]_vars /\ Fairness

ExpiredSlotEventuallyCleared ==
    \A g \in 1..MaxGen :
        (slotOccupied /\ slotGen = g /\ now >= slotDeadline /\ timerArmed) ~> (~slotOccupied \/ slotGen /= g)

====
