import Foundation
import ObjectiveC
import WebKit

/// YouTube players embedded in other sites play signed in to YouTube, with
/// the account of the tab's profile, so YouTube Premium leaves out their
/// ads. WebKit keeps a site's cookies out of other sites' pages, so such a
/// player loads signed out, and YouTube's never asks for them (WebKit's one
/// way in, a press of Watch Later in one, is Safari's alone).
///
/// So a player's frame gets a script of Klar's, in a content world of its
/// own. When its video starts playing with sound (play pressed in the
/// player, or on the site's own button, which many sites draw over a
/// thumbnail and which creates the player playing) while the frame has no
/// access to YouTube's cookies and YouTube is signed in in the profile, it
/// pauses the video and Klar asks for them in that frame
/// (`document.requestStorageAccess()`, as if pressed there; the delegate,
/// `CustomWKUIDelegate`, allows YouTube's without asking), then loads the
/// player again from the page it's on, playing the same video (pressing its
/// play button, as if pressed there, in a tab that waits for a click to
/// play sound, such as one restored at launch). The grant
/// reaches the site's other frames on the page and lasts while the tab
/// stays on the site (`StorageAccessAPIPerPageScopeEnabled`,
/// `WebViewConfiguration`), so players on its next pages load signed in.
/// Signed out, or until a video plays, YouTube gets no cookies there. Not
/// youtube-nocookie.com, which a site picks to leave YouTube's cookies out.
@MainActor
final class YouTubeEmbedSignIn: NSObject, WKScriptMessageHandlerWithReply {
    static let shared = YouTubeEmbedSignIn()

    private static let messageName = "klarYouTubeSignIn"
    private static let contentWorld = WKContentWorld.world(name: "KlarYouTubeSignIn")
    private static let playerAddresses = ["https://www.youtube.com/embed/*", "https://youtube.com/embed/*"]
    /// The cookies a signed-in YouTube has, its account's session
    private static let sessionCookies: Set<String> = ["SID", "__Secure-3PSID"]

    static func install(on configuration: WKWebViewConfiguration) {
        let controller = configuration.userContentController
        controller.addScriptMessageHandler(shared, contentWorld: contentWorld, name: messageName)
        controller.addUserScript(userScript)
    }

    /// Whether a domain or host, as WebKit or a cookie names it, is YouTube's
    static func isYouTube(_ domain: String) -> Bool {
        let domain = domain.lowercased()
        return domain == "youtube.com" || domain.hasSuffix(".youtube.com")
    }

    /// Whether YouTube is signed in in `store`: it has the account's session
    /// cookie for youtube.com.
    func isSignedIn(in store: WKWebsiteDataStore) async -> Bool {
        let cookies: [HTTPCookie]
        if #available(macOS 27.0, *) {
            cookies = await store.httpCookieStore.cookies(for: URL(string: "https://www.youtube.com/")!)
        } else {
            cookies = await store.httpCookieStore.allCookies()
        }
        return cookies.contains { Self.sessionCookies.contains($0.name) && Self.isYouTube($0.domain) }
    }

    /// Players Klar loaded again signed in, by their frame's handle (`_handle`,
    /// private; the same for the documents a frame goes through), until they
    /// play or a little while after
    private var reloadedPlayers: [(frame: NSObject, at: Date)] = []

    // MARK: - Messages

    /// From the script in a player's frame: its state as it loads ("state":
    /// whether it can be signed in, and whether Klar has just loaded it
    /// again signed in), and, as its video starts, to sign it in
    /// (`{action: "signIn", video}`, the video playing; false if it wasn't,
    /// and the video plays on signed out), or, loaded again, to press its
    /// play button ("play"). Only Klar's content world has the handler, so
    /// YouTube's scripts can't ask.
    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage) async -> (Any?, String?) {
        let frame = message.frameInfo
        guard !frame.isMainFrame, frame.securityOrigin.protocol == "https",
              Self.isYouTube(frame.securityOrigin.host),
              let webView = message.webView,
              let handle = frame.privateValue(forKey: "_handle") as? NSObject else {
            return (false, nil)
        }
        reloadedPlayers.removeAll { $0.at.timeIntervalSinceNow < -30 }
        let wasReloaded = reloadedPlayers.contains { $0.frame.isEqual(handle) }

        switch message.body {
        case let action as String where action == "state":
            let canSignIn = await isSignedIn(in: webView.configuration.websiteDataStore)
            return (["canSignIn": canSignIn, "resume": wasReloaded], nil)
        case let action as String where action == "play":
            guard wasReloaded else { return (false, nil) }
            reloadedPlayers.removeAll { $0.frame.isEqual(handle) }
            return (await Self.callWithUserGesture(Self.pressPlayScript, in: frame, of: webView), nil)
        case let body as [String: Any] where body["action"] as? String == "signIn":
            let video = (body["video"] as? String).flatMap { $0.wholeMatch(of: /[A-Za-z0-9_-]{11}/) != nil ? $0 : nil }
            guard await Self.callWithUserGesture(Self.requestScript, in: frame, of: webView),
                  await reloadPlaying(frame, video: video, in: webView) else {
                return (false, nil)
            }
            reloadedPlayers.append((handle, Date()))
            return (true, nil)
        default:
            return (nil, "Unknown action")
        }
    }

    /// Runs `script` in the player's frame, in Klar's content world, as if
    /// the user had pressed something there (`_callAsyncJavaScript:…
    /// withUserGesture:`, private): `document.requestStorageAccess()` is
    /// taken only in a user gesture in that frame, and play may have been
    /// pressed on the site's own button; and a tab that waits for a click to
    /// play sound (one restored at launch) refuses the player loaded again
    /// signed in to start on its own.
    /// True when the script returns true.
    private static func callWithUserGesture(_ script: String, in frame: WKFrameInfo, of webView: WKWebView) async -> Bool {
        let selector = NSSelectorFromString("_callAsyncJavaScript:arguments:inFrame:inContentWorld:withUserGesture:completionHandler:")
        guard webView.responds(to: selector) else { return false }
        typealias Call = @convention(c) (AnyObject, Selector, NSString, NSDictionary?, WKFrameInfo?, WKContentWorld, Bool, @escaping @MainActor @convention(block) (Any?, NSError?) -> Void) -> Void
        let call = unsafeBitCast(webView.method(for: selector), to: Call.self)
        return await withCheckedContinuation { continuation in
            call(webView, selector, script as NSString, nil, frame, contentWorld, true) { result, _ in
                continuation.resume(returning: (result as? Bool) == true)
            }
        }
    }

    /// Loads the player's frame again, playing `video` (else the one it
    /// loaded with), from the page it's on: a frame that loads itself again
    /// sends its own address as the referrer, and YouTube, which looks for
    /// the embedding site there, then refuses to play ("This video is
    /// unavailable", error 152). Every frame on that page at the player's
    /// address goes (the same video twice).
    private func reloadPlaying(_ frame: WKFrameInfo, video: String?, in webView: WKWebView) async -> Bool {
        guard let address = frame.request.url?.absoluteString,
              let handle = frame.privateValue(forKey: "_parentFrameHandle") as AnyObject?,
              let page = await Self.frameInfo(for: handle, in: webView) else {
            return false
        }
        do {
            let reloaded = try await webView.callAsyncJavaScript(
                Self.reloadScript, arguments: ["address": address, "video": video ?? NSNull()],
                in: page, contentWorld: Self.contentWorld
            )
            return ((reloaded as? Int) ?? 0) > 0
        } catch {
            logError(.webView, "Couldn't load a YouTube player again signed in: \(error.localizedDescription)",
                     isPrivate: !webView.configuration.websiteDataStore.isPersistent)
            return false
        }
    }

    /// The frame WebKit's handle names (`_frameInfoFromHandle:completionHandler:`, private)
    private static func frameInfo(for handle: AnyObject, in webView: WKWebView) async -> WKFrameInfo? {
        let selector = NSSelectorFromString("_frameInfoFromHandle:completionHandler:")
        guard webView.responds(to: selector) else { return nil }
        typealias FrameInfo = @convention(c) (AnyObject, Selector, AnyObject, @escaping @MainActor @convention(block) (WKFrameInfo?) -> Void) -> Void
        let frameInfo = unsafeBitCast(webView.method(for: selector), to: FrameInfo.self)
        return await withCheckedContinuation { continuation in
            frameInfo(webView, selector, handle) { continuation.resume(returning: $0) }
        }
    }

    // MARK: - Scripts

    private static let requestScript = "try { await document.requestStorageAccess(); return true; } catch (e) { return false; }"

    /// The big play button, else the video itself
    private static let pressPlayScript = #"""
    const button = document.querySelector('.ytp-large-play-button, .ytmCuedOverlayPlayButton');
    if (button) {
        button.click();
        return true;
    }
    const video = document.querySelector('video');
    if (!video) return false;
    try { await video.play(); return true; } catch (e) { return false; }
    """#

    /// In the frame the player is on: its iframes at the player's address,
    /// open shadow roots included, go to it again playing, the video that
    /// was playing in place of the one it loaded with (a site with a list of
    /// videos changes them in one player).
    private static let reloadScript = #"""
    const player = new URL(address);
    player.hash = '';
    const frames = [];
    const collect = root => {
        frames.push(...root.querySelectorAll('iframe'));
        for (const element of root.querySelectorAll('*')) {
            if (element.shadowRoot) collect(element.shadowRoot);
        }
    };
    collect(document);
    let reloaded = 0;
    for (const frame of frames) {
        let url;
        try { url = new URL(frame.src); } catch (e) { continue; }
        url.hash = '';
        if (url.href !== player.href) continue;
        if (video) url.pathname = '/embed/' + video;
        url.searchParams.set('autoplay', '1');
        frame.src = url.href;
        reloaded += 1;
    }
    return reloaded;
    """#

    /// In YouTube's players only (`includeMatchPatternStrings`, private), so
    /// other frames don't get the content world; in every frame, where the
    /// script itself leaves the others, if WebKit hasn't that. Made once and
    /// shared by every configuration.
    private static let userScript: WKUserScript = {
        let selector = NSSelectorFromString("_initWithSource:injectionTime:forMainFrameOnly:includeMatchPatternStrings:excludeMatchPatternStrings:associatedURL:contentWorld:deferRunningUntilNotification:")
        if let method = class_getInstanceMethod(WKUserScript.self, selector),
           let allocated = (WKUserScript.self as AnyObject).perform(NSSelectorFromString("alloc")) {
            // init takes the allocated object and returns its own, retained
            typealias Initialize = @convention(c) (Unmanaged<AnyObject>, Selector, NSString, Int, Bool, NSArray?, NSArray?, NSURL?, WKContentWorld?, Bool) -> Unmanaged<WKUserScript>?
            let initialize = unsafeBitCast(method_getImplementation(method), to: Initialize.self)
            if let script = initialize(allocated, selector, source as NSString, WKUserScriptInjectionTime.atDocumentStart.rawValue,
                                       false, playerAddresses as NSArray, nil, nil, contentWorld, false)?.takeRetainedValue() {
                return script
            }
        }
        return WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: contentWorld)
    }()

    /// The player's own script. It watches for the first video to start
    /// with sound, or a muted one to be unmuted: a press of play, wherever
    /// it was. Signed in already, or not signable, the video plays on
    /// untouched; else it waits, paused, while Klar signs the player in, and
    /// plays on signed out if that fails. The video playing is the one the
    /// page's media session shows (YouTube's artwork for it), unless an ad
    /// is (the player's `ad-showing`): YouTube's ads are videos of its own,
    /// in the same element, and the player's own video is then kept. Loaded
    /// again signed in, if it hasn't started playing a moment later (the tab
    /// refused it sound) and shows its play button, Klar presses that.
    private static let source = #"""
    (() => {
        if (window.top === window) return;
        const host = location.hostname;
        if ((host !== 'www.youtube.com' && host !== 'youtube.com') || !location.pathname.startsWith('/embed/')) return;
        const handler = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.klarYouTubeSignIn;
        if (!handler || typeof document.hasStorageAccess !== 'function') return;
        const playButtons = '.ytp-large-play-button, .ytmCuedOverlayPlayButton';

        let signsIn;
        const answer = Promise.all([
            document.hasStorageAccess().catch(() => true),
            handler.postMessage('state').catch(() => null),
        ]).then(([hasAccess, state]) => {
            if (state && state.resume) pressPlayIfRefused();
            return (signsIn = !hasAccess && !!(state && state.canSignIn));
        });
        let started = false;

        function pressPlayIfRefused() {
            let playing = false;
            document.addEventListener('playing', () => { playing = true; }, true);
            const begin = Date.now();
            const timer = setInterval(() => {
                const elapsed = Date.now() - begin;
                if (playing || elapsed > 15000) return clearInterval(timer);
                const video = document.querySelector('video');
                if (elapsed > 1500 && video && video.paused && document.querySelector(playButtons)) {
                    clearInterval(timer);
                    handler.postMessage('play').catch(() => {});
                }
            }, 250);
        }

        function playingVideo() {
            const player = document.querySelector('.html5-video-player');
            if (player && (player.classList.contains('ad-showing') || player.classList.contains('ad-interrupting'))) return null;
            const metadata = navigator.mediaSession && navigator.mediaSession.metadata;
            for (const artwork of (metadata && metadata.artwork) || []) {
                const match = /ytimg\.com\/vi(?:_webp)?\/([\w-]{11})\//.exec(artwork.src);
                if (match) return match[1];
            }
            return null;
        }

        function onStart(media) {
            started = true;
            if (signsIn === false) return;
            const video = playingVideo();
            media.pause();
            answer.then(should => should && handler.postMessage({ action: 'signIn', video: video }))
                .catch(() => false)
                .then(reloaded => { if (reloaded !== true) media.play().catch(() => {}); });
        }

        document.addEventListener('play', event => {
            const media = event.target;
            if (!started && media instanceof HTMLMediaElement && !media.muted) onStart(media);
        }, true);
        document.addEventListener('volumechange', event => {
            const media = event.target;
            if (!started && media instanceof HTMLMediaElement && !media.muted && !media.paused) onStart(media);
        }, true);
    })();
    """#
}
