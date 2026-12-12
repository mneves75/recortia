---- MODULE LibraryThumbnail ----
EXTENDS FiniteSets, Naturals

CONSTANTS Rows, Limit
VARIABLES live, pending, ready
vars == <<live, pending, ready>>

\* Each identity belongs to one file incarnation. A replaced ID never becomes live again.
\* Pending includes cancelled decodes that can still complete off the main actor.
Init == live = Rows /\ pending = {} /\ ready = {}

Request(id) ==
    /\ id \in live
    /\ id \notin ready
    /\ pending' = pending \cup {id}
    /\ UNCHANGED <<live, ready>>

Retire(id) ==
    /\ id \in live
    /\ live' = live \ {id}
    /\ ready' = ready \ {id}
    /\ UNCHANGED pending

Complete(id, ok) ==
    /\ id \in pending
    /\ pending' = pending \ {id}
    /\ UNCHANGED live
    /\ IF ok /\ id \in live
       THEN IF Cardinality(ready) < Limit
            THEN ready' = ready \cup {id}
            ELSE \E victim \in ready : ready' = (ready \ {victim}) \cup {id}
       ELSE UNCHANGED ready

Next ==
    \/ \E id \in Rows : Request(id) \/ Retire(id) \/ (\E ok \in BOOLEAN : Complete(id, ok))
    \/ UNCHANGED vars

Spec == Init /\ [][Next]_vars
OnlyCurrent == ready \subseteq live
OnePhase == ready \cap pending = {}
Bounded == Cardinality(ready) <= Limit
====
