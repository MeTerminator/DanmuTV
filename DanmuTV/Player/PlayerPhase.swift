import BiliKit

/// What an item plays: the request (its ids are what progress is saved under) and, for 互动视频, the story module.
struct PlaybackTarget {
    var request: PlayRequest
    var story: StorySession?
    var fallbacks = PlaybackFallbacks()
}

typealias PlayerPhase = PlaybackPhase<PlaybackTarget>

/// What already failed on a page, avoided when it reloads (HDR 播放失败时自动降级 and friends).
struct PlaybackFallbacks {
    /// A decode failure on HEVC/AV1: retry with AVC.
    var forceAVC = false
    /// Never retry a failed quality or a higher one during automatic recovery.
    var belowQuality: Int?
    var refreshedURLs = false
    /// Audio formats that failed for this page.
    var failedAudioFormats: Set<StreamAudioFormat> = []
}
