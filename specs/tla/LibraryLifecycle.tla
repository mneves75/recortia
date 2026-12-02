---- MODULE LibraryLifecycle ----
EXTENDS Integers

CONSTANTS MaxItems, MaxUndo

VARIABLES
    consentSealed,
    libraryEnabled,
    hasFolder,
    maskingPending,
    activeCount,
    trashedCount,
    undoDepth

vars == <<consentSealed, libraryEnabled, hasFolder, maskingPending, activeCount, trashedCount, undoDepth>>

TypeOK ==
    /\ consentSealed \in BOOLEAN
    /\ libraryEnabled \in BOOLEAN
    /\ hasFolder \in BOOLEAN
    /\ maskingPending \in BOOLEAN
    /\ activeCount \in 0..MaxItems
    /\ trashedCount \in 0..MaxItems
    /\ undoDepth \in 0..MaxUndo

Init ==
    /\ consentSealed = FALSE
    /\ libraryEnabled = FALSE
    /\ hasFolder = FALSE
    /\ maskingPending = FALSE
    /\ activeCount = 0
    /\ trashedCount = 0
    /\ undoDepth = 0

CanArchive ==
    consentSealed /\ libraryEnabled /\ hasFolder /\ ~maskingPending

AuthorizeFolder(sealed) ==
    /\ consentSealed' = sealed
    /\ hasFolder' = sealed
    /\ libraryEnabled' = IF sealed THEN libraryEnabled ELSE FALSE
    /\ UNCHANGED <<maskingPending, activeCount, trashedCount, undoDepth>>

SetLibraryEnabled(en) ==
    /\ libraryEnabled' = (en /\ hasFolder /\ consentSealed)
    /\ UNCHANGED <<consentSealed, hasFolder, maskingPending, activeCount, trashedCount, undoDepth>>

SetMaskingPending(p) ==
    /\ maskingPending' = p
    /\ UNCHANGED <<consentSealed, libraryEnabled, hasFolder, activeCount, trashedCount, undoDepth>>

DropUnverifiedConsent ==
    /\ consentSealed' = FALSE
    /\ libraryEnabled' = FALSE
    /\ hasFolder' = FALSE
    /\ UNCHANGED <<maskingPending, activeCount, trashedCount, undoDepth>>

ArchiveSnapshot ==
    /\ CanArchive
    /\ activeCount + trashedCount < MaxItems
    /\ activeCount' = activeCount + 1
    /\ UNCHANGED <<consentSealed, libraryEnabled, hasFolder, maskingPending, trashedCount, undoDepth>>

TrashOne ==
    /\ activeCount > 0
    /\ activeCount' = activeCount - 1
    /\ trashedCount' = trashedCount + 1
    /\ undoDepth' = IF undoDepth < MaxUndo THEN undoDepth + 1 ELSE MaxUndo
    /\ UNCHANGED <<consentSealed, libraryEnabled, hasFolder, maskingPending>>

UndoTrashOne ==
    /\ undoDepth > 0
    /\ trashedCount > 0
    /\ undoDepth' = undoDepth - 1
    /\ trashedCount' = trashedCount - 1
    /\ activeCount' = activeCount + 1
    /\ UNCHANGED <<consentSealed, libraryEnabled, hasFolder, maskingPending>>

Next ==
    \/ \E s \in BOOLEAN : AuthorizeFolder(s)
    \/ \E e \in BOOLEAN : SetLibraryEnabled(e)
    \/ \E p \in BOOLEAN : SetMaskingPending(p)
    \/ DropUnverifiedConsent
    \/ ArchiveSnapshot
    \/ TrashOne
    \/ UndoTrashOne

Spec == Init /\ [][Next]_vars

\* Safety invariants
EnabledRequiresSealedFolder ==
    libraryEnabled => (consentSealed /\ hasFolder)

UndoBoundedByTrashed ==
    undoDepth <= trashedCount /\ undoDepth <= MaxUndo

TotalBounded ==
    activeCount + trashedCount <= MaxItems

====
