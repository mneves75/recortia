---- MODULE QuitAfterLastWindow ----
\* Recortia quits after its last window closes, unless it stays in the menu bar (FR-01). An export or
\* a file being opened finishes first, so the decision waits and is made again when things change.

\* BUG quitsDuringWork breaks QuitsOnlyWhenDone
\* BUG oldDecisionQuits breaks QuitsOnlyWhenAsked
\* BUG waitingForgets breaks WorkOnlyDelays
CONSTANT Bugs

VARIABLES
    stays,      \* the setting: keep running in the menu bar
    busy,       \* an export runs, or files are being opened
    capturing,
    window,     \* a window is open, perhaps minimized or hidden
    open,       \* the person closed the last window, and that decision is not made yet
    late,       \* a decision that no longer counts can still be asked for
    quits       \* termination was requested
world == <<stays, busy, capturing, window>>
vars == <<world, open, late, quits>>

Init ==
    /\ stays = FALSE /\ busy = FALSE /\ capturing = FALSE /\ window = FALSE
    /\ open = FALSE /\ late = FALSE /\ quits = FALSE

SetStays(on) == stays' = on /\ UNCHANGED <<busy, capturing, window, open, late, quits>>
SetBusy(on) == busy' = on /\ UNCHANGED <<stays, capturing, window, open, late, quits>>
OpenWindow == window' = TRUE /\ UNCHANGED <<stays, busy, capturing, open, late, quits>>
EndCapture == capturing' = FALSE /\ UNCHANGED <<stays, busy, window, open, late, quits>>
CloseLast ==
    /\ window /\ window' = FALSE
    /\ open' = TRUE /\ late' = (late \/ open)
    /\ UNCHANGED <<stays, busy, capturing, quits>>
StartCapture ==
    /\ capturing' = TRUE
    /\ open' = FALSE /\ late' = (late \/ open)
    /\ UNCHANGED <<stays, busy, window, quits>>

Waits == busy /\ ~stays /\ ~capturing
Decide ==
    /\ open
    /\ IF Waits /\ "quitsDuringWork" \notin Bugs
       THEN open' = ("waitingForgets" \notin Bugs) /\ UNCHANGED quits
       ELSE open' = FALSE /\ quits' = ~(stays \/ capturing \/ window)
    /\ UNCHANGED <<world, late>>
LateDecide ==
    /\ late /\ late' = FALSE
    /\ quits' = (quits \/ ("oldDecisionQuits" \in Bugs /\ ~(stays \/ busy \/ capturing \/ window)))
    /\ UNCHANGED <<world, open>>
\* An unexported edit can still decline it.
Decline == quits /\ quits' = FALSE /\ UNCHANGED <<world, open, late>>

Next ==
    \/ \E on \in BOOLEAN : SetStays(on) \/ SetBusy(on)
    \/ OpenWindow \/ EndCapture \/ CloseLast \/ StartCapture \/ Decide \/ LateDecide \/ Decline
Spec == Init /\ [][Next]_vars

QuitsOnlyWhenDone == [][~quits /\ quits' => ~stays /\ ~busy /\ ~capturing /\ ~window]_vars
QuitsOnlyWhenAsked == [][~quits /\ quits' => open]_vars
WorkOnlyDelays == [][Decide /\ Waits => open']_vars
====
