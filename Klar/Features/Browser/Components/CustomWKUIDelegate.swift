import Foundation
import WebKit
import AppKit
import CoreLocation
import os

// Custom WKUIDelegate that handles JavaScript dialogs and essential methods
class CustomWKUIDelegate: NSObject, WKUIDelegate {
    
    // Store popup WebViews to manage their lifecycle
    private var popupWebViews: [WKWebView] = []
    /// Open popup windows (nothing else keeps them alive) and their
    /// will-close observers, dropped together when the window closes.
    private var popupWindows: [NSWindow] = []
    private var popupWindowObservers: [ObjectIdentifier: NSObjectProtocol] = [:]

    /// Whether popup windows this page opened are still on screen; they
    /// close with this delegate.
    var hasOpenPopups: Bool {
        !popupWindows.isEmpty
    }

    // Store the tab ID for parent tab tracking when creating new tabs
    private let tabId: UUID
    /// Whether the tab is private: its errors then stay out of the log.
    private let isPrivate: Bool
    
    // Note: Location manager removed - geolocation now handled by per-tab JavaScript bridge
    
    init(tabId: UUID, isPrivate: Bool) {
        self.tabId = tabId
        self.isPrivate = isPrivate
        super.init()
        setupNotificationObservers()
    }
    
    private func setupNotificationObservers() {
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleCustomContextAction(_:)),
            name: NSNotification.Name("HandleCustomContextAction"),
            object: nil
        )
        if isPrivate {
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(privateTabsLockDidChange(_:)),
                name: .privateTabsLockDidChange,
                object: nil
            )
        }
    }

    /// A private tab's while the private tabs are locked (PrivateTabLock): its popups are hidden, and what its
    /// page asks to show (alerts, printing) isn't.
    private var isLocked: Bool {
        isPrivate && PrivateTabLock.shared.isLocked
    }

    /// Hides the page's popup windows while the private tabs are locked, and brings them back once unlocked.
    @objc private func privateTabsLockDidChange(_ notification: Notification) {
        for window in popupWindows {
            if isLocked {
                window.orderOut(nil)
            } else {
                window.orderFront(nil)
            }
        }
    }
    
    @objc private func handleCustomContextAction(_ notification: Notification) {
        // Every tab's delegate hears this notification. Only the delegate of
        // the web view the menu was opened in may act on it — otherwise each
        // open tab downloaded the image, or showed its own save panel/toast.
        guard let sourceWebView = notification.userInfo?["webView"] as? WKWebView,
              sourceWebView.uiDelegate === self else { return }
        guard let userInfo = notification.userInfo,
              let action = userInfo["action"] as? ContextualMenuAction,
              let urlString = userInfo["url"] as? String,
              let url = URL(string: urlString) else {
            logError(.webView, "Invalid custom context action notification", isPrivate: isPrivate)
            return
        }
        
        logDebug(.webView, "🔍 Handling direct custom action: \(action) for URL: \(urlString)")
        
        switch action {
        case .copyLinkAddress, .copyImageAddress:
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(urlString, forType: .string)
            
            NotificationCenter.default.post(
                name: NSNotification.Name("ShowToast"),
                object: nil,
                userInfo: [
                    "message": action == .copyLinkAddress ? "Copied link address" : "Copied image address",
                    "type": "info",
                    "icon": "doc.on.clipboard",
                    "tabId": tabId.uuidString
                ]
            )
            
        case .downloadLinkedFileAs:
            showSavePanel(for: url, type: .linkedFile, in: sourceWebView)
            
        case .saveImageToDownloads:
            startDownload(from: url, in: sourceWebView)
            
        case .saveImageAs:
            showSavePanel(for: url, type: .image, in: sourceWebView)
            
        case .openLinkInNewTab, .openImageInNewTab:
            // These should be handled by createWebViewWith, but include for completeness
            NotificationCenter.default.post(
                name: NSNotification.Name("CreateNewTab"),
                object: nil,
                userInfo: ["url": urlString, "isExternalURL": false, "parentTabId": tabId.uuidString, "activate": false]
            )
        }
    }
    
    /// The tab's own page, not a popup window it opened (they share this
    /// delegate): only its dialogs go to a program controlling the tab.
    private func isOwnPage(_ webView: WKWebView) -> Bool {
        TabWebViewCoordinator.coordinator(for: tabId)?.webView === webView
    }

    // MARK: - JavaScript Dialog Handling
    // In a tab a program controls (the `klar` command), the dialog waits for
    // it instead of the person (CommandLineDialogs), and goes to the person
    // if control ends first.
    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor () -> Void) {
        // A locked private tab's page shows nothing: dismissed unseen
        guard !isLocked else {
            completionHandler()
            return
        }
        if isOwnPage(webView), CommandLineDialogs.shared.intercept(
            tabID: tabId, kind: .alert, message: message, frame: frame,
            reply: { _ in completionHandler() },
            showToPerson: { [weak self, weak webView] in
                guard let self, let webView else { return completionHandler() }
                self.showAlertPanel(message: message, in: webView, completionHandler: completionHandler)
            }) { return }
        DispatchQueue.main.async {
            self.showAlertPanel(message: message, in: webView, completionHandler: completionHandler)
        }
    }

    private func showAlertPanel(message: String, in webView: WKWebView, completionHandler: @escaping @MainActor () -> Void) {
        let alert = NSAlert()
        alert.messageText = "Alert"
        alert.informativeText = message
        alert.alertStyle = .informational
        alert.addButton(withTitle: "OK")

        if let window = webView.presentationWindow {
            alert.beginSheetModal(for: window) { _ in
                completionHandler()
            }
        } else {
            alert.runModal()
            completionHandler()
        }
    }
    
    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor (Bool) -> Void) {
        guard !isLocked else {
            completionHandler(false)
            return
        }
        if isOwnPage(webView), CommandLineDialogs.shared.intercept(
            tabID: tabId, kind: .confirm, message: message, frame: frame,
            reply: { reply in
                if case .accept = reply { completionHandler(true) } else { completionHandler(false) }
            },
            showToPerson: { [weak self, weak webView] in
                guard let self, let webView else { return completionHandler(false) }
                self.showConfirmPanel(message: message, in: webView, completionHandler: completionHandler)
            }) { return }
        DispatchQueue.main.async {
            self.showConfirmPanel(message: message, in: webView, completionHandler: completionHandler)
        }
    }

    private func showConfirmPanel(message: String, in webView: WKWebView, completionHandler: @escaping @MainActor (Bool) -> Void) {
        let alert = NSAlert()
        alert.messageText = "Confirm"
        alert.informativeText = message
        alert.alertStyle = .informational
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Cancel")

        if let window = webView.presentationWindow {
            alert.beginSheetModal(for: window) { response in
                completionHandler(response == .alertFirstButtonReturn)
            }
        } else {
            let response = alert.runModal()
            completionHandler(response == .alertFirstButtonReturn)
        }
    }
    
    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor (String?) -> Void) {
        guard !isLocked else {
            completionHandler(nil)
            return
        }
        if isOwnPage(webView), CommandLineDialogs.shared.intercept(
            tabID: tabId, kind: .prompt, message: prompt, defaultText: defaultText, frame: frame,
            reply: { reply in
                if case .accept(let text) = reply { completionHandler(text ?? defaultText ?? "") } else { completionHandler(nil) }
            },
            showToPerson: { [weak self, weak webView] in
                guard let self, let webView else { return completionHandler(nil) }
                self.showPromptPanel(prompt: prompt, defaultText: defaultText, in: webView, completionHandler: completionHandler)
            }) { return }
        DispatchQueue.main.async {
            self.showPromptPanel(prompt: prompt, defaultText: defaultText, in: webView, completionHandler: completionHandler)
        }
    }

    private func showPromptPanel(prompt: String, defaultText: String?, in webView: WKWebView, completionHandler: @escaping @MainActor (String?) -> Void) {
        let alert = NSAlert()
        alert.messageText = "Input Required"
        alert.informativeText = prompt
        alert.alertStyle = .informational
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Cancel")

        let textField = NSTextField(frame: NSRect(x: 0, y: 0, width: 300, height: 24))
        textField.stringValue = defaultText ?? ""
        textField.placeholderString = "Enter text..."
        alert.accessoryView = textField

        if let window = webView.presentationWindow {
            // Make the text field first responder after a brief delay
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                textField.becomeFirstResponder()
            }

            alert.beginSheetModal(for: window) { response in
                if response == .alertFirstButtonReturn {
                    completionHandler(textField.stringValue.isEmpty ? nil : textField.stringValue)
                } else {
                    completionHandler(nil)
                }
            }
        } else {
            let response = alert.runModal()
            if response == .alertFirstButtonReturn {
                completionHandler(textField.stringValue.isEmpty ? nil : textField.stringValue)
            } else {
                completionHandler(nil)
            }
        }
    }
    
    // MARK: - Media Permissions
    // The site's answer, asked for the page in the tab (SitePermissionsManager)
    func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin, initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType, decisionHandler: @escaping @MainActor (WKPermissionDecision) -> Void) {
        let permissions: [SitePermission]
        switch type {
        case .camera: permissions = [.camera]
        case .microphone: permissions = [.microphone]
        case .cameraAndMicrophone: permissions = [.camera, .microphone]
        @unknown default: permissions = [.camera, .microphone]
        }
        guard let host = webView.url?.host ?? (origin.host.isEmpty ? nil : origin.host) else {
            decisionHandler(.deny)
            return
        }
        SitePermissionsManager.shared.requestAccess(to: permissions, on: host, from: webView) { allowed in
            decisionHandler(allowed ? .grant : .deny)
        }
    }

    /// `navigator.permissions.query`: the site's answers, as above
    /// (SitePermissionsManager). Private (WKUIDelegatePrivate); without it
    /// every page heard "prompt".
    @objc(_webView:queryPermission:forOrigin:completionHandler:)
    func webView(_ webView: WKWebView, queryPermission name: String, for origin: WKSecurityOrigin, completionHandler: @escaping @MainActor (WKPermissionDecision) -> Void) {
        completionHandler(SitePermissionsManager.shared.permissionState(named: name, in: webView, origin: origin))
    }

    /// `Notification.requestPermission()`: the site's answer, as above,
    /// asking in a sheet the first time; never a private tab's
    /// (WebNotifications). Private (WKUIDelegatePrivate); WebKit asks even
    /// when the page has been allowed.
    @objc(_webView:requestNotificationPermissionForSecurityOrigin:decisionHandler:)
    func webView(_ webView: WKWebView, requestNotificationPermissionFor origin: WKSecurityOrigin, decisionHandler: @escaping @MainActor (Bool) -> Void) {
        guard let host = webView.url?.host, !host.isEmpty else {
            decisionHandler(false)
            return
        }
        WebNotifications.shared.pageAsked(from: origin, host: host)
        SitePermissionsManager.shared.requestAccess(to: [.notifications], on: host, from: webView) { allowed in
            decisionHandler(allowed)
        }
    }

    /// The page's badge (the Badging API, `navigator.setAppBadge`): on the
    /// tab's row and pinned tile (`BrowserTab.appBadge`). Not a popup's.
    /// Private (WKUIDelegatePrivate): nil is a dot, 0 none.
    @objc(_webView:updatedAppBadge:fromSecurityOrigin:)
    func webView(_ webView: WKWebView, updatedAppBadge badge: NSNumber?, fromSecurityOrigin origin: WKSecurityOrigin) {
        guard let coordinator = TabWebViewCoordinator.coordinator(for: tabId), coordinator.webView === webView else { return }
        coordinator.tab.appBadge = AppBadge(badge)
    }

    /// `client.focus()` from the page's service worker, handling a click on
    /// one of its notifications (WebNotifications): the tab comes forward.
    /// Private (WKUIDelegatePrivate); WebKit only lets a worker do it while
    /// handling a click.
    @objc(_focusWebViewFromServiceWorker:)
    func focusWebViewFromServiceWorker(_ webView: WKWebView) -> Bool {
        guard !isLocked else { return false }
        WebNotifications.shared.workerFocusedPage()
        NSApp.activate()
        show(webView)
        return true
    }

    /// Screen sharing (getDisplayMedia): the system's picker, which asks
    /// every time, so there's no answer of Klar's own to keep. Answered
    /// Screen or Window, it offers both. Not from a locked private tab,
    /// whose page can't show anything (PrivateTabLock). Private
    /// (WKUIDelegatePrivate; the decision is WKDisplayCapturePermissionDecision:
    /// deny 0, screen 1, window 2).
    @objc(_webView:requestDisplayCapturePermissionForOrigin:initiatedByFrame:withSystemAudio:decisionHandler:)
    func webView(_ webView: WKWebView, decideDisplayCaptureFor origin: WKSecurityOrigin, initiatedByFrame frame: WKFrameInfo, withSystemAudio: Bool, decisionHandler: @escaping @MainActor (Int) -> Void) {
        decisionHandler(isLocked ? 0 : 1)
    }

    // MARK: - Storage Access

    /// `document.requestStorageAccess()`: a frame from another site asks for
    /// its own cookies and website data on this page (an embedded sign-in,
    /// comments, a player). WebKit asks only in a click in the frame, once
    /// its site has been used as a site of its own, and remembers an Allow
    /// in a kept data store (a private tab's until the page is reloaded); a
    /// grant reaches that site's other frames on the page while the tab
    /// stays on the site (`StorageAccessAPIPerPageScopeEnabled`). YouTube's
    /// is allowed without asking while YouTube is signed in in the profile
    /// (`YouTubeEmbedSignIn`), else refused; the others ask in a sheet,
    /// worded as WebKit's own, which this replaces. Private
    /// (WKUIDelegatePrivate). An organization's sign-in across its domains
    /// that WebKit knows of still gets WebKit's sheet (the
    /// `forQuirkDomains:` variant, left out).
    @objc(_webView:requestStorageAccessPanelForDomain:underCurrentDomain:completionHandler:)
    func webView(_ webView: WKWebView, requestStorageAccessPanelForDomain requestingDomain: String, underCurrentDomain currentDomain: String, completionHandler: @escaping @MainActor (Bool) -> Void) {
        guard !isLocked else {
            completionHandler(false)
            return
        }
        if YouTubeEmbedSignIn.isYouTube(requestingDomain) {
            let store = webView.configuration.websiteDataStore
            Task {
                completionHandler(await YouTubeEmbedSignIn.shared.isSignedIn(in: store))
            }
            return
        }

        let alert = NSAlert()
        alert.messageText = "Do you want to allow “\(requestingDomain)” to use cookies and website data while browsing “\(currentDomain)”?"
        alert.informativeText = "This will allow “\(requestingDomain)” to track your activity."
        alert.addButton(withTitle: "Allow")
        alert.addButton(withTitle: "Don’t Allow")
        if let window = webView.presentationWindow {
            alert.beginSheetModal(for: window) { response in
                completionHandler(response == .alertFirstButtonReturn)
            }
        } else {
            completionHandler(alert.runModal() == .alertFirstButtonReturn)
        }
    }

    // MARK: - New Window/Tab Handling with OAuth Support
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        logDebug(.webView, "🔍 createWebViewWith called!")
        
        guard let url = navigationAction.request.url else {
            logError(.webView, "createWebViewWith called with no URL", isPrivate: isPrivate)
            return nil
        }
        
        let urlString = url.absoluteString
        logDebug(.webView, "🔍 createWebViewWith URL: \(urlString)")
        
        // FIRST: Check if this is a custom context menu action
        if let customWebView = webView as? CustomWKWebView,
           let customAction = customWebView.contextualMenuAction {
            
            logDebug(.webView, "🔍 Processing custom context menu action: \(customAction) for URL: \(urlString)")
            
            // Clear the contextual menu action immediately to prevent multiple processing
            customWebView.contextualMenuAction = nil
            
            switch customAction {
            case .openLinkInNewTab, .openImageInNewTab:
                logDebug(.webView, "🔍 Opening in new tab: \(urlString)")
                // In the background
                DispatchQueue.main.async {
                    NotificationCenter.default.post(
                        name: NSNotification.Name("CreateNewTab"),
                        object: nil,
                        userInfo: [
                            "url": urlString, 
                            "isExternalURL": false,
                            "parentTabId": self.tabId.uuidString,
                            "activate": false
                        ]
                    )
                }
                return nil
                
            case .copyLinkAddress, .copyImageAddress:
                logDebug(.webView, "🔍 Copying address: \(urlString)")
                DispatchQueue.main.async {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(urlString, forType: .string)
                    
                    // Show toast notification
                    NotificationCenter.default.post(
                        name: NSNotification.Name("ShowToast"),
                        object: nil,
                        userInfo: [
                            "message": customAction == .copyLinkAddress ? "Copied link address" : "Copied image address",
                            "type": "info",
                            "icon": "doc.on.clipboard",
                            "tabId": self.tabId.uuidString
                        ]
                    )
                }
                return nil
                
            case .downloadLinkedFileAs:
                logDebug(.webView, "🔍 Download linked file as: \(urlString)")
                DispatchQueue.main.async {
                    self.showSavePanel(for: url, type: .linkedFile, in: webView)
                }
                return nil
                
            case .saveImageToDownloads:
                logDebug(.webView, "🔍 Save image to Downloads: \(urlString)")
                DispatchQueue.main.async {
                    self.startDownload(from: url, in: webView)
                }
                return nil
                
            case .saveImageAs:
                logDebug(.webView, "🔍 Save image as: \(urlString)")
                DispatchQueue.main.async {
                    self.showSavePanel(for: url, type: .image, in: webView)
                }
                return nil
                

            }
        }
        
        // Handle deep links and custom URL schemes first
        if DeepLinkHandler.shared.shouldHandleAsDeepLink(urlString) {
            DeepLinkHandler.shared.handleDeepLink(urlString, from: webView)
            return nil
        }
        
        // Enhanced debugging for error page navigation
        if let currentURL = webView.url?.absoluteString {
            logDebug(.webView, "🪟 createWebViewWith called: \(currentURL) → \(urlString)")
            logDebug(.webView, "🪟 Navigation type: \(navigationAction.navigationType.rawValue)")
            logDebug(.webView, "🪟 Source frame: \(navigationAction.sourceFrame.isMainFrame ? "main" : "iframe")")
            logDebug(.webView, "🪟 Target frame: \(navigationAction.targetFrame?.isMainFrame ?? false ? "main" : "iframe/nil")")
        }
        
        // FIRST: Block tracking/advertising URLs regardless of OAuth detection
        if isTrackingOrAdvertisingURL(urlString) {
            logWarning(.webView, "🚫 BLOCKED tracking/advertising popup: \(urlString)")
            // Don't post any notifications or create any tabs for tracking URLs
            return nil
        }
        
        // Check if this is a user-initiated navigation that should open in a new tab.
        // User-initiated actions (link clicks, target="_blank" clicks) always open as tabs.
        // Script-initiated requests (navigationType == .other) are further checked below
        // against WKWindowFeatures to decide tab vs popup.
        let isUserInitiated = navigationAction.navigationType == .linkActivated
        let isUserClickFromIframe = !navigationAction.sourceFrame.isMainFrame && navigationAction.targetFrame == nil && navigationAction.navigationType != .other
        let isUserClickTargetBlank = navigationAction.sourceFrame.isMainFrame && navigationAction.targetFrame == nil && navigationAction.navigationType != .other
        let shouldOpenInNewTab = isUserInitiated || isUserClickFromIframe || isUserClickTargetBlank

        if shouldOpenInNewTab {
            let reason = isUserInitiated ? "link click" : (isUserClickFromIframe ? "iframe target=_blank" : "main frame target=_blank")
            logDebug(.webView, "👆 User-initiated navigation (\(reason)) - opening in new tab instead of popup")
            
            // Note: Download tab detection now happens when download actually starts
            
            // Create a new tab instead of a popup window: behind this one
            // for a link ⌘-clicked or middle-clicked
            let activate = !(navigationAction.opensLinkInNewTab && navigationAction.opensInBackground)
            DispatchQueue.main.async {
                NotificationCenter.default.post(
                    name: NSNotification.Name("CreateNewTab"),
                    object: nil,
                    userInfo: [
                        "url": urlString,
                        "isExternalURL": false,
                        "parentTabId": self.tabId.uuidString,
                        "activate": activate
                    ]
                )
            }
            return nil
        }
        
        // Script-initiated window.open(). Whichever route we take, we MUST return a
        // WKWebView built from the supplied (unmodified) configuration — that is what
        // makes WebKit set window.opener on the new context and hand the JS caller a
        // real Window object back from window.open(). Returning nil severs that bridge
        // and silently breaks OAuth popup → window.opener.postMessage callbacks
        // (e.g. deel.com "Continue with Google").
        let hasExplicitSize = windowFeatures.width != nil || windowFeatures.height != nil
        let hasPopupChrome = windowFeatures.toolbarsVisibility?.boolValue == false
            || windowFeatures.menuBarVisibility?.boolValue == false
        let isExplicitPopup = hasExplicitSize || hasPopupChrome

        if isExplicitPopup {
            logDebug(.webView, "Script-initiated window.open() with popup features (size: \(hasExplicitSize), chrome: \(hasPopupChrome)) - hosting in popup window: \(urlString)")
            return createPopupWebView(configuration: configuration, navigationAction: navigationAction, parentWebView: webView, windowFeatures: windowFeatures)
        }

        // No explicit popup chrome → host as a regular tab, but
        // pre-build the WKWebView here so the opener bridge survives. The WebView is
        // stashed under a predetermined tab UUID; the matching TabWebViewCoordinator
        // adopts it instead of creating a fresh one from the pool.
        logDebug(.webView, "Script-initiated window.open() without popup features - hosting in new tab with opener: \(urlString)")
        let popupWebView = CustomWKWebView(frame: .zero, configuration: configuration)
        WebViewConfiguration.shared.configureWebView(popupWebView)

        let newTabId = UUID()
        TabWebViewCoordinator.stashPreconfiguredWebView(popupWebView, for: newTabId)

        DispatchQueue.main.async {
            NotificationCenter.default.post(
                name: NSNotification.Name("CreateNewTab"),
                object: nil,
                userInfo: [
                    // Seed BrowserTab.url with the destination so BrowserView's
                    // `isEmpty` filter doesn't hide the tab before WebKit's first
                    // KVO update lands. TabManager treats predeterminedId as a
                    // signal to skip the navigateToURL/load that would otherwise
                    // race the WebKit-driven load already in flight.
                    "url": urlString,
                    "isExternalURL": false,
                    "parentTabId": self.tabId.uuidString,
                    "predeterminedTabId": newTabId.uuidString
                ]
            )
        }

        return popupWebView
    }
    
    // MARK: - Tracking/Advertising URL Detection
    
    /// Check if a URL is a tracking or advertising URL that should be blocked from creating tabs
    private func isTrackingOrAdvertisingURL(_ url: String) -> Bool {
        let lowercaseURL = url.lowercased()
        
        // Extract domain from URL for more precise matching
        let domain = extractDomain(from: lowercaseURL)
        
        // List of known tracking/advertising domains
        let trackingDomains = [
            "sync.criteo.com",
            "ssp-sync.criteo.com", 
            "sync.smartadserver.com",
            "csync.smilewanted.com",
            "csync-global.smartadserver.com",
            "sync.teads.tv",
            "sync.1dmp.io",
            "sync.richaudience.com",
            "match.adsystem.com",
            "cm.everesttech.net",
            "pixel.facebook.com",
            "googletagmanager.com",
            "google-analytics.com",
            "googleadservices.com",
            "doubleclick.net",
            "googlesyndication.com",
            "amazon-adsystem.com",
            "i.liadm.com",
            "liadm.com"
        ]
        
        // Check if domain exactly matches known tracking domains
        for trackingDomain in trackingDomains {
            if domain == trackingDomain || domain.hasSuffix("." + trackingDomain) {
                return true
            }
        }
        
        // More specific pattern checks that are less likely to catch legitimate sites
        // Only block if it's specifically a sync endpoint with tracking indicators
        if domain.contains("sync") && domain.contains("ads") {
            return true
        }
        
        // Block specific tracking pixel endpoints (but not domains that just contain "pixel")
        if domain == "pixel.facebook.com" || lowercaseURL.contains("/pixel.") || lowercaseURL.contains("/beacon.") {
            return true
        }
        
        // Block sync-container specific patterns
        if lowercaseURL.contains("sync-container") {
            return true
        }
        
        return false
    }
    
    /// Extract domain from URL for more precise matching
    private func extractDomain(from url: String) -> String {
        guard let urlComponents = URLComponents(string: url),
              let host = urlComponents.host else {
            return ""
        }
        return host.lowercased()
    }
    
    // MARK: - Popup Window Handling
    
    private func createPopupWebView(configuration: WKWebViewConfiguration, navigationAction: WKNavigationAction, parentWebView: WKWebView, windowFeatures: WKWindowFeatures) -> WKWebView? {
        guard let parentWindow = parentWebView.presentationWindow else { 
            logError(.webView, "No parent window found for popup", isPrivate: isPrivate)
            return nil 
        }
        
        logInfo(.webView, "Creating popup window for URL: \(navigationAction.request.url?.absoluteString ?? "unknown")")
        
        // Use the provided configuration with our standard WebView settings
        let popupWebView = CustomWKWebView(frame: .zero, configuration: configuration)
        popupWebView.navigationDelegate = self
        popupWebView.uiDelegate = self
        
        // Apply standard WebView configuration (includes user agent, link preview, etc.)
        WebViewConfiguration.shared.configureWebView(popupWebView)
        
        logDebug(.webView, "Popup using standard User-Agent: \(WebViewConfiguration.safariUserAgent)")
        
        // Determine popup window size
        let width = windowFeatures.width?.doubleValue ?? 500
        let height = windowFeatures.height?.doubleValue ?? 600
        
        logDebug(.webView, "Popup window size: \(width) x \(height)")
        
        // Centered on the opener's window. WebKit then moves it where the
        // opener asked, if it gave a left or top (setWindowFrame).
        let parentFrame = parentWindow.frame
        let x = parentFrame.midX - width / 2
        let y = parentFrame.midY - height / 2
        
        // Create popup window
        let popupWindow = NSWindow(
            contentRect: NSRect(x: x, y: y, width: width, height: height),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        
        popupWindow.title = navigationAction.request.url?.host ?? "Popup Window"
        popupWindow.contentView = popupWebView
        popupWindow.isReleasedWhenClosed = false
        
        // Prevent the popup from blocking the main UI
        popupWindow.level = .floating
        popupWindow.hidesOnDeactivate = false
        
        // Don't use addChildWindow as it can cause focus issues
        // Instead, show as an independent window; a locked private tab's
        // shows once the private tabs are unlocked
        if !isLocked {
            popupWindow.makeKeyAndOrderFront(nil)
        }
        
        // Keep reference to parent for positioning but don't make it a child
        objc_setAssociatedObject(popupWindow, "parentWindow", parentWindow, .OBJC_ASSOCIATION_ASSIGN)
        
        logInfo(.webView, "Popup window created and shown")
        
        // Store reference to manage lifecycle
        popupWebViews.append(popupWebView)
        popupWindows.append(popupWindow)
        
        // Set up close observation. The token is kept and removed on close,
        // and the block captures weakly: a discarded token kept the block —
        // and with it this window, its web view and the parent window —
        // alive for good after every popup.
        let observer = NotificationCenter.default.addMainObserver(
            forName: NSWindow.willCloseNotification,
            object: popupWindow
        ) { [weak self, weak popupWebView, weak popupWindow] _ in
            logDebug(.webView, "Popup window will close notification received")
            guard let self = self, let popupWebView = popupWebView, let popupWindow = popupWindow else { return }
            self.handlePopupWindowClose(popupWebView: popupWebView, popupWindow: popupWindow)
        }
        popupWindowObservers[ObjectIdentifier(popupWindow)] = observer
        
        return popupWebView
    }
    
    private func handlePopupWindowClose(popupWebView: WKWebView, popupWindow: NSWindow) {
        logDebug(.webView, "Cleaning up popup window")
        
        // Since we're not using child windows anymore, no need to remove from parent
        // Just clean up our tracking
        
        // Remove from our tracking array
        if let index = popupWebViews.firstIndex(of: popupWebView) {
            popupWebViews.remove(at: index)
            logDebug(.webView, "Removed popup WebView from tracking array")
        }
        if let observer = popupWindowObservers.removeValue(forKey: ObjectIdentifier(popupWindow)) {
            NotificationCenter.default.removeObserver(observer)
        }
        popupWindows.removeAll { $0 === popupWindow }
        
        // Clean up
        popupWebView.stopLoading()
        popupWebView.navigationDelegate = nil
        popupWebView.uiDelegate = nil
        popupWindow.contentView = nil
        
        // Return focus to the opener's window
        if let openerWindow {
            openerWindow.makeKeyAndOrderFront(nil)
            logDebug(.webView, "Returned focus to the opener's window")
        }
    }

    /// The browser window of the tab whose page opened the popup
    private var openerWindow: NSWindow? {
        BrowserWindowSession.owner(ofTab: tabId)?.window ?? NSApp.mainWindow
    }
    
    // Handle popup close requests from JavaScript
    func webViewDidClose(_ webView: WKWebView) {
        logDebug(.webView, "WebView did close called")
        // The page let go of a close it was asked about: whoever closes it goes on
        if closeAnswer != nil, closingWebView === webView {
            answerClose(true)
            return
        }
        // Popup-window path (sized window.open) — close the hosting NSWindow.
        if let window = webView.window,
           popupWebViews.contains(webView) {
            logDebug(.webView, "Closing popup window from JavaScript")
            window.close()

            // Ensure the opener's window gets focus back
            DispatchQueue.main.async {
                self.openerWindow?.makeKeyAndOrderFront(nil)
            }
            return
        }

        // Tab-hosted path (createWebViewWith handoff) — the OAuth callback page
        // typically calls window.close() right after posting back to the opener.
        // self.tabId is the adopting tab's ID since the coordinator constructs a
        // fresh CustomWKUIDelegate with its own tabId on setup.
        logDebug(.webView, "Closing tab \(tabId.uuidString.prefix(8)) from JavaScript window.close()")
        let closingTabId = tabId
        DispatchQueue.main.async {
            NotificationCenter.default.post(
                name: NSNotification.Name("CloseTab"),
                object: nil,
                userInfo: ["tabId": closingTabId.uuidString]
            )
        }
    }
    
    // MARK: - File Upload Support
    // In a tab a program controls, the files named by `klar upload`, or the
    // chooser waits for it (CommandLineDialogs); cancelled if control ends.
    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor ([URL]?) -> Void) {
        if isOwnPage(webView), CommandLineDialogs.shared.intercept(
            tabID: tabId, kind: .fileChooser, message: "", frame: frame,
            allowsMultipleFiles: parameters.allowsMultipleSelection, allowsDirectories: parameters.allowsDirectories,
            reply: { reply in
                if case .files(let files) = reply { completionHandler(files) } else { completionHandler(nil) }
            },
            showToPerson: nil) { return }
        DispatchQueue.main.async {
            let openPanel = NSOpenPanel()
            openPanel.allowsMultipleSelection = parameters.allowsMultipleSelection
            openPanel.canChooseDirectories = parameters.allowsDirectories
            openPanel.canChooseFiles = true
            openPanel.resolvesAliases = true
            
            if let window = webView.presentationWindow {
                openPanel.beginSheetModal(for: window) { response in
                    if response == .OK {
                        completionHandler(openPanel.urls)
                    } else {
                        completionHandler(nil)
                    }
                }
            } else {
                let response = openPanel.runModal()
                if response == .OK {
                    completionHandler(openPanel.urls)
                } else {
                    completionHandler(nil)
                }
            }
        }
    }
    
    // MARK: - Printing

    /// WebKit's completion handlers for the print panels on screen, by
    /// operation: the page waits on it until its panel closes.
    private var printCompletions: [ObjectIdentifier: @MainActor () -> Void] = [:]

    /// `window.print()`. WebKit asks its private UI delegate
    /// (`WKUIDelegatePrivate`) and drops the call without one. The print
    /// panel is a sheet on the page's window, for the frame
    /// that called it; the page goes on (`afterprint`, the script after
    /// `print()`) once the panel closes.
    @objc(_webView:printFrame:pdfFirstPageSize:completionHandler:)
    func webView(_ webView: WKWebView, printFrame frame: AnyObject, pdfFirstPageSize: CGSize, completionHandler: @escaping @MainActor () -> Void) {
        // A background tab's page is out of the window: no sheet over
        // another page
        guard webView.window != nil else {
            logDebug(.webView, "Ignoring print() from a page that isn't on screen")
            completionHandler()
            return
        }
        runPrintPanel(for: frame, in: webView, completion: completionHandler)
    }

    /// The print panel, a sheet on the page's window, for one of its frames
    /// (a `_WKFrameHandle`) or, without one, the whole page: `window.print()`
    /// and the context menu's Print items. `completion` runs once it closes.
    func runPrintPanel(for frame: AnyObject?, in webView: WKWebView, completion: @escaping @MainActor () -> Void = {}) {
        guard let window = webView.window, !isLocked else {
            completion()
            return
        }

        let printInfo = NSPrintInfo.shared
        let selector = NSSelectorFromString("_printOperationWithPrintInfo:forFrame:")
        let operation: NSPrintOperation
        if let frame, webView.responds(to: selector),
           let frameOperation = webView.perform(selector, with: printInfo, with: frame)?.takeUnretainedValue() as? NSPrintOperation {
            operation = frameOperation
        } else {
            operation = webView.printOperation(with: printInfo)
        }
        // The name Save as PDF suggests
        if let title = webView.title, !title.isEmpty {
            operation.jobTitle = title
        }
        // WebKit's printing view starts out empty, which prints blank pages
        if let view = operation.view, view.frame.isEmpty {
            view.frame = webView.bounds
        }

        printCompletions[ObjectIdentifier(operation)] = completion
        operation.runModal(
            for: window,
            delegate: self,
            didRun: #selector(printOperationDidRun(_:success:contextInfo:)),
            contextInfo: nil
        )
    }

    @objc private func printOperationDidRun(_ operation: NSPrintOperation, success: Bool, contextInfo: UnsafeMutableRawPointer?) {
        printCompletions.removeValue(forKey: ObjectIdentifier(operation))?()
    }

    // MARK: - Leaving a Page

    /// The page being asked whether it may close (`askPageBeforeClosing`),
    /// and who's waiting on the answer
    private weak var closingWebView: WKWebView?
    private var closeAnswer: (@MainActor (Bool) -> Void)?

    /// Asks the page whether it may close, as one closed by hand is: its
    /// `beforeunload`, which may ask the person (`runBeforeUnloadConfirmPanel`).
    /// `answer` comes at once for a page with nothing to ask; otherwise
    /// once the page lets go (WebKit's `webViewDidClose`, also when the
    /// page doesn't answer within WebKit's time limit) or the person cancels.
    func askPageBeforeClosing(_ webView: WKWebView, answer: @escaping @MainActor (Bool) -> Void) {
        // Already asked, its question maybe on screen: this close waits for that one
        guard closeAnswer == nil else {
            answer(false)
            return
        }
        let selector = NSSelectorFromString("_tryClose")
        guard webView.responds(to: selector) else {
            answer(true)
            return
        }
        typealias TryClose = @convention(c) (AnyObject, Selector) -> Bool
        let tryClose = unsafeBitCast(webView.method(for: selector), to: TryClose.self)
        // Set first: WebKit may call back before it returns
        closingWebView = webView
        closeAnswer = answer
        if tryClose(webView, selector) {
            // No beforeunload handler: nothing to ask
            closingWebView = nil
            closeAnswer = nil
            answer(true)
        }
    }

    /// Hands the answer to whoever's waiting on it, once
    private func answerClose(_ mayClose: Bool) {
        guard let answer = closeAnswer else { return }
        closeAnswer = nil
        closingWebView = nil
        answer(mayClose)
    }

    /// A page that asks before it's left (`beforeunload`), the person
    /// having used it: before it navigates, reloads or closes. WebKit asks
    /// its private UI delegate (`WKUIDelegatePrivate`) and, without one,
    /// leaves without asking. The page's own message isn't shown (pages
    /// can't word it), as in other browsers.
    @objc(_webView:runBeforeUnloadConfirmPanelWithMessage:initiatedByFrame:completionHandler:)
    func webView(_ webView: WKWebView, runBeforeUnloadConfirmPanelWithMessage message: String?, initiatedByFrame frame: WKFrameInfo?, completionHandler: @escaping @MainActor (Bool) -> Void) {
        // A locked private tab's page shows nothing, and closes without unlocking
        guard !isLocked, let window = webView.presentationWindow else {
            completionHandler(true)
            return
        }
        let isClosing = closeAnswer != nil && closingWebView === webView
        // Leaving a page in a tab a program controls asks the program
        // (CommandLineDialogs); closing a tab is the person's, and asks them
        if !isClosing, isOwnPage(webView), CommandLineDialogs.shared.intercept(
            tabID: tabId, kind: .leavePage, message: message ?? "", frame: frame,
            reply: { [weak self, weak webView] reply in
                let leaves: Bool
                if case .accept = reply { leaves = true } else { leaves = false }
                completionHandler(leaves)
                guard !leaves, let self, let webView else { return }
                self.pageStayed(webView)
            },
            showToPerson: { [weak self, weak webView] in
                guard let self, let webView else { return completionHandler(true) }
                self.webView(webView, runBeforeUnloadConfirmPanelWithMessage: message, initiatedByFrame: frame, completionHandler: completionHandler)
            }) { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        if isClosing {
            let title = webView.title ?? ""
            alert.messageText = title.isEmpty ? "Close this tab?" : "Close “\(title)”?"
            alert.addButton(withTitle: "Close Tab")
            alert.addButton(withTitle: "Cancel")
        } else {
            alert.messageText = "Leave this page?"
            alert.addButton(withTitle: "Leave Page")
            alert.addButton(withTitle: "Stay on Page").keyEquivalent = "\u{1b}"
        }
        if let host = frame?.securityOrigin.host ?? webView.url?.host(), !host.isEmpty {
            alert.informativeText = "Changes you made on \(host) may not be saved."
        } else {
            alert.informativeText = "Changes you made may not be saved."
        }
        alert.beginSheetModal(for: window) { [weak self, weak webView] response in
            let leaves = response == .alertFirstButtonReturn
            completionHandler(leaves)
            guard !leaves, let self else { return }
            if isClosing {
                self.answerClose(false)
            } else if let webView {
                self.pageStayed(webView)
            }
        }
    }

    /// The page wasn't left: WebKit's pending address goes
    private func pageStayed(_ webView: WKWebView) {
        if let coordinator = TabWebViewCoordinator.coordinator(for: tabId), coordinator.webView === webView {
            coordinator.pageStayed()
        }
    }

    // MARK: - Saving Files

    /// The PDF viewer's download button. WebKit hands its private UI
    /// delegate (`WKUIDelegatePrivate`) the document's bytes and drops the
    /// click without one. They go into the downloads, under WebKit's name
    /// for them, else the address's.
    @objc(_webView:saveDataToFile:suggestedFilename:mimeType:originatingURL:)
    func webView(_ webView: WKWebView, saveDataToFile data: Data?, suggestedFilename: String?, mimeType: String?, originatingURL: URL?) {
        guard let data, !data.isEmpty else { return }
        let mimeType = mimeType ?? ""
        var filename = suggestedFilename ?? ""
        if filename.isEmpty, let lastComponent = originatingURL?.lastPathComponent, lastComponent != "/" {
            filename = lastComponent
        }
        if filename.isEmpty {
            filename = "Document"
        }
        if (filename as NSString).pathExtension.isEmpty {
            let fileExtension = DownloadManager.shared.fileExtension(forMimeType: mimeType.isEmpty ? "application/pdf" : mimeType)
            filename += ".\(fileExtension)"
        }
        logDebug(.webView, "Saving \(filename) (\(mimeType)) from the page")
        DownloadManager.shared.saveData(data, filename: filename, mimeType: mimeType, from: originatingURL,
                                        isPrivate: webView.isPrivateBrowsing)
    }

    /// WebKit's hit test already resolves relative addresses and links in frames.
    @objc(_webView:mouseDidMoveOverElement:withFlags:userInfo:)
    func webView(_ webView: WKWebView, mouseDidMoveOverElement element: NSObject, withFlags flags: UInt, userInfo: AnyObject?) {
        guard TOMLSettingsManager.shared.showLinkAddressesOnHover else { return }
        let address = (element.privateValue(forKey: "absoluteLinkURL") as? URL)?.absoluteString
        WebViewContainerView.container(of: webView)?.showHoveredLink(address)
    }

    // MARK: - Context Menu

    /// WebKit shows its private UI delegate (`WKUIDelegatePrivate`) the
    /// context menu before it opens, with what was clicked. The page keeps
    /// that for its menu (`CustomWKWebView.contextMenuHit`), which adds
    /// the items for the page or frame as it opens (`willOpenMenu`).
    @objc(_webView:getContextMenuFromProposedMenu:forElement:userInfo:completionHandler:)
    func webView(_ webView: WKWebView, getContextMenuFromProposedMenu menu: NSMenu, forElement element: AnyObject, userInfo: AnyObject?, completionHandler: @escaping @MainActor (NSMenu) -> Void) {
        (webView as? CustomWKWebView)?.contextMenuHit = ContextMenuHit(element: element)
        completionHandler(menu)
    }

    // MARK: - Picture in Picture

    /// The Picture in Picture window's button that puts the video back
    /// (`WKUIDelegatePrivate`). WebKit then asks the page to take it out of
    /// Picture in Picture and animates it back to its place there, which
    /// has to be on screen for it to go anywhere: the tab is shown, in its
    /// window, in front. A popup window's page has its window brought
    /// forward.
    @objc(_webViewFullscreenMayReturnToInline:)
    func webViewFullscreenMayReturnToInline(_ webView: WKWebView) {
        NSApp.activate()
        show(webView)
    }

    /// Brings the page forward: a popup's window, or the tab, selected in
    /// its window
    private func show(_ webView: WKWebView) {
        if popupWebViews.contains(webView) {
            if let window = webView.window {
                bringForward(window)
            }
            return
        }
        guard let session = BrowserWindowSession.owner(ofTab: tabId),
              let tab = session.tabManager.tabs.first(where: { $0.id == tabId }) else { return }
        if let window = session.window {
            bringForward(window)
        }
        session.tabManager.switchToTab(tab)
    }

    private func bringForward(_ window: NSWindow) {
        if window.isMiniaturized {
            window.deminiaturize(nil)
        }
        window.makeKeyAndOrderFront(nil)
    }

    // MARK: - Window Focus and Frames

    /// `w.focus()` from the page that opened `w` (WKUIDelegatePrivate):
    /// the popup or tab it opened comes forward. WebKit only asks while
    /// the opener's page is in the active window and on screen, so Klar is
    /// in front already. A page focusing itself or its opener
    /// (`opener.focus()`), and `window.blur()`, never get here: WebKit
    /// restricts window focus (its WindowFocusRestricted, left on), so a
    /// page can't pull itself forward or push itself back.
    @objc(_focusWebView:)
    func focusWebView(_ webView: WKWebView) {
        guard !isLocked else { return }
        show(webView)
    }

    /// The page's window frame (WKUIDelegatePrivate), in AppKit's screen
    /// coordinates, which WebKit turns into the page's `screenX`,
    /// `screenY`, `outerWidth` and `outerHeight` (without it they were all
    /// 0, and a sign-in popup centered on its opener went to the corner of
    /// the screen). A background tab's is its browser window's.
    @objc(_webView:getWindowFrameWithCompletionHandler:)
    func webView(_ webView: WKWebView, getWindowFrameWithCompletionHandler completionHandler: @escaping @MainActor (CGRect) -> Void) {
        completionHandler(webView.presentationWindow?.frame ?? .zero)
    }

    /// A page moving or resizing its window (WKUIDelegatePrivate):
    /// `moveTo`, `resizeTo` and the like, and WebKit placing a new popup
    /// where its opener asked (`window.open`'s `left`, `top`, `width` and
    /// `height`). In AppKit's screen coordinates, title bar included;
    /// WebKit has already kept it on the screen and at least 100 by 100.
    /// Only popup windows: a browser window is the person's to place.
    @objc(_webView:setWindowFrame:)
    func webView(_ webView: WKWebView, setWindowFrame frame: CGRect) {
        guard popupWebViews.contains(webView), let window = webView.window,
              frame.width > 0, frame.height > 0 else { return }
        window.setFrame(frame, display: true)
    }

    // MARK: - Pointer Lock

    /// What the pointer-lock toast says, to dismiss only that one as the lock ends
    private static let pointerLockMessage = "Press Esc to show your pointer"

    /// `element.requestPointerLock()`: games and 3D viewers taking the
    /// pointer (WKUIDelegatePrivate; without it WebKit refuses). Only the
    /// page on screen gets it: in the window in front, focused, and not a
    /// locked private tab's. WebKit gives the pointer back on Escape (the
    /// page's, `KeyboardHandler` leaves it to it) and as the page loses
    /// focus or leaves the screen: another tab, the command palette, the
    /// window going to the back.
    @objc(_webViewDidRequestPointerLock:completionHandler:)
    func webView(_ webView: WKWebView, didRequestPointerLock completionHandler: @escaping @MainActor (Bool) -> Void) {
        guard !isLocked,
              let window = webView.window, window.isKeyWindow,
              !webView.isHiddenOrHasHiddenAncestor,
              let responder = window.firstResponder as? NSView, responder.isDescendant(of: webView) else {
            logDebug(.webView, "Refusing pointer lock for a page that isn't the one on screen")
            completionHandler(false)
            return
        }
        CustomWKWebView.pointerLockOwner = webView
        completionHandler(true)
        // A popup's page would have it shown in its opener's window
        if !popupWebViews.contains(webView) {
            BrowserWindowSession.owner(ofTab: tabId)?.tabManager.toastManager.showToast(
                message: Self.pointerLockMessage, icon: "cursorarrow", duration: 3
            )
        }
    }

    /// The page gave the pointer back, or WebKit took it (Escape, focus lost)
    @objc(_webViewDidLosePointerLock:)
    func webViewDidLosePointerLock(_ webView: WKWebView) {
        if CustomWKWebView.pointerLockOwner === webView {
            CustomWKWebView.pointerLockOwner = nil
        }
        if let toastManager = BrowserWindowSession.owner(ofTab: tabId)?.tabManager.toastManager,
           toastManager.isVisible, toastManager.message == Self.pointerLockMessage {
            toastManager.dismiss()
        }
    }

    // MARK: - Keyboard Focus

    /// Tab past the page's last focusable element, or ⇧Tab before its
    /// first (WKUIDelegatePrivate, `_WKFocusDirection`: 0 backward, 1
    /// forward). Focus goes around to the page's other end, never into
    /// Klar's window: WebKit has already taken it off the element, and
    /// without this AppKit's key view loop took it on to the window's next
    /// key view. The web view takes first responder again as if it were
    /// tabbed to, from the side the key went (`keyViewSelectionDirection`),
    /// which has WebKit focus its first element going forward and its last
    /// going back; a page with nothing to focus doesn't ask again. Only
    /// while the page still has the keys: the request comes from its
    /// process, and they may have gone elsewhere meanwhile.
    @objc(_webView:takeFocus:)
    func webView(_ webView: WKWebView, takeFocus direction: Int) {
        guard let window = webView.window,
              let responder = window.firstResponder as? NSView, responder.isDescendant(of: webView) else { return }
        let forward = direction == 1
        window.makeFirstResponder(nil)
        Self.setKeyViewSelectionDirection(forward ? .selectingNext : .selectingPrevious, in: window)
        window.makeFirstResponder(webView)
        Self.setKeyViewSelectionDirection(.directSelection, in: window)
    }

    /// The private setter AppKit uses while it selects the next or previous
    /// key view
    private static func setKeyViewSelectionDirection(_ direction: NSWindow.SelectionDirection, in window: NSWindow) {
        typealias Setter = @convention(c) (AnyObject, Selector, UInt) -> Void
        let selector = NSSelectorFromString("_setKeyViewSelectionDirection:")
        guard let method = class_getInstanceMethod(NSWindow.self, selector) else { return }
        unsafeBitCast(method_getImplementation(method), to: Setter.self)(window, selector, direction.rawValue)
    }

    isolated deinit {
        // Clean up any remaining popup WebViews
        for observer in popupWindowObservers.values {
            NotificationCenter.default.removeObserver(observer)
        }
        for popupWebView in popupWebViews {
            popupWebView.window?.close()
        }
        popupWebViews.removeAll()

        // WebKit expects its print completion handlers back
        for completion in printCompletions.values {
            completion()
        }

        // Its tab went another way while its page was being asked (a rule,
        // another window): a close waiting on it isn't held up. Later, not
        // from inside this teardown.
        if let closeAnswer {
            DispatchQueue.main.async { closeAnswer(true) }
        }

        // Note: No location manager cleanup needed - handled by per-tab JavaScript bridge
        
        NotificationCenter.default.removeObserver(self)
    }
    
    // MARK: - Download Detection
    // Note: Download tab detection now happens in TabWebViewCoordinator when download actually starts
}

// MARK: - WKNavigationDelegate for Popup WebViews
extension CustomWKUIDelegate: WKNavigationDelegate {
    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        guard let url = navigationAction.request.url else {
            decisionHandler(.allow)
            return
        }
        
        let urlString = url.absoluteString
        
        // Handle deep links and custom URL schemes
        if DeepLinkHandler.shared.shouldHandleAsDeepLink(urlString) {
            DeepLinkHandler.shared.handleDeepLink(urlString, from: webView)
            decisionHandler(.cancel)
            return
        }

        // A link with the download attribute, as in a tab
        if navigationAction.shouldPerformDownload {
            decisionHandler(.download)
            return
        }

        // Let popup windows handle their own navigation - no special callback detection
        if popupWebViews.contains(webView) {
            logDebug(.webView, "Navigation in popup: \(urlString)")
        }

        // Sign-in popups (MSAL.js loginPopup) need the device's headers too.
        if MicrosoftEntraSSO.handle(navigationAction, in: webView, decisionHandler: decisionHandler) {
            return
        }

        decisionHandler(.allow)
    }

    /// Files are downloaded as in a tab. Without this, WebKit dropped one
    /// it can't show without a word.
    func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse, decisionHandler: @escaping @MainActor (WKNavigationResponsePolicy) -> Void) {
        decisionHandler(navigationResponse.isDownload ? .download : .allow)
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        DownloadManager.shared.setupWKDownload(download, fromTabId: nil)
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        DownloadManager.shared.setupWKDownload(download, fromTabId: nil)
    }

    /// Download Linked File and the like in a popup's menu, as in a tab's
    /// (`TabWebViewCoordinator`)
    @objc(_webView:contextMenuDidCreateDownload:)
    func webView(_ webView: WKWebView, contextMenuDidCreate download: AnyObject) {
        guard let download = download as? WKDownload else { return }
        DownloadManager.shared.setupWKDownload(download, fromTabId: nil)
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        // A popup's location requests end with its page, as a tab's do
        GeolocationBridge.pageDidChange(in: webView)
    }

    /// A certificate error the user chose to visit anyway, as in its tab
    func webView(_ webView: WKWebView, didReceive challenge: URLAuthenticationChallenge, completionHandler: @escaping @MainActor (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        if let credential = SSLBypassManager.shared.credential(for: challenge) {
            completionHandler(.useCredential, credential)
        } else {
            completionHandler(.performDefaultHandling, nil)
        }
    }
}

// MARK: - File Download and Image Management

enum DownloadType {
    case linkedFile
    case image
}

extension CustomWKUIDelegate {
    
    func showSavePanel(for url: URL, type: DownloadType, in webView: WKWebView) {
        let savePanel = NSSavePanel()
        
        // Set default filename based on URL
        var filename = url.lastPathComponent
        
        // Remove query parameters
        if let queryIndex = filename.firstIndex(of: "?") {
            filename = String(filename[..<queryIndex])
        }
        
        // Provide fallback names
        if filename.isEmpty {
            filename = type == .image ? "image.jpg" : "download"
        } else if type == .image && !filename.contains(".") {
            filename += ".jpg"
        }
        
        savePanel.nameFieldStringValue = filename
        
        // Set title based on type
        switch type {
        case .linkedFile:
            savePanel.title = "Download Linked File As..."
        case .image:
            savePanel.title = "Save Image As..."
            savePanel.allowedContentTypes = [.image, .png, .jpeg, .gif, .webP]
        }
        
        if let window = webView.presentationWindow {
            savePanel.beginSheetModal(for: window) { [weak webView] response in
                if response == .OK, let saveURL = savePanel.url, let webView {
                    self.startDownload(from: url, in: webView, to: saveURL)
                }
            }
        } else {
            let response = savePanel.runModal()
            if response == .OK, let saveURL = savePanel.url {
                startDownload(from: url, in: webView, to: saveURL)
            }
        }
    }
    
    /// Downloads it from the tab's own web view, as other downloads are:
    /// with the page's cookies and data store (a private tab's stays
    /// private), into the downloads list. `destination` is the file picked
    /// in a save panel; without one it goes to the download folder.
    private func startDownload(from url: URL, in webView: WKWebView, to destination: URL? = nil) {
        logDebug(.webView, "Downloading \(url.absoluteString)")
        webView.startDownload(using: URLRequest(url: url)) { download in
            DownloadManager.shared.setupWKDownload(download, fromTabId: nil, destination: destination)
        }
    }
}
