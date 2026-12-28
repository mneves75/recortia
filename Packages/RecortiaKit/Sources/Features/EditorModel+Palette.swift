import Domain

extension EditorModel {
    public var savedAnnotationColors: [RGBA] {
        annotationPalette.colors
    }

    public var canSaveStrokeColor: Bool {
        canKeepPreferences && annotationPalette.colors.count < SavedAnnotationPalette.maxColors
            && !annotationPalette.contains(style.stroke)
    }

    @discardableResult
    public func saveCurrentStrokeColor() -> Bool {
        guard canSaveStrokeColor else { return false }
        var palette = annotationPalette
        guard palette.insert(style.stroke) else { return false }
        return keep { $0.annotationPalette = palette }
    }

    @discardableResult
    public func removeSavedColor(_ color: RGBA) -> Bool {
        var palette = annotationPalette
        guard palette.remove(color) else { return false }
        return keep { $0.annotationPalette = palette }
    }

    @discardableResult
    public func applySavedColor(_ color: RGBA) -> Bool {
        guard canKeepPreferences, annotationPalette.contains(color) else { return false }
        endContinuousChange()
        setStrokeColor(color.withAlpha(255))
        return true
    }

    private var annotationPalette: SavedAnnotationPalette {
        environment.settings.preferences.annotationPalette ?? SavedAnnotationPalette()
    }

    /// False when a change to the saved colors or framings would be gone after a restart: a newer
    /// Recortia wrote the settings, and this one leaves them as they are.
    public var canKeepPreferences: Bool {
        guard !isClosed else { return false }
        if case .unsupportedSchema = environment.settings.loadIssue { return false }
        return true
    }

    /// Saves for later what the person asked to save. False, and nothing changes, when it would not last.
    func keep(_ change: (inout Preferences) -> Void) -> Bool {
        guard canKeepPreferences else { return false }
        environment.settings.update(change)
        return true
    }
}
