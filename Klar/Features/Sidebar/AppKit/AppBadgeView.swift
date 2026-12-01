import AppKit

/// A tab's badge (`BrowserTab.appBadge`): its count in a red capsule, as
/// the Dock shows an app's, or a red dot. On a tab's row and a pinned
/// site's tile.
final class AppBadgeView: NSView {
    static let height: CGFloat = 16
    private static let dotSize: CGFloat = 8
    private static let horizontalPadding: CGFloat = 5

    private let label = NSTextField(labelWithString: "")

    var badge: AppBadge? {
        didSet {
            guard badge != oldValue else { return }
            update()
        }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.systemRed.cgColor
        layer?.actions = ["backgroundColor": NSNull(), "cornerRadius": NSNull()]

        label.font = .monospacedDigitSystemFont(ofSize: 10, weight: .semibold)
        label.textColor = .white
        label.alignment = .center
        label.drawsBackground = false
        label.isBordered = false
        label.cell?.usesSingleLineMode = true
        addSubview(label)

        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        update()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var intrinsicContentSize: NSSize {
        guard let text = badge?.text else {
            return NSSize(width: Self.dotSize, height: Self.dotSize)
        }
        let width = ceil((text as NSString).size(withAttributes: [.font: label.font as Any]).width)
        return NSSize(width: max(Self.height, width + Self.horizontalPadding * 2), height: Self.height)
    }

    override func layout() {
        super.layout()
        layer?.cornerRadius = bounds.height / 2
        let labelHeight = label.intrinsicContentSize.height
        label.frame = CGRect(x: 0, y: ((bounds.height - labelHeight) / 2).rounded(),
                             width: bounds.width, height: labelHeight)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = NSColor.systemRed.cgColor
        }
    }

    // Clicks go to the row or tile under it
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    private func update() {
        label.stringValue = badge?.text ?? ""
        label.isHidden = badge?.text == nil
        setAccessibilityLabel(badge?.accessibilityLabel)
        invalidateIntrinsicContentSize()
        needsLayout = true
    }
}
