---- MODULE CaptureMaskExport ----
EXTENDS Naturals

CONSTANTS MaxEpoch, MaxRev, MaxGen

VARIABLES
    docExists,
    docEpoch,
    docRevision,
    docMasked,
    autoMaskSetting,
    followUp,
    maskPhase,
    batchState,
    batchBaselineEpoch,
    batchBaselineRevision,
    batchHasUpload,
    exportedWhileMaskPending,
    autoExportedWhileMaskFailed,
    autoExportedUnmaskedPostUndo,
    editorOpen,
    editorMaskNoticeActive,
    quickActionsActive,
    quickActionsHoldsLink,
    pinState,
    pinEpoch,
    pinGeneration,
    pinRenderGeneration,
    pinHasUploadedURL,
    reopenPhase,
    reopenCapturedEpoch,
    reopenCapturedGen,
    reopenedStalePin,
    uploadReceiptStatus,
    receiptDestination

vars == <<
    docExists,
    docEpoch,
    docRevision,
    docMasked,
    autoMaskSetting,
    followUp,
    maskPhase,
    batchState,
    batchBaselineEpoch,
    batchBaselineRevision,
    batchHasUpload,
    exportedWhileMaskPending,
    autoExportedWhileMaskFailed,
    autoExportedUnmaskedPostUndo,
    editorOpen,
    editorMaskNoticeActive,
    quickActionsActive,
    quickActionsHoldsLink,
    pinState,
    pinEpoch,
    pinGeneration,
    pinRenderGeneration,
    pinHasUploadedURL,
    reopenPhase,
    reopenCapturedEpoch,
    reopenCapturedGen,
    reopenedStalePin,
    uploadReceiptStatus,
    receiptDestination
>>

Init ==
    /\ docExists = FALSE
    /\ docEpoch = 0
    /\ docRevision = 0
    /\ docMasked = FALSE
    /\ autoMaskSetting = FALSE
    /\ followUp = "none"
    /\ maskPhase = "none"
    /\ batchState = "none"
    /\ batchBaselineEpoch = 0
    /\ batchBaselineRevision = 0
    /\ batchHasUpload = FALSE
    /\ exportedWhileMaskPending = FALSE
    /\ autoExportedWhileMaskFailed = FALSE
    /\ autoExportedUnmaskedPostUndo = FALSE
    /\ editorOpen = FALSE
    /\ editorMaskNoticeActive = FALSE
    /\ quickActionsActive = FALSE
    /\ quickActionsHoldsLink = FALSE
    /\ pinState = "none"
    /\ pinEpoch = 0
    /\ pinGeneration = 0
    /\ pinRenderGeneration = 0
    /\ pinHasUploadedURL = FALSE
    /\ reopenPhase = "idle"
    /\ reopenCapturedEpoch = 0
    /\ reopenCapturedGen = 0
    /\ reopenedStalePin = FALSE
    /\ uploadReceiptStatus = "none"
    /\ receiptDestination = "none"

TypeOK ==
    /\ docExists \in BOOLEAN
    /\ docEpoch \in 0..MaxEpoch
    /\ docRevision \in 0..MaxRev
    /\ docMasked \in BOOLEAN
    /\ autoMaskSetting \in BOOLEAN
    /\ followUp \in {"none", "editor", "quickActions", "pin"}
    /\ maskPhase \in {"none", "pending", "done", "failed"}
    /\ batchState \in {"none", "waitingMask", "ready", "done", "skipped"}
    /\ batchBaselineEpoch \in 0..MaxEpoch
    /\ batchBaselineRevision \in 0..MaxRev
    /\ batchHasUpload \in BOOLEAN
    /\ exportedWhileMaskPending \in BOOLEAN
    /\ autoExportedWhileMaskFailed \in BOOLEAN
    /\ autoExportedUnmaskedPostUndo \in BOOLEAN
    /\ editorOpen \in BOOLEAN
    /\ editorMaskNoticeActive \in BOOLEAN
    /\ quickActionsActive \in BOOLEAN
    /\ quickActionsHoldsLink \in BOOLEAN
    /\ pinState \in {"none", "rendering", "open", "invalidated"}
    /\ pinEpoch \in 0..MaxEpoch
    /\ pinGeneration \in 0..MaxGen
    /\ pinRenderGeneration \in 0..MaxGen
    /\ pinHasUploadedURL \in BOOLEAN
    /\ reopenPhase \in {"idle", "registering", "opened", "rejected"}
    /\ reopenCapturedEpoch \in 0..MaxEpoch
    /\ reopenCapturedGen \in 0..MaxGen
    /\ reopenedStalePin \in BOOLEAN
    /\ uploadReceiptStatus \in {"none", "confirmed", "surfaced"}
    /\ receiptDestination \in {"none", "editorNotice", "quickActions", "pin", "appAlert"}

\* Synchronous CaptureFollowUp.decide when capture completes.
CaptureComplete(autoMask, afterPref, hasUpload) ==
    /\ followUp = "none"
    /\ autoMask \in BOOLEAN
    /\ afterPref \in {"editor", "quickActions", "pin"}
    /\ hasUpload \in BOOLEAN
    /\ docExists' = TRUE
    /\ docEpoch' = 0
    /\ docRevision' = 0
    /\ docMasked' = FALSE
    /\ autoMaskSetting' = autoMask
    /\ batchHasUpload' = hasUpload
    /\ IF autoMask
       THEN /\ followUp' = "editor"
            /\ editorOpen' = TRUE
            /\ quickActionsActive' = FALSE
            /\ maskPhase' = "pending"
            /\ batchState' = "waitingMask"
       ELSE IF afterPref = "editor"
            THEN /\ followUp' = "editor"
                 /\ editorOpen' = TRUE
                 /\ quickActionsActive' = FALSE
                 /\ maskPhase' = "none"
                 /\ batchState' = "ready"
            ELSE /\ followUp' = afterPref
                 /\ editorOpen' = FALSE
                 /\ quickActionsActive' = FALSE
                 /\ maskPhase' = "none"
                 /\ batchState' = "ready"
    /\ UNCHANGED <<batchBaselineEpoch, batchBaselineRevision, exportedWhileMaskPending, autoExportedWhileMaskFailed, autoExportedUnmaskedPostUndo, editorMaskNoticeActive, quickActionsHoldsLink, pinState, pinEpoch, pinGeneration, pinRenderGeneration, pinHasUploadedURL, reopenPhase, reopenCapturedEpoch, reopenCapturedGen, reopenedStalePin, uploadReceiptStatus, receiptDestination>>

\* Automatic masking settles: success freezes baseline; failure skips batch closed.
MaskingSettles(ok) ==
    /\ maskPhase = "pending"
    /\ ok \in BOOLEAN
    /\ IF ok
       THEN /\ maskPhase' = "done"
            /\ docMasked' = TRUE
            /\ docEpoch' = 1
            /\ docRevision' = 1
            /\ batchBaselineEpoch' = 1
            /\ batchBaselineRevision' = 1
            /\ batchState' = "ready"
            /\ editorMaskNoticeActive' = editorOpen
       ELSE /\ maskPhase' = "failed"
            /\ batchState' = "skipped"
            /\ UNCHANGED <<docMasked, docEpoch, docRevision, batchBaselineEpoch, batchBaselineRevision, editorMaskNoticeActive>>
    /\ UNCHANGED <<docExists, autoMaskSetting, followUp, batchHasUpload, exportedWhileMaskPending, autoExportedWhileMaskFailed, autoExportedUnmaskedPostUndo, editorOpen, quickActionsActive, quickActionsHoldsLink, pinState, pinEpoch, pinGeneration, pinRenderGeneration, pinHasUploadedURL, reopenPhase, reopenCapturedEpoch, reopenCapturedGen, reopenedStalePin, uploadReceiptStatus, receiptDestination>>

\* Manual edit or Undo in editor: refused while masking is pending; Undo clears masks & bumps privacyEpoch.
EditorUndoOrEdit ==
    /\ editorOpen
    /\ maskPhase /= "pending"
    /\ docRevision < MaxRev
    /\ docRevision' = docRevision + 1
    /\ IF docMasked
       THEN /\ docMasked' = FALSE
            /\ docEpoch' = IF docEpoch < MaxEpoch THEN docEpoch + 1 ELSE MaxEpoch
            /\ IF pinState = "open" /\ pinEpoch < (IF docEpoch < MaxEpoch THEN docEpoch + 1 ELSE MaxEpoch)
               THEN pinState' = "invalidated"
               ELSE UNCHANGED pinState
       ELSE UNCHANGED <<docMasked, docEpoch, pinState>>
    /\ UNCHANGED <<docExists, autoMaskSetting, followUp, maskPhase, batchState, batchBaselineEpoch, batchBaselineRevision, batchHasUpload, exportedWhileMaskPending, autoExportedWhileMaskFailed, autoExportedUnmaskedPostUndo, editorOpen, editorMaskNoticeActive, quickActionsActive, quickActionsHoldsLink, pinEpoch, pinGeneration, pinRenderGeneration, pinHasUploadedURL, reopenPhase, reopenCapturedEpoch, reopenCapturedGen, reopenedStalePin, uploadReceiptStatus, receiptDestination>>

\* Dismiss masking notice in editor.
DismissMaskNotice ==
    /\ editorMaskNoticeActive
    /\ editorMaskNoticeActive' = FALSE
    /\ UNCHANGED <<docExists, docEpoch, docRevision, docMasked, autoMaskSetting, followUp, maskPhase, batchState, batchBaselineEpoch, batchBaselineRevision, batchHasUpload, exportedWhileMaskPending, autoExportedWhileMaskFailed, autoExportedUnmaskedPostUndo, editorOpen, quickActionsActive, quickActionsHoldsLink, pinState, pinEpoch, pinGeneration, pinRenderGeneration, pinHasUploadedURL, reopenPhase, reopenCapturedEpoch, reopenCapturedGen, reopenedStalePin, uploadReceiptStatus, receiptDestination>>

\* Close editor (cancels pending masking and skips batch if masking didn't succeed).
CloseEditor ==
    /\ editorOpen
    /\ editorOpen' = FALSE
    /\ editorMaskNoticeActive' = FALSE
    /\ IF maskPhase = "pending"
       THEN /\ maskPhase' = "failed"
            /\ batchState' = "skipped"
       ELSE UNCHANGED <<maskPhase, batchState>>
    /\ UNCHANGED <<docExists, docEpoch, docRevision, docMasked, autoMaskSetting, followUp, batchBaselineEpoch, batchBaselineRevision, batchHasUpload, exportedWhileMaskPending, autoExportedWhileMaskFailed, autoExportedUnmaskedPostUndo, quickActionsActive, quickActionsHoldsLink, pinState, pinEpoch, pinGeneration, pinRenderGeneration, pinHasUploadedURL, reopenPhase, reopenCapturedEpoch, reopenCapturedGen, reopenedStalePin, uploadReceiptStatus, receiptDestination>>

\* Automatic export batch runs on frozen baseline.
RunAutomaticBatch ==
    /\ batchState = "ready"
    /\ IF maskPhase = "pending" \/ maskPhase = "failed"
       THEN /\ batchState' = "skipped"
            /\ UNCHANGED <<uploadReceiptStatus, pinState, pinEpoch, pinRenderGeneration, pinHasUploadedURL, quickActionsActive, quickActionsHoldsLink, autoExportedWhileMaskFailed, autoExportedUnmaskedPostUndo>>
       ELSE IF autoMaskSetting /\ (docEpoch /= batchBaselineEpoch \/ docRevision /= batchBaselineRevision)
            THEN \* Stale relative to frozen baseline (e.g., user undid masks before batch got the slot).
                 /\ batchState' = "skipped"
                 /\ UNCHANGED <<uploadReceiptStatus, pinState, pinEpoch, pinRenderGeneration, pinHasUploadedURL, quickActionsActive, quickActionsHoldsLink, autoExportedWhileMaskFailed, autoExportedUnmaskedPostUndo>>
            ELSE /\ batchState' = "done"
                 /\ autoExportedWhileMaskFailed' = autoExportedWhileMaskFailed \/ (maskPhase = "failed")
                 /\ autoExportedUnmaskedPostUndo' = autoExportedUnmaskedPostUndo \/ (autoMaskSetting /\ ~docMasked)
                 /\ uploadReceiptStatus' = IF batchHasUpload THEN "confirmed" ELSE uploadReceiptStatus
                 /\ IF followUp = "pin"
                    THEN /\ pinState' = "rendering"
                         /\ pinEpoch' = docEpoch
                         /\ pinRenderGeneration' = pinGeneration
                         /\ pinHasUploadedURL' = batchHasUpload
                         /\ UNCHANGED <<quickActionsActive, quickActionsHoldsLink>>
                    ELSE IF followUp = "quickActions"
                         THEN /\ quickActionsActive' = TRUE
                              /\ quickActionsHoldsLink' = batchHasUpload
                              /\ UNCHANGED <<pinState, pinEpoch, pinRenderGeneration, pinHasUploadedURL>>
                         ELSE UNCHANGED <<pinState, pinEpoch, pinRenderGeneration, pinHasUploadedURL, quickActionsActive, quickActionsHoldsLink>>
    /\ UNCHANGED <<docExists, docEpoch, docRevision, docMasked, autoMaskSetting, followUp, maskPhase, batchBaselineEpoch, batchBaselineRevision, batchHasUpload, exportedWhileMaskPending, editorOpen, editorMaskNoticeActive, pinGeneration, reopenPhase, reopenCapturedEpoch, reopenCapturedGen, reopenedStalePin, receiptDestination>>

\* Manual export/pin in editor is admitted only when masking is not pending.
ManualExportOrPin(makePin) ==
    /\ editorOpen
    /\ makePin \in BOOLEAN
    /\ IF maskPhase = "pending"
       THEN \* Refused by EditorModel.admitsAction() with .maskingUnfinished; no export or pin occurs.
            UNCHANGED <<pinState, pinEpoch, pinHasUploadedURL, exportedWhileMaskPending>>
       ELSE /\ exportedWhileMaskPending' = exportedWhileMaskPending \/ (maskPhase = "pending")
            /\ IF makePin /\ pinState = "none"
               THEN /\ pinState' = "open"
                    /\ pinEpoch' = docEpoch
                    /\ pinHasUploadedURL' = FALSE
               ELSE UNCHANGED <<pinState, pinEpoch, pinHasUploadedURL>>
    /\ UNCHANGED <<docExists, docEpoch, docRevision, docMasked, autoMaskSetting, followUp, maskPhase, batchState, batchBaselineEpoch, batchBaselineRevision, batchHasUpload, autoExportedWhileMaskFailed, autoExportedUnmaskedPostUndo, editorOpen, editorMaskNoticeActive, quickActionsActive, quickActionsHoldsLink, pinGeneration, pinRenderGeneration, reopenPhase, reopenCapturedEpoch, reopenCapturedGen, reopenedStalePin, uploadReceiptStatus, receiptDestination>>

\* Automatic pin render completes (succeeds only if not invalidated by closeAll or epoch change; falls back to quickActions on fail/stale).
FinishAutomaticPinRender(ok) ==
    /\ pinState = "rendering"
    /\ ok \in BOOLEAN
    /\ IF ok /\ pinEpoch = docEpoch /\ pinRenderGeneration = pinGeneration
       THEN /\ pinState' = "open"
            /\ UNCHANGED <<quickActionsActive, quickActionsHoldsLink>>
       ELSE /\ pinState' = "none"
            /\ quickActionsActive' = TRUE
            /\ quickActionsHoldsLink' = batchHasUpload
    /\ UNCHANGED <<docExists, docEpoch, docRevision, docMasked, autoMaskSetting, followUp, maskPhase, batchState, batchBaselineEpoch, batchBaselineRevision, batchHasUpload, exportedWhileMaskPending, autoExportedWhileMaskFailed, autoExportedUnmaskedPostUndo, editorOpen, editorMaskNoticeActive, pinEpoch, pinGeneration, pinRenderGeneration, pinHasUploadedURL, reopenPhase, reopenCapturedEpoch, reopenCapturedGen, reopenedStalePin, uploadReceiptStatus, receiptDestination>>

\* CloseAllPins increments requestGeneration and removes live pins (even while reopen or pin render is in flight).
CloseAllPins ==
    /\ pinState \in {"rendering", "open"}
    /\ pinGeneration < MaxGen
    /\ pinGeneration' = pinGeneration + 1
    /\ pinHasUploadedURL' = FALSE
    /\ IF pinState = "open"
       THEN pinState' = "invalidated"
       ELSE UNCHANGED pinState
    /\ UNCHANGED <<docExists, docEpoch, docRevision, docMasked, autoMaskSetting, followUp, maskPhase, batchState, batchBaselineEpoch, batchBaselineRevision, batchHasUpload, exportedWhileMaskPending, autoExportedWhileMaskFailed, autoExportedUnmaskedPostUndo, editorOpen, editorMaskNoticeActive, quickActionsActive, quickActionsHoldsLink, pinEpoch, pinRenderGeneration, reopenPhase, reopenCapturedEpoch, reopenCapturedGen, reopenedStalePin, uploadReceiptStatus, receiptDestination>>

DismissQuickActions ==
    /\ quickActionsActive
    /\ quickActionsActive' = FALSE
    /\ quickActionsHoldsLink' = FALSE
    /\ UNCHANGED <<docExists, docEpoch, docRevision, docMasked, autoMaskSetting, followUp, maskPhase, batchState, batchBaselineEpoch, batchBaselineRevision, batchHasUpload, exportedWhileMaskPending, autoExportedWhileMaskFailed, autoExportedUnmaskedPostUndo, editorOpen, editorMaskNoticeActive, pinState, pinEpoch, pinGeneration, pinRenderGeneration, pinHasUploadedURL, reopenPhase, reopenCapturedEpoch, reopenCapturedGen, reopenedStalePin, uploadReceiptStatus, receiptDestination>>

\* PinsModel.reopenSession: captures generation + epoch before async asset registration.
StartReopenPin ==
    /\ pinState = "open"
    /\ reopenPhase = "idle"
    /\ reopenPhase' = "registering"
    /\ reopenCapturedEpoch' = pinEpoch
    /\ reopenCapturedGen' = pinGeneration
    /\ UNCHANGED <<docExists, docEpoch, docRevision, docMasked, autoMaskSetting, followUp, maskPhase, batchState, batchBaselineEpoch, batchBaselineRevision, batchHasUpload, exportedWhileMaskPending, autoExportedWhileMaskFailed, autoExportedUnmaskedPostUndo, editorOpen, editorMaskNoticeActive, quickActionsActive, quickActionsHoldsLink, pinState, pinEpoch, pinGeneration, pinRenderGeneration, pinHasUploadedURL, reopenedStalePin, uploadReceiptStatus, receiptDestination>>

\* Post-await TOCTOU verification on reopenSession.
FinishReopenPin ==
    /\ reopenPhase = "registering"
    /\ IF reopenCapturedGen = pinGeneration /\ pinState = "open" /\ pinEpoch = reopenCapturedEpoch
       THEN /\ reopenPhase' = "opened"
            /\ reopenedStalePin' = reopenedStalePin \/ (pinEpoch < docEpoch)
       ELSE /\ reopenPhase' = "rejected"
            /\ UNCHANGED reopenedStalePin
    /\ UNCHANGED <<docExists, docEpoch, docRevision, docMasked, autoMaskSetting, followUp, maskPhase, batchState, batchBaselineEpoch, batchBaselineRevision, batchHasUpload, exportedWhileMaskPending, autoExportedWhileMaskFailed, autoExportedUnmaskedPostUndo, editorOpen, editorMaskNoticeActive, quickActionsActive, quickActionsHoldsLink, pinState, pinEpoch, pinGeneration, pinRenderGeneration, pinHasUploadedURL, reopenCapturedEpoch, reopenCapturedGen, uploadReceiptStatus, receiptDestination>>

\* Upload receipt routing (AppModel.reportAutomaticExport + QuickActions + Pins):
\* routes to editor notice (unless masking notice holds the slot), live quickActions, live pin, or appAlert.
SurfaceUploadReceipt ==
    /\ uploadReceiptStatus = "confirmed"
    /\ pinState /= "rendering"
    /\ uploadReceiptStatus' = "surfaced"
    /\ receiptDestination' =
        IF editorOpen
        THEN IF editorMaskNoticeActive THEN "appAlert" ELSE "editorNotice"
        ELSE IF quickActionsHoldsLink
             THEN "quickActions"
             ELSE IF pinState = "open" /\ pinHasUploadedURL
                  THEN "pin"
                  ELSE "appAlert"
    /\ UNCHANGED <<docExists, docEpoch, docRevision, docMasked, autoMaskSetting, followUp, maskPhase, batchState, batchBaselineEpoch, batchBaselineRevision, batchHasUpload, exportedWhileMaskPending, autoExportedWhileMaskFailed, autoExportedUnmaskedPostUndo, editorOpen, editorMaskNoticeActive, quickActionsActive, quickActionsHoldsLink, pinState, pinEpoch, pinGeneration, pinRenderGeneration, pinHasUploadedURL, reopenPhase, reopenCapturedEpoch, reopenCapturedGen, reopenedStalePin>>

\* Clean terminal quiescence (only permitted once no async work, pending masking, or un-surfaced receipt remains).
TerminalQuiescence ==
    /\ followUp /= "none"
    /\ maskPhase \in {"none", "done", "failed"}
    /\ batchState \in {"none", "done", "skipped"}
    /\ ~editorOpen
    /\ ~quickActionsActive
    /\ pinState \in {"none", "invalidated"}
    /\ reopenPhase \in {"idle", "opened", "rejected"}
    /\ uploadReceiptStatus \in {"none", "surfaced"}
    /\ UNCHANGED vars

Next ==
    \/ \E am \in BOOLEAN, ap \in {"editor", "quickActions", "pin"}, hu \in BOOLEAN : CaptureComplete(am, ap, hu)
    \/ \E ok \in BOOLEAN : MaskingSettles(ok)
    \/ EditorUndoOrEdit
    \/ DismissMaskNotice
    \/ CloseEditor
    \/ RunAutomaticBatch
    \/ \E mp \in BOOLEAN : ManualExportOrPin(mp)
    \/ \E ok \in BOOLEAN : FinishAutomaticPinRender(ok)
    \/ CloseAllPins
    \/ DismissQuickActions
    \/ StartReopenPin
    \/ FinishReopenPin
    \/ SurfaceUploadReceipt
    \/ TerminalQuiescence

\* Safety Invariants
NoExportWhileMaskingPending == ~exportedWhileMaskPending
NoAutoExportWhenMaskingFailed == ~autoExportedWhileMaskFailed
NoAutoExportUnmaskedPostUndo == ~autoExportedUnmaskedPostUndo
MaskingForcesEditor ==
    (autoMaskSetting /\ followUp /= "none") => (followUp = "editor")
InvalidatedPinNeverReopensStaleAsset ==
    ~reopenedStalePin
UploadReceiptAlwaysHasOwner ==
    (uploadReceiptStatus = "surfaced") =>
        (receiptDestination /= "none" /\ (editorMaskNoticeActive => receiptDestination /= "editorNotice"))

\* Liveness: every confirmed upload receipt is eventually surfaced (never silently dropped).
Fairness ==
    /\ WF_vars(FinishAutomaticPinRender(TRUE) \/ FinishAutomaticPinRender(FALSE))
    /\ WF_vars(SurfaceUploadReceipt)
    /\ WF_vars(FinishReopenPin)

Spec == Init /\ [][Next]_vars /\ Fairness

UploadReceiptNeverDropped ==
    (uploadReceiptStatus = "confirmed") ~> (uploadReceiptStatus = "surfaced")

ReopenEventuallyResolves ==
    (reopenPhase = "registering") ~> (reopenPhase \in {"opened", "rejected"})

====
