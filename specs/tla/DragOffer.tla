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
CONSTANT Bugs

VARIABLES
    lease,    \* active, writing, revoked while writing, committed or revoked
    offer,    \* shown; dropped or abandoned once the drag ended; reported
    revoked,  \* the lease was revoked before the drag ended: the document changed, or a cancel
    cancel,   \* the person canceled the export
    file,     \* the receiver has the file
    outcome   \* what Recortia reports: dragged, stale or canceled
vars == <<lease, offer, revoked, cancel, file, outcome>>

Init ==
    /\ lease = "active" /\ offer = "shown"
    /\ revoked = FALSE /\ cancel = FALSE /\ file = FALSE
    /\ outcome = "none"

Writing == lease \in {"writing", "revokedWhileWriting"}
\* A write that already began stands; the revoke counts only if it fails.
Revoked(l) == IF l = "active" THEN "revoked" ELSE IF l = "writing" THEN "revokedWhileWriting" ELSE l

Claim ==
    /\ lease = "active" \/ (lease = "revoked" /\ "claimIgnoresRevoke" \in Bugs)
    /\ lease' = "writing"
    /\ UNCHANGED <<offer, revoked, cancel, file, outcome>>
Write(ok) ==
    /\ Writing
    /\ lease' = IF ok THEN "committed" ELSE IF lease = "writing" THEN "active" ELSE "revoked"
    /\ file' = ok
    /\ UNCHANGED <<offer, revoked, cancel, outcome>>
DocumentChanges ==
    /\ offer = "shown"
    /\ lease' = Revoked(lease)
    /\ UNCHANGED <<offer, revoked, cancel, file, outcome>>
Cancel ==
    /\ offer # "reported" /\ ~cancel
    /\ cancel' = TRUE /\ lease' = Revoked(lease)
    /\ UNCHANGED <<offer, revoked, file, outcome>>
\* The drag is over. Whoever asks for the file from now on is too late.
End(how) ==
    /\ offer = "shown"
    /\ offer' = how /\ revoked' = (lease = "revoked") /\ lease' = Revoked(lease)
    /\ UNCHANGED <<cancel, file, outcome>>
\* The report waits for a receiver that is still writing.
Report ==
    /\ offer \in {"dropped", "abandoned"} /\ (~Writing \/ "reportsBeforeWrite" \in Bugs)
    /\ offer' = "reported"
    /\ outcome' = IF lease = "committed" THEN "dragged"
                  ELSE IF (revoked \/ offer = "dropped") /\ (~cancel \/ "cancelReadsAsStale" \in Bugs) THEN "stale"
                  ELSE "canceled"
    /\ UNCHANGED <<lease, revoked, cancel, file>>

\* The next drag is a new offer, with a lease of its own.
Again ==
    /\ offer = "reported"
    /\ lease' = "active" /\ offer' = "shown"
    /\ revoked' = FALSE /\ cancel' = FALSE /\ file' = FALSE /\ outcome' = "none"

Next ==
    \/ Claim \/ DocumentChanges \/ Cancel \/ Report
    \/ \E ok \in BOOLEAN : Write(ok)
    \/ \E how \in {"dropped", "abandoned"} : End(how)
    \/ Again
Spec == Init /\ [][Next]_vars

\* What the person reads is what happened on disk, then and later.
ReportIsTrue == outcome # "none" => file = (outcome = "dragged")
RevokedStaysUnwritten == [][lease = "revoked" => lease' = "revoked" \/ Again]_vars
\* Whoever cancels hears that it was canceled, not that something went wrong.
CancelIsNoFailure == outcome = "stale" => ~cancel
====
