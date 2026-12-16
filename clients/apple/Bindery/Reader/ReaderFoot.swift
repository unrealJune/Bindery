import BinderyKit
import SwiftUI

/// The foot of the page, as Apple Books has it.
///
/// While reading it is only where you are — "22 of 60 · 89%" over a hairline of progress,
/// faint enough to forget. Press and hold it, or just slide along it, and it grows under the
/// same finger into a scrubber across the page. It clicks from step to step (`Scrub`), the
/// book follows, and letting go stays there. Showing the controls leaves it as it is.
///
/// After any jump — the scrubber, the contents, a link, a search — a "Back to 52%" link
/// sits in the foot beside the page count, to return to where you were reading. It leaves
/// when it is used, or once you have read on a few pages from where you landed.
///
/// Tapping the page brings the controls into the same row: back to the shelf on the left,
/// contents and text settings on the right. The title shows at the top meanwhile.
struct ReaderFoot: View {
    @Bindable var reader: ReaderModel
    let palette: ReaderPalette
    let paged: Bool
    var close: () -> Void = {}
    var contents: () -> Void = {}
    var text: () -> Void = {}

    /// The slide, while a finger has the scrubber.
    @State private var scrub: Scrub?
    @State private var press: Press?
    @State private var holding: Task<Void, Never>?
    /// The foot's whole row on the screen, known before the scrubber is there to measure.
    @State private var row = CGRect.zero
    @State private var feedback = ScrubFeedback()

    private struct Press {
        var at: CGPoint
        /// It became a slide, or turned out to be a swipe of some other kind: not a tap.
        var settled = false
    }

    private static let widest = 560.0
    private static let inset = 18.0

    private var held: Bool { scrub != nil }

    private var controls: Bool {
        #if os(iOS)
        reader.chromeShown && !held
        #else
        false
        #endif
    }

    var body: some View {
        ZStack {
            if controls {
                HStack(spacing: 10) {
                    Button("Back to the Shelf", systemImage: "chevron.backward", action: close)
                        .modifier(GlassIcon())
                    Spacer(minLength: 0)
                    GlassEffectContainer(spacing: 10) {
                        HStack(spacing: 10) {
                            Button("Contents", systemImage: "list.bullet", action: contents)
                                .modifier(GlassIcon())
                            Button("Text and Theme", systemImage: "textformat.size", action: text)
                                .modifier(GlassIcon())
                        }
                    }
                }
                .transition(.opacity.combined(with: .scale(scale: 0.85)))
            }

            // One view holds the press, so the gesture survives the foot growing under it.
            ZStack {
                if held { scrubber } else { quiet }
            }
            .gesture(touch)
            // Clear of the buttons when they are there, and still in the middle of the page
            // unless the way back needs the room.
            .padding(.leading, controls ? (reader.returnPoint == nil ? 102 : 52) : 0)
            .padding(.trailing, controls ? 102 : 0)
        }
        .frame(maxWidth: .infinity)
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { row = $0 }
        .padding(.horizontal, 14)
        .animation(.smooth(duration: 0.25), value: reader.chromeShown)
        .animation(.smooth(duration: 0.28), value: held)
        .onChange(of: touching) { _, down in
            // A touch the system took away: land where the finger was.
            if !down { letGo() }
        }
        .animation(.smooth(duration: 0.28), value: reader.returnPoint)
    }

    // ------------------------------------------------------------------ at rest

    private var quiet: some View {
        VStack(spacing: 5) {
            HStack(spacing: 6) {
                if let point = reader.returnPoint {
                    // A link in the line, not a floating button: it belongs to the page.
                    Button {
                        reader.goBack()
                    } label: {
                        Label("Back to \(percent(point.total))", systemImage: "arrow.uturn.backward")
                            .labelStyle(.titleAndIcon)
                            .fontWeight(.semibold)
                            .foregroundStyle(palette.linkColor)
                            .padding(.vertical, 10)
                            .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .transition(.opacity)
                    Text("·").accessibilityHidden(true)
                }
                HStack(spacing: 6) {
                    if paged, reader.place.pages > 1 {
                        Text("\(reader.place.page + 1) of \(reader.place.pages)")
                        Text("·")
                    }
                    Text(percent(reader.totalProgression))
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Position in the book")
                .accessibilityValue(percent(reader.totalProgression))
                .accessibilityHint("Touch and hold, then slide, to move through the book.")
                .accessibilityAdjustableAction(adjust)
            }
            .font(.caption2.monospacedDigit())
            .lineLimit(1)
            Track(value: reader.totalProgression, color: palette.textColor)
                .frame(width: 96, height: 2)
                .accessibilityHidden(true)
        }
        .foregroundStyle(palette.textColor.opacity(0.42))
        .padding(.horizontal, 12)
        .padding(.top, 10)
        .padding(.bottom, 8)
        .contentShape(.rect)
    }

    /// A tap shows the controls, as a tap on the page does. A hold takes the scrubber, and
    /// so does sliding sideways without waiting for one; the same finger then moves it.
    private var touch: some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .global)
            .updating($touching) { _, touching, _ in touching = true }
            .onChanged { value in
                if press == nil {
                    feedback.prepare()
                    holding = Task {
                        try? await Task.sleep(for: .milliseconds(250))
                        guard !Task.isCancelled, let press, !press.settled else { return }
                        take(at: press.at.x)
                    }
                }
                let settled = press?.settled ?? false
                press = Press(at: value.location, settled: settled)
                if held {
                    follow(value.location.x)
                } else if !settled, hypot(value.translation.width, value.translation.height) > 8 {
                    if abs(value.translation.width) > abs(value.translation.height) {
                        // From where it landed, so that sliding back there is back at the start.
                        take(at: value.startLocation.x)
                        follow(value.location.x)
                    } else {
                        // The system's swipe up from the bottom, most likely.
                        press?.settled = true
                    }
                }
            }
            .onEnded { _ in
                if let press, !press.settled {
                    withAnimation(.smooth(duration: 0.25)) { reader.chromeShown.toggle() }
                }
                letGo()
            }
    }

    /// True while a finger is on the foot. SwiftUI resets it even when the touch is
    /// cancelled rather than ended (the system's own swipe along the bottom edge takes
    /// it), when `onEnded` never runs; the scrub must still land then.
    @GestureState private var touching = false

    // ------------------------------------------------------------------ scrubbing

    private var scrubber: some View {
        let shown = scrub?.total ?? reader.totalProgression

        return VStack(spacing: 7) {
            HStack {
                Text(reader.chapterTitle(atTotal: shown))
                    .lineLimit(1)
                Spacer(minLength: 8)
                Text(percent(shown)).monospacedDigit()
            }
            .font(.subheadline.weight(.semibold))

            GeometryReader { proxy in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.primary.opacity(0.18))
                        .frame(height: 5)
                    // Sized here, not by a layout of its own, so it keeps up with the thumb.
                    Capsule().fill(Color.primary.opacity(0.85))
                        .frame(width: max(5, proxy.size.width * shown), height: 5)
                    // The page's own ink: glass thins the system's color until the track shows through.
                    Circle()
                        .fill(palette.textColor)
                        .frame(width: 20, height: 20)
                        .offset(x: proxy.size.width * shown - 10)
                }
                // Quick enough to be a step, not a glide, and there before the next one.
                .animation(.snappy(duration: 0.12, extraBounce: 0), value: shown)
                .frame(maxHeight: .infinity)
            }
            .frame(height: 22)
        }
        .padding(.horizontal, Self.inset)
        .padding(.vertical, 10)
        .frame(maxWidth: Self.widest)
        .glassEffect(.regular, in: .capsule)
        .transition(.scale(scale: 0.6, anchor: .bottom).combined(with: .opacity))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Position in the book")
        .accessibilityValue("\(percent(shown)), \(reader.chapterTitle ?? reader.title)")
        .accessibilityAdjustableAction(adjust)
    }

    private func take(at x: Double) {
        holding?.cancel()
        press?.settled = true
        let half = min(row.width, Self.widest) / 2 - Self.inset
        guard scrub == nil, half > 0 else { return }
        scrub = Scrub(
            from: reader.totalProgression, at: x, track: (row.midX - half)...(row.midX + half),
            chapters: reader.epub?.chapterStarts ?? []
        )
        reader.beginScrub()
        feedback.caught()
    }

    private func follow(_ x: Double) {
        guard let step = scrub?.move(to: x), let scrub else { return }
        feedback.moved(step == .landmark)
        reader.preview(scrub.total)
    }

    private func letGo() {
        holding?.cancel()
        press = nil
        guard let target = scrub?.total else { return }
        scrub = nil
        reader.endScrub(at: target)
    }

    private func adjust(_ direction: AccessibilityAdjustmentDirection) {
        let step = direction == .increment ? 0.02 : -0.02
        reader.seek(min(1, max(0, reader.totalProgression + step)))
    }

    private func percent(_ value: Double) -> String {
        "\(Int((value * 100).rounded()))%"
    }
}

/// A line of progress: the whole book faint, the read part less so.
private struct Track: View {
    let value: Double
    let color: Color

    var body: some View {
        GeometryReader { proxy in
            Capsule().fill(color.opacity(0.12))
                .overlay(alignment: .leading) {
                    Capsule().fill(color.opacity(0.38))
                        .frame(width: max(proxy.size.height, proxy.size.width * min(1, max(0, value))))
                }
        }
    }
}
