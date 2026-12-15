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
    var linkColor: Color { Color(hex: link) }
    var scheme: ColorScheme { dark ? .dark : .light }
}

extension Color {
    init(hex: String) {
        let value = UInt32(hex.dropFirst(), radix: 16) ?? 0
        self.init(red: Double((value >> 16) & 0xFF) / 255, green: Double((value >> 8) & 0xFF) / 255, blue: Double(value & 0xFF) / 255)
    }
}

extension ReaderFont {
    /// The order the typeface picker shows them in: the book's, the system's, then the
    /// faces Apple Books offers, which ship with every iPhone, iPad and Mac.
    static let shown: [ReaderFont] = [.publisher, .serif, .sans, .rounded, .athelas, .charter, .georgia, .iowan, .palatino, .seravek, .times]

    var label: String {
        switch self {
        case .publisher: "Original"
        case .serif: "New York"
        case .sans: "San Francisco"
        case .rounded: "Rounded"
        case .athelas: "Athelas"
        case .charter: "Charter"
        case .georgia: "Georgia"
        case .iowan: "Iowan"
        case .palatino: "Palatino"
        case .seravek: "Seravek"
        case .times: "Times"
        }
    }

    /// For the web view. The system's own faces first, then the installed families.
    var css: String {
        switch self {
        case .publisher: ""
        case .serif: "ui-serif, 'New York', Georgia, serif"
        case .sans: "-apple-system, system-ui, 'Helvetica Neue', sans-serif"
        case .rounded: "ui-rounded, -apple-system, system-ui, sans-serif"
        case .athelas: "Athelas, Georgia, serif"
        case .charter: "Charter, 'Charter Roman', Georgia, serif"
        case .georgia: "Georgia, serif"
        case .iowan: "'Iowan Old Style', Georgia, serif"
        case .palatino: "Palatino, 'Palatino Linotype', 'Book Antiqua', serif"
        case .seravek: "Seravek, -apple-system, sans-serif"
        case .times: "'Times New Roman', Times, serif"
        }
    }

    /// The face itself, to show it by in the picker.
    func preview(size: CGFloat) -> Font {
        switch self {
        case .publisher, .serif: .system(size: size, design: .serif)
        case .sans: .system(size: size)
        case .rounded: .system(size: size, design: .rounded)
        case .athelas: .custom("Athelas", size: size)
        case .charter: .custom("Charter", size: size)
        case .georgia: .custom("Georgia", size: size)
        case .iowan: .custom("Iowan Old Style", size: size)
        case .palatino: .custom("Palatino", size: size)
        case .seravek: .custom("Seravek", size: size)
        case .times: .custom("Times New Roman", size: size)
        }
    }
}

extension PageTurn {
    var label: String {
        switch self {
        case .curl: "Curl"
        case .slide: "Slide"
        case .scroll: "Scroll"
        }
    }

    /// The ways this device can turn a page. The curl is UIKit's.
    static var offered: [PageTurn] {
        #if os(iOS)
        allCases
        #else
        [.slide, .scroll]
        #endif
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
