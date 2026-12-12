import Foundation

public enum StreamAudioFormat: String, CaseIterable, Sendable {
    case atmos, dolby, lossless, aac

    public var title: String {
        switch self {
        case .atmos: return "杜比全景声"
        case .dolby: return "杜比音效"
        case .lossless: return "Hi-Res 无损"
        case .aac: return "AAC"
        }
    }
}

public struct StreamPreferences: Sendable {
    /// Preferred `codecid` (7 AVC, 12 HEVC, 13 AV1). Falls back when the video lacks it.
    public var preferredCodec: Int
    /// Codecs the device can decode in hardware.
    public var supportedCodecs: Set<Int>
    /// Highest qn to offer (0 = no cap).
    public var maxQuality: Int
    /// Offer only the single best variant instead of a bandwidth ladder.
    public var onlyHighest: Bool
    /// After a playback failure, only try strictly lower quality IDs on this page.
    public var belowQuality: Int?
    /// 过滤 60 帧以上: drop high-frame-rate variants (Bilibili's 60 fps qn 74/116) for TVs that stutter on them.
    public var filterHighFramerate: Bool
    /// HDR10 (qn 125) when the display path supports it.
    public var allowHDR: Bool
    /// Dolby Vision (qn 126) when the device supports it.
    public var allowDolbyVision: Bool
    public var preferDolbyAudio: Bool
    /// FLAC (Hi-Res 无损) when the video has it and Dolby isn't chosen.
    public var preferLosslessAudio: Bool
    /// A quality the user picked manually; overrides adaptive selection.
    public var manualQuality: Int?
    public var manualAudio: StreamAudioFormat?
    public var failedAudioFormats: Set<StreamAudioFormat>

    public init(preferredCodec: Int = 12, supportedCodecs: Set<Int> = [7, 12], maxQuality: Int = 0, onlyHighest: Bool = false,
                filterHighFramerate: Bool = false, allowHDR: Bool = false, allowDolbyVision: Bool = false,
                preferDolbyAudio: Bool = true, preferLosslessAudio: Bool = false, manualQuality: Int? = nil,
                manualAudio: StreamAudioFormat? = nil, failedAudioFormats: Set<StreamAudioFormat> = [])
    {
        self.allowDolbyVision = allowDolbyVision
        self.preferLosslessAudio = preferLosslessAudio
        self.preferredCodec = preferredCodec
        self.supportedCodecs = supportedCodecs
        self.maxQuality = maxQuality
        self.onlyHighest = onlyHighest
        self.filterHighFramerate = filterHighFramerate
        self.allowHDR = allowHDR
        self.preferDolbyAudio = preferDolbyAudio
        self.manualQuality = manualQuality
        self.manualAudio = manualAudio
        self.failedAudioFormats = failedAudioFormats
    }
}

public struct StreamSelection: Equatable, Sendable {
    /// Video variants of one codec family, best first. AVPlayer switches between them by bandwidth.
    public var videos: [DashStream]
    public var audio: DashStream
    public var audioIsAtmos = false
    public var thumbnailVideo: DashStream?

    public init(videos: [DashStream], audio: DashStream, audioIsAtmos: Bool = false, thumbnailVideo: DashStream? = nil) {
        self.videos = videos
        self.audio = audio
        self.audioIsAtmos = audioIsAtmos
        self.thumbnailVideo = thumbnailVideo
    }

    // API hints select the candidate track. Verify JOC in dec3 or the audio frames before signaling it in HLS.
    func resolvedAudioFormat(_ info: AudioInitInfo?) -> StreamAudioFormat {
        guard audio.isDolbyAudio else { return audioFormat }
        return info?.jocComplexity != nil ? .atmos : .dolby
    }

    public var audioFormat: StreamAudioFormat {
        if audio.isDolbyAudio { return audioIsAtmos ? .atmos : .dolby }
        return audio.isFLACAudio ? .lossless : .aac
    }

    public var hasHDR: Bool { videos.contains(where: \.isHDR) }
}

public enum StreamSelector {
    static let codecFallbackOrder = [12, 7, 13]
    /// Anything above this counts as high frame rate (Bilibili offers 24/25/30 and 50/60).
    static let highFrameRateThreshold = 40.0

    private static func candidates(_ info: PlayInfo, _ prefs: StreamPreferences) -> [DashStream] {
        info.videos.filter { stream in
            guard stream.id < (prefs.belowQuality ?? Int.max),
                  prefs.supportedCodecs.contains(stream.codecID),
                  !prefs.filterHighFramerate || stream.frameRate <= highFrameRateThreshold
            else { return false }
            if stream.isHDR {
                return (prefs.maxQuality == 0 || prefs.maxQuality >= 120)
                    && (stream.isDolbyVision ? prefs.allowDolbyVision : prefs.allowHDR)
            }
            return prefs.maxQuality == 0 || stream.id <= prefs.maxQuality
        }
    }

    public static func qualityIDs(_ info: PlayInfo, _ prefs: StreamPreferences) -> [Int] {
        Set(candidates(info, prefs).map(\.id)).sorted(by: >)
    }

    public static func hdrQualityIDs(_ info: PlayInfo, _ prefs: StreamPreferences) -> Set<Int> {
        Set(candidates(info, prefs).filter(\.isHDR).map(\.id))
    }

    public static func select(_ info: PlayInfo, _ prefs: StreamPreferences) -> StreamSelection? {
        let eligible = candidates(info, prefs)
        let hdrCandidates = eligible.filter(\.isHDR)
        var candidates = eligible.filter { !$0.isHDR }
        let thumbnail = candidates.min {
            ($0.codecID == 7 ? 0 : 1, $0.bandwidth) < ($1.codecID == 7 ? 0 : 1, $1.bandwidth)
        }
        if prefs.onlyHighest {
            // Pin one quality so AVPlayer cannot silently switch down before a failure.
            // Prefer the requested codec within a tier, never at the cost of a better tier.
            let ids = Set(eligible.map(\.id))
            let wanted = prefs.manualQuality.flatMap { ids.contains($0) ? $0 : nil }
            guard let id = wanted ?? ids.max() else { return nil }
            let tier = eligible.filter { $0.id == id }
            for codec in [prefs.preferredCodec] + codecFallbackOrder {
                if let best = tier.filter({ $0.codecID == codec }).max(by: { $0.bandwidth < $1.bandwidth }) {
                    return selection([best], info, prefs, thumbnail: thumbnail)
                }
            }
            return nil
        }
        // A manual HDR pick can switch codecs without mixing codec families in the HLS ladder.
        if let manual = prefs.manualQuality, let hdr = hdrCandidates.filter({ $0.id == manual }).max(by: { $0.bandwidth < $1.bandwidth }) {
            return selection([hdr], info, prefs, thumbnail: thumbnail)
        }

        // One codec family per master playlist keeps ABR switches seamless.
        let order = [prefs.preferredCodec] + codecFallbackOrder.filter { $0 != prefs.preferredCodec }
        let best = Dictionary(grouping: candidates, by: \.codecID).mapValues { $0.map(\.id).max() ?? 0 }
        guard let top = best.values.max() else {
            guard let hdr = hdrCandidates.max(by: { ($0.isDolbyVision ? 1 : 0, $0.bandwidth) < ($1.isDolbyVision ? 1 : 0, $1.bandwidth) }) else { return nil }
            return selection([hdr], info, prefs, thumbnail: thumbnail)
        }
        // A preferred HEVC/AV1 family that tops out lower than another family (Bilibili transcodes
        // HEVC late, so new uploads may have AVC 1080P but HEVC only 480P) loses to the better one.
        // An explicit AVC preference is honoured as-is: users pick it for compatibility.
        let family: Int
        if let preferredBest = best[prefs.preferredCodec], preferredBest == top || prefs.preferredCodec == 7 {
            family = prefs.preferredCodec
        } else {
            guard let f = order.first(where: { best[$0] == top }) else { return nil }
            family = f
        }
        candidates = candidates.filter { $0.codecID == family }
        // HDR/DV are HEVC: only stacked on an HEVC ladder (one codec family per master).
        let hdr = hdrCandidates.filter { $0.codecID == family }
            .max { ($0.isDolbyVision ? 1 : 0, $0.bandwidth) < ($1.isDolbyVision ? 1 : 0, $1.bandwidth) }

        // Best stream per quality id, highest quality first.
        var bestPerID: [Int: DashStream] = [:]
        for s in candidates where (bestPerID[s.id]?.bandwidth ?? -1) < s.bandwidth {
            bestPerID[s.id] = s
        }
        var videos = bestPerID.values.sorted { ($0.id, $0.bandwidth) > ($1.id, $1.bandwidth) }

        if let manual = prefs.manualQuality {
            // The exact quality, or the best one below it; if none, stay adaptive.
            let picked = videos.drop { $0.id > manual }.prefix(1)
            if !picked.isEmpty { videos = Array(picked) }
        } else {
            if let hdr { videos.insert(hdr, at: 0) }
        }
        return selection(videos, info, prefs, thumbnail: thumbnail)
    }

    public static func audioFormats(_ info: PlayInfo, _ prefs: StreamPreferences) -> [StreamAudioFormat] {
        audioChoices(info, prefs).map(\.format)
    }

    private static func audioChoices(_ info: PlayInfo, _ prefs: StreamPreferences) -> [(format: StreamAudioFormat, track: DashStream)] {
        let dolby = info.dolbyAudios.filter(\.isDolbyAudio)
        let atmos = dolby.filter { info.dolbyIsAtmos || $0.codecs.lowercased().hasPrefix("ec+3") }
        let surround = info.dolbyIsAtmos ? [] : dolby.filter { !$0.codecs.lowercased().hasPrefix("ec+3") }
        let tracks: [(StreamAudioFormat, DashStream?)] = [
            (.atmos, prefs.preferDolbyAudio ? atmos.max { $0.bandwidth < $1.bandwidth } : nil),
            (.dolby, prefs.preferDolbyAudio ? surround.max { $0.bandwidth < $1.bandwidth } : nil),
            (.lossless, prefs.preferLosslessAudio ? info.flacAudio : nil),
            (.aac, info.audios.max { $0.bandwidth < $1.bandwidth }),
        ]
        return tracks.compactMap { format, track in
            guard let track, !prefs.failedAudioFormats.contains(format) else { return nil }
            return (format, track)
        }
    }

    private static func selection(_ videos: [DashStream], _ info: PlayInfo, _ prefs: StreamPreferences,
                                  thumbnail: DashStream?) -> StreamSelection?
    {
        let choices = audioChoices(info, prefs)
        guard let audio = choices.first(where: { $0.format == prefs.manualAudio }) ?? choices.first else { return nil }
        return StreamSelection(videos: videos, audio: audio.track, audioIsAtmos: audio.format == .atmos, thumbnailVideo: thumbnail)
    }
}

/// CDN host handling (CDN 策略).
public enum CDN {
    /// MCDN / PCDN (peer or edge caches) are the usual cause of stalls and "server not found" errors.
    public static func isPCDN(_ url: String) -> Bool {
        guard let components = URLComponents(string: url), let host = components.host?.lowercased() else { return false }
        if host.split(separator: ".").allSatisfy({ Int($0) != nil }) { return true } // bare IPv4
        if host.contains("mcdn.bilivideo") || host.hasSuffix("szbdyd.com") { return true }
        if let port = components.port, port != 443, port != 80 { return true }
        return false
    }

    /// Orders candidate URLs. With `preferOfficial`, official upos/akamai mirrors come first
    /// and MCDN/PCDN last; otherwise the server's order is kept.
    public static func ordered(_ urls: [String], preferOfficial: Bool) -> [String] {
        ordered(urls, policy: CDNPolicy(preferOfficial: preferOfficial), badHosts: [])
    }
}

public enum HLSPlaylist {
    /// DASH `bandwidth` is an average; HLS BANDWIDTH is a peak. Declaring the average makes AVPlayer
    /// see every segment as "over budget" and mis-steer ABR, so declare ~1.5× as the peak.
    static func peak(_ average: Int) -> Int { average * 3 / 2 }

    /// Master playlist. With `mirrors > 1` every variant is listed once per CDN mirror (HLS redundant
    /// streams), each mirror with its own audio group, so AVPlayer fails over to the next mirror by itself
    /// when one stops serving mid-playback.
    ///
    /// The system transport bar reads thumbnails from an HLS I-frame rendition.
    public static func master(_ selection: StreamSelection, mirrors: Int = 1,
                              iFrameVariant: Int? = nil, iFrameURI: String? = nil, iFrameStream: DashStream? = nil,
                              startVariant: Int? = nil, audioInfo: AudioInitInfo? = nil,
                              attributes: (Int) -> (codecs: String, supplemental: String?, range: String)? = { _ in nil },
                              videoURI: (_ variant: Int, _ mirror: Int) -> String,
                              audioURI: (_ mirror: Int) -> String) -> String
    {
        // The first listed variant is where AVPlayer starts.
        var order = Array(selection.videos.indices)
        if let s = startVariant, order.contains(s) { order.removeAll { $0 == s }; order.insert(s, at: 0) }
        let audio = selection.audio
        let format: StreamAudioFormat = selection.resolvedAudioFormat(audioInfo)
        let audioCodecs: String
        let channels: String
        switch format {
        case .atmos:
            audioCodecs = "ec-3"
            channels = audioInfo?.jocComplexity.map { "\($0)/JOC" } ?? ""
        case .dolby:
            audioCodecs = "ec-3"
            channels = audioInfo?.channels.map(String.init) ?? ""
        case .lossless:
            audioCodecs = "fLaC"
            channels = String(audioInfo?.channels ?? 2)
        case .aac:
            audioCodecs = audio.codecs.isEmpty ? "mp4a.40.2" : audio.codecs
            channels = "2"
        }
        let name = format == .aac ? "立体声" : format.title
        let channelAttribute = channels.isEmpty ? "" : #",CHANNELS="\#(channels)""#
        var lines = ["#EXTM3U", "#EXT-X-VERSION:7", "#EXT-X-INDEPENDENT-SEGMENTS"]
        for m in 0 ..< max(1, mirrors) {
            lines.append(#"#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aud\#(m)",NAME="\#(name)",DEFAULT=YES,AUTOSELECT=YES\#(channelAttribute),URI="\#(audioURI(m))""#)
        }
        for m in 0 ..< max(1, mirrors) {
            for i in order {
                let v = selection.videos[i]
                let hls = attributes(i) ?? v.hlsVideo
                var attrs = [
                    "BANDWIDTH=\(peak(v.bandwidth + audio.bandwidth))",
                    "AVERAGE-BANDWIDTH=\(v.bandwidth + audio.bandwidth)",
                    #"CODECS="\#(hls.codecs),\#(audioCodecs)""#,
                    "RESOLUTION=\(v.width)x\(v.height)",
                    #"AUDIO="aud\#(m)""#,
                    "VIDEO-RANGE=\(hls.range)",
                ]
                if let supplemental = hls.supplemental { attrs.append(#"SUPPLEMENTAL-CODECS="\#(supplemental)""#) }
                if v.frameRate > 0 { attrs.append(String(format: "FRAME-RATE=%.3f", v.frameRate)) }
                lines.append("#EXT-X-STREAM-INF:" + attrs.joined(separator: ","))
                lines.append(videoURI(i, m))
            }
        }
        if let iFrameStream, let iFrameURI {
            lines.append(iFrameRendition(iFrameStream, hls: iFrameStream.hlsVideo, uri: iFrameURI))
        } else if let i = iFrameVariant, selection.videos.indices.contains(i) {
            let v = selection.videos[i]
            let hls = attributes(i) ?? v.hlsVideo
            lines.append(iFrameRendition(v, hls: hls, uri: iFrameURI ?? videoURI(i, 0)))
        }
        return lines.joined(separator: "\n") + "\n"
    }

    private static func iFrameRendition(_ stream: DashStream, hls: (codecs: String, supplemental: String?, range: String),
                                        uri: String) -> String
    {
        var attributes = [
            "BANDWIDTH=\(peak(stream.bandwidth))",
            #"CODECS="\#(hls.codecs)""#,
            "RESOLUTION=\(stream.width)x\(stream.height)",
            "VIDEO-RANGE=\(hls.range)",
            #"URI="\#(uri)""#,
        ]
        if let supplemental = hls.supplemental { attributes.append(#"SUPPLEMENTAL-CODECS="\#(supplemental)""#) }
        return "#EXT-X-I-FRAME-STREAM-INF:" + attributes.joined(separator: ",")
    }

    /// Media playlist addressing byte ranges of one fMP4 file. `iFramesOnly` makes it the I-frame
    /// playlist for scrubbing thumbnails: each fragment starts with a keyframe, and AVFoundation
    /// decodes that first frame (whole fragments of the lowest variant are small).
    public static func media(_ stream: DashStream, url: String, index: SegmentIndex, iFramesOnly: Bool = false) -> String {
        var lines = [
            "#EXTM3U",
            "#EXT-X-VERSION:7",
            "#EXT-X-TARGETDURATION:\(Int(index.maxDuration.rounded(.up)))",
            "#EXT-X-MEDIA-SEQUENCE:0",
            "#EXT-X-PLAYLIST-TYPE:VOD",
            iFramesOnly ? "#EXT-X-I-FRAMES-ONLY" : "#EXT-X-INDEPENDENT-SEGMENTS",
            #"#EXT-X-MAP:URI="\#(url)",BYTERANGE="\#(stream.initRange.count)@\#(stream.initRange.lowerBound)""#,
        ]
        for segment in index.segments {
            lines.append(String(format: "#EXTINF:%.5f,", segment.duration))
            lines.append("#EXT-X-BYTERANGE:\(segment.length)@\(segment.offset)")
            lines.append(url)
        }
        lines.append("#EXT-X-ENDLIST")
        return lines.joined(separator: "\n") + "\n"
    }
}
