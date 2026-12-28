import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// The system Paste button, which reads the clipboard without a permission prompt. SwiftUI's
/// `PasteButton` always paints the accent color; this one blends into the bar's glass.
struct PasteControl: UIViewRepresentable {
    /// As big as the bar's glass circle, so that a tap anywhere on it counts: only the system
    /// control itself can paste, not the glass around it.
    static let size: CGFloat = 48
    /// What the bar adds on each side of an item. Taken back, or the circle becomes a pill.
    static let barPadding: CGFloat = 5

    let types: [UTType]
    let onPaste: ([NSItemProvider]) -> Void

    func makeUIView(context: Context) -> PasteTargetView {
        PasteTargetView(types: types)
    }

    func updateUIView(_ view: PasteTargetView, context: Context) {
        view.onPaste = onPaste
        view.show(dark: context.environment.colorScheme == .dark)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: PasteTargetView, context: Context) -> CGSize? {
        CGSize(width: Self.size, height: Self.size)
    }
}

/// Holds the control and receives what it pastes.
final class PasteTargetView: UIView {
    var onPaste: ([NSItemProvider]) -> Void = { _ in }
    private var control: UIPasteControl?
    private var isDark: Bool?

    init(types: [UTType]) {
        super.init(frame: .zero)
        pasteConfiguration = UIPasteConfiguration(acceptableTypeIdentifiers: types.map(\.identifier))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    /// The control never updates its colors, so a theme change needs a new one.
    func show(dark: Bool) {
        guard dark != isDark else { return }
        isDark = dark
        control?.removeFromSuperview()
        let traits = UITraitCollection(userInterfaceStyle: dark ? .dark : .light)
        let look = UIPasteControl.Configuration()
        look.displayMode = .iconOnly
        look.cornerStyle = .capsule
        // Has to be opaque: iOS draws a clear background as black, so that the button stays legible.
        look.baseBackgroundColor = (dark ? UIColor.secondarySystemBackground : .systemBackground)
            .resolvedColor(with: traits)
        look.baseForegroundColor = UIColor.label.resolvedColor(with: traits)
        let new = UIPasteControl(configuration: look)
        new.target = self
        new.frame = bounds
        new.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        addSubview(new)
        control = new
    }

    override func paste(itemProviders: [NSItemProvider]) {
        onPaste(itemProviders)
    }
}
