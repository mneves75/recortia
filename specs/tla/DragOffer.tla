---- MODULE DragOffer ----
\* One image dragged out of Recortia (ExportCoordinator.deliverDrag and ExportLease), from the
\* offer to what Recortia reports about it.
\*
\* The receiver asks for the file on its own thread, whenever it likes. The drag can end, the
\* person can cancel and the document can change before, during or after that write.

\* Defects that shipped or nearly did. The configuration plants none; verify-tla.py plants each one.
\* BUG reportsBeforeWrite breaks ReportIsTrue
\* BUG claimIgnoresRevoke breaks RevokedStaysUnwritten
\* BUG cancelReadsAsStale breaks CancelIsNoFailure
\* BUG endKeepsOffering breaks EndedOffersNothing
\* BUG failureHidesLaterWrite breaks ReportIsTrue
CONSTANT Bugs

VARIABLES
    lease,    \* active, writing, revoked while writing, committed or revoked
    offer,    \* shown; dropped, abandoned or failed once the drag ended; reported
    changed,  \* the document changed while the image was on offer
    cancel,   \* the person canceled the export
    file,     \* the receiver has the file
    outcome   \* what Recortia reports: dragged, stale, canceled or failed
vars == <<lease, offer, changed, cancel, file, outcome>>

Init ==
    /\ lease = "active" /\ offer = "shown"
    /\ changed = FALSE /\ cancel = FALSE /\ file = FALSE
    /\ outcome = "none"

Writing == lease \in {"writing", "revokedWhileWriting"}
\* A write that already began stands; the revoke counts only if it fails.
Revoked(l) == IF l = "active" THEN "revoked" ELSE IF l = "writing" THEN "revokedWhileWriting" ELSE l

Claim ==
    /\ lease = "active" \/ (lease = "revoked" /\ "claimIgnoresRevoke" \in Bugs)
    /\ lease' = "writing"
    /\ UNCHANGED <<offer, changed, cancel, file, outcome>>
Write(ok) ==
    /\ Writing
    /\ lease' = IF ok THEN "committed" ELSE IF lease = "writing" THEN "active" ELSE "revoked"
    /\ file' = ok
    /\ UNCHANGED <<offer, changed, cancel, outcome>>
DocumentChanges ==
    /\ offer = "shown"
    /\ changed' = TRUE /\ lease' = Revoked(lease)
    /\ UNCHANGED <<offer, cancel, file, outcome>>
Cancel ==
    /\ offer # "reported" /\ ~cancel
    /\ cancel' = TRUE /\ lease' = Revoked(lease)
    /\ UNCHANGED <<offer, changed, file, outcome>>
\* The drag is over. Whoever asks for the file from now on is too late, and so is a change of the
\* document. A write that failed ends the offer too, but another receiver may have claimed it since.
End(how) ==
    /\ offer = "shown"
    /\ offer' = how /\ lease' = IF "endKeepsOffering" \in Bugs THEN lease ELSE Revoked(lease)
    /\ UNCHANGED <<changed, cancel, file, outcome>>
\* The report waits for a receiver that is still writing.
Report ==
    LET hides == offer = "failed" /\ "failureHidesLaterWrite" \in Bugs IN
    /\ offer \notin {"shown", "reported"} /\ (~Writing \/ hides \/ "reportsBeforeWrite" \in Bugs)
    /\ offer' = "reported"
    /\ outcome' = IF lease = "committed" /\ ~hides THEN "dragged"
                  ELSE IF offer = "failed" THEN "failed"
                  ELSE IF (changed \/ offer = "dropped") /\ (~cancel \/ "cancelReadsAsStale" \in Bugs) THEN "stale"
                  ELSE "canceled"
    /\ UNCHANGED <<lease, changed, cancel, file>>

\* The next drag is a new offer, with a lease of its own.
Again ==
    /\ offer = "reported"
    /\ lease' = "active" /\ offer' = "shown"
    /\ changed' = FALSE /\ cancel' = FALSE /\ file' = FALSE /\ outcome' = "none"

Next ==
    \/ Claim \/ DocumentChanges \/ Cancel \/ Report
    \/ \E ok \in BOOLEAN : Write(ok)
    \/ \E how \in {"dropped", "abandoned", "failed"} : End(how)
    \/ Again
Spec == Init /\ [][Next]_vars

\* What the person reads is what happened on disk, then and later.
ReportIsTrue == outcome # "none" => file = (outcome = "dragged")
RevokedStaysUnwritten == [][lease = "revoked" => lease' = "revoked" \/ Again]_vars
EndedOffersNothing == offer # "shown" => lease # "active"
\* Whoever cancels hears that it was canceled, not that something went wrong.
CancelIsNoFailure == outcome = "stale" => ~cancel
====
