import BinderyKit
import SwiftUI

/// The foot of the page, as Apple Books has it.
///
/// While reading it is only where you are — "22 of 60 · 89%" over a hairline of progress,
/// faint enough to forget. Press and hold it and it grows, under the same finger, into a
/// scrubber across the page; slide to anywhere in the book and let go to go there. Showing
/// the controls leaves it as it is.
///
/// After any jump — the scrubber, the contents, a link, a search — a small glass back
/// button waits in the corner to return to where you were reading. It leaves when it is
/// used, or once you have read on a few pages from where you landed.
struct ReaderFoot: View {
    @Bindable var reader: ReaderModel
    let palette: ReaderPalette
    let paged: Bool

    /// Where the finger has the scrubber, while it does.
    @State private var scrub: Double?
    /// Grown by a press and hold, without the controls shown.
    @State private var held = false
    @State private var scrubStart = 0.0
    @State private var width = 1.0

    /// Only a press and hold grows it; showing the controls leaves it as it is.
    private var expanded: Bool { held }

    var body: some View {
        HStack(spacing: 8) {
            backButton
            // One view holds the press, so the gesture survives the foot growing under it.
            ZStack {
                if expanded { scrubber } else { quiet }
            }
            .gesture(holdOrTap)
            .frame(maxWidth: .infinity)
            // The foot stays centred under the page whether or not the back button is there.
            Color.clear.frame(width: reader.returnPoint == nil ? 0 : 44, height: 1)
        }
        .padding(.horizontal, 14)
        .animation(.smooth(duration: 0.28), value: expanded)
        .animation(.smooth(duration: 0.28), value: reader.returnPoint)
        .sensoryFeedback(.impact(weight: .light), trigger: held) { _, now in now }
        .sensoryFeedback(.selection, trigger: chapterTick)
    }

    // ------------------------------------------------------------------ at rest

    private var quiet: some View {
        VStack(spacing: 5) {
            HStack(spacing: 6) {
                if paged, reader.place.pages > 1 {
                    Text("\(reader.place.page + 1) of \(reader.place.pages)")
                    Text("·")
                }
                Text(percent(reader.totalProgression))
            }
            .font(.caption2.monospacedDigit())
            Track(value: reader.totalProgression, color: palette.textColor)
                .frame(width: 96, height: 2)
        }
        .foregroundStyle(palette.textColor.opacity(0.42))
        .padding(.horizontal, 24)
        .padding(.top, 10)
        .padding(.vertical, 8)
        .contentShape(.rect)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Position in the book")
        .accessibilityValue(percent(reader.totalProgression))
        .accessibilityHint("Touch and hold, then slide, to move through the book.")
        .accessibilityAdjustableAction(adjust)
    }

    /// A tap shows the controls, as a tap on the page does; a hold grows the scrubber.
    private var holdOrTap: some Gesture {
        holdThenScrub.exclusively(before: TapGesture().onEnded {
            withAnimation(.smooth(duration: 0.25)) { reader.chromeShown.toggle() }
        })
    }

    /// Press and hold, then slide without lifting: the foot grows into the scrubber under
    /// the finger and follows it.
    private var holdThenScrub: some Gesture {
        LongPressGesture(minimumDuration: 0.3)
            .sequenced(before: DragGesture(minimumDistance: 0))
            .onChanged { value in
                switch value {
                case .second(true, let drag):
                    if !held {
                        held = true
                        scrubStart = reader.totalProgression
                        scrub = scrubStart
                    }
                    if let drag { follow(drag.translation.width) }
                default: break
                }
            }
            .onEnded { _ in
                land()
                held = false
            }
    }

    // ------------------------------------------------------------------ scrubbing

    private var scrubber: some View {
        let shown = scrub ?? reader.totalProgression

        return VStack(spacing: 7) {
            HStack {
                Text(scrub.map(reader.chapterTitle(atTotal:)) ?? reader.chapterTitle ?? reader.title)
                    .lineLimit(1)
                Spacer(minLength: 8)
                Text(percent(shown)).monospacedDigit()
            }
            .font(.caption.weight(.medium))
            .foregroundStyle(.secondary)

            GeometryReader { proxy in
                ZStack(alignment: .leading) {
                    Track(value: shown, color: .primary, emphasis: true)
                        .frame(height: 5)
                    Circle()
                        .fill(.primary)
                        .frame(width: scrub == nil ? 14 : 20, height: scrub == nil ? 14 : 20)
                        .shadow(color: .black.opacity(0.2), radius: 3, y: 1)
                        .offset(x: proxy.size.width * shown - (scrub == nil ? 7 : 10))
                }
                .frame(maxHeight: .infinity)
                .onAppear { width = max(1, proxy.size.width) }
                .onChange(of: proxy.size.width) { _, new in width = max(1, new) }
            }
            .frame(height: 22)
            .contentShape(.rect)
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { drag in
                        if scrub == nil {
                            scrubStart = reader.totalProgression
                            scrub = scrubStart
                        }
                        follow(drag.translation.width)
                    }
                    .onEnded { _ in land() }
            )
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
        .frame(maxWidth: 560)
        .glassEffect(.regular, in: .capsule)
        .transition(.scale(scale: 0.6, anchor: .bottom).combined(with: .opacity))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Position in the book")
        .accessibilityValue("\(percent(shown)), \(reader.chapterTitle ?? reader.title)")
        .accessibilityAdjustableAction(adjust)
    }

    /// The scrubber moves with the finger from where the reader was, rather than jumping
    /// to wherever the finger first touched.
    private func follow(_ dx: Double) {
        let next = min(1, max(0, scrubStart + dx / width))
        // A tick as each chapter goes by, as a detent.
        if let scrub, reader.chapterTitle(atTotal: scrub) != reader.chapterTitle(atTotal: next) {
            chapterTick.toggle()
        }
        scrub = next
    }

    @State private var chapterTick = false

    private func land() {
        guard let target = scrub else { return }
        scrub = nil
        if abs(target - reader.totalProgression) > 0.0005 { reader.seek(target) }
    }

    private func adjust(_ direction: AccessibilityAdjustmentDirection) {
        let step = direction == .increment ? 0.02 : -0.02
        reader.seek(min(1, max(0, reader.totalProgression + step)))
    }

    // ------------------------------------------------------------------ the way back

    @ViewBuilder
    private var backButton: some View {
        if let point = reader.returnPoint {
            Button {
                reader.goBack()
            } label: {
                Image(systemName: "arrow.uturn.backward")
                    .font(.body.weight(.semibold))
                    .frame(width: 44, height: 44)
                    .contentShape(.circle)
            }
            .buttonStyle(.plain)
            .glassEffect(.regular.interactive(), in: .circle)
            .accessibilityLabel("Back to \(percent(point.total))")
            .transition(.scale(scale: 0.4).combined(with: .opacity))
        }
    }

    private func percent(_ value: Double) -> String {
        "\(Int((value * 100).rounded()))%"
    }
}

/// A line of progress: the whole book faint, the read part less so.
private struct Track: View {
    let value: Double
    let color: Color
    var emphasis = false

    var body: some View {
        GeometryReader { proxy in
            Capsule().fill(color.opacity(emphasis ? 0.18 : 0.12))
                .overlay(alignment: .leading) {
                    Capsule().fill(color.opacity(emphasis ? 0.85 : 0.38))
                        .frame(width: max(proxy.size.height, proxy.size.width * min(1, max(0, value))))
                }
        }
    }
}
