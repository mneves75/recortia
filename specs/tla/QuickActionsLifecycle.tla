---- MODULE QuickActionsLifecycle ----
\* The thumbnail after a capture (QuickActionsModel, ADR-009). It holds one capture: its automatic
\* exports run first, then it shows until an action ends it or nobody uses it for a while.
\*
\* An export, the text recognition and the large preview each run in a task. Ending or replacing the
\* thumbnail only asks them to stop: each can still answer, when its capture is long gone.
EXTENDS Naturals

\* Defects that shipped or nearly did. The configuration plants none; verify-tla.py plants each one.
\* BUG replacedCaptureLeaks breaks PixelsHaveOneOwner
\* BUG editorLosesPixels breaks PixelsHaveOneOwner
\* BUG useKeepsTimer breaks NeverExpiresInUse
\* BUG closingForgetsTimer breaks UnusedThumbnailLeaves
\* BUG lateAnswerCounts breaks LateAnswersAreDropped
\* BUG secondTaskStarts breaks OneTaskOfAKind
CONSTANT Bugs

VARIABLES
    capture,   \* the newest capture, by number
    s,         \* the thumbnail
    tasks,     \* what still runs, for which capture, and whether anybody still wants the answer
    kept,      \* captures whose pixels the image store keeps
    editors,   \* captures that an editor took over
    clipboard  \* the capture whose text was copied last
vars == <<capture, s, tasks, kept, editors, clipboard>>

None == [phase |-> "none", pointer |-> FALSE, preview |-> FALSE, focus |-> FALSE, timer |-> FALSE]
Init == capture = 0 /\ s = None /\ tasks = {} /\ kept = {} /\ editors = {} /\ clipboard = 0

Wanted(kind, ts) == \E t \in ts : t.kind = kind /\ t.wanted
Acting(ts) == Wanted("export", ts) \/ Wanted("text", ts)
InUse(r, ts) == r.pointer \/ r.focus \/ Acting(ts) \/ Wanted("preview", ts)
\* The time to leave starts over whenever a use ends.
Timed(r, ts) == [r EXCEPT !.timer = (r.phase = "shown" /\ ~InUse(r, ts))]
Unwanted(kinds) == {IF t.kind \in kinds THEN [t EXCEPT !.wanted = FALSE] ELSE t : t \in tasks}
Gone == s' = None /\ tasks' = Unwanted({"export", "text", "preview"})

Capture ==
    /\ capture' = capture + 1
    /\ tasks' = Unwanted({"export", "text", "preview"})
    /\ s' = [None EXCEPT !.phase = "holding"]
    /\ kept' = (IF s.phase = "none" \/ "replacedCaptureLeaks" \in Bugs THEN kept ELSE kept \ {capture})
               \cup {capture + 1}
    /\ UNCHANGED <<editors, clipboard>>
Show ==
    /\ s.phase = "holding"
    /\ s' = Timed([s EXCEPT !.phase = "shown"], tasks)
    /\ UNCHANGED <<capture, tasks, kept, editors, clipboard>>
Dismiss ==
    /\ s.phase # "none" /\ Gone
    /\ kept' = kept \ {capture}
    /\ UNCHANGED <<capture, editors, clipboard>>
Expire ==
    /\ s.timer /\ Gone
    /\ kept' = kept \ {capture}
    /\ UNCHANGED <<capture, editors, clipboard>>
OpenInEditor ==
    /\ s.phase = "shown" /\ Gone
    /\ editors' = editors \cup {capture}
    /\ kept' = IF "editorLosesPixels" \in Bugs THEN kept \ {capture} ELSE kept
    /\ UNCHANGED <<capture, clipboard>>

\* That editor closes later, and the pixels go with it.
CloseEditor ==
    /\ \E c \in editors : editors' = editors \ {c} /\ kept' = kept \ {c}
    /\ UNCHANGED <<capture, s, tasks, clipboard>>

\* The pointer comes or goes; the preview also counts as used while it has the keyboard.
PointerMoves ==
    /\ s.phase # "none"
    /\ s' = Timed([s EXCEPT !.pointer = ~@], tasks)
    /\ UNCHANGED <<capture, tasks, kept, editors, clipboard>>
FocusMoves ==
    /\ s.preview
    /\ s' = Timed([s EXCEPT !.focus = ~@], tasks)
    /\ UNCHANGED <<capture, tasks, kept, editors, clipboard>>

Start(kind) ==
    /\ s.phase = "shown" /\ ~Acting(tasks) /\ (kind = "preview" => ~s.preview)
    /\ (\A t \in tasks : t.kind # kind) \/ "secondTaskStarts" \in Bugs
    /\ tasks' = tasks \cup {[kind |-> kind, capture |-> capture, wanted |-> TRUE]}
    /\ s' = IF "useKeepsTimer" \in Bugs THEN s ELSE Timed(s, tasks')
    /\ UNCHANGED <<capture, kept, editors, clipboard>>
ClosePreview ==
    /\ s.preview \/ Wanted("preview", tasks)
    /\ tasks' = Unwanted({"preview"})
    /\ LET r == [s EXCEPT !.preview = FALSE, !.focus = FALSE]
       IN s' = IF "closingForgetsTimer" \in Bugs THEN r ELSE Timed(r, tasks')
    /\ UNCHANGED <<capture, kept, editors, clipboard>>
\* Copying the link, or the next capture, takes precedence over text that is still being read.
CancelText ==
    /\ Wanted("text", tasks)
    /\ tasks' = Unwanted({"text"})
    /\ s' = Timed(s, tasks')
    /\ UNCHANGED <<capture, kept, editors, clipboard>>
\* An export that wrote something ends the thumbnail. One that did not leaves it for another try.
Finish(kind, ok) ==
    /\ \E t \in tasks :
       /\ t.kind = kind
       /\ IF ~t.wanted /\ "lateAnswerCounts" \notin Bugs
          THEN tasks' = tasks \ {t} /\ UNCHANGED <<s, kept, clipboard>>
          ELSE IF kind = "export" /\ ok
          THEN /\ s' = None /\ tasks' = Unwanted({"text", "preview"}) \ {t}
               /\ kept' = kept \ {capture} /\ UNCHANGED clipboard
          ELSE /\ tasks' = tasks \ {t}
               /\ s' = Timed([s EXCEPT !.preview = @ \/ (kind = "preview" /\ ok)], tasks')
               /\ clipboard' = IF kind = "text" /\ ok THEN t.capture ELSE clipboard
               /\ UNCHANGED kept
    /\ UNCHANGED <<capture, editors>>

Next ==
    \/ Capture \/ Show \/ Dismiss \/ Expire \/ OpenInEditor
    \/ CloseEditor \/ PointerMoves \/ FocusMoves \/ ClosePreview \/ CancelText
    \/ \E kind \in {"export", "text", "preview"} : Start(kind) \/ \E ok \in BOOLEAN : Finish(kind, ok)
Spec == Init /\ [][Next]_vars
Bounds == capture <= 2

PixelsHaveOneOwner == kept = editors \cup (IF s.phase = "none" THEN {} ELSE {capture})
NeverExpiresInUse == [][Expire => ~InUse(s, tasks)]_vars
UnusedThumbnailLeaves == s.phase = "shown" /\ ~InUse(s, tasks) => s.timer
LateAnswersAreDropped ==
    [][(\E t \in tasks : ~t.wanted /\ tasks' = tasks \ {t}) => UNCHANGED <<s, kept, clipboard>>]_vars
OneTaskOfAKind == \A t, u \in tasks : t.kind = u.kind => t = u
====
