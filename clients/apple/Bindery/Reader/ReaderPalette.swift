import BinderyKit
import SwiftUI

/// The colours of a page, for the web view (as CSS) and for the controls around it.
struct ReaderPalette: Equatable {
    var background: String
    var text: String
    var link: String
    var selection: String
    var dark: Bool

    static let light = ReaderPalette(background: "#FFFFFF", text: "#1C1C1E", link: "#A65422", selection: "rgba(166,84,34,0.25)", dark: false)
    static let sepia = ReaderPalette(background: "#F6EEDC", text: "#3A2E1F", link: "#8A4B08", selection: "rgba(138,75,8,0.25)", dark: false)
    static let dark = ReaderPalette(background: "#1C1C1E", text: "#E3E3E8", link: "#F0A86E", selection: "rgba(240,168,110,0.30)", dark: true)
    static let black = ReaderPalette(background: "#000000", text: "#C9C9CE", link: "#F0A86E", selection: "rgba(240,168,110,0.30)", dark: true)

    static func of(_ theme: ReaderTheme, system: ColorScheme) -> ReaderPalette {
        switch theme {
        case .system: system == .dark ? .dark : .light
        case .light: .light
        case .sepia: .sepia
        case .dark: .dark
        case .black: .black
        }
    }

    var backgroundColor: Color { Color(hex: background) }
    var textColor: Color { Color(hex: text) }
    var scheme: ColorScheme { dark ? .dark : .light }
}

extension Color {
    init(hex: String) {
        let value = UInt32(hex.dropFirst(), radix: 16) ?? 0
        self.init(red: Double((value >> 16) & 0xFF) / 255, green: Double((value >> 8) & 0xFF) / 255, blue: Double(value & 0xFF) / 255)
    }
}

extension ReaderFont {
    var label: String {
        switch self {
        case .publisher: "Book’s"
        case .serif: "Serif"
        case .sans: "Sans"
        case .rounded: "Rounded"
        }
    }

    /// The system's own faces: New York, San Francisco, SF Rounded.
    var css: String {
        switch self {
        case .publisher: ""
        case .serif: "ui-serif, 'New York', Georgia, serif"
        case .sans: "-apple-system, system-ui, 'Helvetica Neue', sans-serif"
        case .rounded: "ui-rounded, -apple-system, system-ui, sans-serif"
        }
    }

    var design: Font.Design {
        switch self {
        case .publisher, .serif: .serif
        case .sans: .default
        case .rounded: .rounded
        }
    }
}

extension ReaderTheme {
    var label: String {
        switch self {
        case .system: "Auto"
        case .light: "Light"
        case .sepia: "Sepia"
        case .dark: "Dark"
        case .black: "Black"
        }
    }
}
