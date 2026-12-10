---- MODULE PinHoverFade ----
EXTENDS Integers

CONSTANT MaxGen

VARIABLES
    isClosed,
    isClickThrough,
    pointerInside,
    isFaded,
    monitorActive,
    generation

vars == <<isClosed, isClickThrough, pointerInside, isFaded, monitorActive, generation>>

Init ==
    /\ isClosed = FALSE
    /\ isClickThrough = FALSE
    /\ pointerInside = FALSE
    /\ isFaded = FALSE
    /\ monitorActive = FALSE
    /\ generation = 0

Reconfigure(clickThrough, inside) ==
    /\ generation < MaxGen
    /\ isClickThrough' = clickThrough
    /\ IF isClosed \/ ~clickThrough THEN
          /\ generation' = generation + 1
          /\ pointerInside' = inside
          /\ monitorActive' = FALSE
          /\ isFaded' = FALSE
       ELSE IF monitorActive THEN
          /\ UNCHANGED <<generation, pointerInside, monitorActive, isFaded>>
       ELSE
          /\ generation' = generation + 1
          /\ pointerInside' = inside
          /\ monitorActive' = TRUE
          /\ isFaded' = inside
    /\ UNCHANGED <<isClosed>>

PointerMoved(inside, gen) ==
    /\ pointerInside' = IF ~isClosed /\ isClickThrough /\ monitorActive /\ gen = generation THEN inside ELSE pointerInside
    /\ isFaded' = IF ~isClosed /\ isClickThrough /\ monitorActive /\ gen = generation THEN inside ELSE isFaded
    /\ UNCHANGED <<isClosed, isClickThrough, monitorActive, generation>>

ClosePin ==
    /\ ~isClosed
    /\ generation < MaxGen
    /\ isClosed' = TRUE
    /\ generation' = generation + 1
    /\ monitorActive' = FALSE
    /\ isFaded' = FALSE
    /\ UNCHANGED <<isClickThrough, pointerInside>>

Next ==
    \/ \E ct, inside \in {TRUE, FALSE}: Reconfigure(ct, inside)
    \/ \E inside \in {TRUE, FALSE}, gen \in 0..MaxGen: PointerMoved(inside, gen)
    \/ ClosePin

Spec ==
    /\ Init
    /\ [][Next]_vars

TypeOK ==
    /\ isClosed \in BOOLEAN
    /\ isClickThrough \in BOOLEAN
    /\ pointerInside \in BOOLEAN
    /\ isFaded \in BOOLEAN
    /\ monitorActive \in BOOLEAN
    /\ generation \in 0..MaxGen

ClosedNeverActiveOrFaded ==
    isClosed => (~monitorActive /\ ~isFaded)

NonClickThroughNeverActiveOrFaded ==
    ~isClickThrough => (~monitorActive /\ ~isFaded)

FadedRequiresMonitorActive ==
    isFaded => (monitorActive /\ isClickThrough /\ ~isClosed)

====
