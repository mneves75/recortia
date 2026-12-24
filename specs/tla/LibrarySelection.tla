---- MODULE LibrarySelection ----
\* The rows of the Library window: which exist, which the search shows, which are selected, and
\* which ones an action applies to (LibraryModel, ADR-015).

\* Defects that shipped or nearly did. The configuration plants none; verify-tla.py plants each one.
\* BUG reloadKeepsSelection breaks CurrentRows
\* BUG filterKeepsTargets breaks ExactTargets
CONSTANTS Rows, Bugs

VARIABLES live, visible, selected, targets
vars == <<live, visible, selected, targets>>

Init == live = {} /\ visible = {} /\ selected = {} /\ targets = {}

\* Rows are identities, so replacing a file changes its element.
Reload(next, shown, switched) ==
    /\ live' = next
    /\ visible' = IF switched THEN next ELSE shown
    /\ selected' = IF switched THEN {} ELSE IF "reloadKeepsSelection" \in Bugs THEN selected ELSE selected \cap next
    /\ targets' = visible' \cap selected'
Filter(shown) ==
    /\ visible' = shown
    /\ targets' = IF "filterKeepsTargets" \in Bugs THEN targets ELSE shown \cap selected
    /\ UNCHANGED <<live, selected>>
Select(ids) ==
    /\ selected' = ids
    /\ targets' = visible \cap ids
    /\ UNCHANGED <<live, visible>>

Next ==
    \/ \E shown \in SUBSET live : Filter(shown)
    \/ \E ids \in SUBSET live : Select(ids)
    \/ \E next \in SUBSET Rows :
        \/ Reload(next, next, TRUE)
        \/ \E shown \in SUBSET next : Reload(next, shown, FALSE)
Spec == Init /\ [][Next]_vars

CurrentRows == visible \subseteq live /\ selected \subseteq live
ExactTargets == targets = (selected \cap visible)
====
