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
/// photographs. The live web view lies over the curl, on the page at rest, so text can be
/// selected and links followed; it never moves between pages, which would make WebKit
/// re-host it on every turn. When a finger starts a turn the web view hides, showing the
/// photograph under it; when the paper lands it is told which page it is on and shows
/// again. The pages either side are photographed ahead of time, under a photograph of the
/// page itself so nothing seems to move.
///
/// The curl's own pan gesture is moved from the page view controller to the view holding
/// both, so it hears touches that land on the web view.
///
/// Turning past the end of a chapter curls onto a blank sheet of paper, which the next
/// chapter is drawn onto as it opens.
@MainActor
final class PageCurl: NSObject, UIPageViewControllerDataSource, UIPageViewControllerDelegate {
    let controller: UIPageViewController
    /// The page view controller's view, the live page over it, and a lid over that.
    let host = Host()
    private let web: ReaderWeb
    private weak var reader: ReaderModel?

    private var paper = UIColor.systemBackground
    /// Photographs of this chapter's pages as they are laid out now, by page.
    private var photos: [Int: UIImage] = [:]
    private var photosOf = ""
    private var current: Sheet
    /// The sheets the curl holds, to give them their photograph when it arrives.
    private let sheets = NSHashTable<Sheet>.weakObjects()
    private var turning = false

    init(web: ReaderWeb, reader: ReaderModel) {
        self.web = web
        self.reader = reader
        controller = UIPageViewController(
            transitionStyle: .pageCurl, navigationOrientation: .horizontal,
            options: [.spineLocation: NSNumber(value: UIPageViewController.SpineLocation.min.rawValue)]
        )
        current = Sheet(page: 0, chapter: 0)
        super.init()

        // Single-sided: the back of a turning page is its own front seen through the paper,
        // which is what Books shows.
        controller.isDoubleSided = false
        controller.dataSource = self
        controller.delegate = self
        controller.view.backgroundColor = .clear
        host.curl = self
        for recognizer in controller.gestureRecognizers {
            if recognizer is UITapGestureRecognizer {
                // Taps belong to the page: links, the edges (which ask for a turn), the middle.
                recognizer.isEnabled = false
            } else {
                recognizer.addTarget(self, action: #selector(panned(_:)))
                // Over the web view too, not only the page view controller's own view.
                host.view.addGestureRecognizer(recognizer)
            }
        }
        sheets.add(current)
        controller.setViewControllers([current], direction: .forward, animated: false)
    }

    /// Takes the web view over the curl. Called whenever the curl is put on screen, since
    /// the slide and scroll modes hold the web view themselves.
    func attach() {
        host.hold(web.webView)
        web.webView.isHidden = false
        // The reader may have moved while the curl was off screen: catch up and photograph.
        photosOf = ""
        placeChanged()
    }

    func setPaper(_ color: UIColor) {
        paper = color
        for sheet in sheets.allObjects { sheet.paper = color }
    }

    // ------------------------------------------------------------------ the page at rest

    /// The reader is somewhere new, or the page was laid out again: photograph it and its
    /// neighbours, if they are not photographed already.
    func placeChanged() {
        guard let reader, !turning else { return }
        let place = reader.place
        let size = host.view.bounds.size
        let key = "\(place.spineIndex)|\(place.pages)|\(web.layoutSignature)|\(Int(size.width))x\(Int(size.height))"
        if key != photosOf {
            photos = [:]
            photosOf = key
        }
        if current.page != place.page || current.chapter != place.spineIndex {
            current.page = place.page
            current.chapter = place.spineIndex
            current.photo = photos[place.page]
        }
        prepare()
    }

    /// The same pages, drawn differently: something was highlighted, or no longer is.
    func pagesChanged() {
        photosOf = ""
        placeChanged()
    }

    /// Photographs what is missing, one run at a time: a peek moves the live page, so two
    /// runs at once would photograph each other's pages. A run is never cancelled halfway;
    /// asked again while one is going, it goes round once more when it ends.
    private func prepare() {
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
        }
    }

    private var photographing = false
    private var again = false

    private func photograph() async {
        guard let reader, reader.chapterShown, !turning, !web.webView.isHidden else { return }
        let place = reader.place
        if photos[place.page] == nil {
            guard let photo = await web.snapshot(), reader.place == place, !turning, !web.webView.isHidden else { return }
            keep(photo, place.page)
        }
        // Two pages each way, nearest first, so quick turns find their pages ready.
        for neighbour in [place.page + 1, place.page - 1, place.page + 2, place.page - 2]
        where (0..<place.pages).contains(neighbour) && photos[neighbour] == nil {
            guard !again, !turning, reader.place == place, !web.webView.isHidden, let own = photos[place.page] else { return }
            // The page itself, laid over the web view while it shows a neighbour.
            host.cover(own)
            await web.peek(neighbour)
            let image = turning ? nil : await web.snapshot()
            // A turn that began meanwhile puts the page where it lands; otherwise put it back.
            if !turning {
                await web.turnTo(place.page)
                host.cover(nil)
            }
            if let image, !turning { keep(image, neighbour) }
        }
    }

    /// Shows the live page again, once it is on the page the curl shows.
    private func reveal() {
        let page = current.page
        Task { [weak self] in
            guard let self else { return }
            await web.turnTo(page)
            guard !turning else { return }
            host.cover(nil)
            web.webView.isHidden = false
            prepare()
        }
    }

    private func keep(_ photo: UIImage, _ page: Int) {
        photos[page] = photo
        // Pages further than two turns away are photographed again when they are near.
        if let reader { photos = photos.filter { abs($0.key - reader.place.page) <= 2 } }
        for sheet in sheets.allObjects where sheet.page == page && sheet.chapter == reader?.place.spineIndex {
            sheet.photo = photo
        }
    }

    // ------------------------------------------------------------------ turning

    /// Turns a page by one, as a tap at the edge or a key asks.
    func turn(_ direction: Int) {
        guard !turning else { return }
        let next = direction > 0 ? pageViewController(controller, viewControllerAfter: current) : pageViewController(controller, viewControllerBefore: current)
        guard let sheet = next as? Sheet else {
            web.webView.isHidden = false
            return
        }
        turning = true
        controller.setViewControllers([sheet], direction: direction > 0 ? .forward : .reverse, animated: true) { [weak self] done in
            self?.landed(on: done ? sheet : nil)
        }
    }

    private func sheet(_ offset: Int, from sheet: UIViewController) -> UIViewController? {
        // Nothing turns while a chapter is opening: there is no page yet to turn from.
        // Nor before the page itself is photographed (a moment after it is drawn): the
        // curl would lift blank paper.
        guard let from = sheet as? Sheet, let reader, reader.chapterShown, current.photo != nil, let epub = reader.epub else {
            prepare()
            return nil
        }
        let page = from.page + offset
        let made: Sheet
        if from.chapter == reader.place.spineIndex, (0..<reader.place.pages).contains(page) {
            made = Sheet(page: page, chapter: from.chapter)
            made.photo = photos[page]
        } else if epub.spine.indices.contains(from.chapter + offset) {
            // Into the next or previous chapter: blank paper, until it opens.
            made = Sheet(page: 0, chapter: from.chapter + offset, crossing: offset)
        } else {
            return nil
        }
        made.paper = paper
        sheets.add(made)
        // The photograph of this page takes the live one's place while the paper moves.
        web.webView.isHidden = true
        host.cover(nil)
        return made
    }

    func pageViewController(_ controller: UIPageViewController, viewControllerBefore sheet: UIViewController) -> UIViewController? {
        self.sheet(-1, from: sheet)
    }

    func pageViewController(_ controller: UIPageViewController, viewControllerAfter sheet: UIViewController) -> UIViewController? {
        self.sheet(1, from: sheet)
    }

    func pageViewController(_ controller: UIPageViewController, willTransitionTo pending: [UIViewController]) {
        turning = true
    }

    func pageViewController(_ controller: UIPageViewController, didFinishAnimating finished: Bool, previousViewControllers: [UIViewController], transitionCompleted completed: Bool) {
        landed(on: completed ? controller.viewControllers?.first as? Sheet : nil)
    }

    /// A finger let go before a turn began: the page never left.
    @objc private func panned(_ recognizer: UIGestureRecognizer) {
        guard recognizer.state == .ended || recognizer.state == .cancelled || recognizer.state == .failed else { return }
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(50))
            guard let self, !turning, web.webView.isHidden else { return }
            reveal()
        }
    }

    private func landed(on sheet: Sheet?) {
        guard let sheet, sheet !== current, let reader else {
            turning = false
            reveal()
            return
        }
        current = sheet
        // Until it is on the right page the live view stays hidden over the photograph.

        if let crossing = sheet.crossing {
            turning = false
            reader.chapter(crossing, landing: crossing < 0 ? 1 : 0)
            web.webView.isHidden = false
            return
        }
        Task { @MainActor [weak self] in
            guard let self else { return }
            await web.turnTo(sheet.page)
            turning = false
            host.cover(nil)
            web.webView.isHidden = false
            placeChanged()
        }
    }

    // ------------------------------------------------------------------ a sheet of paper

    final class Sheet: UIViewController {
        var page: Int
        var chapter: Int
        /// Set on a sheet that is the edge of the next (+1) or previous (-1) chapter.
        let crossing: Int?
        var photo: UIImage? { didSet { image.image = photo } }
        var paper: UIColor = .systemBackground { didSet { view.backgroundColor = paper } }

        private let image = UIImageView()

        init(page: Int, chapter: Int, crossing: Int? = nil) {
            self.page = page
            self.chapter = chapter
            self.crossing = crossing
            super.init(nibName: nil, bundle: nil)
        }

        required init?(coder: NSCoder) { fatalError("not from a storyboard") }

        override func loadView() {
            let view = UIView()
            view.backgroundColor = paper
            view.clipsToBounds = true
            image.frame = view.bounds
            image.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            image.contentMode = .scaleToFill
            view.addSubview(image)
            self.view = view
        }

    }

    // ------------------------------------------------------------------ the view holding it all

    /// The curl, the live page over it, and a lid over that for while the page peeks.
    final class Host: UIViewController {
        weak var curl: PageCurl?
        private let lid = UIImageView()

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
            web.removeFromSuperview()
            web.frame = view.bounds
            web.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            view.insertSubview(web, belowSubview: lid)
        }

        /// Lays a photograph over the live page, or takes it away.
        func cover(_ photo: UIImage?) {
            loadViewIfNeeded()
            lid.image = photo
            lid.isHidden = photo == nil
        }
    }
}

struct PageCurlView: UIViewControllerRepresentable {
    let curl: PageCurl
    let paper: Color

    func makeUIViewController(context: Context) -> PageCurl.Host {
        curl.setPaper(UIColor(paper))
        curl.attach()
        return curl.host
    }

    func updateUIViewController(_ host: PageCurl.Host, context: Context) {
        curl.setPaper(UIColor(paper))
    }
}
#endif
