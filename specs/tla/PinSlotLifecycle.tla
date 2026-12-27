---- MODULE PinSlotLifecycle ----
\* Pins on screen (PIN-01, RED-03). A pin is rendered before it appears and its image is registered
\* again before it opens in an editor. Meanwhile the masks can change, every pin can close, or the
\* screen can lock.
EXTENDS Naturals, FiniteSets

\* BUG rendersNotCounted breaks ImagesBounded
\* BUG budgetNotChecked breaks PixelsBounded
\* BUG loweredPinStaysThrough breaks ThroughNeedsOnTop
\* BUG lateRenderKeepsOldMasks breaks MasksAreCurrent
\* BUG lateRenderSurvivesCloseAll breaks CloseAllIsFinal
\* BUG lockDropsPins breaks LockKeepsPins
\* BUG closedPinReopens breaks OnlyPinsReopen
CONSTANTS Bugs, MaxPins, MaxPixels

VARIABLES
    masks,       \* version of the document's masks
    closings,    \* how often every pin was closed or the screen locked
    pins,
    renders,     \* pins that are being rendered
    reopening,   \* pins whose image is being registered again
    opened,      \* the pin whose image an editor opened last, or 0 when it was closed meanwhile
    created
vars == <<masks, closings, pins, renders, reopening, opened, created>>

RECURSIVE Pixels(_)
Pixels(set) == IF set = {} THEN 0 ELSE LET one == CHOOSE p \in set : TRUE IN one.pixels + Pixels(set \ {one})

Init ==
    /\ masks = 0 /\ closings = 0 /\ created = 0
    /\ pins = {} /\ renders = {} /\ reopening = {} /\ opened = 0

\* The render keeps its place until it is done, whatever happens meanwhile: its image is in memory.
HasPlace == Cardinality(pins) + (IF "rendersNotCounted" \in Bugs THEN 0 ELSE Cardinality(renders)) < MaxPins
Fits(pixels) == Pixels(pins) + pixels <= MaxPixels \/ "budgetNotChecked" \in Bugs
New(pixels) ==
    [id |-> created + 1, masks |-> masks, closings |-> closings, pixels |-> pixels, onTop |-> FALSE, through |-> FALSE]

Render(pixels) ==
    /\ HasPlace /\ renders' = renders \cup {New(pixels)} /\ created' = created + 1
    /\ UNCHANGED <<masks, closings, pins, reopening, opened>>
Rendered(ok) ==
    /\ \E pin \in renders :
       /\ renders' = renders \ {pin}
       /\ pins' = IF /\ ok /\ Fits(pin.pixels)
                     /\ pin.masks = masks \/ "lateRenderKeepsOldMasks" \in Bugs
                     /\ pin.closings = closings \/ "lateRenderSurvivesCloseAll" \in Bugs
                  THEN pins \cup {pin} ELSE pins
    /\ UNCHANGED <<masks, closings, reopening, opened, created>>
\* An image that is already rendered, such as recognized text.
Add(pixels) ==
    /\ HasPlace /\ Fits(pixels) /\ pins' = pins \cup {New(pixels)} /\ created' = created + 1
    /\ UNCHANGED <<masks, closings, renders, reopening, opened>>
ChangeMasks ==
    /\ masks' = masks + 1 /\ pins' = {}
    /\ UNCHANGED <<closings, renders, reopening, opened, created>>
Close ==
    /\ \E pin \in pins : pins' = pins \ {pin}
    /\ UNCHANGED <<masks, closings, renders, reopening, opened, created>>
CloseAll ==
    /\ closings' = closings + 1 /\ pins' = {}
    /\ UNCHANGED <<masks, renders, reopening, opened, created>>
\* A pin still rendering never appears after a lock or a sleep. The pins on screen stay.
Lock ==
    /\ closings' = closings + 1
    /\ pins' = IF "lockDropsPins" \in Bugs THEN {} ELSE {[pin EXCEPT !.closings = closings + 1] : pin \in pins}
    /\ UNCHANGED <<masks, renders, reopening, opened, created>>
KeepOnTop(on) ==
    /\ \E pin \in pins : pins' = (pins \ {pin}) \cup
         {[pin EXCEPT !.onTop = on, !.through = @ /\ (on \/ "loweredPinStaysThrough" \in Bugs)]}
    /\ UNCHANGED <<masks, closings, renders, reopening, opened, created>>
ClickThrough(on) ==
    /\ \E pin \in pins : pins' = (pins \ {pin}) \cup {[pin EXCEPT !.through = on /\ pin.onTop]}
    /\ UNCHANGED <<masks, closings, renders, reopening, opened, created>>
Unlock ==
    /\ pins' = {[pin EXCEPT !.through = FALSE] : pin \in pins}
    /\ UNCHANGED <<masks, closings, renders, reopening, opened, created>>
Reopen ==
    /\ \E pin \in pins : reopening' = reopening \cup {pin.id}
    /\ UNCHANGED <<masks, closings, pins, renders, opened, created>>
Registered ==
    /\ \E id \in reopening :
       /\ reopening' = reopening \ {id}
       /\ opened' = IF (\E pin \in pins : pin.id = id) \/ "closedPinReopens" \in Bugs THEN id ELSE 0
    /\ UNCHANGED <<masks, closings, pins, renders, created>>

Next ==
    \/ \E pixels \in 1..2 : Render(pixels) \/ Add(pixels)
    \/ \E yes \in BOOLEAN : Rendered(yes) \/ KeepOnTop(yes) \/ ClickThrough(yes)
    \/ Close \/ Reopen \/ Registered \/ ChangeMasks \/ CloseAll \/ Lock \/ Unlock
Spec == Init /\ [][Next]_vars
Bounds == created <= 3 /\ masks <= 1 /\ closings <= 1

ImagesBounded == Cardinality(pins) + Cardinality(renders) <= MaxPins
PixelsBounded == Pixels(pins) <= MaxPixels
\* Clicks would bring the window below in front of a click-through pin that is not kept on top.
ThroughNeedsOnTop == \A pin \in pins : pin.through => pin.onTop
MasksAreCurrent == \A pin \in pins : pin.masks = masks
LockKeepsPins == [][Lock => Cardinality(pins') = Cardinality(pins)]_vars
CloseAllIsFinal == \A pin \in pins : pin.closings = closings
OnlyPinsReopen ==
    [][Registered /\ opened' # 0 => \E pin \in pins : pin.id = opened']_vars
====
