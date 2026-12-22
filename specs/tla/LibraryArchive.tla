---- MODULE LibraryArchive ----
EXTENDS FiniteSets, Naturals

\* LibraryModel.archive and the permission it writes under. A copy holds one lease from its capture
\* (ExportCoordinator.beginLibraryCopy) until its write claims it (ExportLease.whileValid). The
\* render, the write and the scan leave the main actor, while Trash, Refresh and other archives
\* change the listing on it. Every applied listing increments `revision`.
CONSTANTS Files, Writers, MaxReloads
VARIABLES disk, listed, revision, writers, unused, reloads, withdrawn
vars == <<disk, listed, revision, writers, unused, reloads, withdrawn>>

Idle == [phase |-> "idle", lease |-> "none", file |-> "none", started |-> 0, seen |-> {}]

Init ==
    /\ disk = {} /\ listed = {} /\ revision = 0
    /\ writers = [w \in Writers |-> Idle]
    /\ unused = Files /\ reloads = 0
    /\ withdrawn = {}

Capture(w, f) ==
    /\ writers[w].phase = "idle" /\ f \in unused
    /\ unused' = unused \ {f}
    /\ writers' = [writers EXCEPT ![w].phase = "rendering", ![w].lease = "active", ![w].file = f]
    /\ withdrawn' = withdrawn \ {w}
    /\ UNCHANGED <<disk, listed, revision, reloads>>

\* An edit or a close in any editor of the capture, the Library turned off or moved, a screen lock
\* or sleep. Turning the Library on again gives nothing back. `withdrawn` is history: it records what
\* the person did, never what the lease says, so it can judge the lease. Automatic masks belong to
\* the copy, which waits for them, so they withdraw nothing.
Withdraw(w) ==
    /\ writers[w].phase = "rendering" /\ w \notin withdrawn
    /\ withdrawn' = withdrawn \cup {w}
    /\ writers' = [writers EXCEPT ![w].lease = "revoked"]
    /\ UNCHANGED <<disk, listed, revision, unused, reloads>>

Save(w) ==
    /\ writers[w].phase = "rendering" /\ writers[w].lease = "active"
    /\ disk' = disk \cup {writers[w].file}
    /\ writers' = [writers EXCEPT ![w].phase = "saved", ![w].lease = "claimed"]
    /\ UNCHANGED <<listed, revision, unused, reloads, withdrawn>>

\* A withdrawn copy writes nothing. It still lists the folder when the write was about to start.
Refuse(w) ==
    /\ writers[w].phase = "rendering" /\ writers[w].lease = "revoked"
    /\ \/ writers' = [writers EXCEPT ![w].phase = "saved"]
       \/ writers' = [writers EXCEPT ![w] = Idle]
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
    /\ IF writers[w].started = revision
       THEN /\ listed' = writers[w].seen
            /\ revision' = revision + 1
            /\ writers' = [writers EXCEPT ![w] = Idle]
       ELSE /\ writers' = [writers EXCEPT ![w].phase = "saved"]
            /\ UNCHANGED <<listed, revision>>
    /\ UNCHANGED <<disk, unused, reloads, withdrawn>>

\* The scan found another folder at the same path: forget the old rows, then scan again.
Adopt(w) ==
    /\ writers[w].phase = "read" /\ writers[w].started = revision
    /\ reloads < MaxReloads
    /\ reloads' = reloads + 1
    /\ listed' = {} /\ revision' = revision + 1
    /\ writers' = [writers EXCEPT ![w].phase = "saved"]
    /\ UNCHANGED <<disk, unused, withdrawn>>

\* Refresh removes nothing; Trash removes rows it can see. Both list the folder in one main-actor turn.
Reload(removed) ==
    /\ reloads < MaxReloads
    /\ reloads' = reloads + 1
    /\ disk' = disk \ removed
    /\ listed' = disk'
    /\ revision' = revision + 1
    /\ UNCHANGED <<writers, unused, withdrawn>>

Next ==
    \/ \E w \in Writers :
        \/ \E f \in Files : Capture(w, f)
        \/ Withdraw(w) \/ Save(w) \/ Refuse(w)
        \/ StartScan(w) \/ ReadFolder(w) \/ FinishScan(w) \/ Adopt(w)
    \/ \E removed \in SUBSET listed : Reload(removed)
    \/ UNCHANGED vars

Spec == Init /\ [][Next]_vars

NoGhostRow == listed \subseteq disk
SettlesOnDisk ==
    (\A w \in Writers : writers[w].phase \in {"idle", "rendering"}) => listed = disk
\* No pixels are written after their permission was withdrawn (RED-03, ADR-015).
NoWithdrawnWrite == \A w \in withdrawn : writers[w].lease # "claimed"
====
