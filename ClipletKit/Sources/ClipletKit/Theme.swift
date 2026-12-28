import SwiftUI

/// Light or dark, or whichever the device uses. A choice for this device only, like on Linux
/// (clipletLinux/src/theme.js). Kept where the share sheet action can read it too.
public enum Theme: String, CaseIterable, Identifiable, Sendable {
    case system, light, dark

    public static let key = "theme"
    public static var defaults: UserDefaults {
        #if os(macOS)
        .standard
        #else
        UserDefaults(suiteName: Paths.appGroup) ?? .standard
        #endif
    }
    public static var current: Theme { defaults.string(forKey: key).flatMap(Theme.init) ?? .system }

    public var id: Self { self }

    public var label: String { rawValue.capitalized }

    public var symbol: String {
        switch self {
        case .system: "circle.lefthalf.filled"
        case .light: "sun.max"
        case .dark: "moon"
        }
    }

    /// Nil follows the device.
    public var colorScheme: ColorScheme? {
        switch self {
        case .system: nil
        case .light: .light
        case .dark: .dark
        }
    }
}
