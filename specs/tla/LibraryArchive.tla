---- MODULE LibraryArchive ----
\* LibraryModel.archive and the permission it writes under. A copy holds one lease from its capture
\* (ExportCoordinator.beginLibraryCopy) until its write claims it (ExportLease.whileValid). The
\* render, the write and the scan leave the main actor, while Trash, Refresh and other archives
\* change the listing on it. Every applied listing increments `revision`.
EXTENDS Naturals

\* Defects that shipped or nearly did. The configuration plants none; verify-tla.py plants each one.
\* BUG staleScanApplies breaks NoGhostRow
\* BUG savedCopyStaysUnlisted breaks SettlesOnDisk
\* BUG withdrawnCopyWrites breaks NoWithdrawnWrite
\* BUG closingTakesPixels breaks CopyKeepsItsPixels
\* BUG pixelsStayBehind breaks NothingStaysBehind
\* BUG failureStaysSilent breaks NoSilentLoss
\* BUG lateWithdrawalHidesFailure breaks NoSilentLoss
CONSTANTS Files, Writers, MaxReloads, Bugs

VARIABLES disk, listed, revision, writers, unused, reloads, withdrawn
vars == <<disk, listed, revision, writers, unused, reloads, withdrawn>>

\* `pixels`: kept while the thumbnail or an editor shows the capture. When that closes during the
\* copy, they are leaving: they go as soon as the copy no longer reads them.
Idle ==
    [phase |-> "idle", lease |-> "none", file |-> "none", pixels |-> "none", started |-> 0, seen |-> {}]

Init ==
    /\ disk = {} /\ listed = {} /\ revision = 0
    /\ writers = [w \in Writers |-> Idle]
    /\ unused = Files /\ reloads = 0
    /\ withdrawn = {}

Told == IF "failureStaysSilent" \in Bugs THEN "lost" ELSE "reported"
\* The copy no longer reads its pixels.
Read(pixels) == IF pixels = "leaving" /\ "pixelsStayBehind" \notin Bugs THEN "none" ELSE pixels

Capture(w, f) ==
    /\ writers[w].phase = "idle" /\ f \in unused
    /\ unused' = unused \ {f}
    /\ writers' = [writers EXCEPT ![w] =
        [Idle EXCEPT !.phase = "rendering", !.lease = "active", !.file = f, !.pixels = "kept"]]
    /\ withdrawn' = withdrawn \ {w}
    /\ UNCHANGED <<disk, listed, revision, reloads>>
\* The thumbnail or the editor is gone. That alone withdraws nothing.
Close(w) ==
    /\ writers[w].pixels = "kept"
    /\ writers' = [writers EXCEPT ![w].pixels =
        IF writers[w].phase = "rendering" /\ "closingTakesPixels" \notin Bugs THEN "leaving" ELSE "none"]
    /\ UNCHANGED <<disk, listed, revision, unused, reloads, withdrawn>>
\* An edit or a close in any editor of the capture, the Library turned off or moved, a screen lock
\* or sleep. Turning the Library on again gives nothing back. `withdrawn` is history: it records what
\* the person did, never what the lease says, so it can judge the lease. Automatic masks belong to
\* the copy, which waits for them, so they withdraw nothing.
\* It can come after the write failed, while the folder is listed again: that failure still counts.
Withdraw(w) ==
    /\ writers[w].phase = "rendering" \/ writers[w].lease = "failed"
    /\ w \notin withdrawn
    /\ withdrawn' = withdrawn \cup {w}
    /\ writers' = [writers EXCEPT ![w].lease =
        IF @ = "active" THEN "revoked" ELSE IF "lateWithdrawalHidesFailure" \in Bugs THEN "lost" ELSE @]
    /\ UNCHANGED <<disk, listed, revision, unused, reloads>>

Save(w) ==
    /\ writers[w].phase = "rendering"
    /\ writers[w].lease = "active" \/ "withdrawnCopyWrites" \in Bugs
    /\ disk' = disk \cup {writers[w].file}
    /\ writers' = [writers EXCEPT
        ![w].phase = IF "savedCopyStaysUnlisted" \in Bugs THEN "idle" ELSE "saved",
        ![w].lease = "claimed", ![w].pixels = Read(@)]
    /\ UNCHANGED <<listed, revision, unused, reloads, withdrawn>>
\* A withdrawn copy writes nothing. It still lists the folder when the write was about to start.
Refuse(w) ==
    /\ writers[w].phase = "rendering" /\ writers[w].lease = "revoked"
    /\ \E next \in {"saved", "idle"} :
        writers' = [writers EXCEPT ![w].phase = next, ![w].pixels = Read(@)]
    /\ UNCHANGED <<disk, listed, revision, unused, reloads, withdrawn>>
\* The disk is full, or the folder is gone. The person hears of it: nothing else kept the capture.
\* A failed write lists the folder first, a failed render has nothing to list.
Fail(w) ==
    /\ writers[w].phase = "rendering" /\ writers[w].lease = "active"
    /\ \/ writers' = [writers EXCEPT ![w].phase = "saved", ![w].pixels = Read(@), ![w].lease = "failed"]
       \/ writers' = [writers EXCEPT ![w].phase = "idle", ![w].pixels = Read(@), ![w].lease = Told]
    /\ UNCHANGED <<disk, listed, revision, unused, reloads, withdrawn>>

StartScan(w) ==
    /\ writers[w].phase = "saved"
    /\ writers' = [writers EXCEPT ![w].phase = "started", ![w].started = revision, ![w].seen = {}]
    /\ UNCHANGED <<disk, listed, revision, unused, reloads, withdrawn>>
ReadFolder(w) ==
    /\ writers[w].phase = "started"
    /\ writers' = [writers EXCEPT ![w].phase = "read", ![w].seen = disk]
    /\ UNCHANGED <<disk, listed, revision, unused, reloads, withdrawn>>
\* A listing applied after this scan started makes it stale: scan again.
FinishScan(w) ==
    /\ writers[w].phase = "read"
    /\ IF writers[w].started = revision \/ "staleScanApplies" \in Bugs
       THEN /\ listed' = writers[w].seen /\ revision' = revision + 1
            /\ writers' = [writers EXCEPT ![w].phase = "idle", ![w].started = 0, ![w].seen = {},
                ![w].lease = IF @ = "failed" THEN Told ELSE @]
       ELSE writers' = [writers EXCEPT ![w].phase = "saved"] /\ UNCHANGED <<listed, revision>>
    /\ UNCHANGED <<disk, unused, reloads, withdrawn>>
\* The scan found another folder at the same path: forget the old rows, then scan again.
Adopt(w) ==
    /\ writers[w].phase = "read" /\ writers[w].started = revision
    /\ reloads < MaxReloads /\ reloads' = reloads + 1
    /\ listed' = {} /\ revision' = revision + 1
    /\ writers' = [writers EXCEPT ![w].phase = "saved"]
    /\ UNCHANGED <<disk, unused, withdrawn>>
\* Refresh removes nothing; Trash removes rows it can see. Both list the folder in one main-actor turn.
Reload(removed) ==
    /\ reloads < MaxReloads /\ reloads' = reloads + 1
    /\ disk' = disk \ removed /\ listed' = disk'
    /\ revision' = revision + 1
    /\ UNCHANGED <<writers, unused, withdrawn>>

Again ==
    /\ \A w \in Writers : writers[w].phase = "idle"
    /\ disk' = {} /\ listed' = {} /\ revision' = 0
    /\ writers' = [w \in Writers |-> Idle]
    /\ unused' = Files /\ reloads' = 0
    /\ withdrawn' = {}

Next ==
    \/ \E w \in Writers :
        \/ \E f \in Files : Capture(w, f)
        \/ Close(w) \/ Withdraw(w) \/ Save(w) \/ Refuse(w) \/ Fail(w)
        \/ StartScan(w) \/ ReadFolder(w) \/ FinishScan(w) \/ Adopt(w)
    \/ \E removed \in SUBSET listed : Reload(removed)
    \/ Again
    \/ UNCHANGED vars
Spec == Init /\ [][Next]_vars

NoGhostRow == listed \subseteq disk
SettlesOnDisk ==
    (\A w \in Writers : writers[w].phase \in {"idle", "rendering"}) => listed = disk
\* No pixels are written after their permission was withdrawn (RED-03, ADR-015).
NoWithdrawnWrite == \A w \in withdrawn : writers[w].lease # "claimed"
NoSilentLoss == \A w \in Writers : writers[w].lease # "lost"
CopyKeepsItsPixels == \A w \in Writers : writers[w].phase = "rendering" => writers[w].pixels # "none"
NothingStaysBehind == \A w \in Writers : writers[w].pixels = "leaving" => writers[w].phase = "rendering"
====
