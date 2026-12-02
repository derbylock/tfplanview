import AppKit
import SwiftUI

/// App-level light/dark choice, persisted across launches.
enum AppAppearance: String, CaseIterable {
    case system, light, dark

    var label: String {
        switch self {
        case .system: return "Follow System"
        case .light:  return "Light"
        case .dark:   return "Dark"
        }
    }

    var symbol: String {
        switch self {
        case .system: return "circle.lefthalf.filled"
        case .light:  return "sun.max"
        case .dark:   return "moon.fill"
        }
    }
}

final class AppearanceManager: ObservableObject {
    static let shared = AppearanceManager()
    private static let defaultsKey = "tfplanview.appearance"

    @Published var mode: AppAppearance {
        didSet {
            UserDefaults.standard.set(mode.rawValue, forKey: Self.defaultsKey)
            apply()
        }
    }

    private init() {
        let raw = UserDefaults.standard.string(forKey: Self.defaultsKey) ?? AppAppearance.system.rawValue
        mode = AppAppearance(rawValue: raw) ?? .system
    }

    /// Pushes the choice onto NSApp. Called once at launch and on every change.
    func apply() {
        guard let app = NSApp else { return }
        switch mode {
        case .system: app.appearance = nil
        case .light:  app.appearance = NSAppearance(named: .aqua)
        case .dark:   app.appearance = NSAppearance(named: .darkAqua)
        }
    }
}
