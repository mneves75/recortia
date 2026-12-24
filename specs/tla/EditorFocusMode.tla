---- MODULE EditorFocusMode ----
\* Focus Mode hides both side panes of the editor, then brings back the ones it hid (FR-02). The person
\* can also show or hide one pane with its command or its divider.

\* BUG nothingToBringBack breaks FocusAlwaysChanges
CONSTANT Bugs

Panes == [sidebar : BOOLEAN, inspector : BOOLEAN]
Hidden == [sidebar |-> FALSE, inspector |-> FALSE]
Shown == [sidebar |-> TRUE, inspector |-> TRUE]

VARIABLES
    panes,
    saved   \* the panes Focus Mode hid, or Hidden for none
vars == <<panes, saved>>

Init == panes \in Panes /\ saved = Hidden

Focus ==
    IF panes = Hidden
    THEN /\ panes' = IF saved = Hidden /\ "nothingToBringBack" \notin Bugs THEN Shown ELSE saved
         /\ saved' = Hidden
    ELSE panes' = Hidden /\ saved' = panes
\* A choice made with a command replaces what Focus Mode would bring back.
Toggle(next) == panes' = next /\ saved' = Hidden
DragDivider(next) == panes' = next /\ UNCHANGED saved

Next == Focus \/ \E next \in Panes : Toggle(next) \/ DragDivider(next)
Spec == Init /\ [][Next]_vars

\* The command always does something, even when both panes were hidden by hand.
FocusAlwaysChanges == ENABLED <<Focus>>_vars
====
