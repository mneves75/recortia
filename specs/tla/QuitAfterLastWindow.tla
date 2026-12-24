---- MODULE QuitAfterLastWindow ----
\* Recortia quits after its last window closes, unless it stays in the menu bar (FR-01). An export or
\* a file being opened finishes first, so the decision waits and is made again when things change.
EXTENDS Naturals

\* BUG quitsDuringWork breaks QuitsOnlyWhenDone
\* BUG oldDecisionQuits breaks QuitsOnlyWhenAsked
CONSTANT Bugs

VARIABLES
    stays,      \* the setting: keep running in the menu bar
    busy,       \* an export runs, or files are being opened
    capturing,
    window,     \* a window is open, perhaps minimized or hidden
    decision,   \* number of the newest decision
    observed,   \* closes whose decision may still be made again, even an outdated one
    asked,      \* the person closed the last window, and nothing since then was a reason to stay
    quits       \* termination was requested; an unexported edit may still decline it
world == <<stays, busy, capturing, window>>
vars == <<world, decision, observed, asked, quits>>

Init ==
    /\ stays \in BOOLEAN /\ busy = FALSE /\ capturing = FALSE /\ window = FALSE
    /\ decision = 0 /\ observed = {} /\ asked = FALSE /\ quits = FALSE

Changes ==
    /\ \/ stays' \in BOOLEAN /\ UNCHANGED <<busy, capturing, window>>
       \/ busy' \in BOOLEAN /\ UNCHANGED <<stays, capturing, window>>
       \/ window' = TRUE /\ UNCHANGED <<stays, busy, capturing>>
       \/ capturing' = FALSE /\ UNCHANGED <<stays, busy, window>>
    /\ UNCHANGED <<decision, observed, asked, quits>>
CloseLast ==
    /\ window /\ window' = FALSE
    /\ decision' = decision + 1 /\ observed' = observed \cup {decision + 1}
    /\ asked' = TRUE /\ quits' = FALSE
    /\ UNCHANGED <<stays, busy, capturing>>
StartCapture ==
    /\ capturing' = TRUE
    /\ decision' = decision + 1 /\ asked' = FALSE /\ quits' = FALSE
    /\ UNCHANGED <<stays, busy, window, observed>>
Decide(n) ==
    /\ n \in observed
    /\ IF n # decision /\ "oldDecisionQuits" \notin Bugs THEN UNCHANGED <<decision, asked, quits>>
       ELSE IF ~stays /\ ~capturing /\ busy /\ "quitsDuringWork" \notin Bugs
       THEN quits' = FALSE /\ UNCHANGED <<decision, asked>>
       ELSE /\ decision' = decision + 1
            /\ quits' = ~(stays \/ capturing \/ window)
            /\ asked' = (asked /\ quits')
    /\ UNCHANGED <<world, observed>>

Next == Changes \/ CloseLast \/ StartCapture \/ \E n \in observed : Decide(n)
Spec == Init /\ [][Next]_vars
Bounds == decision <= 4

QuitsOnlyWhenDone == [][~quits /\ quits' => ~stays /\ ~busy /\ ~capturing /\ ~window]_vars
QuitsOnlyWhenAsked == [][~quits /\ quits' => asked]_vars
====
