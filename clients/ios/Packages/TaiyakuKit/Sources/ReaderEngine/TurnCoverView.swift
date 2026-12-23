#if canImport(UIKit)
import CoreModels
import UIKit

/// The pages last shown, kept over the reader while the ones turned to are still loading.
///
/// Touches go through it, so the reader can turn on without waiting.
@MainActor
final class TurnCoverView: UIView {
    /// How long a turn may take before the cover says that something is loading.
    private static let spinnerDelay: TimeInterval = 0.5

    /// Shows the pages, for the reader to ask which they are and how they are drawn.
    let pagesView: MangaPageCell
    /// Whose pages they are in Compare Editions. The cells under the cover can be filled from others while it is up.
    let comparedEditions: MangaReaderViewController.ComparedEditions?
    private let spinner = UIActivityIndicatorView(style: .medium)
    /// Dark, since most pages are white and so is the spinner.
    private let spinnerBackground = UIView()

    init(
        frame: CGRect,
        contents: MangaPageCell.Contents,
        comparedEditions: MangaReaderViewController.ComparedEditions?
    ) {
        pagesView = MangaPageCell(frame: CGRect(origin: .zero, size: frame.size))
        self.comparedEditions = comparedEditions
        super.init(frame: frame)
        isUserInteractionEnabled = false
        accessibilityElementsHidden = true

        pagesView.show(contents)
        addSubview(pagesView)

        spinnerBackground.backgroundColor = UIColor.black.withAlphaComponent(0.6)
        spinnerBackground.layer.cornerRadius = 12
        spinnerBackground.frame = CGRect(x: 0, y: 0, width: 56, height: 56)
        spinnerBackground.center = CGPoint(x: bounds.midX, y: bounds.midY)
        spinner.color = .white
        spinner.center = CGPoint(x: spinnerBackground.bounds.midX, y: spinnerBackground.bounds.midY)
        spinner.startAnimating()
        spinnerBackground.addSubview(spinner)
        addSubview(spinnerBackground)

        spinnerBackground.alpha = 0
        UIView.animate(withDuration: 0.2, delay: Self.spinnerDelay) {
            self.spinnerBackground.alpha = 1
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    var pages: [Int] { pagesView.pages }
}
#endif
