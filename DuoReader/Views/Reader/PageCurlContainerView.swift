import SwiftUI
import UIKit

/// Authentic 3D Paper Page-Curl wrapper using UIPageViewController.
/// Supports BOTH single-page (.min spine) and iPhone Duo unfolded dual-page spread (.mid spine)!
/// Disables UIPageViewController's default tap stealing and installs a clean 26% / 48% / 26% tap recognizer
/// so tapping the middle of ANY screen or orientation ALWAYS toggles the Reader Menu!
struct PageCurlContainerView<PageContent: View>: UIViewControllerRepresentable {
    let pageCount: Int
    @Binding var currentPageIndex: Int
    let isDualSpread: Bool
    let backgroundColor: UIColor
    let renderKey: String
    let pageBuilder: (Int) -> PageContent
    let onTapCenter: () -> Void
    let onReachPreviousChapter: () -> Void
    let onReachNextChapter: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIViewController(context: Context) -> UIPageViewController {
        let spine: UIPageViewController.SpineLocation = isDualSpread ? .mid : .min
        let options: [UIPageViewController.OptionsKey: Any] = [.spineLocation: spine.rawValue]
        let pvc = UIPageViewController(transitionStyle: .pageCurl, navigationOrientation: .horizontal, options: options)
        pvc.isDoubleSided = isDualSpread
        pvc.dataSource = context.coordinator
        pvc.delegate = context.coordinator
        pvc.view.backgroundColor = backgroundColor

        // Disable UIPageViewController's built-in tap gestures so our unified 26%/48%/26% handler has 100% control
        for g in pvc.gestureRecognizers where g is UITapGestureRecognizer {
            g.isEnabled = false
        }

        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleTap(_:)))
        tap.cancelsTouchesInView = false
        tap.delegate = context.coordinator
        pvc.view.addGestureRecognizer(tap)

        context.coordinator.pageViewController = pvc
        context.coordinator.syncPages(animated: false, force: true)
        return pvc
    }

    func updateUIViewController(_ uiViewController: UIPageViewController, context: Context) {
        context.coordinator.parent = self
        uiViewController.view.backgroundColor = backgroundColor

        let needsFullReload = (context.coordinator.lastRenderKey != renderKey) || (context.coordinator.lastDualSpread != isDualSpread)
        if needsFullReload {
            context.coordinator.lastRenderKey = renderKey
            context.coordinator.lastDualSpread = isDualSpread
            context.coordinator.syncPages(animated: false, force: true)
        } else if context.coordinator.displayedIndex != currentPageIndex {
            context.coordinator.syncPages(animated: true, force: false)
        }
    }

    @MainActor
    final class Coordinator: NSObject, UIPageViewControllerDataSource, UIPageViewControllerDelegate, UIGestureRecognizerDelegate {
        var parent: PageCurlContainerView
        weak var pageViewController: UIPageViewController?
        var displayedIndex: Int = -1
        var lastRenderKey: String = ""
        var lastDualSpread: Bool = false

        init(parent: PageCurlContainerView) {
            self.parent = parent
            self.lastRenderKey = parent.renderKey
            self.lastDualSpread = parent.isDualSpread
        }

        private func makeController(for index: Int) -> IndexedHostingController<PageContent> {
            let vc = IndexedHostingController(pageIndex: index, rootView: parent.pageBuilder(index))
            vc.view.backgroundColor = parent.backgroundColor
            vc.additionalSafeAreaInsets = .zero
            return vc
        }

        func syncPages(animated: Bool, force: Bool) {
            guard let pvc = pageViewController else { return }
            let safeMax = max(0, parent.pageCount - 1)
            let target = max(0, min(safeMax, parent.currentPageIndex))
            let aligned = parent.isDualSpread ? (target / 2) * 2 : target

            if !force && displayedIndex == aligned { return }

            let direction: UIPageViewController.NavigationDirection = (aligned >= displayedIndex || displayedIndex < 0) ? .forward : .reverse
            displayedIndex = aligned

            if parent.isDualSpread {
                let left = makeController(for: aligned)
                let right = makeController(for: aligned + 1)
                pvc.setViewControllers([left, right], direction: direction, animated: animated && !force, completion: nil)
            } else {
                let single = makeController(for: aligned)
                pvc.setViewControllers([single], direction: direction, animated: animated && !force, completion: nil)
            }
        }

        @objc func handleTap(_ recognizer: UITapGestureRecognizer) {
            guard let view = recognizer.view, view.bounds.width > 0 else { return }
            let x = recognizer.location(in: view).x
            let ratio = x / view.bounds.width

            if ratio < 0.26 {
                turnPage(delta: parent.isDualSpread ? -2 : -1)
            } else if ratio > 0.74 {
                turnPage(delta: parent.isDualSpread ? 2 : 1)
            } else {
                parent.onTapCenter()
            }
        }

        private func turnPage(delta: Int) {
            let next = displayedIndex + delta
            if next < 0 {
                parent.onReachPreviousChapter()
            } else if next >= parent.pageCount {
                parent.onReachNextChapter()
            } else {
                parent.currentPageIndex = parent.isDualSpread ? (next / 2) * 2 : next
                syncPages(animated: true, force: false)
            }
        }

        // MARK: - UIPageViewControllerDataSource

        func pageViewController(_ pageViewController: UIPageViewController, viewControllerBefore viewController: UIViewController) -> UIViewController? {
            guard let vc = viewController as? IndexedHostingController<PageContent> else { return nil }
            let prev = vc.pageIndex - 1
            if prev < 0 { return nil }
            return makeController(for: prev)
        }

        func pageViewController(_ pageViewController: UIPageViewController, viewControllerAfter viewController: UIViewController) -> UIViewController? {
            guard let vc = viewController as? IndexedHostingController<PageContent> else { return nil }
            let next = vc.pageIndex + 1
            let effectiveLimit = parent.isDualSpread ? (parent.pageCount % 2 == 0 ? parent.pageCount : parent.pageCount + 1) : parent.pageCount
            if next >= effectiveLimit { return nil }
            return makeController(for: next)
        }

        // MARK: - UIPageViewControllerDelegate

        func pageViewController(
            _ pageViewController: UIPageViewController,
            didFinishAnimating finished: Bool,
            previousViewControllers: [UIViewController],
            transitionCompleted completed: Bool
        ) {
            guard completed,
                  let first = pageViewController.viewControllers?.first as? IndexedHostingController<PageContent> else { return }
            let aligned = parent.isDualSpread ? (first.pageIndex / 2) * 2 : first.pageIndex
            displayedIndex = aligned
            if parent.currentPageIndex != aligned {
                parent.currentPageIndex = aligned
            }
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            return true
        }
    }
}

private final class IndexedHostingController<Content: View>: UIHostingController<Content> {
    let pageIndex: Int

    init(pageIndex: Int, rootView: Content) {
        self.pageIndex = pageIndex
        super.init(rootView: rootView)
    }

    @MainActor @preconcurrency required dynamic init?(coder aDecoder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}
