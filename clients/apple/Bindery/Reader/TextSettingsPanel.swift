import BinderyKit
import SwiftUI

/// Themes, size, typeface, how pages turn, and the finer layout Apple Books puts under
/// Customize: bold text, line, character and word spacing, paragraph spacing and indent,
/// margins, justification and hyphenation. Each finer setting starts at the book's own and
/// can be put back to it.
struct TextSettingsPanel: View {
    @Environment(AppModel.self) private var model
    @Environment(\.colorScheme) private var systemScheme

    var body: some View {
        @Bindable var shelf = model.shelf
        let settings = shelf.readerSettings

        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                themes(settings)

                HStack(spacing: 14) {
                    Button("Smaller Text", systemImage: "textformat.size.smaller") { shelf.readerSettings.textScale = max(70, settings.textScale - 10) }
                        .disabled(settings.textScale <= 70)
                    Text("\(settings.textScale)%").font(.subheadline.monospacedDigit().weight(.medium)).frame(minWidth: 52)
                    Button("Larger Text", systemImage: "textformat.size.larger") { shelf.readerSettings.textScale = min(220, settings.textScale + 10) }
                        .disabled(settings.textScale >= 220)
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.glass)
                .controlSize(.large)
                .frame(maxWidth: .infinity)

                section("Page Turn") {
                    Picker("Page Turn", selection: $shelf.readerSettings.pageTurn) {
                        ForEach(PageTurn.offered, id: \.self) { Text($0.label).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                }

                section("Typeface") { typefaces(settings) }

                section("Layout") {
                    VStack(spacing: 14) {
                        Toggle("Bold Text", isOn: $shelf.readerSettings.bold)
                        Divider()
                        Spacing("Line Spacing", value: Binding(
                            get: { settings.lineHeight > 0 ? settings.lineHeight : nil },
                            set: { shelf.readerSettings.lineHeight = $0 ?? 0 }
                        ), range: 1.0...2.4, step: 0.05, starting: 1.5) { String(format: "%.2f×", $0) }
                        Spacing("Character Spacing", value: $shelf.readerSettings.letterSpacing, range: -0.05...0.15, step: 0.01, starting: 0.02) {
                            "\($0 >= 0 ? "+" : "")\(Int(($0 * 100).rounded()))%"
                        }
                        Spacing("Word Spacing", value: $shelf.readerSettings.wordSpacing, range: -0.1...0.5, step: 0.02, starting: 0.1) {
                            "\($0 >= 0 ? "+" : "")\(Int(($0 * 100).rounded()))%"
                        }
                        Spacing("Paragraph Spacing", value: $shelf.readerSettings.paragraphSpacing, range: 0...2, step: 0.1, starting: 0.8) {
                            String(format: "%.1f em", $0)
                        }
                        Spacing("First-Line Indent", value: $shelf.readerSettings.paragraphIndent, range: 0...3, step: 0.25, starting: 1.5) {
                            $0 == 0 ? "None" : String(format: "%.2g em", $0)
                        }
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text("Margins")
                                Spacer()
                                Text("\(settings.margin) pt").foregroundStyle(.secondary).monospacedDigit()
                            }
                            Slider(value: Binding(get: { Double(settings.margin) }, set: { shelf.readerSettings.margin = Int(($0 / 4).rounded()) * 4 }), in: 8...72) {
                                Text("Margins")
                            } minimumValueLabel: {
                                Image(systemName: "rectangle.portrait")
                            } maximumValueLabel: {
                                Image(systemName: "rectangle.portrait.inset.filled")
                            }
                        }
                        Divider()
                        Toggle("Justify Text", isOn: $shelf.readerSettings.justify)
                        Toggle("Hyphenation", isOn: $shelf.readerSettings.hyphenate)
                        if !settings.usesBookLayout {
                            Button("Use the Book’s Layout") { shelf.readerSettings.resetLayout() }
                                .buttonStyle(.glass)
                                .frame(maxWidth: .infinity)
                        }
                    }
                    .font(.subheadline)
                }

                #if os(iOS)
                Toggle("Keep the Screen On", isOn: $shelf.readerSettings.keepScreenOn).font(.subheadline)
                #endif
            }
            .padding(22)
        }
        .scrollBounceBehavior(.basedOnSize)
    }

    private func themes(_ settings: ReaderSettings) -> some View {
        HStack(spacing: 12) {
            ForEach(ReaderTheme.allCases, id: \.self) { theme in
                let palette = ReaderPalette.of(theme, system: systemScheme)
                Button {
                    model.shelf.readerSettings.theme = theme
                } label: {
                    VStack(spacing: 6) {
                        Text("Aa")
                            .font(settings.font.preview(size: 20).weight(.medium))
                            .foregroundStyle(palette.textColor)
                            .frame(maxWidth: .infinity, minHeight: 52)
                            .background(palette.backgroundColor, in: .rect(cornerRadius: 16, style: .continuous))
                            .overlay {
                                RoundedRectangle(cornerRadius: 16, style: .continuous)
                                    .strokeBorder(settings.theme == theme ? AnyShapeStyle(.tint) : AnyShapeStyle(.separator), lineWidth: settings.theme == theme ? 2.5 : 1)
                            }
                        Text(theme.label).font(.caption2).foregroundStyle(settings.theme == theme ? .primary : .secondary)
                    }
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(settings.theme == theme ? .isSelected : [])
            }
        }
    }

    /// Each face drawn in itself, as Books lists them.
    private func typefaces(_ settings: ReaderSettings) -> some View {
        ScrollView(.horizontal) {
            HStack(spacing: 10) {
                ForEach(ReaderFont.shown, id: \.self) { font in
                    let chosen = settings.font == font
                    Button {
                        model.shelf.readerSettings.font = font
                    } label: {
                        VStack(spacing: 4) {
                            Text("Ag").font(font.preview(size: 24))
                            Text(font.label).font(.caption2).lineLimit(1)
                        }
                        .frame(width: 78, height: 64)
                        .background(.fill.quaternary, in: .rect(cornerRadius: 14, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .strokeBorder(chosen ? AnyShapeStyle(.tint) : AnyShapeStyle(.clear), lineWidth: 2.5)
                        }
                        .foregroundStyle(chosen ? .primary : .secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(font.label)
                    .accessibilityAddTraits(chosen ? .isSelected : [])
                }
            }
            .padding(.vertical, 2)
        }
        .scrollIndicators(.hidden)
    }

    private func section(_ title: String, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            content()
        }
    }
}

/// A spacing that is the book's own until it is moved, and can be put back.
private struct Spacing: View {
    let title: String
    @Binding var value: Double?
    let range: ClosedRange<Double>
    let step: Double
    /// Where the slider sits while the book's own value is in use.
    let starting: Double
    let format: (Double) -> String

    init(_ title: String, value: Binding<Double?>, range: ClosedRange<Double>, step: Double, starting: Double, format: @escaping (Double) -> String) {
        self.title = title
        _value = value
        self.range = range
        self.step = step
        self.starting = starting
        self.format = format
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title)
                Spacer()
                if let value {
                    Text(format(value)).foregroundStyle(.secondary).monospacedDigit()
                    Button("Use the Book’s \(title)", systemImage: "arrow.counterclockwise") { self.value = nil }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                        .font(.caption)
                } else {
                    Text("Book’s").foregroundStyle(.tertiary)
                }
            }
            // Rounded here rather than given a `step`, which would draw a tick for every one.
            Slider(value: Binding(get: { value ?? starting }, set: { value = ($0 / step).rounded() * step }), in: range) {
                Text(title)
            }
            .opacity(value == nil ? 0.55 : 1)
        }
    }
}
