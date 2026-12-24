---- MODULE PinHoverFade ----
\* A click-through pin fades while the pointer is over it, so the person sees what a click will reach
\* (PIN-02). The pin gets no mouse events then, so a task polls the pointer. A task that was stopped
\* can still poll once more.

\* BUG stoppedTaskCounts breaks FadeNeedsClickThrough
\* BUG taskIsNotRestarted breaks PointerIsWatched
CONSTANT Bugs

VARIABLES
    through,  \* the pin lets clicks through; it no longer does once it closes
    faded,
    watched,  \* a task polls the pointer
    late      \* a stopped task can still poll
vars == <<through, faded, watched, late>>

Init == through = FALSE /\ faded = FALSE /\ watched = FALSE /\ late = FALSE

ClickThrough(inside) ==
    /\ ~through /\ through' = TRUE /\ faded' = inside
    /\ watched' = (~late \/ "taskIsNotRestarted" \notin Bugs)
    /\ UNCHANGED late
\* The person turns it off, or closes the pin.
Stop ==
    /\ through /\ through' = FALSE /\ faded' = FALSE
    /\ watched' = FALSE /\ late' = TRUE
Poll(inside) ==
    /\ watched /\ faded' = inside
    /\ UNCHANGED <<through, watched, late>>
LatePoll(inside) ==
    /\ late /\ late' = FALSE
    /\ faded' = IF "stoppedTaskCounts" \in Bugs THEN inside ELSE faded
    /\ UNCHANGED <<through, watched>>

Next == Stop \/ \E inside \in BOOLEAN : ClickThrough(inside) \/ Poll(inside) \/ LatePoll(inside)
Spec == Init /\ [][Next]_vars

FadeNeedsClickThrough == faded => through
PointerIsWatched == through => watched
====
