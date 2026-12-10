---- MODULE AppPresenceLifecycle ----
EXTENDS Integers

CONSTANT MaxHolds

VARIABLES
    holds,
    alwaysShowsInDock,
    hasSwitchableWindows,
    isAppHidden,
    closedSwitchableWindow,
    hasPreviousApp,
    policy,
    lastFocusReturned,
    lastNotifiedClosed

vars == <<holds, alwaysShowsInDock, hasSwitchableWindows, isAppHidden,
          closedSwitchableWindow, hasPreviousApp, policy,
          lastFocusReturned, lastNotifiedClosed>>

TargetPolicy(dock, windows, h) ==
    IF dock \/ windows \/ h > 0 THEN "regular" ELSE "accessory"

Init ==
    /\ holds = 0
    /\ alwaysShowsInDock = FALSE
    /\ hasSwitchableWindows = FALSE
    /\ isAppHidden = FALSE
    /\ closedSwitchableWindow = FALSE
    /\ hasPreviousApp = FALSE
    /\ policy = "accessory"
    /\ lastFocusReturned = FALSE
    /\ lastNotifiedClosed = FALSE

BeginHold ==
    /\ holds < MaxHolds
    /\ holds' = holds + 1
    /\ policy' = TargetPolicy(alwaysShowsInDock, hasSwitchableWindows, holds + 1)
    /\ lastFocusReturned' = FALSE
    /\ lastNotifiedClosed' = FALSE
    /\ UNCHANGED <<alwaysShowsInDock, hasSwitchableWindows, isAppHidden,
                   closedSwitchableWindow, hasPreviousApp>>

EndHold ==
    /\ holds > 0
    /\ LET h2 == holds - 1 IN
       /\ holds' = h2
       /\ policy' = TargetPolicy(alwaysShowsInDock, hasSwitchableWindows, h2)
       /\ closedSwitchableWindow' = FALSE
       /\ IF h2 = 0 /\ ~isAppHidden /\ ~hasSwitchableWindows THEN
             /\ lastFocusReturned' = (closedSwitchableWindow /\ hasPreviousApp)
             /\ hasPreviousApp' = IF closedSwitchableWindow /\ hasPreviousApp THEN FALSE ELSE hasPreviousApp
             /\ lastNotifiedClosed' = closedSwitchableWindow
          ELSE
             /\ lastFocusReturned' = FALSE
             /\ lastNotifiedClosed' = FALSE
             /\ UNCHANGED <<hasPreviousApp>>
    /\ UNCHANGED <<alwaysShowsInDock, hasSwitchableWindows, isAppHidden>>

SetDockPreference(val) ==
    /\ val # alwaysShowsInDock
    /\ alwaysShowsInDock' = val
    /\ policy' = TargetPolicy(val, hasSwitchableWindows, holds)
    /\ closedSwitchableWindow' = FALSE
    /\ IF holds = 0 /\ ~isAppHidden /\ ~hasSwitchableWindows THEN
          /\ lastFocusReturned' = (closedSwitchableWindow /\ hasPreviousApp)
          /\ hasPreviousApp' = IF closedSwitchableWindow /\ hasPreviousApp THEN FALSE ELSE hasPreviousApp
          /\ lastNotifiedClosed' = closedSwitchableWindow
       ELSE
          /\ lastFocusReturned' = FALSE
          /\ lastNotifiedClosed' = FALSE
          /\ UNCHANGED <<hasPreviousApp>>
    /\ UNCHANGED <<holds, hasSwitchableWindows, isAppHidden>>

SetAppHidden(hidden) ==
    /\ hidden # isAppHidden
    /\ isAppHidden' = hidden
    /\ policy' = TargetPolicy(alwaysShowsInDock, hasSwitchableWindows, holds)
    /\ closedSwitchableWindow' = FALSE
    /\ IF ~hidden /\ holds = 0 /\ ~hasSwitchableWindows THEN
          /\ lastFocusReturned' = (closedSwitchableWindow /\ hasPreviousApp)
          /\ hasPreviousApp' = IF closedSwitchableWindow /\ hasPreviousApp THEN FALSE ELSE hasPreviousApp
          /\ lastNotifiedClosed' = closedSwitchableWindow
       ELSE
          /\ lastFocusReturned' = FALSE
          /\ lastNotifiedClosed' = FALSE
          /\ UNCHANGED <<hasPreviousApp>>
    /\ UNCHANGED <<holds, alwaysShowsInDock, hasSwitchableWindows>>

PresentWindow(prevApp) ==
    /\ hasSwitchableWindows' = TRUE
    /\ closedSwitchableWindow' = FALSE
    /\ hasPreviousApp' = prevApp
    /\ policy' = TargetPolicy(alwaysShowsInDock, TRUE, holds)
    /\ lastFocusReturned' = FALSE
    /\ lastNotifiedClosed' = FALSE
    /\ UNCHANGED <<holds, alwaysShowsInDock, isAppHidden>>

NoteSwitchableWindowClosed(remaining) ==
    /\ hasSwitchableWindows
    /\ hasSwitchableWindows' = remaining
    /\ closedSwitchableWindow' = TRUE
    /\ lastFocusReturned' = FALSE
    /\ lastNotifiedClosed' = FALSE
    /\ UNCHANGED <<holds, alwaysShowsInDock, isAppHidden, hasPreviousApp, policy>>

Refresh ==
    /\ closedSwitchableWindow' = FALSE
    /\ policy' = TargetPolicy(alwaysShowsInDock, hasSwitchableWindows, holds)
    /\ IF holds = 0 /\ ~isAppHidden /\ ~hasSwitchableWindows THEN
          /\ lastFocusReturned' = (closedSwitchableWindow /\ hasPreviousApp)
          /\ hasPreviousApp' = IF closedSwitchableWindow /\ hasPreviousApp THEN FALSE ELSE hasPreviousApp
          /\ lastNotifiedClosed' = closedSwitchableWindow
       ELSE
          /\ lastFocusReturned' = FALSE
          /\ lastNotifiedClosed' = FALSE
          /\ UNCHANGED <<hasPreviousApp>>
    /\ UNCHANGED <<holds, alwaysShowsInDock, hasSwitchableWindows, isAppHidden>>

ReleaseHold ==
    /\ holds > 0
    /\ holds' = holds - 1
    /\ policy' = TargetPolicy(alwaysShowsInDock, hasSwitchableWindows, holds - 1)
    /\ lastFocusReturned' = FALSE
    /\ lastNotifiedClosed' = FALSE
    /\ UNCHANGED <<alwaysShowsInDock, hasSwitchableWindows, isAppHidden,
                   closedSwitchableWindow, hasPreviousApp>>

SyncRefresh(w, h, d, p) ==
    /\ hasSwitchableWindows' = w
    /\ isAppHidden' = h
    /\ alwaysShowsInDock' = d
    /\ closedSwitchableWindow' = FALSE
    /\ policy' = TargetPolicy(d, w, holds)
    /\ IF holds = 0 /\ ~h /\ ~w THEN
          /\ lastFocusReturned' = (closedSwitchableWindow /\ p)
          /\ hasPreviousApp' = IF closedSwitchableWindow /\ p THEN FALSE ELSE p
          /\ lastNotifiedClosed' = closedSwitchableWindow
       ELSE
          /\ lastFocusReturned' = FALSE
          /\ lastNotifiedClosed' = FALSE
          /\ hasPreviousApp' = p
    /\ UNCHANGED <<holds>>

Next ==
    \/ BeginHold
    \/ EndHold
    \/ ReleaseHold
    \/ \E b \in {TRUE, FALSE}: SetDockPreference(b)
    \/ \E b \in {TRUE, FALSE}: SetAppHidden(b)
    \/ \E b \in {TRUE, FALSE}: PresentWindow(b)
    \/ \E b \in {TRUE, FALSE}: NoteSwitchableWindowClosed(b)
    \/ Refresh
    \/ \E w, h, d, p \in {TRUE, FALSE}: SyncRefresh(w, h, d, p)

Spec ==
    /\ Init
    /\ [][Next]_vars
    /\ WF_vars(Refresh)

TypeOK ==
    /\ holds \in 0..MaxHolds
    /\ alwaysShowsInDock \in BOOLEAN
    /\ hasSwitchableWindows \in BOOLEAN
    /\ isAppHidden \in BOOLEAN
    /\ closedSwitchableWindow \in BOOLEAN
    /\ hasPreviousApp \in BOOLEAN
    /\ policy \in {"regular", "accessory"}
    /\ lastFocusReturned \in BOOLEAN
    /\ lastNotifiedClosed \in BOOLEAN

HoldOrWindowKeepsRegular ==
    (holds > 0 \/ hasSwitchableWindows \/ alwaysShowsInDock) => policy = "regular"

AccessoryImpliesNoHoldsNoWindowsNoDock ==
    (policy = "accessory") => (holds = 0 /\ ~hasSwitchableWindows /\ ~alwaysShowsInDock)

FocusReturnOnlyWhenDemotable ==
    lastFocusReturned => (~isAppHidden /\ holds = 0 /\ ~hasSwitchableWindows)

NotifyLastWindowOnlyWhenDemotable ==
    lastNotifiedClosed => (~isAppHidden /\ holds = 0 /\ ~hasSwitchableWindows)

PendingCloseClearsOnRefresh ==
    closedSwitchableWindow ~> ~closedSwitchableWindow

====
