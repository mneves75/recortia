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
    app,       \* what a running Recortia holds; doubt: treats masking as on until the person decides
    wanted     \* the last masking choice Recortia sealed for the person was on
vars == <<file, sealMade, app, wanted>>

Closed == [kind |-> "closed", masks |-> FALSE, grants |-> FALSE, doubt |-> FALSE]
Running == app # Closed

Init ==
    /\ file = [kind |-> "missing", masks |-> FALSE, grants |-> FALSE, seal |-> "none"]
    /\ sealMade = FALSE /\ app = Closed /\ wanted = FALSE

\* A file of a newer Recortia is unreadable here, and so is a damaged one.
Launch ==
    LET known == file.seal # "none" \/ (sealMade /\ "keychainIsNotAsked" \notin Bugs)
        readable == file.kind = "ours"
        doubt == IF readable THEN file.seal # "valid" /\ (file.grants \/ known) ELSE known
    IN /\ app' = [kind |-> file.kind, masks |-> readable /\ file.masks, doubt |-> doubt,
                  grants |-> readable /\ file.grants /\ (~doubt \/ "unsealedGrantCounts" \in Bugs)]
       /\ UNCHANGED <<file, sealMade, wanted>>
Quit == app' = Closed /\ UNCHANGED <<file, sealMade, wanted>>

\* While in doubt the file keeps masking on for the next launch, and stays without a seal.
Save(next) ==
    LET seals == ~next.doubt \/ "editSealsDoubt" \in Bugs
    IN IF next.kind = "newer" /\ "editReplacesNewerFile" \notin Bugs THEN UNCHANGED <<file, sealMade>>
       ELSE /\ file' = [kind |-> "ours", masks |-> next.masks \/ next.doubt, grants |-> next.grants,
                        seal |-> IF seals THEN "valid" ELSE "none"]
            /\ sealMade' = (sealMade \/ seals)
Edit(grants) ==
    /\ Running /\ app' = [app EXCEPT !.grants = grants]
    /\ Save(app') /\ UNCHANGED wanted
ChooseMasking(on) ==
    /\ Running /\ app' = [app EXCEPT !.masks = on, !.doubt = FALSE]
    /\ Save(app') /\ wanted' = (on /\ (wanted \/ app.kind # "newer"))
Reset ==
    /\ Running /\ app' = [kind |-> "ours", masks |-> FALSE, grants |-> FALSE, doubt |-> FALSE]
    /\ Save(app') /\ wanted' = FALSE

Tamper ==
    /\ file' \in [kind : {"missing", "damaged", "newer", "ours"}, masks : BOOLEAN, grants : BOOLEAN,
                  seal : {"none", "wrong"}]
    /\ UNCHANGED <<sealMade, app, wanted>>

Next == Launch \/ Quit \/ Reset \/ Tamper \/ \E on \in BOOLEAN : Edit(on) \/ ChooseMasking(on)
Spec == Init /\ [][Next]_vars

\* Only the person turns masking off again.
MaskingStaysOn == Running /\ wanted => app.masks \/ app.doubt
GrantsAreSealed == [][Launch /\ app'.grants => file.seal = "valid"]_vars
DoubtIsNeverSealed == Running /\ app.doubt => file.seal # "valid"
\* Going back to an older Recortia does not cost the person the newer one's settings.
NewerFileIsKept ==
    [][app.kind = "newer" /\ (\E on \in BOOLEAN : Edit(on) \/ ChooseMasking(on)) => UNCHANGED file]_vars
====
