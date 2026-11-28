import AppKit

/// Where a page's video waits as it goes into Picture in Picture. WebKit
/// adds the video's view (its private `WebVideoViewContainer`) to the page's
/// window's content view, at the video's place in window coordinates, for
/// the system's Picture in Picture to take it from there. A browser window's
/// content view is SwiftUI's hosting view, which logs any subview it didn't
/// add itself as a runtime issue ("Adding 'WebVideoViewContainer' as a
/// subview of NSHostingController.view is not supported…"), and is flipped,
/// so it read the video's place upside down. The container goes into the
/// window's `BrowserWindowLayoutView` instead: plain AppKit, unflipped and
/// filling the window, so window coordinates are its own.
enum PictureInPictureContainer {
    private static let containerClass: AnyClass? = NSClassFromString("WebVideoViewContainer")
    /// The content view classes given their own `addSubview`, once each
    private static var reroutedClasses: Set<ObjectIdentifier> = []

    /// Gives the browser window's content view class an `addSubview(_:)` and
    /// `addSubview(_:positioned:relativeTo:)` of its own, which put WebKit's
    /// container in the window's layout view and everything else where it's
    /// asked to go. Every browser window's content view is of that class.
    static func reroute(contentViewOf window: NSWindow) {
        guard let containerClass, let contentView = window.contentView,
              var hostClass = object_getClass(contentView) else { return }
        // Its own class, not one key-value observing made for it
        while NSStringFromClass(hostClass).hasPrefix("NSKVONotifying_"),
              let superclass = class_getSuperclass(hostClass) {
            hostClass = superclass
        }
        guard reroutedClasses.insert(ObjectIdentifier(hostClass)).inserted else { return }

        /// The window's layout view, for WebKit's container
        func layoutView(for subview: NSView, in host: NSView) -> NSView? {
            guard subview.isKind(of: containerClass),
                  let layoutView = BrowserWindowSession.session(for: host.window)?.layoutView,
                  layoutView.window === host.window else { return nil }
            return layoutView
        }

        // Each calls the implementation the class inherits for everything else
        let addSubview = #selector(NSView.addSubview(_:))
        if let method = class_getInstanceMethod(hostClass, addSubview) {
            typealias AddSubview = @convention(c) (NSView, Selector, NSView) -> Void
            let inherited = unsafeBitCast(method_getImplementation(method), to: AddSubview.self)
            let implementation: @convention(block) (NSView, NSView) -> Void = { host, subview in
                if let layoutView = layoutView(for: subview, in: host) {
                    layoutView.addSubview(subview)
                } else {
                    inherited(host, addSubview, subview)
                }
            }
            // Not to a class with one of its own already, which this would replace
            class_addMethod(hostClass, addSubview, imp_implementationWithBlock(implementation), method_getTypeEncoding(method))
        }

        let addSubviewPositioned = #selector(NSView.addSubview(_:positioned:relativeTo:))
        if let method = class_getInstanceMethod(hostClass, addSubviewPositioned) {
            typealias AddSubview = @convention(c) (NSView, Selector, NSView, NSWindow.OrderingMode, NSView?) -> Void
            let inherited = unsafeBitCast(method_getImplementation(method), to: AddSubview.self)
            let implementation: @convention(block) (NSView, NSView, NSWindow.OrderingMode, NSView?) -> Void = { host, subview, place, otherView in
                if let layoutView = layoutView(for: subview, in: host) {
                    // WebKit asks for it above everything
                    layoutView.addSubview(subview, positioned: place, relativeTo: nil)
                } else {
                    inherited(host, addSubviewPositioned, subview, place, otherView)
                }
            }
            class_addMethod(hostClass, addSubviewPositioned, imp_implementationWithBlock(implementation), method_getTypeEncoding(method))
        }
    }
}
