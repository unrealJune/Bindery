#if os(iOS)
import SwiftUI
import UIKit

/// Pages that turn like paper, the way Apple Books turns them.
///
/// The curl is UIKit's own (`UIPageViewController` with `.pageCurl`): it follows the finger
/// from any point on the edge, lifts a corner, can be pulled back and forth and let go, and
/// shows the page's back through the paper. It is the same curl Books uses, so it feels
/// the same in the hand.
///
/// A curl turns views, and a chapter is one web view, so the pages it turns are
/// photographs. The live web view lies over the paper, on the page at rest, so text can be
/// selected and links followed; it never moves between pages, which would make WebKit
/// re-host it on every turn. When a turn really begins the paper is lifted over the web
/// view, and when it lands the web view is told which page it is on and the paper goes
/// back under. The web view is never hidden: a hidden one takes no taps and draws no
/// frames, and the system can take a finger away without saying so, which once left a page
/// that heard nothing until the next turn.
///
/// The pages either side are photographed ahead of time, under a photograph of the page
/// itself so nothing seems to move. At either end of a chapter the page beyond is in
/// another document, so a second web view (the scout) opens that chapter out of sight and
/// photographs it.
///
/// The curl's own pan gesture is moved from the page view controller to the view holding
/// both, so it hears touches that land on the web view.
///
/// This holds the web view in every mode, with the curl switched off for slide and scroll,
/// so that changing how pages turn moves and redraws nothing.
@MainActor
final class PageCurl: NSObject, UIPageViewControllerDataSource, UIPageViewControllerDelegate {
    let controller: UIPageViewController
    let host = Host()
    private let web: ReaderWeb
    private weak var reader: ReaderModel?

    private var enabled = false
    private var paper = UIColor.systemBackground
    /// Photographs of this chapter's pages as they are laid out now, by page.
    private var photos: [Int: UIImage] = [:]
    private var photosOf = ""
    /// Counts the times the photographs were thrown away. One begun before that is of a page
    /// as it was: without the highlight just made, say.
    private var edition = 0
    private var current: Sheet
    /// The sheets the curl holds, to give them their photograph when it arrives.
    private let sheets = NSHashTable<Sheet>.weakObjects()
    private var turning = false
    /// Counts landings. A photograph begun before one is of a page that has since moved.
    private var landings = 0
    private var pans: [UIGestureRecognizer] = []

    init(web: ReaderWeb, reader: ReaderModel) {
        self.web = web
        self.reader = reader
        controller = UIPageViewController(
            transitionStyle: .pageCurl, navigationOrientation: .horizontal,
            options: [.spineLocation: NSNumber(value: UIPageViewController.SpineLocation.min.rawValue)]
        )
        current = Sheet(page: 0, chapter: 0)
        super.init()

        // The backs of pages are ours (`Back`): the one UIKit makes is washed with white,
        // which glares on a dark page.
        controller.isDoubleSided = true
        controller.dataSource = self
        controller.delegate = self
        controller.view.backgroundColor = .clear
        // Touches are the live page's, even while paper lies over it.
        controller.view.isUserInteractionEnabled = false
        host.curl = self
        for recognizer in controller.gestureRecognizers {
            if recognizer is UITapGestureRecognizer {
                // Taps belong to the page: links, the edges (which ask for a turn), the middle.
                recognizer.isEnabled = false
            } else {
                // Over the web view too, not only the page view controller's own view.
                host.view.addGestureRecognizer(recognizer)
                recognizer.isEnabled = false
                pans.append(recognizer)
            }
        }
        sheets.add(current)
        controller.setViewControllers([current], direction: .forward, animated: false)
        host.hold(web.webView)
    }

    /// Whether pages curl, or the web view turns its own.
    func enable(_ on: Bool) {
        guard on != enabled else { return }
        enabled = on
        for pan in pans { pan.isEnabled = on }
        if on { placeChanged() } else if host.raised, !turning { uncover() }
    }

    func setPaper(_ color: UIColor) {
        guard color != paper else { return }
        paper = color
        for sheet in sheets.allObjects { sheet.paper = color }
    }

    // ------------------------------------------------------------------ the page at rest

    private var layoutKey: String {
        let size = host.view.bounds.size
        return "\(web.layoutSignature)|\(Int(size.width))x\(Int(size.height))"
    }

    /// What the photographs of a chapter's pages are of: which chapter, laid out how.
    private func photosKey(_ place: Place) -> String { "\(place.spineIndex)|\(place.pages)|\(layoutKey)" }

    /// The reader is somewhere new, or the page was laid out again: photograph it and its
    /// neighbours, if they are not photographed already.
    func placeChanged() {
        guard enabled, let reader, !turning else { return }
        let place = reader.place
        let key = photosKey(place)
        if key != photosOf {
            photos = [:]
            photosOf = key
            edition += 1
        }
        if current.page != place.page || current.chapter != place.spineIndex {
            current.page = place.page
            current.chapter = place.spineIndex
            // Paper still lying over a chapter that is opening keeps what it shows.
            if !host.raised { current.photo = photos[place.page] }
        }
        if host.raised {
            // It comes back here once the paper is out of the way.
            if reader.chapterShown { uncover() }
            return
        }
        prepare()
    }

    /// The pages are drawn differently: something was highlighted, or no longer is, or the
    /// chapter was laid out again.
    func pagesChanged() {
        photosOf = ""
        edition += 1
        again = again || photographing // even while paper turns, when `placeChanged` waits
        placeChanged()
    }

    /// Photographs what is missing, one run at a time: a peek moves the live page, so two
    /// runs at once would photograph each other's pages. A run is never cancelled halfway;
    /// asked again while one is going, it goes round once more when it ends.
    private func prepare() {
        misses = 0
        if photographing {
            again = true
            return
        }
        photographing = true
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(30)) // let the page be drawn first
            repeat {
                self?.again = false
                await self?.photograph()
            } while self?.again == true
            self?.photographing = false
            self?.sendScout()
        }
    }

    private var photographing = false
    private var again = false
    /// Neighbours in a row that could not be photographed, so as not to try for ever.
    private var misses = 0

    /// Goes on while paper is turning, which hides the live page as well as a lid does: a
    /// page turned to before it was photographed is drawn onto the paper as it moves.
    private func photograph() async {
        // Not between a landing and the live page being shown: that page must not be peeking.
        // Nor under a moving scrubber: photographing covers the page it is there to show.
        guard enabled, let reader, reader.chapterShown, !reader.scrubbing, turning || !host.raised else { return }
        let place = reader.place
        let edition = edition
        let landing = landings
        func still() -> Bool {
            enabled && landing == landings && edition == self.edition && reader.place == place
                && reader.chapterShown && !reader.scrubbing && !reader.unrolled
        }

        if photos[place.page] == nil {
            await web.drawn() // with any highlight just sent to it
            guard still(), let photo = await web.snapshot(), still() else { return }
            keep(photo, place.page)
        }
        // Two pages each way, nearest first, so quick turns find their pages ready.
        for neighbour in [place.page + 1, place.page - 1, place.page + 2, place.page - 2]
        where (0..<place.pages).contains(neighbour) && photos[neighbour] == nil {
            guard !again, still(), let own = photos[place.page] else { return }
            // The page itself, laid over the web view while it shows a neighbour.
            host.cover(own)
            let shown = await web.peek(neighbour, covered: turning)
            let image = shown && still() ? await web.snapshot() : nil
            // The lid stays until the page says it is back, however busy it is. This only
            // ever shows the page the reader is on, so it is right after a landing too.
            var lasted = await web.unpeek()
            for _ in 0..<4 where lasted == nil && reader.chapterShown { lasted = await web.unpeek() }
            host.cover(nil)
            guard still() else { return }
            if let image, lasted == true {
                keep(image, neighbour)
                misses = 0
            } else {
                // A finger took the page back. Try again when it has turned it, or gone.
                misses += 1
                guard misses < 20 else { return }
                try? await Task.sleep(for: .milliseconds(100))
                again = true
                return
            }
        }
    }

    private func keep(_ photo: UIImage, _ page: Int) {
        photos[page] = photo
        // Pages further than two turns away are photographed again when they are near.
        if let reader { photos = photos.filter { abs($0.key - reader.place.page) <= 2 } }
        for sheet in sheets.allObjects where sheet.page == page && sheet.chapter == reader?.place.spineIndex && sheet.crossing == nil {
            sheet.photo = photo
        }
    }

    // ------------------------------------------------------------------ the next chapter over

    /// The near page of a chapter either side: the first of the next one (+1), or the last of
    /// the previous one (-1). A chapter read through is first the one and then the other, so
    /// which chapter it is does not say which of its pages is meant.
    private struct Edge: Hashable {
        let chapter: Int
        let crossing: Int
        /// Where in the chapter a turn across lands.
        var progression: Double { crossing < 0 ? 1 : 0 }
    }

    /// Photographs of those pages, and what they were drawn with.
    private var beyond: [Edge: (key: String, photo: UIImage)] = [:]
    private var scout: ReaderWeb?
    private var scouting = false

    private func beyondKey(_ chapter: Int) -> String { "\(layoutKey)|\(web.marksKey(chapter))" }

    private func photoBeyond(_ edge: Edge) -> UIImage? {
        beyond[edge].flatMap { $0.key == beyondKey(edge.chapter) ? $0.photo : nil }
    }

    /// Near the end (or the start) of a chapter, photographs the page across it.
    private func sendScout() {
        guard enabled, !scouting, let reader, reader.chapterShown, let epub = reader.epub else { return }
        let place = reader.place
        // Across either end of this chapter, and its own ends, for when it is turned back into.
        beyond = beyond.filter { $0.key.chapter == place.spineIndex || $0.key.chapter == place.spineIndex + $0.key.crossing }
        var wanted: [Edge] = []
        if place.page >= place.pages - 2 { wanted.append(Edge(chapter: place.spineIndex + 1, crossing: 1)) }
        if place.page <= 1 { wanted.append(Edge(chapter: place.spineIndex - 1, crossing: -1)) }
        guard let next = wanted.first(where: { epub.spine.indices.contains($0.chapter) && photoBeyond($0) == nil }) else { return }

        scouting = true
        let key = beyondKey(next.chapter)
        let scout = scout ?? ReaderWeb()
        self.scout = scout
        host.hide(scout.webView)
        Task { [weak self] in
            let photo = await scout.photograph(next.chapter, progression: next.progression, like: self?.web)
            guard let self else { return }
            scouting = false
            guard let photo else { return }
            beyond[next] = (key, photo)
            for sheet in sheets.allObjects where sheet.chapter == next.chapter && sheet.crossing == next.crossing {
                sheet.photo = photoBeyond(next)
            }
            sendScout()
        }
    }

    func close() {
        enabled = false
        scout?.close()
        scout = nil
    }

    // ------------------------------------------------------------------ turning

    /// Turns a page by one, as a tap at the edge or a key asks.
    func turn(_ direction: Int) {
        guard enabled, !turning, let target = neighbour(direction, of: current) else { return }
        turning = true
        let from = current
        Task { [weak self] in
            // The page is usually photographed by now. If not, it is about to be.
            for _ in 0..<20 where target.photo == nil { try? await Task.sleep(for: .milliseconds(15)) }
            guard let self else { return }
            host.raise(true)
            controller.setViewControllers(
                [target, Back(of: direction > 0 ? from : target, following: direction > 0 ? target : from)],
                direction: direction > 0 ? .forward : .reverse, animated: true
            ) { [weak self] _ in self?.landed() }
        }
    }

    /// The page before or after a sheet, or nil when there is none, or none to turn from yet.
    private func neighbour(_ offset: Int, of from: Sheet) -> Sheet? {
        // Nothing turns while a chapter is opening: there is no page yet to turn from.
        // Nor before the page itself is photographed (a moment after it is drawn): the
        // curl would lift blank paper.
        guard let reader, reader.chapterShown, !host.raised || turning, current.photo != nil, let epub = reader.epub else {
            prepare()
            return nil
        }
        let page = from.page + offset
        let made: Sheet
        if from.chapter == reader.place.spineIndex, (0..<reader.place.pages).contains(page) {
            made = Sheet(page: page, chapter: from.chapter)
            made.photo = photos[page]
        } else if from.chapter == reader.place.spineIndex, epub.spine.indices.contains(from.chapter + offset) {
            made = Sheet(page: 0, chapter: from.chapter + offset, crossing: offset)
            made.photo = photoBeyond(Edge(chapter: made.chapter, crossing: offset))
        } else {
            return nil
        }
        made.paper = paper
        sheets.add(made)
        return made
    }

    // Asked as a finger goes down, whether or not a turn follows: change nothing here.

    func pageViewController(_ controller: UIPageViewController, viewControllerBefore shown: UIViewController) -> UIViewController? {
        if let back = shown as? Back { return back.front }
        guard let sheet = shown as? Sheet, let previous = neighbour(-1, of: sheet) else { return nil }
        return Back(of: previous, following: sheet)
    }

    func pageViewController(_ controller: UIPageViewController, viewControllerAfter shown: UIViewController) -> UIViewController? {
        if let back = shown as? Back { return back.following }
        guard let sheet = shown as? Sheet, let next = neighbour(1, of: sheet) else { return nil }
        return Back(of: sheet, following: next)
    }

    func pageViewController(_ controller: UIPageViewController, willTransitionTo pending: [UIViewController]) {
        turning = true
        host.raise(true)
    }

    func pageViewController(_ controller: UIPageViewController, didFinishAnimating finished: Bool, previousViewControllers: [UIViewController], transitionCompleted completed: Bool) {
        landed()
    }

    /// The paper is still. What it shows is asked of the curl itself: a turn the system cut
    /// short (the app left the screen) says it did not finish, and may have turned anyway.
    private func landed() {
        turning = false
        landings += 1
        guard let sheet = controller.viewControllers?.lazy.compactMap({ $0 as? Sheet }).first, let reader else {
            uncover()
            return
        }
        let left = current
        current = sheet
        if sheet !== left, let crossing = sheet.crossing {
            // A page of the open chapter from here on, photographed like any other.
            sheet.crossing = nil
            // The page just left is the one across this boundary now. Turning straight back
            // finds it ready, sooner than the scout could photograph it.
            if photosOf == photosKey(reader.place), let photo = photos[left.page] {
                beyond[Edge(chapter: left.chapter, crossing: -crossing)] = (beyondKey(left.chapter), photo)
            }
            // The paper stays over the page, showing the chapter's photograph, while the
            // chapter itself opens under it; `placeChanged` takes it away.
            reader.paperShown = sheet.photo != nil && enabled
            if !reader.paperShown { host.raise(false) }
            reader.chapter(crossing, landing: crossing < 0 ? 1 : 0)
            return
        }
        uncover()
    }

    private var uncovering = false

    /// Puts the paper back under the live page, once that is drawn on the page the paper shows.
    ///
    /// One at a time. The page reports its move while this waits for it, and `placeChanged`
    /// asks for this again; a second one, ending after the first had let photographing go
    /// on, took the lid away from a page that was peeking, and the reader saw another page
    /// flash by.
    private func uncover() {
        guard !uncovering else { return } // it looks again at where things are before it ends
        uncovering = true
        Task { [weak self] in
            guard let self else { return }
            var silences = 0
            // A chapter still opening keeps its paper, and asks again when it is there.
            while host.raised, !turning, !enabled || reader?.chapterShown == true {
                let page = current.page
                let landing = landings
                let drawn = await web.turnTo(page)
                guard !turning else { break } // its own landing uncovers
                guard landing == landings, page == current.page else { continue }
                if !drawn, silences < 4 {
                    silences += 1
                    continue
                }
                // Nothing peeks while paper lies still, so the lid is not in use.
                host.cover(nil)
                host.raise(false)
                reader?.paperShown = false
                current.photo = photos[current.page] ?? current.photo
            }
            uncovering = false
            placeChanged()
        }
    }

    // ------------------------------------------------------------------ a sheet of paper

    final class Sheet: UIViewController {
        var page: Int
        var chapter: Int
        /// Set on a sheet that is the edge of the next (+1) or previous (-1) chapter, until
        /// the reader lands on it and that chapter opens.
        fileprivate(set) var crossing: Int?
        var photo: UIImage? {
            didSet {
                image.image = photo
                back?.show(photo)
            }
        }
        var paper: UIColor = .systemBackground {
            didSet {
                view.backgroundColor = paper
                back?.view.backgroundColor = Back.paper(paper)
            }
        }
        fileprivate weak var back: Back?

        private let image = UIImageView()

        init(page: Int, chapter: Int, crossing: Int? = nil) {
            self.page = page
            self.chapter = chapter
            self.crossing = crossing
            super.init(nibName: nil, bundle: nil)
        }

        required init?(coder: NSCoder) { fatalError("not from a storyboard") }

        override func loadView() { view = PageCurl.sheetView(image, paper) }
    }

    /// The back of a sheet: the same paper, with its print showing faintly through.
    final class Back: UIViewController {
        let front: Sheet
        /// The page that follows, for when the curl asks what comes after this one.
        let following: Sheet
        private let image = UIImageView()

        init(of front: Sheet, following: Sheet) {
            self.front = front
            self.following = following
            super.init(nibName: nil, bundle: nil)
            front.back = self
        }

        required init?(coder: NSCoder) { fatalError("not from a storyboard") }

        override func loadView() {
            view = PageCurl.sheetView(image, front.paper)
            view.backgroundColor = Back.paper(front.paper)
            image.alpha = 0.12
            image.transform = CGAffineTransform(scaleX: -1, y: 1)
            image.image = front.photo
        }

        func show(_ photo: UIImage?) { image.image = photo }

        /// UIKit lights the curl with white, however dark the paper: lost on a light page,
        /// but a dark one shines like metal. The light falls only as far as the back is
        /// solid, so dark paper is thin, and the page shows through it a little.
        static func paper(_ color: UIColor) -> UIColor {
            var white: CGFloat = 1
            color.getWhite(&white, alpha: nil)
            return white < 0.5 ? color.withAlphaComponent(0.45) : color
        }
    }

    private static func sheetView(_ image: UIImageView, _ paper: UIColor) -> UIView {
        let view = UIView()
        view.backgroundColor = paper
        view.clipsToBounds = true
        image.frame = view.bounds
        image.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        image.contentMode = .scaleToFill
        view.addSubview(image)
        return view
    }

    // ------------------------------------------------------------------ the view holding it all

    /// The paper, the live page over it, and a lid over that for while the page peeks.
    final class Host: UIViewController {
        weak var curl: PageCurl?
        private let lid = UIImageView()
        /// Whether the paper lies over the live page: while it turns, and until the page
        /// under it is ready to be seen.
        private(set) var raised = false

        override func viewDidLoad() {
            super.viewDidLoad()
            view.clipsToBounds = true
            lid.isUserInteractionEnabled = false
            lid.isHidden = true
            lid.contentMode = .scaleToFill
            lid.frame = view.bounds
            lid.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            view.addSubview(lid)
            if let page = curl?.controller {
                addChild(page)
                page.view.frame = view.bounds
                page.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
                view.insertSubview(page.view, at: 0)
                page.didMove(toParent: self)
            }
        }

        func hold(_ web: UIView) {
            loadViewIfNeeded()
            web.frame = view.bounds
            web.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            view.insertSubview(web, belowSubview: lid)
        }

        /// Puts a web view at the very bottom: on screen, so it draws, but never seen.
        func hide(_ web: UIView) {
            guard web.superview !== view else { return }
            web.frame = view.bounds
            web.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            web.isUserInteractionEnabled = false
            web.accessibilityElementsHidden = true
            view.insertSubview(web, at: 0)
        }

        func raise(_ up: Bool) {
            guard up != raised, let paper = curl?.controller.view else { return }
            raised = up
            paper.layer.zPosition = up ? 1 : 0
        }

        /// Lays a photograph over the live page, or takes it away.
        func cover(_ photo: UIImage?) {
            lid.image = photo
            lid.isHidden = photo == nil
        }
    }
}

/// The book's pages on iOS, however they turn.
struct PagesView: UIViewControllerRepresentable {
    let curl: PageCurl
    let paper: Color
    let curls: Bool

    func makeUIViewController(context: Context) -> PageCurl.Host { curl.host }

    func updateUIViewController(_ host: PageCurl.Host, context: Context) {
        curl.setPaper(UIColor(paper))
        curl.enable(curls)
    }
}
#endif
