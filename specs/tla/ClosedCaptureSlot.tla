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
    slot,     \* the kept capture, or None
    left,     \* how long it can still be reopened
    timer,    \* its expiry timer runs
    late,     \* the timer of an earlier capture was stopped, but can still wake up
    editors,  \* captures that are open in an editor
    kept      \* closed captures whose pixels are still in memory
vars == <<slot, left, timer, late, editors, kept>>

Emptied == slot' = None /\ left' = 0 /\ timer' = FALSE /\ late' = (late \/ timer)
Expired == slot' = None /\ left' = 0 /\ timer' = FALSE /\ kept' = kept \ {slot}

Init ==
    /\ slot = None /\ left = 0 /\ timer = FALSE /\ late = FALSE
    /\ editors = {} /\ kept = {}

Open(c) ==
    /\ c \notin editors \cup kept
    /\ editors' = editors \cup {c}
    /\ UNCHANGED <<slot, left, timer, late, kept>>
Close(c) ==
    /\ c \in editors /\ editors' = editors \ {c}
    /\ slot' = c /\ left' = Lifetime /\ timer' = TRUE /\ late' = (late \/ timer)
    /\ kept' = (IF "replacedCaptureLeaks" \in Bugs THEN kept ELSE kept \ {slot}) \cup {c}
\* An editor whose masks are pending or failed is not kept, and the capture before it goes too.
CloseUnkept(c) ==
    /\ c \in editors /\ editors' = editors \ {c}
    /\ IF "unkeptCloseKeepsPrevious" \in Bugs THEN UNCHANGED <<slot, left, timer, late, kept>>
       ELSE Emptied /\ kept' = kept \ {slot}
Reopen ==
    /\ slot # None /\ Emptied /\ kept' = kept \ {slot}
    /\ editors' = IF left = 0 /\ "expiredReopens" \notin Bugs THEN editors ELSE editors \cup {slot}
\* Recortia quits.
Clear == slot # None /\ Emptied /\ kept' = kept \ {slot} /\ UNCHANGED editors

Tick ==
    /\ slot # None /\ left' = (IF left = 0 THEN 0 ELSE left - 1)
    /\ UNCHANGED <<slot, timer, late, editors, kept>>
\* The timer can wake up early, and then sleeps again.
TimerWakes ==
    /\ timer
    /\ IF left = 0 \/ "earlyTimerReleases" \in Bugs THEN Expired
       ELSE timer' = ("earlyTimerGivesUp" \notin Bugs) /\ UNCHANGED <<slot, left, kept>>
    /\ UNCHANGED <<late, editors>>
LateTimerWakes ==
    /\ late /\ late' = FALSE
    /\ IF "replacedTimerReleases" \in Bugs /\ slot # None THEN Expired
       ELSE UNCHANGED <<slot, left, timer, kept>>
    /\ UNCHANGED editors

Next ==
    \/ \E c \in Captures : Open(c) \/ Close(c) \/ CloseUnkept(c)
    \/ Reopen \/ Clear \/ Tick \/ TimerWakes \/ LateTimerWakes
Spec == Init /\ [][Next]_vars

SlotOwnsItsPixels == kept = IF slot = None THEN {} ELSE {slot}
EveryKeptCaptureExpires == slot # None => timer
NothingExpiredReopens == [][Reopen /\ left = 0 => editors' = editors]_vars
OnlyDueCapturesExpire == [][(TimerWakes \/ LateTimerWakes) /\ slot' # slot => left = 0]_vars
\* Reopen never brings back a capture older than the last one closed.
NewestCloseDecides == [][(\E c \in Captures : CloseUnkept(c)) => slot' = None]_vars
====
