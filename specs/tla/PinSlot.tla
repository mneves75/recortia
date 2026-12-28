---- MODULE PinSlot ----
EXTENDS Naturals, FiniteSets

CONSTANTS Capacity, PixelBudget, MaxGeneration

Workers == {"first", "second"}
PinIDs == 1..3
Generations == 0..MaxGeneration
NoReservation == MaxGeneration + 1
NoTicket == <<0, 0>>
Sources == <<"capture", "capture", "other">>
Epochs == <<0, 1, 0>>

VARIABLES live, onTop, clickThrough, reservations, generation, nextID,
          reopenTicket, reopenCanceled, reopenOutcome

vars == <<live, onTop, clickThrough, reservations, generation, nextID,
          reopenTicket, reopenCanceled, reopenOutcome>>

Init ==
    /\ live = {}
    /\ onTop = {}
    /\ clickThrough = {}
    /\ reservations = [w \in Workers |-> NoReservation]
    /\ generation = 0
    /\ nextID = 1
    /\ reopenTicket = NoTicket
    /\ reopenCanceled = FALSE
    /\ reopenOutcome = "none"

TypeOK ==
    /\ nextID \in 1..4
    /\ live \subseteq 1..(nextID - 1)
    /\ onTop \subseteq live
    /\ clickThrough \subseteq live
    /\ generation \in Generations
    /\ reservations \in [Workers -> 0..NoReservation]
    /\ reopenTicket \in (1..(nextID - 1)) \X Generations \cup {NoTicket}
    /\ reopenCanceled \in BOOLEAN
    /\ reopenOutcome \in {"none", "opened", "released", "registrationFailed"}

Pending == {w \in Workers : reservations[w] # NoReservation}
HasFreeSlot == Cardinality(live) + Cardinality(Pending) < Capacity

\* The three fixtures cost 1, 2 and 2 units respectively.
Pixels(pins) == Cardinality(pins) + Cardinality(pins \cap {2, 3})
CanRetain ==
    /\ nextID \in PinIDs
    /\ Cardinality(live) < Capacity
    /\ Pixels(live \cup {nextID}) <= PixelBudget

Retain ==
    /\ live' = live \cup {nextID}
    /\ nextID' = nextID + 1

Reserve(w) ==
    /\ w \notin Pending
    /\ HasFreeSlot
    /\ reservations' = [reservations EXCEPT ![w] = generation]
    /\ UNCHANGED <<live, onTop, clickThrough, generation, nextID,
                   reopenTicket, reopenCanceled, reopenOutcome>>

\* One MainActor turn checks freshness, inserts if possible and runs the deferred release.
FinishRender(w, imageUsable) ==
    /\ w \in Pending
    /\ reservations' = [reservations EXCEPT ![w] = NoReservation]
    /\ IF imageUsable /\ reservations[w] = generation /\ CanRetain
       THEN Retain ELSE UNCHANGED <<live, nextID>>
    /\ UNCHANGED <<onTop, clickThrough, generation, reopenTicket, reopenCanceled, reopenOutcome>>

AddSanitized ==
    /\ HasFreeSlot
    /\ CanRetain
    /\ Retain
    /\ UNCHANGED <<onTop, clickThrough, reservations, generation,
                   reopenTicket, reopenCanceled, reopenOutcome>>

RemovePins(removed) ==
    /\ live' = live \ removed
    /\ onTop' = onTop \ removed
    /\ clickThrough' = clickThrough \ removed

CloseOrInvalidate(removed) ==
    /\ RemovePins(removed)
    /\ UNCHANGED <<reservations, generation, nextID, reopenTicket, reopenCanceled, reopenOutcome>>

CloseAll ==
    /\ generation < MaxGeneration
    /\ generation' = generation + 1
    /\ RemovePins(live)
    /\ UNCHANGED <<reservations, nextID, reopenTicket, reopenCanceled, reopenOutcome>>

BeginReopen(p) ==
    /\ reopenTicket = NoTicket
    /\ p \in live
    /\ reopenTicket' = <<p, generation>>
    /\ reopenCanceled' = FALSE
    /\ reopenOutcome' = "none"
    /\ UNCHANGED <<live, onTop, clickThrough, reservations, generation, nextID>>

CancelReopen ==
    /\ reopenTicket # NoTicket
    /\ reopenCanceled' = TRUE
    /\ UNCHANGED <<live, onTop, clickThrough, reservations, generation, nextID,
                   reopenTicket, reopenOutcome>>

FinishReopen(registered) ==
    /\ reopenTicket # NoTicket
    /\ reopenTicket' = NoTicket
    /\ reopenCanceled' = FALSE
    /\ reopenOutcome' =
        IF ~registered THEN "registrationFailed"
        ELSE IF ~reopenCanceled /\ reopenTicket[1] \in live /\ reopenTicket[2] = generation
        THEN "opened" ELSE "released"
    /\ UNCHANGED <<live, onTop, clickThrough, reservations, generation, nextID>>

SetOnTop(p, enabled) ==
    /\ onTop' = IF enabled THEN onTop \cup {p} ELSE onTop \ {p}
    /\ clickThrough' = IF enabled THEN clickThrough ELSE clickThrough \ {p}
    /\ UNCHANGED <<live, reservations, generation, nextID, reopenTicket, reopenCanceled, reopenOutcome>>

SetClickThrough(p, enabled) ==
    /\ clickThrough' = IF enabled /\ p \in onTop THEN clickThrough \cup {p} ELSE clickThrough \ {p}
    /\ UNCHANGED <<live, onTop, reservations, generation, nextID,
                   reopenTicket, reopenCanceled, reopenOutcome>>

UnlockAll ==
    /\ clickThrough' = {}
    /\ UNCHANGED <<live, onTop, reservations, generation, nextID,
                   reopenTicket, reopenCanceled, reopenOutcome>>

Next ==
    \/ \E w \in Workers : Reserve(w)
    \/ \E w \in Workers, usable \in BOOLEAN : FinishRender(w, usable)
    \/ AddSanitized
    \/ \E p \in live : CloseOrInvalidate({p})
    \/ \E source \in {"capture", "other"}, epoch \in 1..2 :
           CloseOrInvalidate({p \in live : Sources[p] = source /\ Epochs[p] < epoch})
    \/ CloseAll
    \/ \E p \in live : BeginReopen(p)
    \/ CancelReopen
    \/ \E registered \in BOOLEAN : FinishReopen(registered)
    \/ \E p \in live, enabled \in BOOLEAN : SetOnTop(p, enabled) \/ SetClickThrough(p, enabled)
    \/ UnlockAll

Spec == Init /\ [][Next]_vars

SlotLimit == Cardinality(live) + Cardinality(Pending) <= Capacity
RetainedPixelLimit == Pixels(live) <= PixelBudget
ClickThroughRequiresOnTop == clickThrough \subseteq onTop

CloseAllKeepsReservations == [][(generation' # generation) => reservations' = reservations]_vars

OnlyCurrentRenderCommits ==
    [][\A w \in Pending :
        (reservations'[w] = NoReservation /\ live' \ live # {}) => reservations[w] = generation]_vars

RegistrationResolvesWithCurrentTicket ==
    [][(reopenTicket # NoTicket /\ reopenTicket' = NoTicket /\ reopenOutcome' # "registrationFailed") =>
       IF ~reopenCanceled /\ reopenTicket[1] \in live /\ reopenTicket[2] = generation
       THEN reopenOutcome' = "opened" ELSE reopenOutcome' = "released"]_vars

====
