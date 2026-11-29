import Foundation

// MARK: - Tab Media State

class TabMediaState: ObservableObject {
    @Published var isPlayingMedia: Bool = false
    @Published var isMediaMuted: Bool = false
    @Published var isMediaPaused: Bool = false
    @Published var lastDetectionTime: Date = Date()
    /// Left out of the Now Playing preview (its close button, or Hide Mini
    /// Player) while what plays in it goes on, until it's shown again from
    /// the tab's menu or the tab opens another page
    @Published var isHiddenFromNowPlaying: Bool = false

    /// Whether this tab has active media (playing, paused, or muted)
    var hasActiveMedia: Bool {
        isPlayingMedia || isMediaPaused || isMediaMuted
    }

    func updatePlaybackState(_ isPlaying: Bool) {
        if isPlayingMedia != isPlaying {
            // When media resumes playing, clear the paused flag
            if isPlaying {
                isMediaPaused = false
            }
            isPlayingMedia = isPlaying
            lastDetectionTime = Date()
        }
    }
    
    func updateMuteState(_ isMuted: Bool) {
        if isMediaMuted != isMuted {
            isMediaMuted = isMuted
            lastDetectionTime = Date()
        }
    }
}
