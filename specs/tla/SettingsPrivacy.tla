---- MODULE SettingsPrivacy ----
\* What Recortia believes of its settings file (PRV-02). Another program can change, replace or delete
\* the file and the seal beside it, but not the Keychain, which holds the seal's secret and remembers
\* that a seal was made. A seal covers only the newest file, so an older one put back does not pass.

\* BUG keychainIsNotAsked breaks MaskingStaysOn
\* BUG unsealedGrantCounts breaks GrantsAreSealed
\* BUG editSealsDoubt breaks DoubtIsNeverSealed
\* BUG editReplacesNewerFile breaks NewerFileIsKept
CONSTANT Bugs

VARIABLES
    file,      \* masks: mask sensitive text; grants: upload or save without asking
    sealMade,  \* the Keychain remembers a seal
    app,       \* what a running Recortia holds; newer: the file is one of a newer Recortia;
               \* doubt: masking counts as on until the person decides
    wanted     \* the last masking choice Recortia sealed for the person was on
vars == <<file, sealMade, app, wanted>>

Closed == [open |-> FALSE, newer |-> FALSE, masks |-> FALSE, grants |-> FALSE, doubt |-> FALSE]
Running == app.open

Init ==
    /\ file = [kind |-> "missing", masks |-> FALSE, grants |-> FALSE, seal |-> "none"]
    /\ sealMade = FALSE /\ app = Closed /\ wanted = FALSE

\* A file of a newer Recortia is unreadable here, and so is a damaged one.
Launch ==
    LET known == file.seal # "none" \/ (sealMade /\ "keychainIsNotAsked" \notin Bugs)
        readable == file.kind = "ours"
        doubt == IF readable THEN file.seal # "valid" /\ (file.grants \/ known) ELSE known
    IN /\ app' = [open |-> TRUE, newer |-> file.kind = "newer", masks |-> readable /\ file.masks, doubt |-> doubt,
                  grants |-> readable /\ file.grants /\ (~doubt \/ "unsealedGrantCounts" \in Bugs)]
       /\ UNCHANGED <<file, sealMade, wanted>>
Quit == app' = Closed /\ UNCHANGED <<file, sealMade, wanted>>

\* While in doubt the file keeps masking on for the next launch, and stays without a seal.
Save(next) ==
    LET seals == ~next.doubt \/ "editSealsDoubt" \in Bugs
    IN IF next.newer /\ "editReplacesNewerFile" \notin Bugs THEN UNCHANGED <<file, sealMade>>
       ELSE /\ file' = [kind |-> "ours", masks |-> next.masks \/ next.doubt, grants |-> next.grants,
                        seal |-> IF seals THEN "valid" ELSE "none"]
            /\ sealMade' = (sealMade \/ seals)
Edit(grants) ==
    /\ Running /\ grants # app.grants /\ app' = [app EXCEPT !.grants = grants]
    /\ Save(app') /\ UNCHANGED wanted
\* The first choice is saved even when it is what the app does anyway.
ChooseMasking(on) ==
    /\ Running /\ app' = [app EXCEPT !.masks = on, !.doubt = FALSE]
    /\ Save(app') /\ wanted' = (on /\ (wanted \/ ~app.newer))
Reset ==
    /\ Running /\ app' = [Closed EXCEPT !.open = TRUE]
    /\ Save(app') /\ wanted' = FALSE

Tamper ==
    /\ file' \in [kind : {"missing", "damaged", "newer", "ours"}, masks : BOOLEAN, grants : BOOLEAN,
                  seal : {"none", "wrong"}]
    /\ UNCHANGED <<sealMade, app, wanted>>

\* The Keychain is reset, or the file moves to another Mac. Without its secret nothing shows any more
\* that Recortia ever sealed a file, or what the person chose.
LoseSecret ==
    /\ sealMade' = FALSE /\ wanted' = FALSE
    /\ file' = [file EXCEPT !.seal = IF @ = "valid" THEN "wrong" ELSE @]
    /\ UNCHANGED app

Next == Launch \/ Quit \/ Reset \/ Tamper \/ LoseSecret \/ \E on \in BOOLEAN : Edit(on) \/ ChooseMasking(on)
Spec == Init /\ [][Next]_vars

\* Only the person turns masking off again.
MaskingStaysOn == Running /\ wanted => app.masks \/ app.doubt
GrantsAreSealed == [][Launch /\ app'.grants => file.seal = "valid"]_vars
DoubtIsNeverSealed == Running /\ app.doubt => file.seal # "valid"
\* Going back to an older Recortia does not cost the person the newer one's settings.
NewerFileIsKept ==
    [][app.newer /\ (\E on \in BOOLEAN : Edit(on) \/ ChooseMasking(on)) => UNCHANGED file]_vars
====
