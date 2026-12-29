---- MODULE ScrollSession ----
\* One scrolling capture (ScrollSessionModel), from the menu command to the review.
\*
\* The frame loop, the settle timer, the scroll step and the end-of-page question are separate
\* tasks that share one session. Pause, Stop, a lock or sleep can land between any two of them.

\* Defects that shipped or nearly did. The configuration plants none; verify-tla.py plants each one.
\* BUG startSurvivesLock breaks NothingRunsAway
\* BUG frameCancelsStep breaks NeverStalls
\* BUG pausedFirstViewDropped breaks NeverStalls
\* BUG pausedLimitWaits breaks NeverStalls
\* BUG resumeBeforeFirstView breaks FirstViewKept
\* BUG timerDuringMatch breaks StillMeansStill
\* BUG asksDuringStep breaks StillMeansStill
\* BUG staleStepCounts breaks StaleAnswersEndNothing
\* BUG staleEndCounts breaks StaleAnswersEndNothing
\* BUG discardWhileAccepting breaks AcceptIsNotDiscarded
\* BUG stopAlwaysWaits breaks FinishWaitsForFrame
\* BUG emptyReviewOpens breaks ReviewShowsSomething
\* BUG stepDuringMatch breaks NoStepDuringMatch
CONSTANT Bugs

VARIABLES
    away,     \* the screen is locked or the Mac sleeps
    command,  \* the menu command waits for its turn, or for the permission answer
    s         \* the session
vars == <<away, command, s>>

Idle == [
    phase |-> "idle",
    automatic |-> FALSE,  \* Recortia scrolls the page
    arrived |-> FALSE,    \* the stream delivered its first view of the page
    kept |-> FALSE,       \* a view of the page was accepted: there is something to review
    append |-> FALSE,     \* a frame is being matched
    finish |-> FALSE,     \* a Stop or a limit waits for that frame
    step |-> "none",      \* scroll step: queued, sent, or stale once Pause or Resume came after it
    asked |-> "none",     \* end-of-page question: sent, or stale likewise
    timer |-> FALSE,      \* settle timer: no frame before it fires means the page did not move
    review |-> "none"]    \* drawing, ready, accepting, or unusable

Interruptible == {"selecting", "armed", "collecting", "paused"}
Capturing == s.phase \in {"collecting", "paused"}
Scrolls == s.phase = "collecting" /\ s.automatic /\ ~s.finish

\* An ending drops every task: a later answer finds another session, or none.
Ended(r, how) ==
    [r EXCEPT !.phase = how, !.append = FALSE, !.finish = FALSE, !.step = "none",
              !.asked = "none", !.timer = FALSE, !.review = "none"]
Reviewed(r) ==
    IF ~r.kept /\ "emptyReviewOpens" \notin Bugs THEN Ended(r, "failed")
    ELSE [Ended(r, "reviewing") EXCEPT !.review = "drawing"]
\* A frame that is being matched settles first, so the review shows everything that was accepted.
Finished(r) ==
    IF r.append \/ "stopAlwaysWaits" \in Bugs THEN [r EXCEPT !.finish = TRUE, !.timer = FALSE]
    ELSE Reviewed(r)
\* A match that is running queues the next step when it ends. One more now would move the page twice
\* between two views of it.
Matching(r) == r.append /\ "stepDuringMatch" \notin Bugs
Queued(r) == IF r.automatic /\ r.step = "none" /\ ~Matching(r) THEN [r EXCEPT !.step = "queued"] ELSE r
Outdated(answer) == IF answer = "sent" THEN "stale" ELSE answer
OutdatedAnswers(r) == [r EXCEPT !.step = Outdated(@), !.asked = Outdated(@), !.timer = FALSE]

Init == away = FALSE /\ command = FALSE /\ s = Idle

---- \* Commands

Command ==
    /\ ~away /\ ~command /\ s.phase \in {"idle", "accepted", "canceled", "failed"}
    /\ command' = TRUE /\ s' = Idle
    /\ UNCHANGED away
Begin ==
    /\ command /\ command' = FALSE
    /\ s' = [s EXCEPT !.phase = "selecting"]
    /\ UNCHANGED away
Denied == command /\ command' = FALSE /\ UNCHANGED <<away, s>>
ChooseTarget(automatic) ==
    /\ s.phase = "selecting"
    /\ s' = [s EXCEPT !.phase = "armed", !.automatic = automatic]
    /\ UNCHANGED <<away, command>>
Start ==
    /\ s.phase = "armed"
    /\ s' = [s EXCEPT !.phase = "collecting"]
    /\ UNCHANGED <<away, command>>
Pause ==
    /\ s.phase = "collecting" /\ ~s.finish
    /\ s' = [OutdatedAnswers(s) EXCEPT !.phase = "paused"]
    /\ UNCHANGED <<away, command>>
\* Before the first view there is nothing to scroll away from.
Resume ==
    /\ s.phase = "paused" /\ ~s.finish
    /\ LET r == [OutdatedAnswers(s) EXCEPT !.phase = "collecting"]
       IN s' = IF s.kept \/ "resumeBeforeFirstView" \in Bugs THEN Queued(r) ELSE r
    /\ UNCHANGED <<away, command>>
\* Stop, or the time limit.
Stop ==
    /\ Capturing /\ ~s.finish
    /\ s' = Finished(s)
    /\ UNCHANGED <<away, command>>
\* Cancel, a display change, a revoked permission, or a target that went away.
Interrupt(how) ==
    /\ s.phase \in Interruptible
    /\ s' = Ended(s, how)
    /\ UNCHANGED <<away, command>>
\* A lock or sleep ends the session and withdraws a command that has not begun one.
Leave(how) ==
    /\ ~away /\ away' = TRUE
    /\ command' = (command /\ "startSurvivesLock" \in Bugs)
    /\ s' = IF s.phase \in Interruptible THEN Ended(s, how) ELSE s
Return == away /\ away' = FALSE /\ UNCHANGED <<command, s>>

---- \* The frame loop

\* Later frames are dropped while paused. The first is kept: no other shows where the page began.
Frame ==
    /\ Capturing /\ ~s.append /\ ~s.finish
    /\ s' = IF s.phase = "collecting" \/ (~s.kept /\ "pausedFirstViewDropped" \notin Bugs)
            THEN [s EXCEPT !.arrived = TRUE, !.append = TRUE, !.timer = FALSE, !.asked = "none",
                           !.step = IF "frameCancelsStep" \in Bugs /\ @ = "sent" THEN "lost" ELSE @]
            ELSE [s EXCEPT !.arrived = TRUE]
    /\ UNCHANGED <<away, command>>
\* The first view has nothing to match: it is accepted, or is over a limit. Without a first view
\* there is nothing to resume, so such a limit ends even a paused capture. "joinedAtEnd": a new view,
\* and the last answer was that the page is at its end: ask again instead of scrolling on.
Appended(result) ==
    /\ s.append /\ (s.kept \/ result \in {"accepted", "limit"})
    /\ LET r == [s EXCEPT !.append = FALSE, !.kept = @ \/ result = "accepted"]
       IN s' = IF s.finish THEN Reviewed(r)
               ELSE IF s.phase = "paused" /\ (r.kept \/ "pausedLimitWaits" \in Bugs) THEN r
               ELSE IF result = "limit" THEN Reviewed(r)
               ELSE IF result = "ambiguous" THEN [r EXCEPT !.phase = "paused"]
               ELSE IF result \in {"atRest", "joinedAtEnd"} /\ s.automatic /\ (s.step = "none" \/ "asksDuringStep" \in Bugs)
                    THEN [r EXCEPT !.asked = "sent"]
               ELSE Queued(r)
    /\ UNCHANGED <<away, command>>

---- \* Automatic scrolling

\* A queued step runs only while the session scrolls and no frame came first. Permission or the
\* setting may be gone by then.
SendStep(allowed) ==
    /\ s.step = "queued"
    /\ LET runs == Scrolls /\ ~Matching(s)
       IN s' = [s EXCEPT !.step = IF runs /\ allowed THEN "sent" ELSE "none",
                         !.automatic = @ /\ (allowed \/ ~runs)]
    /\ UNCHANGED <<away, command>>
\* "off": the setting was turned off while the step ran.
StepAnswered(answer) ==
    /\ s.step \in {"sent", "stale", "lost"}
    /\ LET r == [s EXCEPT !.step = "none"]
       IN s' = IF ~Scrolls \/ s.step = "lost" THEN r
               ELSE IF answer = "off" THEN [r EXCEPT !.automatic = FALSE]
               ELSE IF s.step = "stale" /\ "staleStepCounts" \notin Bugs THEN Queued(r)
               ELSE IF answer = "scrolled" THEN [r EXCEPT !.timer = ~s.append \/ "timerDuringMatch" \in Bugs]
               ELSE IF answer = "atEnd" THEN Finished(r)
               ELSE Ended(r, "failed")
    /\ UNCHANGED <<away, command>>
\* No frame came: scroll again, or after a few such steps ask whether the page is at its end.
TimerFired(asks) ==
    /\ s.timer
    /\ LET r == [s EXCEPT !.timer = FALSE]
       IN s' = IF ~Scrolls THEN r
               ELSE IF asks THEN [r EXCEPT !.asked = "sent"]
               ELSE Queued(r)
    /\ UNCHANGED <<away, command>>
\* The answer decides whether the result is labeled partial. A yes can be newer than the view that led
\* to the question: then the views that still wait are looked at first, and the page is left alone.
EndAnswered ==
    /\ s.asked # "none"
    /\ LET r == [s EXCEPT !.asked = "none"]
       IN IF ~Scrolls \/ (s.asked = "stale" /\ "staleEndCounts" \notin Bugs) THEN s' = r
          ELSE s' \in {Queued(r), [r EXCEPT !.timer = TRUE], Finished(r)}
    /\ UNCHANGED <<away, command>>

---- \* The review

Previewed(drawn) ==
    /\ s.review = "drawing"
    /\ s' = [s EXCEPT !.review = IF drawn THEN "ready" ELSE "unusable"]
    /\ UNCHANGED <<away, command>>
Accept ==
    /\ s.review = "ready"
    /\ s' = [s EXCEPT !.review = "accepting"]
    /\ UNCHANGED <<away, command>>
Assembled(ok) ==
    /\ s.review = "accepting"
    /\ s' = IF ok THEN Ended(s, "accepted") ELSE [s EXCEPT !.review = "unusable"]
    /\ UNCHANGED <<away, command>>
Discard ==
    /\ s.phase = "reviewing" /\ (s.review # "accepting" \/ "discardWhileAccepting" \in Bugs)
    /\ s' = Ended(s, "canceled")
    /\ UNCHANGED <<away, command>>

----

Next ==
    \/ Command \/ Begin \/ Denied \/ Start \/ Pause \/ Resume \/ Stop \/ Return
    \/ Frame \/ EndAnswered \/ Accept \/ Discard
    \/ \E how \in {"canceled", "failed"} : Interrupt(how) \/ Leave(how)
    \/ \E result \in {"accepted", "joinedAtEnd", "still", "atRest", "ambiguous", "limit"} : Appended(result)
    \/ \E answer \in {"scrolled", "atEnd", "targetLost", "off"} : StepAnswered(answer)
    \/ \E yes \in BOOLEAN :
        ChooseTarget(yes) \/ SendStep(yes) \/ TimerFired(yes) \/ Previewed(yes) \/ Assembled(yes)
Spec == Init /\ [][Next]_vars

\* Nothing selects or captures while nobody can see it (PERM-02).
NothingRunsAway == away => s.phase \notin Interruptible
\* Once the page is in view, something is always on its way to scroll it again or end the capture.
NeverStalls ==
    (Scrolls /\ s.arrived)
        => (s.append \/ s.timer \/ s.step \in {"queued", "sent", "stale"} \/ s.asked = "sent")
\* The page counts as still only when neither a frame nor a scroll step is on its way.
StillMeansStill ==
    /\ s.timer => ~s.append /\ s.step = "none"
    /\ s.asked = "sent" => ~s.append /\ s.step = "none" /\ ~s.timer
\* No step moves the page before its first view is captured, and no timer waits for one.
FirstViewKept == s.step \in {"sent", "stale"} \/ s.timer => s.kept
NoStepDuringMatch == [][s.append /\ s.step # "sent" => s'.step # "sent"]_vars
\* A waiting Stop always has a frame to wait for, and a review something to show.
FinishWaitsForFrame == s.finish => s.append
ReviewShowsSomething == s.phase = "reviewing" => s.kept
\* An answer from before a Pause or Resume says nothing about the page now. Stopping the scroller
\* on Pause even makes it report a lost target.
Continues == s'.phase = s.phase /\ s'.finish = s.finish
StaleAnswersEndNothing ==
    [][/\ (s.step = "stale" /\ \E answer \in {"atEnd", "targetLost"} : StepAnswered(answer)) => Continues
       /\ (s.asked = "stale" /\ EndAnswered) => Continues]_vars
\* A confirmed Discard never races an assembly that is about to open an editor.
AcceptIsNotDiscarded == [][s.review = "accepting" => s'.phase # "canceled"]_vars
====
