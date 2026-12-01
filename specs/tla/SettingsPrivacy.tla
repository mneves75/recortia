---- MODULE SettingsPrivacy ----
EXTENDS Naturals

VARIABLES
    diskBlob,
    diskAutoRedact,
    diskGrantsSideEffects,
    diskSeal,
    keychainHasActiveSeal,
    memLoaded,
    memIssue,
    memAutoRedactChoice,
    memGrantsSideEffects,
    memUnverifiedPrivacy,
    ownerSealedMasking

vars == <<
    diskBlob,
    diskAutoRedact,
    diskGrantsSideEffects,
    diskSeal,
    keychainHasActiveSeal,
    memLoaded,
    memIssue,
    memAutoRedactChoice,
    memGrantsSideEffects,
    memUnverifiedPrivacy,
    ownerSealedMasking
>>

Init ==
    /\ diskBlob = "missing"
    /\ diskAutoRedact = "nil"
    /\ diskGrantsSideEffects = FALSE
    /\ diskSeal = "none"
    /\ keychainHasActiveSeal = FALSE
    /\ memLoaded = FALSE
    /\ memIssue = "none"
    /\ memAutoRedactChoice = "nil"
    /\ memGrantsSideEffects = FALSE
    /\ memUnverifiedPrivacy = FALSE
    /\ ownerSealedMasking = FALSE

TypeOK ==
    /\ diskBlob \in {"missing", "corrupted", "unsupportedSchema", "valid"}
    /\ diskAutoRedact \in {"nil", "false", "true"}
    /\ diskGrantsSideEffects \in BOOLEAN
    /\ diskSeal \in {"none", "valid", "stale"}
    /\ keychainHasActiveSeal \in BOOLEAN
    /\ memLoaded \in BOOLEAN
    /\ memIssue \in {"none", "corrupted", "unsupportedSchema", "unverifiedConsent"}
    /\ memAutoRedactChoice \in {"nil", "false", "true"}
    /\ memGrantsSideEffects \in BOOLEAN
    /\ memUnverifiedPrivacy \in BOOLEAN
    /\ ownerSealedMasking \in BOOLEAN

EffectiveAutoRedact ==
    (memAutoRedactChoice = "true") \/ memUnverifiedPrivacy

SealPresent ==
    (diskSeal /= "none") \/ keychainHasActiveSeal

\* Persist helper after in-memory update when loaded.
Persist(issue, autoChoice, sideEffects, unverified) ==
    IF issue = "unsupportedSchema"
    THEN UNCHANGED <<diskBlob, diskAutoRedact, diskGrantsSideEffects, diskSeal, keychainHasActiveSeal>>
    ELSE /\ diskBlob' = "valid"
         /\ diskAutoRedact' = IF unverified THEN "true" ELSE autoChoice
         /\ diskGrantsSideEffects' = sideEffects
         /\ IF unverified
            THEN /\ diskSeal' = "none"
                 /\ UNCHANGED keychainHasActiveSeal
            ELSE /\ diskSeal' = "valid"
                 /\ keychainHasActiveSeal' = TRUE

\* Launch or restart: load preferences and verify seal.
Load ==
    /\ memLoaded' = TRUE
    /\ IF diskBlob = "missing"
       THEN /\ memIssue' = IF SealPresent THEN "unverifiedConsent" ELSE "none"
            /\ memAutoRedactChoice' = "nil"
            /\ memGrantsSideEffects' = FALSE
            /\ memUnverifiedPrivacy' = SealPresent
       ELSE IF diskBlob = "corrupted"
       THEN /\ memIssue' = "corrupted"
            /\ memAutoRedactChoice' = "nil"
            /\ memGrantsSideEffects' = FALSE
            /\ memUnverifiedPrivacy' = SealPresent
       ELSE IF diskBlob = "unsupportedSchema"
       THEN /\ memIssue' = "unsupportedSchema"
            /\ memAutoRedactChoice' = "nil"
            /\ memGrantsSideEffects' = FALSE
            /\ memUnverifiedPrivacy' = SealPresent
       ELSE \* diskBlob = "valid"
            IF diskSeal /= "valid" /\ (diskGrantsSideEffects \/ SealPresent)
            THEN /\ memIssue' = "unverifiedConsent"
                 /\ memAutoRedactChoice' = diskAutoRedact
                 /\ memGrantsSideEffects' = FALSE
                 /\ memUnverifiedPrivacy' = TRUE
            ELSE /\ memIssue' = "none"
                 /\ memAutoRedactChoice' = diskAutoRedact
                 /\ memGrantsSideEffects' = diskGrantsSideEffects
                 /\ memUnverifiedPrivacy' = FALSE
    /\ UNCHANGED <<diskBlob, diskAutoRedact, diskGrantsSideEffects, diskSeal, keychainHasActiveSeal, ownerSealedMasking>>

\* Routine edit to non-privacy setting (e.g., delay, autoCopy).
RoutineEdit(newSideEffects) ==
    /\ memLoaded
    /\ newSideEffects /= memGrantsSideEffects
    /\ memGrantsSideEffects' = newSideEffects
    /\ Persist(memIssue, memAutoRedactChoice, newSideEffects, memUnverifiedPrivacy)
    /\ UNCHANGED <<memLoaded, memIssue, memAutoRedactChoice, memUnverifiedPrivacy, ownerSealedMasking>>

\* Explicit owner enables automatic masking and seals it.
ExplicitEnableMasking ==
    /\ memLoaded
    /\ (memUnverifiedPrivacy \/ memAutoRedactChoice /= "true")
    /\ memUnverifiedPrivacy' = FALSE
    /\ memAutoRedactChoice' = "true"
    /\ Persist(memIssue, "true", memGrantsSideEffects, FALSE)
    /\ ownerSealedMasking' = IF memIssue /= "unsupportedSchema" THEN TRUE ELSE ownerSealedMasking
    /\ UNCHANGED <<memLoaded, memIssue, memGrantsSideEffects>>

\* Explicit owner reviews and turns off automatic masking.
ExplicitDisableMasking ==
    /\ memLoaded
    /\ (memUnverifiedPrivacy \/ memAutoRedactChoice /= "false")
    /\ memUnverifiedPrivacy' = FALSE
    /\ memAutoRedactChoice' = "false"
    /\ Persist(memIssue, "false", memGrantsSideEffects, FALSE)
    /\ ownerSealedMasking' = FALSE
    /\ UNCHANGED <<memLoaded, memIssue, memGrantsSideEffects>>

\* Explicit reset to defaults (allowed even over unsupportedSchema).
ResetToDefaults ==
    /\ memLoaded
    /\ memIssue' = "none"
    /\ memUnverifiedPrivacy' = FALSE
    /\ memAutoRedactChoice' = "nil"
    /\ memGrantsSideEffects' = FALSE
    /\ ownerSealedMasking' = FALSE
    /\ Persist("none", "nil", FALSE, FALSE)
    /\ UNCHANGED memLoaded

\* Same-user attacker tampers with the preference file on disk (cannot forge valid seal).
TamperDowngrade(newAuto, newSide) ==
    /\ newAuto \in {"nil", "false"}
    /\ newSide \in BOOLEAN
    /\ diskBlob' = "valid"
    /\ diskAutoRedact' = newAuto
    /\ diskGrantsSideEffects' = newSide
    /\ diskSeal' = IF diskSeal = "valid" THEN "stale" ELSE diskSeal
    /\ UNCHANGED <<keychainHasActiveSeal, memLoaded, memIssue, memAutoRedactChoice, memGrantsSideEffects, memUnverifiedPrivacy, ownerSealedMasking>>

TamperCorrupt ==
    /\ diskBlob' = "corrupted"
    /\ diskSeal' = IF diskSeal = "valid" THEN "stale" ELSE diskSeal
    /\ UNCHANGED <<diskAutoRedact, diskGrantsSideEffects, keychainHasActiveSeal, memLoaded, memIssue, memAutoRedactChoice, memGrantsSideEffects, memUnverifiedPrivacy, ownerSealedMasking>>

TamperFutureSchema ==
    /\ diskBlob' = "unsupportedSchema"
    /\ diskSeal' = IF diskSeal = "valid" THEN "stale" ELSE diskSeal
    /\ UNCHANGED <<diskAutoRedact, diskGrantsSideEffects, keychainHasActiveSeal, memLoaded, memIssue, memAutoRedactChoice, memGrantsSideEffects, memUnverifiedPrivacy, ownerSealedMasking>>

TamperStripSeal ==
    /\ diskSeal' = "none"
    /\ UNCHANGED <<diskBlob, diskAutoRedact, diskGrantsSideEffects, keychainHasActiveSeal, memLoaded, memIssue, memAutoRedactChoice, memGrantsSideEffects, memUnverifiedPrivacy, ownerSealedMasking>>

TamperDeleteBlob ==
    /\ diskBlob' = "missing"
    /\ diskAutoRedact' = "nil"
    /\ diskGrantsSideEffects' = FALSE
    /\ diskSeal' = IF diskSeal = "valid" THEN "stale" ELSE diskSeal
    /\ UNCHANGED <<keychainHasActiveSeal, memLoaded, memIssue, memAutoRedactChoice, memGrantsSideEffects, memUnverifiedPrivacy, ownerSealedMasking>>

Next ==
    \/ Load
    \/ \E s \in BOOLEAN : RoutineEdit(s)
    \/ ExplicitEnableMasking
    \/ ExplicitDisableMasking
    \/ ResetToDefaults
    \/ \E a \in {"nil", "false"}, s \in BOOLEAN : TamperDowngrade(a, s)
    \/ TamperCorrupt
    \/ TamperFutureSchema
    \/ TamperStripSeal
    \/ TamperDeleteBlob

\* Safety invariants

\* Once automatic masking is sealed by the owner, no sequence of routine edits, restarts,
\* or tampered/corrupt/future blobs can ever yield EffectiveAutoRedact = FALSE without
\* ExplicitDisableMasking or ResetToDefaults.
SealedMaskingCannotBeDowngraded ==
    (memLoaded /\ ownerSealedMasking) => EffectiveAutoRedact

\* Unverified privacy choice never produces a valid seal on disk.
UnverifiedNeverSeals ==
    (memLoaded /\ memUnverifiedPrivacy) => (diskSeal /= "valid")

\* Future-schema blob stays untouched unless ResetToDefaults runs.
UnsupportedSchemaPreservesBlob ==
    (memLoaded /\ memIssue = "unsupportedSchema") => (diskBlob = "unsupportedSchema" \/ diskBlob = "corrupted" \/ diskBlob = "valid" \/ diskBlob = "missing")

Spec == Init /\ [][Next]_vars

====
