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
/// photographs. The live web view sits on the page at rest, so text can be selected and
/// links followed; when a turn begins it steps aside for its photograph, and when the
/// paper lands it is told which page it is on and comes back. The neighbouring pages are
/// photographed ahead of time, while the reader reads, under a photograph of the page
/// itself so nothing seems to move.
///
/// Turning past the end of a chapter curls onto a blank sheet of paper, which the next
/// chapter is drawn onto as it opens.
@MainActor
final class PageCurl: NSObject, UIPageViewControllerDataSource, UIPageViewControllerDelegate {
    let controller: UIPageViewController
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
    private var preparing: Task<Void, Never>?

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
        for recognizer in controller.gestureRecognizers {
            if recognizer is UITapGestureRecognizer {
                // Taps belong to the page: links, the edges (which ask for a turn), the middle.
                recognizer.isEnabled = false
            } else {
                recognizer.addTarget(self, action: #selector(panned(_:)))
            }
        }
        sheets.add(current)
        controller.setViewControllers([current], direction: .forward, animated: false)
    }

    /// Takes the web view onto the page at rest. Called whenever the curl is put on screen,
    /// since the slide and scroll modes hold the web view themselves.
    func attach() {
        hold(in: current)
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
    /// neighbours.
    func placeChanged() {
        guard let reader, !turning else { return }
        let place = reader.place
        let size = controller.view.bounds.size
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

    private func prepare() {
        preparing?.cancel()
        preparing = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(120)) // the page has to be drawn before it is photographed
            guard let self, !Task.isCancelled, let reader, reader.chapterShown else { return }
            let place = reader.place
            guard let photo = await web.snapshot(), !Task.isCancelled, !turning, reader.place == place else { return }
            keep(photo, place.page)

            for neighbour in [place.page + 1, place.page - 1] where (0..<place.pages).contains(neighbour) && photos[neighbour] == nil {
                guard !Task.isCancelled, !turning else { return }
                // The page itself, laid over the web view while it shows a neighbour.
                current.cover(photo)
                await web.peek(neighbour)
                let image = Task.isCancelled ? nil : await web.snapshot()
                if !turning { await web.turnTo(place.page) }
                current.cover(nil)
                if let image, !Task.isCancelled { keep(image, neighbour) }
            }
        }
    }

    private func keep(_ photo: UIImage, _ page: Int) {
        photos[page] = photo
        // Pages further than one turn away are photographed again when they are near.
        if let reader { photos = photos.filter { abs($0.key - reader.place.page) <= 2 } }
        for sheet in sheets.allObjects where sheet.page == page && sheet.chapter == reader?.place.spineIndex {
            sheet.photo = photo
        }
    }

    /// The live page goes on `sheet`, over its photograph.
    private func hold(in sheet: Sheet) {
        current.cover(nil)
        web.webView.removeFromSuperview()
        sheet.hold(web.webView)
        web.webView.isHidden = false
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
        guard let from = sheet as? Sheet, let reader, reader.chapterShown, let epub = reader.epub else { return nil }
        preparing?.cancel()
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
        if current.photo != nil { web.webView.isHidden = true }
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
        preparing?.cancel()
    }

    func pageViewController(_ controller: UIPageViewController, didFinishAnimating finished: Bool, previousViewControllers: [UIViewController], transitionCompleted completed: Bool) {
        landed(on: completed ? controller.viewControllers?.first as? Sheet : nil)
    }

    /// A finger let go before a turn began: the page never left.
    @objc private func panned(_ recognizer: UIGestureRecognizer) {
        guard recognizer.state == .ended || recognizer.state == .cancelled || recognizer.state == .failed else { return }
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(50))
            guard let self, !turning else { return }
            web.webView.isHidden = false
        }
    }

    private func landed(on sheet: Sheet?) {
        guard let sheet, sheet !== current, let reader else {
            turning = false
            web.webView.isHidden = false
            prepare()
            return
        }
        current = sheet
        hold(in: sheet)
        // Until it is on the right page the live view stays hidden over its photograph.
        web.webView.isHidden = sheet.photo != nil

        if let crossing = sheet.crossing {
            turning = false
            reader.chapter(crossing, landing: crossing < 0 ? 1 : 0)
            web.webView.isHidden = false
            return
        }
        Task { @MainActor [weak self] in
            guard let self else { return }
            await web.turnTo(sheet.page)
            web.webView.isHidden = false
            turning = false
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
        private let lid = UIImageView()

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
            for layer in [image, lid] {
                layer.frame = view.bounds
                layer.autoresizingMask = [.flexibleWidth, .flexibleHeight]
                layer.contentMode = .scaleToFill
                layer.isUserInteractionEnabled = false
                view.addSubview(layer)
            }
            lid.isHidden = true
            self.view = view
        }

        func hold(_ web: UIView) {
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

    func makeUIViewController(context: Context) -> UIPageViewController {
        curl.setPaper(UIColor(paper))
        curl.attach()
        return curl.controller
    }

    func updateUIViewController(_ controller: UIPageViewController, context: Context) {
        curl.setPaper(UIColor(paper))
    }
}
#endif
