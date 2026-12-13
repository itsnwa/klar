import Foundation
import AppKit
import Combine
import WebKit

/// Custom NSView container that uses frame-based layout instead of autolayout
/// to avoid conflicts with WKWebView's web inspector when docked
final class WebViewContainerView: NSView {
  private let webView: WKWebView

  /// Each tab's container, by its web view, for while that's out of the window.
  private static let containers = NSMapTable<WKWebView, WebViewContainerView>.weakToWeakObjects()

  /// The container a tab's web view belongs in, whether or not it's in it.
  static func container(of webView: WKWebView) -> WebViewContainerView? {
    containers.object(forKey: webView)
  }

  init(webView: WKWebView) {
    self.webView = webView
    super.init(frame: .zero)
    Self.containers.setObject(self, forKey: webView)
    setupWebView()
  }

  private(set) var isActive = false
  private var keepsWebViewInWindow = false
  /// The view this background tab's web view is lent to — the Now Playing
  /// preview, which shows its video live. It stays there until it's given
  /// back or the tab is shown.
  private weak var borrower: NSView?

  /// The tabs on screen, in every window: the active one, or the panes of
  /// its split view. Once others are shown in a window, its shown ones stay
  /// there until those have drawn.
  private static let shown = NSHashTable<WebViewContainerView>.weakObjects()
  /// The tabs taking the place of those in `shown`, until they've drawn.
  private static let incoming = NSHashTable<WebViewContainerView>.weakObjects()
  /// Tells a reveal apart from the ones of earlier times this tab was shown.
  private var showCount = 0

  /// Shows the tab (on screen: the active tab, or a pane of its split view)
  /// or hides it. A hidden tab's web view leaves the window unless
  /// `keepsWebViewInWindow`: in a window, even hidden, WebKit keeps the
  /// page's rendered layers ready to show (about 20 MB a tab at 1200×800);
  /// out of it, the system may reclaim them.
  func setActive(_ isActive: Bool, keepsWebViewInWindow: Bool) {
    let wasActive = self.isActive
    self.isActive = isActive
    self.keepsWebViewInWindow = keepsWebViewInWindow
    if isActive {
      borrower = nil
    }
    if borrower == nil, isActive || keepsWebViewInWindow {
      addWebViewIfNeeded()
    }
    if isActive {
      if !wasActive {
        show()
      }
    } else if Self.shown.contains(self) || Self.incoming.contains(self) {
      // A tab on screen stays until those taking its place have drawn.
      if Self.incoming.contains(self) {
        Self.incoming.remove(self)
        hide()
      }
      Self.hideShownUnlessReplaced(in: window)
    } else {
      hide()
    }
  }

  /// A web view coming back to the window may have lost its rendered layers
  /// (see setActive), and until WebKit draws it again it's blank: white,
  /// even in dark mode, for as long as the main thread is busy switching
  /// (a space's sidebar, say). So it joins the window transparent, and the
  /// tabs on screen stay there until it has drawn: those it replaces, or
  /// the panes it joins.
  private func show() {
    isHidden = false
    guard let window, Self.shown.allObjects.contains(where: { $0 !== self && $0.window === window }) else {
      reveal()
      return
    }
    alphaValue = 0
    Self.incoming.add(self)
    showCount += 1
    let showCount = showCount
    let revealIfStillShowing: @MainActor () -> Void = { [weak self] in
      guard let self, self.isActive, self.showCount == showCount, self.alphaValue == 0 else { return }
      self.reveal()
    }
    guard webView.doAfterNextPresentationUpdate(revealIfStillShowing) else {
      reveal()
      return
    }
    // In case WebKit has nothing to draw for it.
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: revealIfStillShowing)
  }

  private func reveal() {
    alphaValue = 1
    Self.shown.add(self)
    Self.incoming.remove(self)
    Self.hideReplacedOnceDrawn(in: window)
  }

  private func hide() {
    isHidden = true
    alphaValue = 0
    if borrower == nil, !isActive, !keepsWebViewInWindow, webView.superview === self {
      webView.removeFromSuperview()
    }
  }

  private var linkHoverInteractionEnabled = false
  private var linkAddressBubble: LinkAddressBubble?
  private var linkHoverTrackingArea: NSTrackingArea?
  private var linkHoverObservers = Set<AnyCancellable>()

  func setLinkHoverInteractionEnabled(_ enabled: Bool) {
    linkHoverInteractionEnabled = enabled
    if !enabled {
      clearHoveredLink()
    }
  }

  func showHoveredLink(_ address: String?) {
    guard let address, !address.isEmpty, linkHoverInteractionEnabled,
          !isHidden, alphaValue > 0, webView.superview === self,
          let window, window.isKeyWindow,
          visibleRect.contains(convert(window.mouseLocationOutsideOfEventStream, from: nil)) else {
      clearHoveredLink()
      return
    }

    if let bubble = linkAddressBubble {
      bubble.show(address, in: bounds)
      return
    }

    let bubble = LinkAddressBubble()
    bubble.show(address, in: bounds)
    addSubview(bubble, positioned: .above, relativeTo: webView)
    linkAddressBubble = bubble

    // WebKit also reports non-link elements. Track exits from the pane
    // itself while a bubble is up, in case the cursor goes straight out.
    let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect, .assumeInside], owner: self)
    addTrackingArea(area)
    linkHoverTrackingArea = area

    TOMLSettingsManager.shared.$showLinkAddressesOnHover
      .dropFirst()
      .sink { [weak self] enabled in
        if !enabled { self?.clearHoveredLink() }
      }
      .store(in: &linkHoverObservers)
    NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)
      .sink { [weak self] notification in
        guard let self, let window = notification.object as? NSWindow, window === self.window else { return }
        self.clearHoveredLink()
      }
      .store(in: &linkHoverObservers)
  }

  func clearHoveredLink() {
    guard let linkAddressBubble, let linkHoverTrackingArea else { return }
    linkAddressBubble.removeFromSuperview()
    self.linkAddressBubble = nil
    removeTrackingArea(linkHoverTrackingArea)
    self.linkHoverTrackingArea = nil
    linkHoverObservers.removeAll()
  }

  override func mouseExited(with event: NSEvent) {
    if let linkHoverTrackingArea, event.trackingArea === linkHoverTrackingArea {
      clearHoveredLink()
    } else {
      super.mouseExited(with: event)
    }
  }

  override func viewWillMove(toWindow newWindow: NSWindow?) {
    if newWindow !== window {
      clearHoveredLink()
    }
    super.viewWillMove(toWindow: newWindow)
  }

  /// Once every tab coming on screen in a window has drawn, the ones they
  /// replace there go.
  private static func hideReplacedOnceDrawn(in window: NSWindow?) {
    guard !incoming.allObjects.contains(where: { $0.window === window }) else { return }
    for container in shown.allObjects where !container.isActive && container.window === window {
      shown.remove(container)
      container.hide()
    }
  }

  /// No tab took a shown one's place (a space with none open), or the one
  /// taking it went too: the shown ones go once SwiftUI has updated the
  /// other tabs too.
  private static func hideShownUnlessReplaced(in window: NSWindow?) {
    DispatchQueue.main.async { [weak window] in
      hideReplacedOnceDrawn(in: window)
    }
  }

  /// Lends this background tab's web view to `host`, which adds it as its
  /// subview. The web view keeps its size, so the page doesn't lay out
  /// again. Nil for the active tab.
  func lendWebView(to host: NSView) -> WKWebView? {
    guard !isActive, webView.fullscreenState == .notInFullscreen else { return nil }
    // Still on screen for the tabs taking its place: those show now.
    if Self.shown.contains(self) {
      Self.incoming.allObjects.filter { $0.window === window }.forEach { $0.reveal() }
    }
    borrower = host
    return webView
  }

  /// Takes the web view back from `host` (from whoever has it, if nil), and
  /// puts it where `setActive` last left it.
  func reclaimWebView(from host: NSView? = nil) {
    guard let borrower, host == nil || borrower === host else { return }
    self.borrower = nil
    if webView.superview === borrower {
      webView.removeFromSuperview()
    }
    if isActive || keepsWebViewInWindow {
      addWebViewIfNeeded()
    }
  }

  /// A pane of the split view on screen: its handle and close button, over
  /// the top of the page
  private var paneControls: SplitPaneControlsView?

  /// Shows the pane controls for the tab, or none (nil)
  func setPaneControls(tabID: UUID?, tabManager: TabManager) {
    guard let tabID else {
      paneControls?.removeFromSuperview()
      paneControls = nil
      return
    }
    let controls = paneControls ?? SplitPaneControlsView()
    if paneControls == nil {
      // Above the web view, which is added below everything
      addSubview(controls)
      paneControls = controls
    }
    controls.tabID = tabID
    controls.tabManager = tabManager
    controls.placeAtTop(of: self)
  }

  /// Rounded as a pane of a split view, which the content area's shape
  /// doesn't clip on its own; square (0) otherwise
  func setCornerRadius(_ radius: CGFloat) {
    guard let layer, layer.cornerRadius != radius else { return }
    layer.cornerRadius = radius
    layer.cornerCurve = .continuous
    layer.masksToBounds = radius > 0
  }

  private func addWebViewIfNeeded() {
    // WebKit hosts the web view in its fullscreen window and returns it
    // to the placeholder in this container when fullscreen ends.
    guard webView.superview !== self, webView.fullscreenState == .notInFullscreen else { return }
    // Laid out for the tab's current size in one step, as on unhiding.
    sizeBeforeHiding = nil
    webView.frame = bounds
    addSubview(webView, positioned: .below, relativeTo: nil)
  }
  
  required init?(coder: NSCoder) {
    fatalError("init(coder:) has not been implemented")
  }
  
  private func setupWebView() {
    // Enable layer-backed rendering for smooth resizing performance
    wantsLayer = true
    autoresizesSubviews = true
    
    // Optimize layer redraw policy for better resize performance
    layerContentsRedrawPolicy = .onSetNeedsDisplay
    
    // Disable autolayout for the WebView to avoid conflicts with inspector
    webView.translatesAutoresizingMaskIntoConstraints = true
    
    // Configure autoresizing mask to fill the container - let AppKit handle the layout
    webView.autoresizingMask = [.width, .height]
    
    addWebViewIfNeeded()
  }
  
  
  override func viewDidMoveToSuperview() {
    super.viewDidMoveToSuperview()
    
    // Ensure layer configuration is applied after view hierarchy is established
    if superview != nil && wantsLayer {
      layerContentsRedrawPolicy = .onSetNeedsDisplay
    }
  }
  
  /// The size the subviews were last laid out for, while this (background)
  /// tab is hidden. Resizing a hidden web view makes its page lay out again
  /// for nothing — on every window resize, and on every frame of the
  /// sidebar sliding in or out — so it catches up in one step when shown.
  private var sizeBeforeHiding: NSSize?

  override func resizeSubviews(withOldSize oldSize: NSSize) {
    paneControls?.placeAtTop(of: self)
    linkAddressBubble?.place(in: bounds)
    // A background tab's web view, out of the window, gets the tab's size
    // once, so a page opened in the background loads for it. After that it
    // catches up when it's added back.
    if webView.superview !== self {
      if webView.frame.isEmpty {
        webView.frame = bounds
      }
      return
    }
    // The first real layout (from zero) always goes through.
    if isHidden, oldSize.width > 0, oldSize.height > 0 {
      if sizeBeforeHiding == nil {
        sizeBeforeHiding = oldSize
      }
      return
    }
    // Let autoresizing mask handle the frame updates automatically
    super.resizeSubviews(withOldSize: oldSize)
  }

  override func viewDidUnhide() {
    super.viewDidUnhide()
    guard let oldSize = sizeBeforeHiding else { return }
    sizeBeforeHiding = nil
    if oldSize != bounds.size {
      // Autoresizing applies the whole change at once (and a docked
      // inspector re-lays itself out from the web view's new frame).
      super.resizeSubviews(withOldSize: oldSize)
    }
  }

  override var acceptsFirstResponder: Bool {
    return false // Let the WebView handle first responder
  }
  
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
    return webView.acceptsFirstMouse(for: event)
  }
  
  override func hitTest(_ point: NSPoint) -> NSView? {
    // Use normal hit testing - no overlay interception
    return super.hitTest(point)
  }
  
  override func mouseDown(with event: NSEvent) {
    super.mouseDown(with: event)
  }
  
  override func mouseDragged(with event: NSEvent) {
    super.mouseDragged(with: event)
  }
  
  override func mouseUp(with event: NSEvent) {
    super.mouseUp(with: event)
  }
  
}

private final class LinkAddressBubble: NSVisualEffectView {
  private let addressField = NSTextField(labelWithString: "")

  init() {
    super.init(frame: .zero)
    material = .popover
    blendingMode = .withinWindow
    state = .active
    wantsLayer = true
    layer?.cornerRadius = 6
    layer?.masksToBounds = true

    addressField.font = .systemFont(ofSize: 11)
    addressField.maximumNumberOfLines = 1
    addressField.lineBreakMode = .byTruncatingMiddle
    addressField.cell?.usesSingleLineMode = true
    addSubview(addressField)
  }

  required init?(coder: NSCoder) {
    fatalError("init(coder:) has not been implemented")
  }

  func show(_ address: String, in paneBounds: NSRect) {
    guard addressField.stringValue != address else { return }
    addressField.stringValue = address
    place(in: paneBounds)
  }

  func place(in paneBounds: NSRect) {
    let margin: CGFloat = 8
    let horizontalPadding: CGFloat = 7
    let textSize = addressField.intrinsicContentSize
    let width = max(0, min(ceil(textSize.width) + 2 * horizontalPadding, paneBounds.width - 2 * margin))
    let height: CGFloat = 22
    frame = NSRect(x: paneBounds.minX + margin, y: paneBounds.minY + margin, width: width, height: height)
    addressField.frame = NSRect(
      x: horizontalPadding, y: floor((height - textSize.height) / 2),
      width: max(0, width - 2 * horizontalPadding), height: textSize.height
    )
  }

  override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

extension WKWebView {
  /// The window for this page's sheets and popups. A background tab's web
  /// view is out of the window (WebViewContainerView.setActive), so for it
  /// that's the window the tab is in.
  var presentationWindow: NSWindow? {
    window ?? WebViewContainerView.container(of: self)?.window
  }

  /// Whether this is a private tab's page (or a popup of one): they share a
  /// data store that keeps nothing.
  var isPrivateBrowsing: Bool {
    !configuration.websiteDataStore.isPersistent
  }

  /// Runs `body` once the page's next drawing is on screen. Private
  /// (`_doAfterNextPresentationUpdate:`); false, without running it, if
  /// it's not there.
  func doAfterNextPresentationUpdate(_ body: @escaping () -> Void) -> Bool {
    let selector = NSSelectorFromString("_doAfterNextPresentationUpdate:")
    // A block argument, which perform(_:with:) doesn't pass as one: call
    // the method's implementation as a C function. WebKit keeps the block
    // until then, so it's escaping (a non-escaping one traps once it has).
    typealias DoAfterIMP = @convention(c) (NSObject, Selector, @escaping @convention(block) () -> Void) -> Void
    guard responds(to: selector), let implementation = method(for: selector) else { return false }
    let doAfter = unsafeBitCast(implementation, to: DoAfterIMP.self)
    doAfter(self, selector, body)
    return true
  }
}
