---- MODULE ClosedCaptureSlot ----
\* Reopen Closed Capture (ClosedCaptureSlot): the last closed editor stays in memory for a few
\* minutes. Nothing is on disk, and the pixels must leave memory in time.
EXTENDS Naturals

\* BUG expiredReopens breaks NothingExpiredReopens
\* BUG earlyTimerReleases breaks OnlyDueCapturesExpire
\* BUG replacedTimerReleases breaks OnlyDueCapturesExpire
\* BUG earlyTimerGivesUp breaks EveryKeptCaptureExpires
\* BUG replacedCaptureLeaks breaks SlotOwnsItsPixels
\* BUG unkeptCloseKeepsPrevious breaks NewestCloseDecides
CONSTANTS Bugs, Captures, Lifetime

None == 0

VARIABLES
    slot,    \* the kept capture, or None
    left,    \* how long it can still be reopened
    timer,   \* its expiry timer runs
    late,    \* the timer of an earlier capture was stopped, but can still wake up
    pixels   \* where each capture is: in an editor, kept, or released
vars == <<slot, left, timer, late, pixels>>

Moved(place) == IF slot = None THEN pixels ELSE [pixels EXCEPT ![slot] = place]
Emptied == slot' = None /\ left' = 0 /\ timer' = FALSE /\ late' = (late \/ timer)

Init ==
    /\ slot = None /\ left = 0 /\ timer = FALSE /\ late = FALSE
    /\ pixels = [c \in Captures |-> "released"]

Open(c) ==
    /\ pixels[c] = "released"
    /\ pixels' = [pixels EXCEPT ![c] = "editor"]
    /\ UNCHANGED <<slot, left, timer, late>>
Close(c) ==
    /\ pixels[c] = "editor"
    /\ slot' = c /\ left' = Lifetime /\ timer' = TRUE /\ late' = (late \/ timer)
    /\ pixels' = [(IF "replacedCaptureLeaks" \in Bugs THEN pixels ELSE Moved("released"))
                     EXCEPT ![c] = "kept"]
\* An editor whose masks are pending or failed is not kept, and the capture before it goes too.
CloseUnkept(c) ==
    /\ pixels[c] = "editor"
    /\ IF "unkeptCloseKeepsPrevious" \in Bugs
       THEN UNCHANGED <<slot, left, timer, late>> /\ pixels' = [pixels EXCEPT ![c] = "released"]
       ELSE Emptied /\ pixels' = [Moved("released") EXCEPT ![c] = "released"]
Reopen ==
    /\ slot # None /\ Emptied
    /\ pixels' = Moved(IF left = 0 /\ "expiredReopens" \notin Bugs THEN "released" ELSE "editor")
\* Recortia quits.
Clear == slot # None /\ Emptied /\ pixels' = Moved("released")

Tick ==
    /\ slot # None /\ left' = (IF left = 0 THEN 0 ELSE left - 1)
    /\ UNCHANGED <<slot, timer, late, pixels>>
\* The timer can wake up early, and then sleeps again.
TimerWakes ==
    /\ timer
    /\ IF left = 0 \/ "earlyTimerReleases" \in Bugs
       THEN slot' = None /\ left' = 0 /\ timer' = FALSE /\ pixels' = Moved("released")
       ELSE timer' = ("earlyTimerGivesUp" \notin Bugs) /\ UNCHANGED <<slot, left, pixels>>
    /\ UNCHANGED late
LateTimerWakes ==
    /\ late /\ late' = FALSE
    /\ IF "replacedTimerReleases" \in Bugs /\ slot # None
       THEN slot' = None /\ left' = 0 /\ timer' = FALSE /\ pixels' = Moved("released")
       ELSE UNCHANGED <<slot, left, timer, pixels>>

Next ==
    \/ \E c \in Captures : Open(c) \/ Close(c) \/ CloseUnkept(c)
    \/ Reopen \/ Clear \/ Tick \/ TimerWakes \/ LateTimerWakes
Spec == Init /\ [][Next]_vars

SlotOwnsItsPixels == \A c \in Captures : pixels[c] = "kept" <=> slot = c
EveryKeptCaptureExpires == slot # None => timer
NothingExpiredReopens == [][Reopen /\ left = 0 => pixels'[slot] # "editor"]_vars
OnlyDueCapturesExpire == [][(TimerWakes \/ LateTimerWakes) /\ slot' # slot => left = 0]_vars
\* Reopen never brings back a capture older than the last one closed.
NewestCloseDecides == [][(\E c \in Captures : CloseUnkept(c)) => slot' = None]_vars
====
