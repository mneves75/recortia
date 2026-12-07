---- MODULE QuickActionsLifecycle ----
EXTENDS Naturals

CONSTANTS MaxCapId, MaxGen, MaxTime, Timeout

VARIABLES
    phase,
    captureId,
    preparingPin,
    isActing,
    isPointerInside,
    isPointerInsidePreview,
    isPreviewKey,
    previewInFlight,
    previewReqCap,
    hasExpandedPreview,
    textCopyInFlight,
    textCopyReqCap,
    timerGen,
    timerArmed,
    timerDeadline,
    now,
    timeoutEnabled,
    assetState,
    clipboardFromStale

vars == <<
    phase,
    captureId,
    preparingPin,
    isActing,
    isPointerInside,
    isPointerInsidePreview,
    isPreviewKey,
    previewInFlight,
    previewReqCap,
    hasExpandedPreview,
    textCopyInFlight,
    textCopyReqCap,
    timerGen,
    timerArmed,
    timerDeadline,
    now,
    timeoutEnabled,
    assetState,
    clipboardFromStale
>>

Captures == 1..MaxCapId

CanExpire ==
    /\ phase = "shown"
    /\ ~isActing
    /\ ~isPointerInside
    /\ ~isPointerInsidePreview
    /\ ~isPreviewKey
    /\ previewReqCap = 0

CanOpenPreview ==
    /\ phase = "shown"
    /\ ~isActing
    /\ ~previewInFlight
    /\ ~hasExpandedPreview

CanCopyText ==
    /\ phase = "shown"
    /\ ~isActing
    /\ ~textCopyInFlight

Init ==
    /\ phase = "empty"
    /\ captureId = 0
    /\ preparingPin = FALSE
    /\ isActing = FALSE
    /\ isPointerInside = FALSE
    /\ isPointerInsidePreview = FALSE
    /\ isPreviewKey = FALSE
    /\ previewInFlight = FALSE
    /\ previewReqCap = 0
    /\ hasExpandedPreview = FALSE
    /\ textCopyInFlight = FALSE
    /\ textCopyReqCap = 0
    /\ timerGen = 0
    /\ timerArmed = FALSE
    /\ timerDeadline = 0
    /\ now = 0
    /\ timeoutEnabled = TRUE
    /\ assetState = [c \in Captures |-> "new"]
    /\ clipboardFromStale = FALSE

TypeOK ==
    /\ phase \in {"empty", "holding", "shown"}
    /\ captureId \in 0..MaxCapId
    /\ preparingPin \in BOOLEAN
    /\ isActing \in BOOLEAN
    /\ isPointerInside \in BOOLEAN
    /\ isPointerInsidePreview \in BOOLEAN
    /\ isPreviewKey \in BOOLEAN
    /\ previewInFlight \in BOOLEAN
    /\ previewReqCap \in 0..MaxCapId
    /\ hasExpandedPreview \in BOOLEAN
    /\ textCopyInFlight \in BOOLEAN
    /\ textCopyReqCap \in 0..MaxCapId
    /\ timerGen \in 0..MaxGen
    /\ timerArmed \in BOOLEAN
    /\ timerDeadline \in 0..(MaxTime + Timeout)
    /\ now \in 0..MaxTime
    /\ timeoutEnabled \in BOOLEAN
    /\ assetState \in [Captures -> {"new", "held", "editor", "released"}]
    /\ clipboardFromStale \in BOOLEAN

RearmTimerVars ==
    /\ timerGen' = IF timerGen < MaxGen THEN timerGen + 1 ELSE timerGen
    /\ IF timeoutEnabled /\ CanExpire
       THEN /\ timerArmed' = TRUE
            /\ timerDeadline' = now + Timeout
       ELSE /\ timerArmed' = FALSE
            /\ timerDeadline' = 0

\* Hold a new capture, discarding & releasing any previous capture.
Hold(c, pinPrep) ==
    /\ c \in Captures
    /\ assetState[c] = "new"
    /\ pinPrep \in BOOLEAN
    /\ (phase = "empty" \/ timerGen < MaxGen)
    /\ phase' = "holding"
    /\ captureId' = c
    /\ preparingPin' = pinPrep
    /\ isActing' = FALSE
    /\ isPointerInside' = FALSE
    /\ isPointerInsidePreview' = FALSE
    /\ isPreviewKey' = FALSE
    /\ previewReqCap' = 0
    /\ hasExpandedPreview' = FALSE
    /\ textCopyReqCap' = 0
    /\ timerGen' = IF phase /= "empty" THEN timerGen + 1 ELSE timerGen
    /\ timerArmed' = FALSE
    /\ timerDeadline' = 0
    /\ assetState' = [x \in Captures |->
        IF x = c THEN "held"
        ELSE IF captureId /= 0 /\ x = captureId THEN "released"
        ELSE assetState[x]]
    /\ UNCHANGED <<previewInFlight, textCopyInFlight, now, timeoutEnabled, clipboardFromStale>>

\* Automatic batch settles and thumbnail is shown.
MarkShown ==
    /\ phase = "holding"
    /\ captureId \in Captures
    /\ timerGen < MaxGen
    /\ phase' = "shown"
    /\ preparingPin' = FALSE
    /\ timerGen' = timerGen + 1
    /\ IF timeoutEnabled /\ ~isPointerInside /\ ~isActing /\ ~isPointerInsidePreview /\ ~isPreviewKey /\ previewReqCap = 0
       THEN /\ timerArmed' = TRUE
            /\ timerDeadline' = now + Timeout
       ELSE /\ timerArmed' = FALSE
            /\ timerDeadline' = 0
    /\ UNCHANGED <<captureId, isActing, isPointerInside, isPointerInsidePreview, isPreviewKey, previewInFlight, previewReqCap, hasExpandedPreview, textCopyInFlight, textCopyReqCap, now, timeoutEnabled, assetState, clipboardFromStale>>

\* Dismiss / sleep / lock / cancel / finish-export discard: releases pixels.
Discard ==
    /\ phase \in {"holding", "shown"}
    /\ captureId \in Captures
    /\ timerGen < MaxGen
    /\ phase' = "empty"
    /\ captureId' = 0
    /\ preparingPin' = FALSE
    /\ isActing' = FALSE
    /\ isPointerInside' = FALSE
    /\ isPointerInsidePreview' = FALSE
    /\ isPreviewKey' = FALSE
    /\ previewReqCap' = 0
    /\ hasExpandedPreview' = FALSE
    /\ textCopyReqCap' = 0
    /\ timerGen' = timerGen + 1
    /\ timerArmed' = FALSE
    /\ timerDeadline' = 0
    /\ assetState' = [assetState EXCEPT ![captureId] = "released"]
    /\ UNCHANGED <<previewInFlight, textCopyInFlight, now, timeoutEnabled, clipboardFromStale>>

\* Open in Editor: hands pixels to editor without releasing.
OpenInEditor ==
    /\ phase = "shown"
    /\ captureId \in Captures
    /\ timerGen < MaxGen
    /\ phase' = "empty"
    /\ captureId' = 0
    /\ preparingPin' = FALSE
    /\ isActing' = FALSE
    /\ isPointerInside' = FALSE
    /\ isPointerInsidePreview' = FALSE
    /\ isPreviewKey' = FALSE
    /\ previewReqCap' = 0
    /\ hasExpandedPreview' = FALSE
    /\ textCopyReqCap' = 0
    /\ timerGen' = timerGen + 1
    /\ timerArmed' = FALSE
    /\ timerDeadline' = 0
    /\ assetState' = [assetState EXCEPT ![captureId] = "editor"]
    /\ UNCHANGED <<previewInFlight, textCopyInFlight, now, timeoutEnabled, clipboardFromStale>>

\* Hover state transitions.
SetPointerInside(inside) ==
    /\ captureId /= 0
    /\ inside \in BOOLEAN
    /\ isPointerInside /= inside
    /\ timerGen < MaxGen
    /\ isPointerInside' = inside
    /\ timerGen' = timerGen + 1
    /\ IF timeoutEnabled /\ phase = "shown" /\ ~isActing /\ ~inside /\ ~isPointerInsidePreview /\ ~isPreviewKey /\ previewReqCap = 0
       THEN /\ timerArmed' = TRUE
            /\ timerDeadline' = now + Timeout
       ELSE /\ timerArmed' = FALSE
            /\ timerDeadline' = 0
    /\ UNCHANGED <<phase, captureId, preparingPin, isActing, isPointerInsidePreview, isPreviewKey, previewInFlight, previewReqCap, hasExpandedPreview, textCopyInFlight, textCopyReqCap, now, timeoutEnabled, assetState, clipboardFromStale>>

\* Begin/End export/pin action.
BeginAction ==
    /\ phase = "shown"
    /\ ~isActing
    /\ timerGen < MaxGen
    /\ isActing' = TRUE
    /\ timerGen' = timerGen + 1
    /\ timerArmed' = FALSE
    /\ timerDeadline' = 0
    /\ UNCHANGED <<phase, captureId, preparingPin, isPointerInside, isPointerInsidePreview, isPreviewKey, previewInFlight, previewReqCap, hasExpandedPreview, textCopyInFlight, textCopyReqCap, now, timeoutEnabled, assetState, clipboardFromStale>>

EndAction(wrote) ==
    /\ phase = "shown"
    /\ isActing
    /\ textCopyReqCap = 0
    /\ wrote \in BOOLEAN
    /\ timerGen < MaxGen
    /\ IF wrote
       THEN /\ phase' = "empty"
            /\ captureId' = 0
            /\ preparingPin' = FALSE
            /\ isActing' = FALSE
            /\ isPointerInside' = FALSE
            /\ isPointerInsidePreview' = FALSE
            /\ isPreviewKey' = FALSE
            /\ previewReqCap' = 0
            /\ hasExpandedPreview' = FALSE
            /\ timerGen' = timerGen + 1
            /\ timerArmed' = FALSE
            /\ timerDeadline' = 0
            /\ assetState' = [assetState EXCEPT ![captureId] = "released"]
       ELSE /\ isActing' = FALSE
            /\ timerGen' = timerGen + 1
            /\ IF timeoutEnabled /\ ~isPointerInside /\ ~isPointerInsidePreview /\ ~isPreviewKey /\ previewReqCap = 0
               THEN /\ timerArmed' = TRUE
                    /\ timerDeadline' = now + Timeout
               ELSE /\ timerArmed' = FALSE
                    /\ timerDeadline' = 0
            /\ UNCHANGED <<phase, captureId, preparingPin, isPointerInside, isPointerInsidePreview, isPreviewKey, previewReqCap, hasExpandedPreview, assetState>>
    /\ UNCHANGED <<previewInFlight, textCopyInFlight, textCopyReqCap, now, timeoutEnabled, clipboardFromStale>>

\* Copy Text (OCR) lifecycle with unwind slot protection.
BeginTextCopy ==
    /\ CanCopyText
    /\ timerGen < MaxGen
    /\ isActing' = TRUE
    /\ textCopyInFlight' = TRUE
    /\ textCopyReqCap' = captureId
    /\ timerGen' = timerGen + 1
    /\ timerArmed' = FALSE
    /\ timerDeadline' = 0
    /\ UNCHANGED <<phase, captureId, preparingPin, isPointerInside, isPointerInsidePreview, isPreviewKey, previewInFlight, previewReqCap, hasExpandedPreview, now, timeoutEnabled, assetState, clipboardFromStale>>

CancelTextCopy ==
    /\ textCopyReqCap /= 0
    /\ timerGen < MaxGen
    /\ textCopyReqCap' = 0
    /\ isActing' = FALSE
    /\ timerGen' = timerGen + 1
    /\ IF timeoutEnabled /\ phase = "shown" /\ ~isPointerInside /\ ~isPointerInsidePreview /\ ~isPreviewKey /\ previewReqCap = 0
       THEN /\ timerArmed' = TRUE
            /\ timerDeadline' = now + Timeout
       ELSE /\ timerArmed' = FALSE
            /\ timerDeadline' = 0
    /\ UNCHANGED <<phase, captureId, preparingPin, isPointerInside, isPointerInsidePreview, isPreviewKey, previewInFlight, previewReqCap, hasExpandedPreview, textCopyInFlight, now, timeoutEnabled, assetState, clipboardFromStale>>

FinishTextCopy ==
    /\ textCopyInFlight
    /\ textCopyInFlight' = FALSE
    /\ IF textCopyReqCap /= 0 /\ textCopyReqCap = captureId
       THEN /\ clipboardFromStale' = clipboardFromStale \/ (phase /= "shown" \/ assetState[captureId] /= "held")
            /\ textCopyReqCap' = 0
            /\ isActing' = FALSE
            /\ timerGen' = IF timerGen < MaxGen THEN timerGen + 1 ELSE timerGen
            /\ IF timeoutEnabled /\ phase = "shown" /\ ~isPointerInside /\ ~isPointerInsidePreview /\ ~isPreviewKey /\ previewReqCap = 0
               THEN /\ timerArmed' = TRUE
                    /\ timerDeadline' = now + Timeout
               ELSE /\ timerArmed' = FALSE
                    /\ timerDeadline' = 0
       ELSE /\ textCopyReqCap' = 0
            /\ UNCHANGED <<isActing, timerGen, timerArmed, timerDeadline, clipboardFromStale>>
    /\ UNCHANGED <<phase, captureId, preparingPin, isPointerInside, isPointerInsidePreview, isPreviewKey, previewInFlight, previewReqCap, hasExpandedPreview, now, timeoutEnabled, assetState>>

\* Expanded preview lifecycle with unwind slot protection.
BeginPreview ==
    /\ CanOpenPreview
    /\ timerGen < MaxGen
    /\ previewInFlight' = TRUE
    /\ previewReqCap' = captureId
    /\ timerGen' = timerGen + 1
    /\ timerArmed' = FALSE
    /\ timerDeadline' = 0
    /\ UNCHANGED <<phase, captureId, preparingPin, isActing, isPointerInside, isPointerInsidePreview, isPreviewKey, hasExpandedPreview, textCopyInFlight, textCopyReqCap, now, timeoutEnabled, assetState, clipboardFromStale>>

FinishPreview(ok) ==
    /\ previewInFlight
    /\ ok \in BOOLEAN
    /\ previewInFlight' = FALSE
    /\ IF previewReqCap /= 0 /\ previewReqCap = captureId
       THEN /\ previewReqCap' = 0
            /\ hasExpandedPreview' = ok
            /\ timerGen' = IF timerGen < MaxGen THEN timerGen + 1 ELSE timerGen
            /\ IF timeoutEnabled /\ phase = "shown" /\ ~isActing /\ ~isPointerInside /\ ~isPointerInsidePreview /\ ~isPreviewKey
               THEN /\ timerArmed' = TRUE
                    /\ timerDeadline' = now + Timeout
               ELSE /\ timerArmed' = FALSE
                    /\ timerDeadline' = 0
       ELSE /\ previewReqCap' = 0
            /\ UNCHANGED <<hasExpandedPreview, timerGen, timerArmed, timerDeadline>>
    /\ UNCHANGED <<phase, captureId, preparingPin, isActing, isPointerInside, isPointerInsidePreview, isPreviewKey, textCopyInFlight, textCopyReqCap, now, timeoutEnabled, assetState, clipboardFromStale>>

ClosePreview ==
    /\ (previewReqCap /= 0 \/ hasExpandedPreview)
    /\ previewReqCap' = 0
    /\ hasExpandedPreview' = FALSE
    /\ isPointerInsidePreview' = FALSE
    /\ isPreviewKey' = FALSE
    /\ timerGen' = IF timerGen < MaxGen THEN timerGen + 1 ELSE timerGen
    /\ IF timeoutEnabled /\ phase = "shown" /\ ~isActing /\ ~isPointerInside
       THEN /\ timerArmed' = TRUE
            /\ timerDeadline' = now + Timeout
       ELSE /\ timerArmed' = FALSE
            /\ timerDeadline' = 0
    /\ UNCHANGED <<phase, captureId, preparingPin, isActing, isPointerInside, previewInFlight, textCopyInFlight, textCopyReqCap, now, timeoutEnabled, assetState, clipboardFromStale>>

\* Timer expiry (gated by monotonic deadline and CanExpire).
TimerExpire ==
    /\ timerArmed
    /\ CanExpire
    /\ now >= timerDeadline
    /\ captureId \in Captures
    /\ phase' = "empty"
    /\ captureId' = 0
    /\ preparingPin' = FALSE
    /\ isActing' = FALSE
    /\ isPointerInside' = FALSE
    /\ isPointerInsidePreview' = FALSE
    /\ isPreviewKey' = FALSE
    /\ previewReqCap' = 0
    /\ hasExpandedPreview' = FALSE
    /\ textCopyReqCap' = 0
    /\ timerGen' = IF timerGen < MaxGen THEN timerGen + 1 ELSE timerGen
    /\ timerArmed' = FALSE
    /\ timerDeadline' = 0
    /\ assetState' = [assetState EXCEPT ![captureId] = "released"]
    /\ UNCHANGED <<previewInFlight, textCopyInFlight, now, timeoutEnabled, clipboardFromStale>>

ToggleTimeoutSetting(en) ==
    /\ en \in BOOLEAN
    /\ timeoutEnabled /= en
    /\ timeoutEnabled' = en
    /\ UNCHANGED <<phase, captureId, preparingPin, isActing, isPointerInside, isPointerInsidePreview, isPreviewKey, previewInFlight, previewReqCap, hasExpandedPreview, textCopyInFlight, textCopyReqCap, timerGen, timerArmed, timerDeadline, now, assetState, clipboardFromStale>>

AdvanceClock ==
    /\ now < MaxTime
    /\ now' = now + 1
    /\ UNCHANGED <<phase, captureId, preparingPin, isActing, isPointerInside, isPointerInsidePreview, isPreviewKey, previewInFlight, previewReqCap, hasExpandedPreview, textCopyInFlight, textCopyReqCap, timerGen, timerArmed, timerDeadline, timeoutEnabled, assetState, clipboardFromStale>>

TerminalQuiescence ==
    /\ phase = "empty"
    /\ ~previewInFlight
    /\ ~textCopyInFlight
    /\ (now = MaxTime \/ timerGen = MaxGen \/ (\A c \in Captures : assetState[c] /= "new"))
    /\ UNCHANGED vars

Next ==
    \/ \E c \in Captures, p \in BOOLEAN : Hold(c, p)
    \/ MarkShown
    \/ Discard
    \/ OpenInEditor
    \/ \E ins \in BOOLEAN : SetPointerInside(ins)
    \/ BeginAction
    \/ \E w \in BOOLEAN : EndAction(w)
    \/ BeginTextCopy
    \/ CancelTextCopy
    \/ FinishTextCopy
    \/ BeginPreview
    \/ \E ok \in BOOLEAN : FinishPreview(ok)
    \/ ClosePreview
    \/ TimerExpire
    \/ \E en \in BOOLEAN : ToggleTimeoutSetting(en)
    \/ AdvanceClock
    \/ TerminalQuiescence

\* Safety Invariants
EmptyHasNoCapture ==
    (phase = "empty") => (captureId = 0 /\ ~isActing /\ ~preparingPin /\ ~timerArmed)

HeldAssetExclusive ==
    /\ (phase /= "empty" => (captureId \in Captures /\ assetState[captureId] = "held"))
    /\ (phase = "empty" => \A c \in Captures : assetState[c] /= "held")
    /\ (\A c1, c2 \in Captures : (assetState[c1] = "held" /\ assetState[c2] = "held") => c1 = c2)

HoverOrActingDisarmsTimer ==
    (isPointerInside \/ isActing \/ previewReqCap /= 0) => ~timerArmed

NoStaleClipboardWrite ==
    ~clipboardFromStale

Fairness ==
    /\ WF_vars(FinishTextCopy)
    /\ WF_vars(FinishPreview(TRUE) \/ FinishPreview(FALSE))
    /\ WF_vars(TimerExpire)

Spec == Init /\ [][Next]_vars /\ Fairness

InFlightTasksEventuallyUnwind ==
    /\ textCopyInFlight ~> ~textCopyInFlight
    /\ previewInFlight ~> ~previewInFlight

====
