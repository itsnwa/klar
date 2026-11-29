import Foundation
import WebKit

// MARK: - Media Control Service

class MediaControlService {
    static let shared = MediaControlService()

    /// How long a page out of sight goes without anything audible before
    /// its Web Audio is suspended: a running AudioContext keeps the audio
    /// device open, and the Mac awake, even while it renders silence.
    static let silentAudioDelay: TimeInterval = 30

    /// The reply handler a page asks whether its audio has been idle that
    /// long (`AudioIdleMessageHandler`).
    static let audioIdleMessageName = "klarAudioIdle"

    private init() {}

    // MARK: - JavaScript Generation

    /// The media control script, in every frame: Web Audio in frames is
    /// tracked too, so it can be let go of once it's idle out of sight
    /// (mute and pause/resume only reach the main frame's).
    func generateMediaControlScript() -> String {
        return """
        (function() {
            'use strict';
            if (window.__mediaControl) return;
            const isMainFrame = window.top === window;
            const silentAudioDelay = \(Int(Self.silentAudioDelay * 1000));
            const audioIdleHandler = window.webkit && window.webkit.messageHandlers
                && window.webkit.messageHandlers.\(Self.audioIdleMessageName);

            // Holds tracked media elements weakly, so tracking never keeps a
            // removed <video> or a finished `new Audio()` alive. Dead refs are
            // swept whenever the list doubles, which keeps add() amortised O(1).
            class WeakList {
                constructor() {
                    this.refs = [];
                    this.members = new WeakSet();
                    this.sweepAt = 64;
                }
                // Returns true the first time a value is added.
                add(value) {
                    if (this.members.has(value)) return false;
                    this.members.add(value);
                    this.refs.push(new WeakRef(value));
                    if (this.refs.length >= this.sweepAt) {
                        this.refs = this.refs.filter(ref => ref.deref() !== undefined);
                        this.sweepAt = Math.max(64, this.refs.length * 2);
                    }
                    return true;
                }
                forEach(callback) {
                    for (const ref of this.refs) {
                        const value = ref.deref();
                        if (value !== undefined) callback(value);
                    }
                }
            }

            // Global media control state. AudioContexts stay strongly held
            // until they close (WebKit keeps an unclosed one alive anyway):
            // one Klar suspended must be resumable. Gain nodes are held
            // weakly, since pages such as games make one per sound, and
            // strongly only while muted (`mutedGainNodes`, with the gain each
            // had): a muted node the page keeps no reference to still carries
            // audio, and must be unmutable. Closed ones are dropped whenever
            // another context is created or mute changes.
            //
            // `suspendedBy`: the contexts Klar suspended, each with why
            // ('mute', 'pause', 'idle'). Klar only suspends a running one,
            // and resumes it once the last reason goes, so it never starts
            // one the page suspended itself or never started. One the page
            // resumes is the page's again. `liveContexts` play a media
            // stream (a call), whose silence isn't idle.
            window.__mediaControl = {
                isMuted: false,
                audioContexts: [],
                suspendedBy: new Map(),
                suspending: new WeakSet(),
                liveContexts: new WeakSet(),
                gainNodes: new WeakList(),
                mutedGainNodes: new Map(),
                mediaElements: new WeakList(),
                originalValues: new WeakMap()
            };

            const mc = window.__mediaControl;

            function pruneClosedContexts() {
                mc.audioContexts = mc.audioContexts.filter(ctx => {
                    try { return ctx.state !== 'closed'; } catch(e) { return false; }
                });
                for (const ctx of mc.suspendedBy.keys()) {
                    if (!mc.audioContexts.includes(ctx)) mc.suspendedBy.delete(ctx);
                }
                for (const node of mc.mutedGainNodes.keys()) {
                    let isOpen = false;
                    try { isOpen = node.context.state !== 'closed'; } catch(e) {}
                    if (!isOpen) mc.mutedGainNodes.delete(node);
                }
            }

            // Suspends a running context for `reason`, or adds the reason to
            // one Klar already holds suspended.
            mc.hold = function(context, reason) {
                let reasons = mc.suspendedBy.get(context);
                if (!reasons) {
                    if (context.state !== 'running') return;
                    reasons = new Set();
                    mc.suspendedBy.set(context, reasons);
                    mc.suspending.add(context);
                    context.suspend().catch(() => {}).finally(() => mc.suspending.delete(context));
                }
                reasons.add(reason);
            };

            // Drops `reason`, and resumes the context if it was the last.
            mc.release = function(context, reason) {
                const reasons = mc.suspendedBy.get(context);
                if (!reasons || !reasons.delete(reason) || reasons.size) return;
                mc.suspendedBy.delete(context);
                if (context.state === 'suspended') context.resume().catch(() => {});
            };

            function contextStateChanged(context) {
                // Running again, not by Klar's own suspend still under way:
                // the page resumed it.
                if (context.state === 'running' && !mc.suspending.has(context)) {
                    mc.suspendedBy.delete(context);
                    scheduleIdleCheck();
                } else if (context.state === 'closed') {
                    mc.suspendedBy.delete(context);
                }
            }

            // MARK: - Silent Audio Out of Sight

            // A running AudioContext keeps the audio device open (and the
            // Mac awake) even while it renders silence, as one a page set up
            // for later sounds, or a script left behind, does. Once the page
            // is out of sight and Klar says the tab has played nothing
            // audible for `silentAudioDelay`, its running contexts are
            // suspended ('idle'), until the page shows again or starts a
            // sound in one.
            let idleTimer = 0;

            function releasableContexts() {
                return mc.audioContexts.filter(ctx =>
                    ctx.state === 'running' && !mc.suspendedBy.has(ctx) && !mc.liveContexts.has(ctx));
            }

            // Only with a running context to let go of: a page without one
            // (most) sets no timer as it goes out of sight. One that starts
            // running later schedules it then (contextStateChanged).
            function scheduleIdleCheck() {
                if (idleTimer || !audioIdleHandler || document.visibilityState !== 'hidden') return;
                if (!releasableContexts().length) return;
                idleTimer = setTimeout(checkIdle, silentAudioDelay);
            }

            function checkIdle() {
                idleTimer = 0;
                if (document.visibilityState !== 'hidden') return;
                pruneClosedContexts();
                if (!releasableContexts().length) return;
                audioIdleHandler.postMessage('idle').then(isIdle => {
                    if (document.visibilityState !== 'hidden') return;
                    if (isIdle === true) {
                        releasableContexts().forEach(ctx => mc.hold(ctx, 'idle'));
                    } else {
                        scheduleIdleCheck();
                    }
                }, () => {});
            }

            // Resumes a context suspended for being idle, as the page
            // starts a sound in it. Once it's running again, it's checked
            // again (contextStateChanged).
            function wake(context) {
                const reasons = mc.suspendedBy.get(context);
                if (!reasons || !reasons.has('idle')) return;
                mc.release(context, 'idle');
            }

            document.addEventListener('visibilitychange', () => {
                if (document.visibilityState === 'hidden') {
                    scheduleIdleCheck();
                    return;
                }
                clearTimeout(idleTimer);
                idleTimer = 0;
                for (const ctx of [...mc.suspendedBy.keys()]) mc.release(ctx, 'idle');
            });

            function setupSourceStartWaking() {
                const sources = [window.AudioScheduledSourceNode, window.AudioBufferSourceNode,
                                 window.OscillatorNode, window.ConstantSourceNode];
                for (const Source of sources) {
                    if (!Source || !Object.prototype.hasOwnProperty.call(Source.prototype, 'start')) continue;
                    const originalStart = Source.prototype.start;
                    Source.prototype.start = function(...args) {
                        if (mc.suspendedBy.size) {
                            try { wake(this.context); } catch (e) {}
                        }
                        return originalStart.apply(this, args);
                    };
                }
            }

            function muteGainNode(gainNode) {
                if (mc.mutedGainNodes.has(gainNode)) return;
                try {
                    mc.mutedGainNodes.set(gainNode, gainNode.gain.value);
                    gainNode.gain.value = 0;
                } catch (e) {}
            }

            // Initialize media control system. Muting `new Audio()` and media
            // that plays is the main frame's (mute only reaches it).
            function initializeMediaControl() {
                setupAudioContextInterception();
                setupSourceStartWaking();
                if (isMainFrame) {
                    setupAudioConstructorInterception();
                    setupPlaybackTracking();
                }
            }

            // MARK: - Audio Context Interception

            function setupAudioContextInterception() {
                const OriginalAudioContext = window.AudioContext || window.webkitAudioContext;
                if (!OriginalAudioContext) return;

                function TrackedAudioContext(...args) {
                    // With new.target, a page's subclass of AudioContext
                    // gets an instance of itself.
                    const context = Reflect.construct(OriginalAudioContext, args, new.target || OriginalAudioContext);
                    pruneClosedContexts();
                    mc.audioContexts.push(context);
                    context.addEventListener('statechange', () => contextStateChanged(context));

                    // Override createGain
                    const originalCreateGain = context.createGain.bind(context);
                    context.createGain = function() {
                        const gainNode = originalCreateGain();
                        mc.gainNodes.add(gainNode);

                        // Apply current mute state
                        if (mc.isMuted) {
                            muteGainNode(gainNode);
                        }

                        return gainNode;
                    };

                    // Override createMediaElementSource (SoundCloud's main method)
                    const originalCreateMediaElementSource = context.createMediaElementSource.bind(context);
                    context.createMediaElementSource = function(mediaElement) {
                        const source = originalCreateMediaElementSource(mediaElement);
                        // Often a never-inserted element, so this may be the
                        // only place it is seen.
                        trackMediaElement(mediaElement);
                        // Its sound goes through the context: playing it
                        // wakes the context if it was let go of while idle.
                        mediaElement.addEventListener('play', () => wake(context));
                        return source;
                    };

                    // A call's audio: never idle, however quiet.
                    for (const name of ['createMediaStreamSource', 'createMediaStreamTrackSource',
                                        'createMediaStreamDestination']) {
                        if (typeof context[name] !== 'function') continue;
                        const original = context[name].bind(context);
                        context[name] = function(...args) {
                            mc.liveContexts.add(context);
                            wake(context);
                            return original(...args);
                        };
                    }

                    return context;
                }

                // The same prototype, so `instanceof AudioContext` holds for
                // its instances; and the static properties.
                TrackedAudioContext.prototype = OriginalAudioContext.prototype;
                Object.setPrototypeOf(TrackedAudioContext, OriginalAudioContext);

                // Replace constructors
                if (window.AudioContext) {
                    window.AudioContext = TrackedAudioContext;
                }
                if (window.webkitAudioContext) {
                    window.webkitAudioContext = TrackedAudioContext;
                }
            }

            // MARK: - Audio Constructor Interception

            function setupAudioConstructorInterception() {
                // Override Audio constructor (covers new Audio() calls)
                const OriginalAudio = window.Audio;
                if (OriginalAudio) {
                    window.Audio = function(...args) {
                        const audio = new OriginalAudio(...args);
                        trackMediaElement(audio);
                        return audio;
                    };
                }
                // Note: document.createElement is intentionally NOT overridden.
                // Media in the document is tracked when it plays (see
                // setupPlaybackTracking) without the cost of intercepting all
                // element creation.
            }

            function trackMediaElement(element) {
                // Originals are captured once, the first time an element is seen,
                // so a later sighting can't record our own muted state as the
                // page's.
                if (mc.mediaElements.add(element)) {
                    mc.originalValues.set(element, { muted: element.muted, volume: element.volume });
                }

                // Apply current mute state
                if (mc.isMuted) {
                    element.muted = true;
                }
            }

            // MARK: - Playback Tracking

            function setupPlaybackTracking() {
                // Track document media when it starts playing instead of watching
                // every DOM insertion: no per-mutation work, and it also works in
                // hidden tabs, where the old animation-frame batching never ran
                // (and kept every added node queued). Media that hasn't played
                // is picked up by __muteMedia's document sweep. Capture phase
                // because media events don't bubble.
                document.addEventListener('play', event => {
                    const element = event.target;
                    if (element && (element.tagName === 'AUDIO' || element.tagName === 'VIDEO')) {
                        trackMediaElement(element);
                    }
                }, true);
            }

            // MARK: - Global Mute Control

            window.__muteMedia = function(shouldMute) {
                mc.isMuted = shouldMute;

                // Drop closed contexts before iterating
                pruneClosedContexts();

                // Method 1: Suspend/Resume AudioContexts: unmuting resumes
                // only those muting suspended.
                mc.audioContexts.forEach(context => {
                    try {
                        if (shouldMute) {
                            mc.hold(context, 'mute');
                        } else {
                            mc.release(context, 'mute');
                        }
                    } catch (e) {}
                });

                // Method 2: Control Gain Nodes. Each is given back the gain
                // it had when muted, which the page may have changed since
                // creating it.
                if (shouldMute) {
                    mc.gainNodes.forEach(muteGainNode);
                } else {
                    mc.mutedGainNodes.forEach((gain, gainNode) => {
                        try { gainNode.gain.value = gain; } catch (e) {}
                    });
                    mc.mutedGainNodes.clear();
                }

                // Method 3: Control Media Elements — everything tracked
                // (`new Audio()`, Web Audio sources, media that has played)
                // plus any media currently in the DOM.
                document.querySelectorAll('audio, video').forEach(trackMediaElement);
                mc.mediaElements.forEach(element => {
                    try {
                        if (shouldMute) {
                            element.muted = true;
                            element.volume = 0;
                        } else {
                            const original = mc.originalValues.get(element) || { muted: false, volume: 1 };
                            element.muted = original.muted;
                            element.volume = original.volume;
                        }
                    } catch (e) {}
                });
            };

            // MARK: - Initialization

            initializeMediaControl();

        })();
        """
    }
    
    // MARK: - Mute Control
    
    func generateMuteScript(shouldMute: Bool) -> String {
        return """
        // Media Control Mute Operation
        if (typeof window.__muteMedia === 'function') {
            window.__muteMedia(\(shouldMute));
        } else {
            // Fallback mute control
            document.querySelectorAll('audio, video').forEach(element => {
                element.muted = \(shouldMute);
                if (\(shouldMute)) {
                    element.volume = 0;
                } else {
                    element.volume = 1;
                }
            });
        }
        """
    }

    func generatePauseResumeScript(shouldPause: Bool) -> String {
        return """
        (function() {
            document.querySelectorAll('audio, video').forEach(element => {
                try {
                    if (\(shouldPause)) {
                        if (!element.paused) element.pause();
                    } else {
                        if (element.paused && element.readyState > 0) element.play();
                    }
                } catch(e) {}
            });
            // Also handle AudioContexts: resuming only those pausing
            // suspended.
            const mc = window.__mediaControl;
            if (mc && mc.hold) {
                mc.audioContexts.forEach(ctx => {
                    try {
                        if (\(shouldPause)) {
                            mc.hold(ctx, 'pause');
                        } else {
                            mc.release(ctx, 'pause');
                        }
                    } catch(e) {}
                });
            }
        })();
        """
    }
}
