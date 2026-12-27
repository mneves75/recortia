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
\* BUG laterWriteHidesLeftover breaks LeftoverIsReported
CONSTANT Bugs

VARIABLES
    lease,    \* active, writing, revoked while writing, committed or revoked
    offer,    \* shown; dropped, abandoned, failed or leftover once the drag ended; reported
    changed,  \* the document changed while the image was on offer
    cancel,   \* the person canceled the export
    file,     \* the receiver has the file
    outcome,  \* what Recortia reports: dragged, stale, canceled, failed or leftover
    warned    \* it also told the person about part of a file that a failed write left behind
vars == <<lease, offer, changed, cancel, file, outcome, warned>>

Init ==
    /\ lease = "active" /\ offer = "shown"
    /\ changed = FALSE /\ cancel = FALSE /\ file = FALSE
    /\ outcome = "none" /\ warned = FALSE

Writing == lease \in {"writing", "revokedWhileWriting"}
\* A write that already began stands; the revoke counts only if it fails.
Revoked(l) == IF l = "active" THEN "revoked" ELSE IF l = "writing" THEN "revokedWhileWriting" ELSE l

Claim ==
    /\ lease = "active" \/ (lease = "revoked" /\ "claimIgnoresRevoke" \in Bugs)
    /\ lease' = "writing"
    /\ UNCHANGED <<offer, changed, cancel, file, outcome, warned>>
Write(ok) ==
    /\ Writing
    /\ lease' = IF ok THEN "committed" ELSE IF lease = "writing" THEN "active" ELSE "revoked"
    /\ file' = ok
    /\ UNCHANGED <<offer, changed, cancel, outcome, warned>>
DocumentChanges ==
    /\ offer = "shown"
    /\ changed' = TRUE /\ lease' = Revoked(lease)
    /\ UNCHANGED <<offer, cancel, file, outcome, warned>>
Cancel ==
    /\ offer # "reported" /\ ~cancel
    /\ cancel' = TRUE /\ lease' = Revoked(lease)
    /\ UNCHANGED <<offer, changed, file, outcome, warned>>
\* The drag is over. Whoever asks for the file from now on is too late, and so is a change of the
\* document. A write that failed ends the offer too, but another receiver may have claimed it since.
End(how) ==
    /\ offer = "shown"
    /\ offer' = how /\ lease' = IF "endKeepsOffering" \in Bugs THEN lease ELSE Revoked(lease)
    /\ UNCHANGED <<changed, cancel, file, outcome, warned>>
\* The report waits for a receiver that is still writing. One failed write can leave part of a file
\* while another delivers it: the person hears of both.
Report ==
    LET hides == offer \in {"failed", "leftover"} /\ "failureHidesLaterWrite" \in Bugs IN
    /\ offer \notin {"shown", "reported"} /\ (~Writing \/ hides \/ "reportsBeforeWrite" \in Bugs)
    /\ offer' = "reported"
    /\ outcome' = IF lease = "committed" /\ ~hides THEN "dragged"
                  ELSE IF offer \in {"failed", "leftover"} THEN offer
                  ELSE IF (changed \/ offer = "dropped") /\ (~cancel \/ "cancelReadsAsStale" \in Bugs) THEN "stale"
                  ELSE "canceled"
    /\ warned' = (offer = "leftover" /\ outcome' = "dragged" /\ "laterWriteHidesLeftover" \notin Bugs)
    /\ UNCHANGED <<lease, changed, cancel, file>>

\* The next drag is a new offer, with a lease of its own.
Again ==
    /\ offer = "reported"
    /\ lease' = "active" /\ offer' = "shown"
    /\ changed' = FALSE /\ cancel' = FALSE /\ file' = FALSE /\ outcome' = "none"
    /\ warned' = FALSE

Next ==
    \/ Claim \/ DocumentChanges \/ Cancel \/ Report
    \/ \E ok \in BOOLEAN : Write(ok)
    \/ \E how \in {"dropped", "abandoned", "failed", "leftover"} : End(how)
    \/ Again
Spec == Init /\ [][Next]_vars

\* What the person reads is what happened on disk, then and later.
ReportIsTrue == outcome # "none" => file = (outcome = "dragged")
LeftoverIsReported == [][Report /\ offer = "leftover" => outcome' = "leftover" \/ warned']_vars
RevokedStaysUnwritten == [][lease = "revoked" => lease' = "revoked" \/ Again]_vars
EndedOffersNothing == offer # "shown" => lease # "active"
\* Whoever cancels hears that it was canceled, not that something went wrong.
CancelIsNoFailure == outcome = "stale" => ~cancel
====
