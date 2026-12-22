---- MODULE LibraryArchive ----
EXTENDS FiniteSets, Naturals

\* LibraryModel.archive: the write and the scan run off the main actor, while Trash, Refresh and
\* other archives change the listing on it. Every applied listing increments `revision`.
CONSTANTS Files, Writers, MaxReloads
VARIABLES disk, listed, revision, writers, unused, reloads
vars == <<disk, listed, revision, writers, unused, reloads>>

Idle == [phase |-> "idle", started |-> 0, seen |-> {}]

Init ==
    /\ disk = {} /\ listed = {} /\ revision = 0
    /\ writers = [w \in Writers |-> Idle]
    /\ unused = Files /\ reloads = 0

Save(w, f) ==
    /\ writers[w].phase = "idle" /\ f \in unused
    /\ disk' = disk \cup {f}
    /\ unused' = unused \ {f}
    /\ writers' = [writers EXCEPT ![w].phase = "saved"]
    /\ UNCHANGED <<listed, revision, reloads>>

StartScan(w) ==
    /\ writers[w].phase = "saved"
    /\ writers' = [writers EXCEPT ![w] = [phase |-> "started", started |-> revision, seen |-> {}]]
    /\ UNCHANGED <<disk, listed, revision, unused, reloads>>

ReadFolder(w) ==
    /\ writers[w].phase = "started"
    /\ writers' = [writers EXCEPT ![w].phase = "read", ![w].seen = disk]
    /\ UNCHANGED <<disk, listed, revision, unused, reloads>>

\* A listing applied after this scan started makes it stale: scan again.
FinishScan(w) ==
    /\ writers[w].phase = "read"
    /\ IF writers[w].started = revision
       THEN /\ listed' = writers[w].seen
            /\ revision' = revision + 1
            /\ writers' = [writers EXCEPT ![w] = Idle]
       ELSE /\ writers' = [writers EXCEPT ![w].phase = "saved"]
            /\ UNCHANGED <<listed, revision>>
    /\ UNCHANGED <<disk, unused, reloads>>

\* The scan found another folder at the same path: forget the old rows, then scan again.
Adopt(w) ==
    /\ writers[w].phase = "read" /\ writers[w].started = revision
    /\ reloads < MaxReloads
    /\ reloads' = reloads + 1
    /\ listed' = {} /\ revision' = revision + 1
    /\ writers' = [writers EXCEPT ![w].phase = "saved"]
    /\ UNCHANGED <<disk, unused>>

\* Refresh removes nothing; Trash removes rows it can see. Both list the folder in one main-actor turn.
Reload(removed) ==
    /\ reloads < MaxReloads
    /\ reloads' = reloads + 1
    /\ disk' = disk \ removed
    /\ listed' = disk'
    /\ revision' = revision + 1
    /\ UNCHANGED <<writers, unused>>

Next ==
    \/ \E w \in Writers :
        \/ \E f \in Files : Save(w, f)
        \/ StartScan(w) \/ ReadFolder(w) \/ FinishScan(w) \/ Adopt(w)
    \/ \E removed \in SUBSET listed : Reload(removed)
    \/ UNCHANGED vars

Spec == Init /\ [][Next]_vars

NoGhostRow == listed \subseteq disk
SettlesOnDisk == (\A w \in Writers : writers[w].phase = "idle") => listed = disk
====
