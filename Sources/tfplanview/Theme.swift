import SwiftUI

/// Shared colors, fonts and metrics for the diff UI. Tuned to feel like the
/// side-by-side editors in Araxis Merge / VS Code: soft line tints with a
/// stronger word-level highlight on top.
enum Theme {
    // Line backgrounds.
    static let deletedLine = Color.red.opacity(0.14)
    static let addedLine = Color.green.opacity(0.14)
    static let changedLeftLine = Color.red.opacity(0.10)
    static let changedRightLine = Color.green.opacity(0.10)

    // Word-level highlights (drawn over the line tint).
    static let deletedWord = Color.red.opacity(0.34)
    static let addedWord = Color.green.opacity(0.34)

    // The "nothing here" filler for the blank half of an add/remove row.
    static let filler = Color.gray.opacity(0.08)

    // Gutter with line numbers.
    static let gutter = Color.gray.opacity(0.12)
    static let gutterText = Color.secondary

    // Center "flow" ribbon colors (the Araxis-style connector).
    static let flowChanged  = Color.orange.opacity(0.50)
    static let flowAdded    = Color.green.opacity(0.50)
    static let flowDeleted  = Color.red.opacity(0.50)

    // Metrics.
    static let gutterWidth: CGFloat = 46
    static let connectorWidth: CGFloat = 52
    static let horizontalPadding: CGFloat = 8
    static let verticalPadding: CGFloat = 2

    static let diffFont = Font.system(size: 12, weight: .regular, design: .monospaced)
    static let gutterFont = Font.system(size: 11, weight: .regular, design: .monospaced)
}

/// Tree/header glyphs and colors for each terraform action.
extension TfAction {
    var fileSymbol: String {
        switch self {
        case .created:   return "plus.circle.fill"
        case .updated:   return "pencil.circle.fill"
        case .replaced:  return "arrow.triangle.2.circlepath.circle.fill"
        case .destroyed: return "minus.circle.fill"
        case .read:      return "eye.circle.fill"
        case .drift:     return "exclamationmark.arrow.triangle.2.circlepath"
        case .outputs:   return "curlybraces"
        }
    }

    var folderSymbol: String { "folder.fill" }

    var tintColor: Color {
        switch self {
        case .created:   return .green
        case .updated:   return .orange
        case .replaced:  return .blue
        case .destroyed: return .red
        case .read:      return .secondary
        case .drift:     return .purple
        case .outputs:   return .secondary
        }
    }

    var label: String {
        switch self {
        case .created:   return "Will be created"
        case .updated:   return "Will be updated in-place"
        case .replaced:  return "Must be replaced"
        case .destroyed: return "Will be destroyed"
        case .read:      return "Will be read"
        case .drift:     return "Changed outside Terraform"
        case .outputs:   return "Outputs"
        }
    }

    /// Short verb for count badges.
    var shortLabel: String {
        switch self {
        case .created:   return "create"
        case .updated:   return "update"
        case .replaced:  return "replace"
        case .destroyed: return "destroy"
        case .read:      return "read"
        case .drift:     return "drift"
        case .outputs:   return "outputs"
        }
    }
}
