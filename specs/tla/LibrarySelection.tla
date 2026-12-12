---- MODULE LibrarySelection ----
EXTENDS FiniteSets
CONSTANT Rows
VARIABLES live, visible, selected, targets
vars == <<live, visible, selected, targets>>

Init == live = {} /\ visible = {} /\ selected = {} /\ targets = {}

\* Rows are identities, so replacing a file changes its element.
Reload(next, shown, switched) ==
    /\ live' = next
    /\ visible' = IF switched THEN next ELSE shown
    /\ selected' = IF switched THEN {} ELSE selected \cap next
    /\ targets' = visible' \cap selected'

Filter(shown) ==
    /\ UNCHANGED <<live, selected>>
    /\ visible' = shown
    /\ targets' = shown \cap selected

Select(ids) ==
    /\ UNCHANGED <<live, visible>>
    /\ selected' = ids
    /\ targets' = visible \cap ids

Next ==
    \/ \E shown \in SUBSET live : Filter(shown)
    \/ \E ids \in SUBSET live : Select(ids)
    \/ \E next \in SUBSET Rows :
        \/ Reload(next, next, TRUE)
        \/ \E shown \in SUBSET next : Reload(next, shown, FALSE)

Spec == Init /\ [][Next]_vars
CurrentRows == live \subseteq Rows /\ visible \subseteq live /\ selected \subseteq live
ExactTargets == targets = (selected \cap visible)
====
