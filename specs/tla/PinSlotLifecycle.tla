---- MODULE PinSlotLifecycle ----
EXTENDS Naturals

CONSTANTS MaxPins, MaxPixels, MaxEpoch, MaxGen

Slots == 1..MaxPins
Workers == {"w1", "w2"}

VARIABLES
    docEpoch,
    slotActive,
    slotEpoch,
    slotPixels,
    slotHasURL,
    slotKeepsOnTop,
    slotClickThrough,
    pendingRenders,
    requestGen,
    renderPhase,
    renderGen,
    renderEpoch,
    renderPixels,
    reopenPhase,
    reopenSlot,
    reopenGen,
    reopenEpoch,
    reopenedStale,
    assetLeaked

vars == <<
    docEpoch,
    slotActive,
    slotEpoch,
    slotPixels,
    slotHasURL,
    slotKeepsOnTop,
    slotClickThrough,
    pendingRenders,
    requestGen,
    renderPhase,
    renderGen,
    renderEpoch,
    renderPixels,
    reopenPhase,
    reopenSlot,
    reopenGen,
    reopenEpoch,
    reopenedStale,
    assetLeaked
>>

RECURSIVE SumActive(_, _)
SumActive(i, f) ==
    IF i > MaxPins THEN 0
    ELSE (IF slotActive[i] THEN f[i] ELSE 0) + SumActive(i + 1, f)

ActiveCount ==
    SumActive(1, [s \in Slots |-> 1])

TotalPixels ==
    SumActive(1, slotPixels)

Init ==
    /\ docEpoch = 0
    /\ slotActive = [s \in Slots |-> FALSE]
    /\ slotEpoch = [s \in Slots |-> 0]
    /\ slotPixels = [s \in Slots |-> 0]
    /\ slotHasURL = [s \in Slots |-> FALSE]
    /\ slotKeepsOnTop = [s \in Slots |-> FALSE]
    /\ slotClickThrough = [s \in Slots |-> FALSE]
    /\ pendingRenders = 0
    /\ requestGen = 0
    /\ renderPhase = [w \in Workers |-> "idle"]
    /\ renderGen = [w \in Workers |-> 0]
    /\ renderEpoch = [w \in Workers |-> 0]
    /\ renderPixels = [w \in Workers |-> 1]
    /\ reopenPhase = "idle"
    /\ reopenSlot = 0
    /\ reopenGen = 0
    /\ reopenEpoch = 0
    /\ reopenedStale = FALSE
    /\ assetLeaked = FALSE

TypeOK ==
    /\ docEpoch \in 0..MaxEpoch
    /\ slotActive \in [Slots -> BOOLEAN]
    /\ slotEpoch \in [Slots -> 0..MaxEpoch]
    /\ slotPixels \in [Slots -> 0..2]
    /\ slotHasURL \in [Slots -> BOOLEAN]
    /\ slotKeepsOnTop \in [Slots -> BOOLEAN]
    /\ slotClickThrough \in [Slots -> BOOLEAN]
    /\ pendingRenders \in 0..MaxPins
    /\ requestGen \in 0..MaxGen
    /\ renderPhase \in [Workers -> {"idle", "rendering"}]
    /\ renderGen \in [Workers -> 0..MaxGen]
    /\ renderEpoch \in [Workers -> 0..MaxEpoch]
    /\ renderPixels \in [Workers -> 1..2]
    /\ reopenPhase \in {"idle", "registering", "opened", "rejected"}
    /\ reopenSlot \in 0..MaxPins
    /\ reopenGen \in 0..MaxGen
    /\ reopenEpoch \in 0..MaxEpoch
    /\ reopenedStale \in BOOLEAN
    /\ assetLeaked \in BOOLEAN

ClearSlot(s) ==
    /\ slotActive' = [slotActive EXCEPT ![s] = FALSE]
    /\ slotEpoch' = [slotEpoch EXCEPT ![s] = 0]
    /\ slotPixels' = [slotPixels EXCEPT ![s] = 0]
    /\ slotHasURL' = [slotHasURL EXCEPT ![s] = FALSE]
    /\ slotKeepsOnTop' = [slotKeepsOnTop EXCEPT ![s] = FALSE]
    /\ slotClickThrough' = [slotClickThrough EXCEPT ![s] = FALSE]

\* PinsModel.pin: reserve a slot before async render.
BeginRender(w, pix) ==
    /\ w \in Workers
    /\ pix \in 1..2
    /\ renderPhase[w] = "idle"
    /\ ActiveCount + pendingRenders < MaxPins
    /\ pendingRenders' = pendingRenders + 1
    /\ renderPhase' = [renderPhase EXCEPT ![w] = "rendering"]
    /\ renderGen' = [renderGen EXCEPT ![w] = requestGen]
    /\ renderEpoch' = [renderEpoch EXCEPT ![w] = docEpoch]
    /\ renderPixels' = [renderPixels EXCEPT ![w] = pix]
    /\ UNCHANGED <<docEpoch, slotActive, slotEpoch, slotPixels, slotHasURL, slotKeepsOnTop, slotClickThrough, requestGen, reopenPhase, reopenSlot, reopenGen, reopenEpoch, reopenedStale, assetLeaked>>

\* Async render finishes; inserts only if generation, epoch, pin cap, and pixel budget still hold.
FinishRender(w, s, ok, hasURL) ==
    /\ w \in Workers
    /\ s \in Slots
    /\ ok \in BOOLEAN
    /\ hasURL \in BOOLEAN
    /\ renderPhase[w] = "rendering"
    /\ pendingRenders' = pendingRenders - 1
    /\ renderPhase' = [renderPhase EXCEPT ![w] = "idle"]
    /\ renderGen' = [renderGen EXCEPT ![w] = 0]
    /\ renderEpoch' = [renderEpoch EXCEPT ![w] = 0]
    /\ renderPixels' = [renderPixels EXCEPT ![w] = 1]
    /\ IF ok
          /\ renderGen[w] = requestGen
          /\ renderEpoch[w] = docEpoch
          /\ ~slotActive[s]
          /\ ActiveCount < MaxPins
          /\ TotalPixels + renderPixels[w] <= MaxPixels
       THEN /\ slotActive' = [slotActive EXCEPT ![s] = TRUE]
            /\ slotEpoch' = [slotEpoch EXCEPT ![s] = renderEpoch[w]]
            /\ slotPixels' = [slotPixels EXCEPT ![s] = renderPixels[w]]
            /\ slotHasURL' = [slotHasURL EXCEPT ![s] = hasURL]
            /\ slotKeepsOnTop' = [slotKeepsOnTop EXCEPT ![s] = FALSE]
            /\ slotClickThrough' = [slotClickThrough EXCEPT ![s] = FALSE]
       ELSE UNCHANGED <<slotActive, slotEpoch, slotPixels, slotHasURL, slotKeepsOnTop, slotClickThrough>>
    /\ UNCHANGED <<docEpoch, requestGen, reopenPhase, reopenSlot, reopenGen, reopenEpoch, reopenedStale, assetLeaked>>

\* PinsModel.add: direct insertion respecting canAddPin and pixel budget.
AddPin(s, pix, hasURL) ==
    /\ s \in Slots
    /\ pix \in 1..2
    /\ hasURL \in BOOLEAN
    /\ ~slotActive[s]
    /\ ActiveCount + pendingRenders < MaxPins
    /\ TotalPixels + pix <= MaxPixels
    /\ slotActive' = [slotActive EXCEPT ![s] = TRUE]
    /\ slotEpoch' = [slotEpoch EXCEPT ![s] = docEpoch]
    /\ slotPixels' = [slotPixels EXCEPT ![s] = pix]
    /\ slotHasURL' = [slotHasURL EXCEPT ![s] = hasURL]
    /\ slotKeepsOnTop' = [slotKeepsOnTop EXCEPT ![s] = FALSE]
    /\ slotClickThrough' = [slotClickThrough EXCEPT ![s] = FALSE]
    /\ UNCHANGED <<docEpoch, pendingRenders, requestGen, renderPhase, renderGen, renderEpoch, renderPixels, reopenPhase, reopenSlot, reopenGen, reopenEpoch, reopenedStale, assetLeaked>>

ClosePin(s) ==
    /\ s \in Slots
    /\ slotActive[s]
    /\ ClearSlot(s)
    /\ UNCHANGED <<docEpoch, pendingRenders, requestGen, renderPhase, renderGen, renderEpoch, renderPixels, reopenPhase, reopenSlot, reopenGen, reopenEpoch, reopenedStale, assetLeaked>>

CloseAll ==
    /\ requestGen < MaxGen
    /\ requestGen' = requestGen + 1
    /\ slotActive' = [s \in Slots |-> FALSE]
    /\ slotEpoch' = [s \in Slots |-> 0]
    /\ slotPixels' = [s \in Slots |-> 0]
    /\ slotHasURL' = [s \in Slots |-> FALSE]
    /\ slotKeepsOnTop' = [s \in Slots |-> FALSE]
    /\ slotClickThrough' = [s \in Slots |-> FALSE]
    /\ UNCHANGED <<docEpoch, pendingRenders, renderPhase, renderGen, renderEpoch, renderPixels, reopenPhase, reopenSlot, reopenGen, reopenEpoch, reopenedStale, assetLeaked>>

\* Privacy epoch advances (new redaction/mask change) and drops pins from older epochs.
InvalidateOlderEpoch ==
    /\ docEpoch < MaxEpoch
    /\ docEpoch' = docEpoch + 1
    /\ slotActive' = [s \in Slots |-> slotActive[s] /\ slotEpoch[s] >= docEpoch + 1]
    /\ slotEpoch' = [s \in Slots |-> IF slotActive[s] /\ slotEpoch[s] >= docEpoch + 1 THEN slotEpoch[s] ELSE 0]
    /\ slotPixels' = [s \in Slots |-> IF slotActive[s] /\ slotEpoch[s] >= docEpoch + 1 THEN slotPixels[s] ELSE 0]
    /\ slotHasURL' = [s \in Slots |-> slotHasURL[s] /\ slotActive[s] /\ slotEpoch[s] >= docEpoch + 1]
    /\ slotKeepsOnTop' = [s \in Slots |-> slotKeepsOnTop[s] /\ slotActive[s] /\ slotEpoch[s] >= docEpoch + 1]
    /\ slotClickThrough' = [s \in Slots |-> slotClickThrough[s] /\ slotActive[s] /\ slotEpoch[s] >= docEpoch + 1]
    /\ UNCHANGED <<pendingRenders, requestGen, renderPhase, renderGen, renderEpoch, renderPixels, reopenPhase, reopenSlot, reopenGen, reopenEpoch, reopenedStale, assetLeaked>>

SetKeepsOnTop(s, on) ==
    /\ s \in Slots
    /\ on \in BOOLEAN
    /\ slotActive[s]
    /\ slotKeepsOnTop[s] /= on
    /\ slotKeepsOnTop' = [slotKeepsOnTop EXCEPT ![s] = on]
    /\ slotClickThrough' = [slotClickThrough EXCEPT ![s] = IF on THEN slotClickThrough[s] ELSE FALSE]
    /\ UNCHANGED <<docEpoch, slotActive, slotEpoch, slotPixels, slotHasURL, pendingRenders, requestGen, renderPhase, renderGen, renderEpoch, renderPixels, reopenPhase, reopenSlot, reopenGen, reopenEpoch, reopenedStale, assetLeaked>>

SetClickThrough(s, on) ==
    /\ s \in Slots
    /\ on \in BOOLEAN
    /\ slotActive[s]
    /\ slotClickThrough[s] /= (on /\ slotKeepsOnTop[s])
    /\ slotClickThrough' = [slotClickThrough EXCEPT ![s] = on /\ slotKeepsOnTop[s]]
    /\ UNCHANGED <<docEpoch, slotActive, slotEpoch, slotPixels, slotHasURL, slotKeepsOnTop, pendingRenders, requestGen, renderPhase, renderGen, renderEpoch, renderPixels, reopenPhase, reopenSlot, reopenGen, reopenEpoch, reopenedStale, assetLeaked>>

UnlockAll ==
    /\ \E s \in Slots : slotClickThrough[s]
    /\ slotClickThrough' = [s \in Slots |-> FALSE]
    /\ UNCHANGED <<docEpoch, slotActive, slotEpoch, slotPixels, slotHasURL, slotKeepsOnTop, pendingRenders, requestGen, renderPhase, renderGen, renderEpoch, renderPixels, reopenPhase, reopenSlot, reopenGen, reopenEpoch, reopenedStale, assetLeaked>>

\* PinsModel.reopenSession TOCTOU flow.
StartReopen(s) ==
    /\ s \in Slots
    /\ reopenPhase = "idle"
    /\ slotActive[s]
    /\ reopenPhase' = "registering"
    /\ reopenSlot' = s
    /\ reopenGen' = requestGen
    /\ reopenEpoch' = slotEpoch[s]
    /\ UNCHANGED <<docEpoch, slotActive, slotEpoch, slotPixels, slotHasURL, slotKeepsOnTop, slotClickThrough, pendingRenders, requestGen, renderPhase, renderGen, renderEpoch, renderPixels, reopenedStale, assetLeaked>>

FinishReopen ==
    /\ reopenPhase = "registering"
    /\ IF reopenGen = requestGen /\ slotActive[reopenSlot] /\ slotEpoch[reopenSlot] = reopenEpoch
       THEN /\ reopenPhase' = "opened"
            /\ reopenedStale' = reopenedStale \/ (slotEpoch[reopenSlot] < docEpoch)
            /\ UNCHANGED assetLeaked
       ELSE /\ reopenPhase' = "rejected"
            /\ UNCHANGED <<reopenedStale, assetLeaked>>
    /\ UNCHANGED <<docEpoch, slotActive, slotEpoch, slotPixels, slotHasURL, slotKeepsOnTop, slotClickThrough, pendingRenders, requestGen, renderPhase, renderGen, renderEpoch, renderPixels, reopenSlot, reopenGen, reopenEpoch>>

ResetReopen ==
    /\ reopenPhase \in {"opened", "rejected"}
    /\ reopenPhase' = "idle"
    /\ reopenSlot' = 0
    /\ reopenGen' = 0
    /\ reopenEpoch' = 0
    /\ UNCHANGED <<docEpoch, slotActive, slotEpoch, slotPixels, slotHasURL, slotKeepsOnTop, slotClickThrough, pendingRenders, requestGen, renderPhase, renderGen, renderEpoch, renderPixels, reopenedStale, assetLeaked>>

TerminalQuiescence ==
    /\ pendingRenders = 0
    /\ reopenPhase = "idle"
    /\ docEpoch = MaxEpoch
    /\ requestGen = MaxGen
    /\ UNCHANGED vars

Next ==
    \/ \E w \in Workers, pix \in 1..2 : BeginRender(w, pix)
    \/ \E w \in Workers, s \in Slots, ok \in BOOLEAN, u \in BOOLEAN : FinishRender(w, s, ok, u)
    \/ \E s \in Slots, pix \in 1..2, u \in BOOLEAN : AddPin(s, pix, u)
    \/ \E s \in Slots : ClosePin(s)
    \/ CloseAll
    \/ InvalidateOlderEpoch
    \/ \E s \in Slots, on \in BOOLEAN : SetKeepsOnTop(s, on)
    \/ \E s \in Slots, on \in BOOLEAN : SetClickThrough(s, on)
    \/ UnlockAll
    \/ \E s \in Slots : StartReopen(s)
    \/ FinishReopen
    \/ ResetReopen
    \/ TerminalQuiescence

\* Safety Invariants
PinSlotsAndReservationsBounded ==
    ActiveCount + pendingRenders <= MaxPins

PixelBudgetBounded ==
    TotalPixels <= MaxPixels

ClickThroughRequiresKeepsOnTop ==
    \A s \in Slots : slotClickThrough[s] => (slotActive[s] /\ slotKeepsOnTop[s])

NoStalePinRetained ==
    \A s \in Slots : slotActive[s] => slotEpoch[s] >= docEpoch

NoStaleReopenOrLeak ==
    ~reopenedStale /\ ~assetLeaked

Fairness ==
    /\ \A w \in Workers : WF_vars(\E s \in Slots, ok \in BOOLEAN, u \in BOOLEAN : FinishRender(w, s, ok, u))
    /\ WF_vars(FinishReopen)

Spec == Init /\ [][Next]_vars /\ Fairness

RenderReservationsEventuallyFinish ==
    \A w \in Workers : renderPhase[w] = "rendering" ~> renderPhase[w] = "idle"

ReopenEventuallyResolves ==
    (reopenPhase = "registering") ~> (reopenPhase \in {"opened", "rejected"})

====
