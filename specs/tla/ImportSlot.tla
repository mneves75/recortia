---- MODULE ImportSlot ----
\* The one place for reading and decoding an image (IO-01), shared by new documents and editor layers.
\* A decoder cannot be interrupted, so a canceled import keeps the place until its decoder returns.

\* BUG cancelFreesPlace breaks OneAtATime
\* BUG failedReadKeepsPlace breaks PlaceIsFreed
\* BUG canceledImportDelivers breaks CanceledDeliversNothing
\* BUG canceledImportLeaks breaks PixelsHaveAnOwner
CONSTANTS Bugs, Imports

VARIABLES
    taken,      \* another import is refused before it reads anything
    admitted,   \* imports that took the place and have not started
    decoding,   \* imports whose source is being read and decoded
    canceled,   \* of those, the ones nobody waits for any more
    delivered,  \* the last import gave its caller an image
    kept        \* the image store has the pixels of the last import
vars == <<taken, admitted, decoding, canceled, delivered, kept>>

Init ==
    /\ taken = FALSE /\ admitted = {} /\ decoding = {} /\ canceled = {}
    /\ delivered = FALSE /\ kept = FALSE

Admit(i) ==
    /\ ~taken /\ i \notin admitted \cup decoding
    /\ taken' = TRUE /\ admitted' = admitted \cup {i} /\ delivered' = FALSE /\ kept' = FALSE
    /\ UNCHANGED <<decoding, canceled>>
\* The source could not be read, or its editor closed first.
GiveUp(i) ==
    /\ i \in admitted
    /\ admitted' = admitted \ {i} /\ taken' = ("failedReadKeepsPlace" \in Bugs)
    /\ UNCHANGED <<decoding, canceled, delivered, kept>>
Start(i) ==
    /\ i \in admitted
    /\ admitted' = admitted \ {i} /\ decoding' = decoding \cup {i}
    /\ UNCHANGED <<taken, canceled, delivered, kept>>
Cancel(i) ==
    /\ i \in decoding \ canceled
    /\ canceled' = canceled \cup {i} /\ taken' = ("cancelFreesPlace" \notin Bugs)
    /\ UNCHANGED <<admitted, decoding, delivered, kept>>
Finish(i, ok) ==
    /\ i \in decoding
    /\ decoding' = decoding \ {i} /\ canceled' = canceled \ {i} /\ taken' = FALSE
    /\ delivered' = (ok /\ (i \notin canceled \/ "canceledImportDelivers" \in Bugs))
    /\ kept' = (ok /\ (i \notin canceled \/ "canceledImportLeaks" \in Bugs))
    /\ UNCHANGED admitted

Next ==
    \E i \in Imports :
        Admit(i) \/ GiveUp(i) \/ Start(i) \/ Cancel(i) \/ \E ok \in BOOLEAN : Finish(i, ok)
Spec == Init /\ [][Next]_vars

OneAtATime == \A a, b \in admitted \cup decoding : a = b
PlaceIsFreed == admitted \cup decoding = {} => ~taken
CanceledDeliversNothing == [][\A i \in canceled : Finish(i, TRUE) => ~delivered']_vars
PixelsHaveAnOwner == kept = delivered
====
