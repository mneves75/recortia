---- MODULE AppPresenceLifecycle ----
\* Recortia is in the Dock and the app switcher while it has a window to return to (FR-01). Window
\* events only ask for a refresh, which looks at the windows on a later turn. A capture orders the
\* windows out for a moment, and holds the presence meanwhile.
EXTENDS Naturals

\* BUG captureIsNoReason breaks PresentWhileNeeded
\* BUG hidingIsNoReason breaks PresentWhileNeeded
\* BUG captureReportsClose breaks ReportsOnlyLastClose
\* BUG leavesOnlyAfterClose breaks LeavesWhenGone
CONSTANT Bugs

VARIABLES
    windows,    \* shown or minimized windows
    held,       \* windows a capture ordered out
    capturing,
    hidden,     \* the person hid Recortia, and its windows with it
    closed,     \* a window closed since the last refresh
    due,        \* a refresh is on its way
    present,    \* in the Dock and the app switcher
    reported    \* the last refresh said that the last window closed
vars == <<windows, held, capturing, hidden, closed, due, present, reported>>

Init ==
    /\ windows = 0 /\ held = 0 /\ capturing = FALSE /\ hidden = FALSE
    /\ closed = FALSE /\ due = FALSE /\ present = FALSE /\ reported = FALSE

\* Presence comes first, so macOS shows the window in the current Space.
Open ==
    /\ ~capturing /\ ~hidden /\ windows' = windows + 1 /\ present' = TRUE
    /\ UNCHANGED <<held, capturing, hidden, closed, due, reported>>
Close ==
    /\ windows > 0 /\ windows' = windows - 1 /\ closed' = TRUE /\ due' = TRUE
    /\ UNCHANGED <<held, capturing, hidden, present, reported>>
Capture ==
    /\ ~capturing /\ capturing' = TRUE /\ held' = windows /\ windows' = 0
    /\ UNCHANGED <<hidden, closed, due, present, reported>>
EndCapture ==
    /\ capturing /\ capturing' = FALSE /\ windows' = held /\ held' = 0 /\ due' = TRUE
    /\ UNCHANGED <<hidden, closed, present, reported>>
Hide == ~hidden /\ hidden' = TRUE /\ UNCHANGED <<windows, held, capturing, closed, due, present, reported>>
Unhide ==
    /\ hidden /\ hidden' = FALSE /\ due' = TRUE
    /\ UNCHANGED <<windows, held, capturing, closed, present, reported>>

Seen == IF hidden THEN 0 ELSE windows
Waits == (capturing /\ "captureIsNoReason" \notin Bugs) \/ (hidden /\ "hidingIsNoReason" \notin Bugs)
\* A close counts for the first refresh after it only: later the person has moved on.
Refresh ==
    /\ due /\ due' = FALSE /\ closed' = FALSE
    /\ present' = (Seen > 0 \/ (present /\ (Waits \/ ("leavesOnlyAfterClose" \in Bugs /\ ~closed))))
    /\ reported' = (closed /\ Seen = 0 /\ (~Waits \/ "captureReportsClose" \in Bugs))
    /\ UNCHANGED <<windows, held, capturing, hidden>>

Next == Open \/ Close \/ Capture \/ EndCapture \/ Hide \/ Unhide \/ Refresh
Spec == Init /\ [][Next]_vars
Bounds == windows + held <= 2

PresentWhileNeeded == windows + held > 0 => present
ReportsOnlyLastClose == [][Refresh /\ reported' => windows + held = 0]_vars
LeavesWhenGone == windows + held = 0 /\ ~capturing /\ ~hidden /\ ~due => ~present
====
