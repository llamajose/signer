import SwiftUI

/// Settings › Appearance: light/dark mode and the theme color, applied at the
/// root (RootView) and through `Color.theme`.
@MainActor
@Observable
final class AppAppearance {
    static let shared = AppAppearance()

    enum Mode: String, CaseIterable, Identifiable {
        case system, light, dark
        var id: String { rawValue }
        var title: String {
            switch self {
            case .system: "System"
            case .light: "Light"
            case .dark: "Dark"
            }
        }
        var scheme: ColorScheme? {
            switch self {
            case .system: nil
            case .light: .light
            case .dark: .dark
            }
        }
    }

    enum Theme: String, CaseIterable, Identifiable {
        case violet, blue, teal, green, orange, pink, red, graphite
        var id: String { rawValue }
        var title: String { rawValue.capitalized }
        var color: Color {
            switch self {
            case .violet: Color("AccentColor")
            case .blue: .blue
            case .teal: .teal
            case .green: .green
            case .orange: .orange
            case .pink: .pink
            case .red: .red
            case .graphite: Color(light: Color(white: 0.35), dark: Color(white: 0.75))
            }
        }
    }

    var mode: Mode {
        didSet { UserDefaults.standard.set(mode.rawValue, forKey: "appearanceMode") }
    }
    var theme: Theme {
        didSet { UserDefaults.standard.set(theme.rawValue, forKey: "appearanceTheme") }
    }

    private init() {
        mode = UserDefaults.standard.string(forKey: "appearanceMode").flatMap(Mode.init(rawValue:)) ?? .system
        theme = UserDefaults.standard.string(forKey: "appearanceTheme").flatMap(Theme.init(rawValue:)) ?? .violet
    }
}

extension Color {
    /// The chosen theme color (Settings › Appearance). Views that read it
    /// update when it changes.
    @MainActor static var theme: Color { AppAppearance.shared.theme.color }

    /// A color with separate light and dark values.
    init(light: Color, dark: Color) {
        self.init(uiColor: UIColor { $0.userInterfaceStyle == .dark ? UIColor(dark) : UIColor(light) })
    }
}

/// Settings › Appearance.
struct AppearanceView: View {
    @State private var appearance = AppAppearance.shared

    var body: some View {
        @Bindable var appearance = appearance
        Form {
            Section("Mode") {
                Picker("Mode", selection: $appearance.mode) {
                    ForEach(AppAppearance.Mode.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
            }
            Section("Theme Color") {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 12), count: 4), spacing: 16) {
                    ForEach(AppAppearance.Theme.allCases) { theme in
                        Button {
                            appearance.theme = theme
                        } label: {
                            VStack(spacing: 6) {
                                Circle()
                                    .fill(theme.color)
                                    .frame(width: 40, height: 40)
                                    .overlay {
                                        if appearance.theme == theme {
                                            Image(systemName: "checkmark").font(.headline).foregroundStyle(.white)
                                        }
                                    }
                                    .overlay(Circle().strokeBorder(.primary.opacity(appearance.theme == theme ? 0.35 : 0), lineWidth: 2).padding(-4))
                                Text(theme.title).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(theme.title)
                        .accessibilityAddTraits(appearance.theme == theme ? .isSelected : [])
                    }
                }
                .padding(.vertical, 6)
            }
        }
        .navigationTitle("Appearance")
        .navigationBarTitleDisplayMode(.inline)
    }
}
