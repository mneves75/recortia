---- MODULE QuitAfterLastWindow ----
EXTENDS Naturals

CONSTANTS MaxToken

VARIABLES
    keepsRunningInMenuBar,
    isExporting,
    isOpeningFiles,
    windowState,
    isCapturing,
    decisionToken,
    waitingToken,
    didRequestQuit,
    lastTrigger,
    illegalQuit

vars == <<
    keepsRunningInMenuBar,
    isExporting,
    isOpeningFiles,
    windowState,
    isCapturing,
    decisionToken,
    waitingToken,
    didRequestQuit,
    lastTrigger,
    illegalQuit
>>

HasUserWindow ==
    windowState /= "none"

CanQuitNow ==
    /\ ~keepsRunningInMenuBar
    /\ ~isExporting
    /\ ~isOpeningFiles
    /\ ~HasUserWindow
    /\ ~isCapturing

Init ==
    /\ keepsRunningInMenuBar \in BOOLEAN
    /\ isExporting = FALSE
    /\ isOpeningFiles = FALSE
    /\ windowState = "none"
    /\ isCapturing = FALSE
    /\ decisionToken = 0
    /\ waitingToken = 0
    /\ didRequestQuit = FALSE
    /\ lastTrigger = "launch"
    /\ illegalQuit = FALSE

TypeOK ==
    /\ keepsRunningInMenuBar \in BOOLEAN
    /\ isExporting \in BOOLEAN
    /\ isOpeningFiles \in BOOLEAN
    /\ windowState \in {"none", "visible", "minimized", "hidden"}
    /\ isCapturing \in BOOLEAN
    /\ decisionToken \in 0..MaxToken
    /\ waitingToken \in 0..MaxToken
    /\ didRequestQuit \in BOOLEAN
    /\ lastTrigger \in {"launch", "realClose", "minimize", "hide", "captureStart", "reevaluate", "cancelQuit"}
    /\ illegalQuit \in BOOLEAN

EvaluateQuit(tok, trigger) ==
    /\ decisionToken < MaxToken
    /\ IF keepsRunningInMenuBar \/ isCapturing
       THEN \* .stay
            /\ decisionToken' = decisionToken + 1
            /\ waitingToken' = 0
            /\ UNCHANGED <<didRequestQuit, illegalQuit>>
       ELSE IF isExporting \/ isOpeningFiles
       THEN \* .wait
            /\ waitingToken' = tok
            /\ UNCHANGED <<decisionToken, didRequestQuit, illegalQuit>>
       ELSE IF HasUserWindow
       THEN \* .stay
            /\ decisionToken' = decisionToken + 1
            /\ waitingToken' = 0
            /\ UNCHANGED <<didRequestQuit, illegalQuit>>
       ELSE \* .quit
            /\ decisionToken' = decisionToken + 1
            /\ waitingToken' = 0
            /\ didRequestQuit' = TRUE
            /\ illegalQuit' = illegalQuit \/ (~CanQuitNow) \/ (trigger \notin {"realClose", "reevaluate"})
    /\ lastTrigger' = trigger

ToggleMenuBar ==
    /\ ~didRequestQuit
    /\ keepsRunningInMenuBar' = ~keepsRunningInMenuBar
    /\ UNCHANGED <<isExporting, isOpeningFiles, windowState, isCapturing, decisionToken, waitingToken, didRequestQuit, lastTrigger, illegalQuit>>

SetExporting(b) ==
    /\ ~didRequestQuit
    /\ b \in BOOLEAN
    /\ isExporting /= b
    /\ isExporting' = b
    /\ UNCHANGED <<keepsRunningInMenuBar, isOpeningFiles, windowState, isCapturing, decisionToken, waitingToken, didRequestQuit, lastTrigger, illegalQuit>>

SetOpeningFiles(b) ==
    /\ ~didRequestQuit
    /\ b \in BOOLEAN
    /\ isOpeningFiles /= b
    /\ isOpeningFiles' = b
    /\ UNCHANGED <<keepsRunningInMenuBar, isExporting, windowState, isCapturing, decisionToken, waitingToken, didRequestQuit, lastTrigger, illegalQuit>>

OpenWindow ==
    /\ ~didRequestQuit
    /\ windowState = "none"
    /\ windowState' = "visible"
    /\ UNCHANGED <<keepsRunningInMenuBar, isExporting, isOpeningFiles, isCapturing, decisionToken, waitingToken, didRequestQuit, lastTrigger, illegalQuit>>

\* Only a real close of the last switchable window calls onLastWindowClosed() -> evaluate.
RealCloseLastWindow ==
    /\ ~didRequestQuit
    /\ windowState = "visible"
    /\ decisionToken + 1 < MaxToken
    /\ windowState' = "none"
    /\ IF keepsRunningInMenuBar \/ isCapturing
       THEN /\ decisionToken' = decisionToken + 2
            /\ waitingToken' = 0
            /\ UNCHANGED <<didRequestQuit, illegalQuit>>
       ELSE IF isExporting \/ isOpeningFiles
       THEN /\ decisionToken' = decisionToken + 1
            /\ waitingToken' = decisionToken + 1
            /\ UNCHANGED <<didRequestQuit, illegalQuit>>
       ELSE /\ decisionToken' = decisionToken + 2
            /\ waitingToken' = 0
            /\ didRequestQuit' = TRUE
            /\ illegalQuit' = illegalQuit \/ (~keepsRunningInMenuBar /\ ~isExporting /\ ~isOpeningFiles /\ ~isCapturing) = FALSE
    /\ lastTrigger' = "realClose"
    /\ UNCHANGED <<keepsRunningInMenuBar, isExporting, isOpeningFiles, isCapturing>>

MinimizeWindow ==
    /\ ~didRequestQuit
    /\ windowState = "visible"
    /\ windowState' = "minimized"
    /\ lastTrigger' = "minimize"
    /\ UNCHANGED <<keepsRunningInMenuBar, isExporting, isOpeningFiles, isCapturing, decisionToken, waitingToken, didRequestQuit, illegalQuit>>

HideWindow ==
    /\ ~didRequestQuit
    /\ windowState = "visible"
    /\ windowState' = "hidden"
    /\ lastTrigger' = "hide"
    /\ UNCHANGED <<keepsRunningInMenuBar, isExporting, isOpeningFiles, isCapturing, decisionToken, waitingToken, didRequestQuit, illegalQuit>>

RestoreWindow ==
    /\ ~didRequestQuit
    /\ windowState \in {"minimized", "hidden"}
    /\ windowState' = "visible"
    /\ UNCHANGED <<keepsRunningInMenuBar, isExporting, isOpeningFiles, isCapturing, decisionToken, waitingToken, didRequestQuit, lastTrigger, illegalQuit>>

\* Accepted capture startup invalidates any pending quit decision synchronously.
StartCapture ==
    /\ ~didRequestQuit
    /\ ~isCapturing
    /\ decisionToken < MaxToken
    /\ isCapturing' = TRUE
    /\ decisionToken' = decisionToken + 1
    /\ waitingToken' = 0
    /\ lastTrigger' = "captureStart"
    /\ UNCHANGED <<keepsRunningInMenuBar, isExporting, isOpeningFiles, windowState, didRequestQuit, illegalQuit>>

FinishCapture ==
    /\ ~didRequestQuit
    /\ isCapturing
    /\ isCapturing' = FALSE
    /\ UNCHANGED <<keepsRunningInMenuBar, isExporting, isOpeningFiles, windowState, decisionToken, waitingToken, didRequestQuit, lastTrigger, illegalQuit>>

\* Re-evaluation of an active waiting token when observed dependencies change out of .wait.
ReevaluateWaiting ==
    /\ ~didRequestQuit
    /\ waitingToken /= 0
    /\ waitingToken = decisionToken
    /\ (keepsRunningInMenuBar \/ isCapturing \/ HasUserWindow \/ (~isExporting /\ ~isOpeningFiles))
    /\ EvaluateQuit(waitingToken, "reevaluate")
    /\ UNCHANGED <<keepsRunningInMenuBar, isExporting, isOpeningFiles, windowState, isCapturing>>

\* AppKit termination declined (e.g. "Keep Editing" in shouldTerminate): process stays alive
\* and later genuine last-window closes can request quit again.
CancelTermination ==
    /\ didRequestQuit
    /\ didRequestQuit' = FALSE
    /\ lastTrigger' = "cancelQuit"
    /\ UNCHANGED <<keepsRunningInMenuBar, isExporting, isOpeningFiles, windowState, isCapturing, decisionToken, waitingToken, illegalQuit>>

TerminalQuiescence ==
    /\ (didRequestQuit \/ (waitingToken = 0 /\ decisionToken >= MaxToken - 1))
    /\ UNCHANGED vars

Next ==
    \/ ToggleMenuBar
    \/ \E b \in BOOLEAN : SetExporting(b)
    \/ \E b \in BOOLEAN : SetOpeningFiles(b)
    \/ OpenWindow
    \/ RealCloseLastWindow
    \/ MinimizeWindow
    \/ HideWindow
    \/ RestoreWindow
    \/ StartCapture
    \/ FinishCapture
    \/ ReevaluateWaiting
    \/ CancelTermination
    \/ TerminalQuiescence

\* Safety Invariants
NoIllegalQuit ==
    ~illegalQuit

QuitImpliesCleanState ==
    didRequestQuit => (CanQuitNow /\ waitingToken = 0 /\ lastTrigger \in {"realClose", "reevaluate"})

NonCloseEventsNeverQuit ==
    (lastTrigger \in {"launch", "minimize", "hide", "captureStart"}) => ~didRequestQuit

WaitingRequiresCurrentToken ==
    (waitingToken /= 0) => (waitingToken = decisionToken /\ ~didRequestQuit)

Fairness ==
    /\ SF_vars(ReevaluateWaiting)

Spec == Init /\ [][Next]_vars /\ Fairness

WaitingEventuallyResolves ==
    (waitingToken /= 0 /\ [](~isExporting /\ ~isOpeningFiles)) ~> (waitingToken = 0)

====
