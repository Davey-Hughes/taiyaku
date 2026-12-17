import Foundation

/// Shared horizontal tap-zone thresholds and double-tap exclusion rules for the manga reader.
///
/// Unzoomed taps in the left/right page-turn edges exclude double-tap recognition so single-tap
/// page turns fire immediately on touch-up without waiting ~350 ms for double-tap failure.
public enum ReaderTapZone {
    public static let leadingEdgeThreshold: Double = 0.28
    public static let trailingEdgeThreshold: Double = 0.72
    public static let centerTapDebounceMilliseconds: Int = 160

    public static func isPageTurnEdge(normalizedX: Double) -> Bool {
        normalizedX < leadingEdgeThreshold || normalizedX > trailingEdgeThreshold
    }

    public static func shouldAcceptDoubleTap(normalizedX: Double, isZoomedIn: Bool) -> Bool {
        if isZoomedIn {
            return true
        }
        return !isPageTurnEdge(normalizedX: normalizedX)
    }
}

#if canImport(UIKit)
import CoreModels
import UIKit

/// Zoomable, pannable `UICollectionViewCell` rendering either a single manga page or a
/// spine-aligned dual-page spread respecting RTL and LTR reading directions.
@MainActor
public final class MangaPageCell: UICollectionViewCell, UIScrollViewDelegate, UIGestureRecognizerDelegate {
    public static let reuseIdentifier = "MangaPageCell"

    private let scrollView = UIScrollView()
    private let contentContainerView = UIView()
    private let leftImageView = UIImageView()
    private let rightImageView = UIImageView()
    private let activityIndicator = UIActivityIndicatorView(style: .medium)
    private let errorLabel = UILabel()

    private lazy var doubleTapGesture: UITapGestureRecognizer = {
        let recognizer = UITapGestureRecognizer(target: self, action: #selector(handleDoubleTap(_:)))
        recognizer.numberOfTapsRequired = 2
        recognizer.delegate = self
        return recognizer
    }()

    private lazy var singleTapGesture: UITapGestureRecognizer = {
        let recognizer = UITapGestureRecognizer(target: self, action: #selector(handleSingleTap(_:)))
        recognizer.numberOfTapsRequired = 1
        recognizer.delegate = self
        return recognizer
    }()

    private var slot: PageSlot = .single(0)
    private var readingDirection: ReadingDirection = .rtl
    private var pendingCenterTapTask: Task<Void, Never>?

    /// Monotonic token updated on each `configure` and `prepareForReuse` to fence stale async image loads.
    public private(set) var configurationToken = UUID()

    /// Invoked on single tap with the normalized horizontal tap position in `0...1`.
    public var onSingleTap: ((CGFloat) -> Void)?

    /// Invoked on single tap with both the normalized horizontal tap position and point in cell bounds.
    public var onSingleTapPoint: ((_ normalizedX: CGFloat, _ locationInCell: CGPoint) -> Void)?

    public override init(frame: CGRect) {
        super.init(frame: frame)
        setupHierarchy()
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setupHierarchy() {
        backgroundColor = .black
        contentView.backgroundColor = .black

        scrollView.delegate = self
        scrollView.minimumZoomScale = 1.0
        scrollView.maximumZoomScale = 4.0
        scrollView.bouncesZoom = true
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.showsVerticalScrollIndicator = false
        scrollView.contentInsetAdjustmentBehavior = .never
        scrollView.backgroundColor = .black
        contentView.addSubview(scrollView)

        contentContainerView.backgroundColor = .black
        scrollView.addSubview(contentContainerView)

        for imageView in [leftImageView, rightImageView] {
            imageView.contentMode = .scaleAspectFit
            imageView.clipsToBounds = true
            imageView.backgroundColor = .clear
            contentContainerView.addSubview(imageView)
        }

        activityIndicator.color = .white
        activityIndicator.hidesWhenStopped = true
        contentView.addSubview(activityIndicator)

        errorLabel.textColor = .secondaryLabel
        errorLabel.font = .preferredFont(forTextStyle: .footnote)
        errorLabel.textAlignment = .center
        errorLabel.numberOfLines = 0
        errorLabel.isHidden = true
        contentView.addSubview(errorLabel)

        scrollView.addGestureRecognizer(doubleTapGesture)
        scrollView.addGestureRecognizer(singleTapGesture)
    }

    public override func prepareForReuse() {
        super.prepareForReuse()
        pendingCenterTapTask?.cancel()
        pendingCenterTapTask = nil
        configurationToken = UUID()
        onSingleTap = nil
        onSingleTapPoint = nil
        resetZoom(animated: false)
        leftImageView.image = nil
        rightImageView.image = nil
        rightImageView.isHidden = true
        activityIndicator.stopAnimating()
        errorLabel.isHidden = true
        errorLabel.text = nil
    }

    public override func layoutSubviews() {
        super.layoutSubviews()
        let boundsSize = contentView.bounds.size
        guard boundsSize.width > 0, boundsSize.height > 0 else { return }

        if scrollView.frame != contentView.bounds {
            let wasZoomed = scrollView.zoomScale > scrollView.minimumZoomScale + 0.01
            scrollView.frame = contentView.bounds
            if !wasZoomed {
                contentContainerView.frame = CGRect(origin: .zero, size: boundsSize)
                scrollView.contentSize = boundsSize
            }
        } else if scrollView.zoomScale <= scrollView.minimumZoomScale + 0.01 {
            contentContainerView.frame = CGRect(origin: .zero, size: boundsSize)
            scrollView.contentSize = boundsSize
        }

        layoutImageViews()
        centerContentContainer()

        activityIndicator.center = CGPoint(x: boundsSize.width / 2, y: boundsSize.height / 2)
        errorLabel.frame = contentView.bounds.insetBy(dx: 24, dy: 24)
    }

    /// Configures the cell for a single page or dual-page spread and returns the new fence token.
    @discardableResult
    public func configure(
        slot: PageSlot,
        readingDirection: ReadingDirection,
        leadingImage: UIImage?,
        trailingImage: UIImage?
    ) -> UUID {
        let token = UUID()
        configurationToken = token
        self.slot = slot
        self.readingDirection = readingDirection

        resetZoom(animated: false)
        errorLabel.isHidden = true
        errorLabel.text = nil

        switch slot {
        case .single:
            leftImageView.image = leadingImage
            rightImageView.image = nil
            rightImageView.isHidden = true
            if leadingImage == nil {
                activityIndicator.startAnimating()
            } else {
                activityIndicator.stopAnimating()
            }

        case .pair:
            rightImageView.isHidden = false
            applyPairImages(leading: leadingImage, trailing: trailingImage)
            if leadingImage == nil && trailingImage == nil {
                activityIndicator.startAnimating()
            } else {
                activityIndicator.stopAnimating()
            }
        }

        setNeedsLayout()
        layoutIfNeeded()
        return token
    }

    var pages: [Int] { slot.pageIndices }

    var showsError: Bool { !errorLabel.isHidden }

    /// Pages of the cell's slot that have no image yet.
    var pagesWithoutImage: [Int] {
        pages.filter { image(forPage: $0) == nil }
    }

    /// The image the cell holds for a page, which can outlive the one in the cache.
    func image(forPage pageIndex: Int) -> UIImage? {
        imageView(forPage: pageIndex)?.image
    }

    private func imageView(forPage pageIndex: Int) -> UIImageView? {
        switch slot {
        case let .single(page):
            return page == pageIndex ? leftImageView : nil
        case let .pair(leading, trailing):
            if pageIndex == leading {
                return readingDirection == .rtl ? rightImageView : leftImageView
            }
            if pageIndex == trailing {
                return readingDirection == .rtl ? leftImageView : rightImageView
            }
            return nil
        }
    }

    /// Puts the same page at another resolution in place of the image shown. The layout and the zoom stay
    /// as they are, so nothing moves under the reader.
    func replaceImage(_ image: UIImage, forPage pageIndex: Int) {
        guard let imageView = imageView(forPage: pageIndex), imageView.image != nil else { return }
        imageView.image = image
    }

    /// Applies an asynchronously decoded image if `expectedToken` still matches the cell.
    public func applyImage(_ image: UIImage, forPage pageIndex: Int, expectedToken: UUID) {
        guard configurationToken == expectedToken else { return }
        errorLabel.isHidden = true
        activityIndicator.stopAnimating()

        switch slot {
        case let .single(page):
            guard page == pageIndex else { return }
            leftImageView.image = image

        case let .pair(leading, trailing):
            if pageIndex == leading {
                if readingDirection == .rtl {
                    rightImageView.image = image
                } else {
                    leftImageView.image = image
                }
            } else if pageIndex == trailing {
                if readingDirection == .rtl {
                    leftImageView.image = image
                } else {
                    rightImageView.image = image
                }
            }
        }

        setNeedsLayout()
        layoutIfNeeded()
    }

    /// Shows a non-intrusive error message inside the cell when loading fails.
    public func showError(_ message: String, expectedToken: UUID) {
        guard configurationToken == expectedToken else { return }
        activityIndicator.stopAnimating()
        if leftImageView.image == nil && rightImageView.image == nil {
            errorLabel.text = message
            errorLabel.isHidden = false
        }
    }

    /// Resets any active pinch or double-tap zoom back to 1.0x.
    public func resetZoom(animated: Bool) {
        if scrollView.zoomScale != 1.0 {
            scrollView.setZoomScale(1.0, animated: animated)
        }
        scrollView.contentOffset = .zero
    }

    private func applyPairImages(leading: UIImage?, trailing: UIImage?) {
        switch readingDirection {
        case .rtl:
            // In RTL manga spreads, the leading (earlier) page is on the right
            // and the trailing (next) page is on the left.
            rightImageView.image = leading
            leftImageView.image = trailing
        case .ltr:
            leftImageView.image = leading
            rightImageView.image = trailing
        }
    }

    private func layoutImageViews() {
        let size = contentContainerView.bounds.size
        guard size.width > 0, size.height > 0 else { return }

        switch slot {
        case .single:
            leftImageView.frame = CGRect(origin: .zero, size: size)
            rightImageView.frame = .zero

        case .pair:
            let halfWidth = size.width / 2.0
            let halfSize = CGSize(width: halfWidth, height: size.height)

            if let leftImage = leftImageView.image {
                let fitted = aspectFitSize(for: leftImage.size, inside: halfSize)
                leftImageView.frame = CGRect(
                    x: halfWidth - fitted.width,
                    y: (size.height - fitted.height) / 2.0,
                    width: fitted.width,
                    height: fitted.height
                )
            } else {
                leftImageView.frame = CGRect(x: 0, y: 0, width: halfWidth, height: size.height)
            }

            if let rightImage = rightImageView.image {
                let fitted = aspectFitSize(for: rightImage.size, inside: halfSize)
                rightImageView.frame = CGRect(
                    x: halfWidth,
                    y: (size.height - fitted.height) / 2.0,
                    width: fitted.width,
                    height: fitted.height
                )
            } else {
                rightImageView.frame = CGRect(x: halfWidth, y: 0, width: halfWidth, height: size.height)
            }
        }
    }

    private func aspectFitSize(for imageSize: CGSize, inside boundingSize: CGSize) -> CGSize {
        guard imageSize.width > 0, imageSize.height > 0,
              boundingSize.width > 0, boundingSize.height > 0
        else {
            return boundingSize
        }
        let scale = min(boundingSize.width / imageSize.width, boundingSize.height / imageSize.height)
        return CGSize(width: imageSize.width * scale, height: imageSize.height * scale)
    }

    private func centerContentContainer() {
        let boundsSize = scrollView.bounds.size
        let contentSize = scrollView.contentSize
        let offsetX = max((boundsSize.width - contentSize.width) * 0.5, 0)
        let offsetY = max((boundsSize.height - contentSize.height) * 0.5, 0)
        contentContainerView.center = CGPoint(
            x: contentSize.width * 0.5 + offsetX,
            y: contentSize.height * 0.5 + offsetY
        )
    }

    // MARK: - Gestures

    @objc private func handleDoubleTap(_ recognizer: UITapGestureRecognizer) {
        pendingCenterTapTask?.cancel()
        pendingCenterTapTask = nil
        if scrollView.zoomScale > scrollView.minimumZoomScale + 0.01 {
            scrollView.setZoomScale(scrollView.minimumZoomScale, animated: true)
        } else {
            let targetScale: CGFloat = 2.5
            let tapPoint = recognizer.location(in: contentContainerView)
            let rect = zoomRect(forScale: targetScale, center: tapPoint)
            scrollView.zoom(to: rect, animated: true)
        }
    }

    @objc private func handleSingleTap(_ recognizer: UITapGestureRecognizer) {
        let width = max(bounds.width, 1)
        let location = recognizer.location(in: self)
        let normalizedX = min(max(location.x / width, 0), 1)
        let isZoomedIn = scrollView.zoomScale > scrollView.minimumZoomScale + 0.01

        if !ReaderTapZone.shouldAcceptDoubleTap(normalizedX: Double(normalizedX), isZoomedIn: isZoomedIn) {
            pendingCenterTapTask?.cancel()
            pendingCenterTapTask = nil
            onSingleTap?(normalizedX)
            onSingleTapPoint?(normalizedX, location)
            return
        }

        // Use a short debounce instead of UIKit's ~350 ms require(toFail:) so center taps
        // toggle the HUD quickly while double-tap zoom still cancels it cleanly.
        pendingCenterTapTask?.cancel()
        pendingCenterTapTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(ReaderTapZone.centerTapDebounceMilliseconds))
            guard !Task.isCancelled, let self else { return }
            self.pendingCenterTapTask = nil
            self.onSingleTap?(normalizedX)
            self.onSingleTapPoint?(normalizedX, location)
        }
    }

    private func zoomRect(forScale scale: CGFloat, center: CGPoint) -> CGRect {
        let width = scrollView.bounds.width / scale
        let height = scrollView.bounds.height / scale
        return CGRect(
            x: center.x - width / 2.0,
            y: center.y - height / 2.0,
            width: width,
            height: height
        )
    }

    // MARK: - UIGestureRecognizerDelegate

    public func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldReceive touch: UITouch
    ) -> Bool {
        if gestureRecognizer === doubleTapGesture {
            let isZoomedIn = scrollView.zoomScale > scrollView.minimumZoomScale + 0.01
            let width = max(bounds.width, 1)
            let normalizedX = Double(min(max(touch.location(in: self).x / width, 0), 1))
            return ReaderTapZone.shouldAcceptDoubleTap(normalizedX: normalizedX, isZoomedIn: isZoomedIn)
        }
        return true
    }

    public func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRequireFailureOf otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        false
    }

    // MARK: - UIScrollViewDelegate

    public func viewForZooming(in scrollView: UIScrollView) -> UIView? {
        contentContainerView
    }

    public func scrollViewDidZoom(_ scrollView: UIScrollView) {
        centerContentContainer()
    }
}
#endif
