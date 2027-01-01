import Foundation

/// Three presets (⌃⌥1/2/3), each a bundle of the OverlayOptions switches. The Show submenu
/// still holds every switch; changing one there leaves the preset (no mode is ticked).
enum OverlayMode: String, CaseIterable {
    case openings, analyse, quiet

    var title: String {
        switch self {
        case .openings: return "Openings"
        case .analyse: return "Analyse"
        case .quiet: return "Quiet"
        }
    }

    private var flags: [WritableKeyPath<OverlayOptions, Bool>: Bool] {
        switch self {
        case .openings:
            return [\.showOpeningMove: true, \.showGambits: true, \.showBestMove: false, \.showBrilliant: false,
                    \.showMoveReview: true, \.showEvalBar: true, \.showMoveSafety: true,
                    \.showDanger: true, \.showDefended: false, \.showAttackerArrows: false,
                    \.showMates: true, \.showThreats: true, \.showForks: false, \.showPins: false, \.showCritical: false]
        case .analyse:
            return [\.showOpeningMove: true, \.showGambits: false, \.showBestMove: true, \.showBrilliant: true,
                    \.showMoveReview: true, \.showEvalBar: true, \.showMoveSafety: true,
                    \.showDanger: true, \.showDefended: false, \.showAttackerArrows: true,
                    \.showMates: true, \.showThreats: true, \.showForks: true, \.showPins: true, \.showCritical: true]
        case .quiet:
            return [\.showOpeningMove: false, \.showGambits: false, \.showBestMove: false, \.showBrilliant: false,
                    \.showMoveReview: false, \.showEvalBar: false, \.showMoveSafety: false,
                    \.showDanger: true, \.showDefended: false, \.showAttackerArrows: false,
                    \.showMates: false, \.showThreats: true, \.showForks: false, \.showPins: false, \.showCritical: false]
        }
    }

    func apply(to options: inout OverlayOptions) {
        for (key, value) in flags { options[keyPath: key] = value }
    }

    /// The preset these options are exactly, or nil once a switch was changed by hand.
    static func matching(_ options: OverlayOptions) -> OverlayMode? {
        allCases.first { mode in mode.flags.allSatisfy { options[keyPath: $0.key] == $0.value } }
    }
}

/// ⌃⌥T: Auto → White → Black → Auto.
func nextTurnMode(_ mode: String) -> String {
    switch mode {
    case "auto": return "white"
    case "white": return "black"
    default: return "auto"
    }
}

func turnModeTitle(_ mode: String) -> String {
    switch mode {
    case "white": return "White"
    case "black": return "Black"
    default: return "Auto"
    }
}
