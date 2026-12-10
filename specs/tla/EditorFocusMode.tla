---- MODULE EditorFocusMode ----

VARIABLES
    sidebarCollapsed,
    inspectorCollapsed,
    hasPreFocusSaved,
    savedSidebar,
    savedInspector

vars == <<sidebarCollapsed, inspectorCollapsed, hasPreFocusSaved, savedSidebar, savedInspector>>

FocusActive == sidebarCollapsed /\ inspectorCollapsed

Init ==
    /\ sidebarCollapsed = FALSE
    /\ inspectorCollapsed = FALSE
    /\ hasPreFocusSaved = FALSE
    /\ savedSidebar = FALSE
    /\ savedInspector = FALSE

ToggleFocusMode ==
    IF FocusActive THEN
       /\ sidebarCollapsed' = IF hasPreFocusSaved THEN savedSidebar ELSE FALSE
       /\ inspectorCollapsed' = IF hasPreFocusSaved THEN savedInspector ELSE FALSE
       /\ hasPreFocusSaved' = FALSE
       /\ savedSidebar' = FALSE
       /\ savedInspector' = FALSE
    ELSE
       /\ savedSidebar' = sidebarCollapsed
       /\ savedInspector' = inspectorCollapsed
       /\ hasPreFocusSaved' = TRUE
       /\ sidebarCollapsed' = TRUE
       /\ inspectorCollapsed' = TRUE

ToggleSidebar ==
    /\ sidebarCollapsed' = ~sidebarCollapsed
    /\ hasPreFocusSaved' = FALSE
    /\ savedSidebar' = FALSE
    /\ savedInspector' = FALSE
    /\ UNCHANGED <<inspectorCollapsed>>

ToggleInspector ==
    /\ inspectorCollapsed' = ~inspectorCollapsed
    /\ hasPreFocusSaved' = FALSE
    /\ savedSidebar' = FALSE
    /\ savedInspector' = FALSE
    /\ UNCHANGED <<sidebarCollapsed>>

Next ==
    \/ ToggleFocusMode
    \/ ToggleSidebar
    \/ ToggleInspector

Spec ==
    /\ Init
    /\ [][Next]_vars
    /\ WF_vars(ToggleFocusMode)

TypeOK ==
    /\ sidebarCollapsed \in BOOLEAN
    /\ inspectorCollapsed \in BOOLEAN
    /\ hasPreFocusSaved \in BOOLEAN
    /\ savedSidebar \in BOOLEAN
    /\ savedInspector \in BOOLEAN

SavedSnapshotImpliesFocusActive ==
    hasPreFocusSaved => (sidebarCollapsed /\ inspectorCollapsed)

NoSavedMeansClearedSnapshot ==
    ~hasPreFocusSaved => (~savedSidebar /\ ~savedInspector)

FocusModeCanAlwaysExit ==
    FocusActive ~> ~FocusActive

====
