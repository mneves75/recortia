---- MODULE LibraryThumbnail ----
\* The Library's thumbnails (LibraryModel, ADR-015). Decoding leaves the main actor, so a picture can
\* arrive after its row is gone.
\*
\* A row is one file at one time: a file that takes its name is another row, and a row that is gone
\* never comes back.
EXTENDS FiniteSets, Naturals

\* Defects that shipped or nearly did. The configuration plants none; verify-tla.py plants each one.
\* BUG lateDecodeAccepted breaks OnlyCurrent
\* BUG readyRowDecodesAgain breaks OnePhase
\* BUG nothingLeavesTheCache breaks Bounded
CONSTANTS Rows, Limit, Bugs

VARIABLES
    live,     \* the rows of the latest scan
    pending,  \* decodes that run, also for rows that are gone
    ready     \* pictures in memory
vars == <<live, pending, ready>>

Init == live = Rows /\ pending = {} /\ ready = {}

Request(id) ==
    /\ id \in live /\ (id \notin ready \/ "readyRowDecodesAgain" \in Bugs)
    /\ pending' = pending \cup {id}
    /\ UNCHANGED <<live, ready>>
Retire(id) ==
    /\ id \in live
    /\ live' = live \ {id} /\ ready' = ready \ {id}
    /\ UNCHANGED pending
Complete(id, ok) ==
    /\ id \in pending
    /\ pending' = pending \ {id}
    /\ IF ok /\ (id \in live \/ "lateDecodeAccepted" \in Bugs)
       THEN IF Cardinality(ready) < Limit \/ "nothingLeavesTheCache" \in Bugs
            THEN ready' = ready \cup {id}
            ELSE \E victim \in ready : ready' = (ready \ {victim}) \cup {id}
       ELSE UNCHANGED ready
    /\ UNCHANGED live

Again ==
    /\ live = {} /\ pending = {}
    /\ live' = Rows /\ pending' = {} /\ ready' = {}

Next ==
    \/ \E id \in Rows : Request(id) \/ Retire(id) \/ (\E ok \in BOOLEAN : Complete(id, ok))
    \/ Again
    \/ UNCHANGED vars
Spec == Init /\ [][Next]_vars

OnlyCurrent == ready \subseteq live
OnePhase == ready \cap pending = {}
Bounded == Cardinality(ready) <= Limit
====
