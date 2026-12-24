---- MODULE ImportSlot ----
\* The one place for reading and decoding an image (IO-01), shared by new documents and editor layers.
\* A decoder cannot be interrupted, so a canceled import keeps the place until its decoder returns.
EXTENDS Naturals

\* BUG cancelFreesSlot breaks OneDecoder
\* BUG failedReadKeepsSlot breaks SlotIsFreed
\* BUG canceledImportDelivers breaks CanceledDeliversNothing
CONSTANT Bugs

Free == 0

VARIABLES
    slot,       \* the import that owns the place
    reading,    \* imports admitted, whose source is being read
    decoding,
    canceled,
    delivered,
    created
vars == <<slot, reading, decoding, canceled, delivered, created>>

Init == slot = Free /\ reading = {} /\ decoding = {} /\ canceled = {} /\ delivered = {} /\ created = 0

\* A busy importer refuses before it reads anything.
Admit ==
    /\ slot = Free /\ created' = created + 1 /\ slot' = created' /\ reading' = reading \cup {created'}
    /\ UNCHANGED <<decoding, canceled, delivered>>
\* The source could not be read, or the caller gave the place back.
GiveUp(id) ==
    /\ id \in reading /\ reading' = reading \ {id}
    /\ slot' = IF "failedReadKeepsSlot" \in Bugs THEN slot ELSE Free
    /\ UNCHANGED <<decoding, canceled, delivered, created>>
Decode(id) ==
    /\ id \in reading /\ reading' = reading \ {id} /\ decoding' = decoding \cup {id}
    /\ UNCHANGED <<slot, canceled, delivered, created>>
Cancel(id) ==
    /\ canceled' = canceled \cup {id}
    /\ slot' = IF "cancelFreesSlot" \in Bugs THEN Free ELSE slot
    /\ UNCHANGED <<reading, decoding, delivered, created>>
Decoded(id, ok) ==
    /\ id \in decoding /\ decoding' = decoding \ {id} /\ slot' = Free
    /\ delivered' = IF ok /\ (id \notin canceled \/ "canceledImportDelivers" \in Bugs)
                    THEN delivered \cup {id} ELSE delivered
    /\ UNCHANGED <<reading, canceled, created>>

Next ==
    \/ Admit
    \/ \E id \in reading \cup decoding : GiveUp(id) \/ Decode(id) \/ Cancel(id) \/ \E ok \in BOOLEAN : Decoded(id, ok)
Spec == Init /\ [][Next]_vars
Bounds == created <= 3

OneDecoder == \A a, b \in reading \cup decoding : a = b
SlotIsFreed == reading \cup decoding = {} => slot = Free
CanceledDeliversNothing == [][\A id \in delivered' \ delivered : id \notin canceled]_vars
====
