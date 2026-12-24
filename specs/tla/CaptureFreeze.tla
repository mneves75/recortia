---- MODULE CaptureFreeze ----
\* Freezing the screen during a region selection (CaptureCoordinator, FR-02, SEC-11): the selection
\* shows a still of one display for a short time, and the capture is cut from that still.
EXTENDS Naturals

\* BUG lateReadFreezes breaks StillIsCurrent
\* BUG movedDisplayFreezes breaks StillIsCurrent
\* BUG replacementKeepsStill breaks CaptureIsCurrent
\* BUG expiredStillCaptures breaks CaptureIsCurrent
\* BUG secondReadStarts breaks OneReadAtATime
CONSTANTS Bugs, Displays, Lifetime

VARIABLES
    selecting,  \* a region selection is on screen
    request,    \* its number
    still,      \* what it shows instead of the live screen, or Live
    reads,      \* display reads in flight: "wanted", or "late" once their still was dropped
    display,    \* the display under the selection
    allowed,    \* the Screen Recording permission
    now
vars == <<selecting, request, still, reads, display, allowed, now>>

Live == [phase |-> "live", request |-> 0, display |-> 0, deadline |-> 0]
IsDue == still # Live /\ now >= still.deadline
IsValid == allowed /\ (still.display = display \/ "movedDisplayFreezes" \in Bugs)
Drop == still' = Live /\ reads' = IF "wanted" \in reads THEN {"late"} ELSE reads

Init ==
    /\ selecting = FALSE /\ request = 0 /\ still = Live /\ reads = {}
    /\ display \in Displays /\ allowed = TRUE /\ now = 0

\* A capture command, which replaces a selection that is still open.
Select ==
    /\ selecting' = TRUE /\ request' = request + 1
    /\ IF "replacementKeepsStill" \in Bugs THEN UNCHANGED <<still, reads>> ELSE Drop
    /\ UNCHANGED <<display, allowed, now>>
\* Freeze, or show the live screen again. A read still in flight makes the person wait.
Toggle ==
    /\ selecting
    /\ IF still # Live THEN Drop /\ UNCHANGED selecting
       ELSE IF reads # {} /\ "secondReadStarts" \notin Bugs THEN UNCHANGED <<selecting, still, reads>>
       ELSE IF ~allowed THEN selecting' = FALSE /\ UNCHANGED <<still, reads>>
       ELSE /\ still' = [phase |-> "preparing", request |-> request, display |-> display,
                         deadline |-> now + Lifetime]
            /\ reads' = reads \cup {"wanted"}
            /\ UNCHANGED selecting
    /\ UNCHANGED <<request, display, allowed, now>>
ReadFails ==
    /\ "wanted" \in reads
    /\ still' = Live /\ reads' = reads \ {"wanted"}
    /\ UNCHANGED <<selecting, request, display, allowed, now>>
ReadSucceeds ==
    /\ "wanted" \in reads
    /\ still' = IF IsDue \/ ~IsValid THEN Live ELSE [still EXCEPT !.phase = "frozen"]
    /\ reads' = reads \ {"wanted"}
    /\ selecting' = IsValid
    /\ UNCHANGED <<request, display, allowed, now>>
LateRead ==
    /\ "late" \in reads
    /\ still' = IF "lateReadFreezes" \in Bugs THEN [still EXCEPT !.phase = "frozen"] ELSE still
    /\ reads' = reads \ {"late"}
    /\ UNCHANGED <<selecting, request, display, allowed, now>>
Expire ==
    /\ IsDue /\ Drop
    /\ UNCHANGED <<selecting, request, display, allowed, now>>
\* The person lets go of the mouse: the capture is cut from the still, or taken live.
Capture ==
    /\ selecting
    /\ IF IsDue /\ "expiredStillCaptures" \notin Bugs THEN Drop /\ UNCHANGED selecting
       ELSE IF still.phase = "preparing" THEN UNCHANGED <<selecting, still, reads>>
       ELSE selecting' = FALSE /\ still' = Live /\ UNCHANGED reads
    /\ UNCHANGED <<request, display, allowed, now>>
\* Escape, a lock, or the app hearing that the display or the permission changed.
End ==
    /\ selecting /\ selecting' = FALSE /\ Drop
    /\ UNCHANGED <<request, display, allowed, now>>
Moved(d) == display' = d /\ UNCHANGED <<selecting, request, still, reads, allowed, now>>
Allow(yes) == allowed' = yes /\ UNCHANGED <<selecting, request, still, reads, display, now>>
Tick == now' = now + 1 /\ UNCHANGED <<selecting, request, still, reads, display, allowed>>

Next ==
    \/ Select \/ Toggle \/ ReadFails \/ ReadSucceeds \/ LateRead \/ Expire \/ Capture \/ End \/ Tick
    \/ \E d \in Displays : Moved(d)
    \/ \E yes \in BOOLEAN : Allow(yes)
Spec == Init /\ [][Next]_vars
Bounds == request <= 2 /\ now <= 3

\* What freezes is the display under this selection, read with permission.
StillIsCurrent ==
    [][still'.phase = "frozen" /\ still.phase # "frozen"
        => selecting /\ still'.request = request /\ still'.display = display /\ allowed]_vars
\* What is cut from a still belongs to this selection and is recent.
CaptureIsCurrent ==
    [][Capture /\ still.phase = "frozen" /\ ~selecting'
        => still.request = request /\ now < still.deadline]_vars
OneReadAtATime == reads # {"wanted", "late"}
====
