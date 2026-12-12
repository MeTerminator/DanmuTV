import Foundation

/// What the init segment (moov) says about a video track — the only reliable source for
/// Dolby Vision profile/compatibility and HDR transfer function.
public struct VideoInitInfo: Equatable, Sendable {
    /// Sample entry four-cc: hvc1, hev1, dvh1, dvhe, avc1, av01…
    public var sampleEntry: String
    /// From dvcC/dvvC.
    public var dvProfile: Int?
    public var dvLevel: Int?
    /// dv_bl_signal_compatibility_id: 0 none (profile 5), 1 HDR10/PQ, 2 SDR, 4 HLG.
    public var dvCompatibility: Int?
    /// colr nclx transfer_characteristics: 1 BT.709, 16 PQ, 18 HLG.
    public var transfer: Int?
    /// hvcC general_level_idc (e.g. 153 = level 5.1).
    public var hevcLevel: Int?
    /// hvcC general_profile_idc (2 = Main 10).
    public var hevcProfile: Int?

    public var isDolbyVision: Bool { dvProfile != nil }

    /// HLS attributes per Apple's HLS Authoring Specification.
    public func hls(fallbackCodecs: String, fallbackRange: String = "SDR") -> (codecs: String, supplemental: String?, range: String) {
        let baseRange: String
        switch transfer {
        case 16: baseRange = "PQ"
        case 18: baseRange = "HLG"
        case 1: baseRange = "SDR"
        default: baseRange = fallbackRange
        }
        let level = hevcLevel ?? 153
        let hevcCodecs = "hvc1.\(hevcProfile ?? 2).4.L\(level).b0"
        guard let profile = dvProfile else {
            // The API can advertise hev1 even for an hvc1 sample entry. Match the actual
            // entry and Main 10 profile instead of passing conflicting metadata to AVKit.
            if sampleEntry == "hvc1", let profile = hevcProfile, let level = hevcLevel {
                let parts = fallbackCodecs.split(separator: ".")
                if parts.count >= 4, Int(parts[1]) == profile, Int(parts[3].dropFirst()) == level {
                    return ("hvc1." + parts.dropFirst().joined(separator: "."), nil, baseRange)
                }
                return (hevcCodecs, nil, baseRange)
            }
            return (fallbackCodecs, nil, baseRange)
        }
        let dv = String(format: "dvh1.%02d.%02d", profile, dvLevel ?? 6)
        if ["hvc1", "hev1"].contains(sampleEntry) {
            // Profile 8.x: an HEVC base layer playable without DV, DV described as supplemental.
            switch dvCompatibility {
            case 4: return (hevcCodecs, dv + "/db4h", "HLG")
            case 1: return (hevcCodecs, dv + "/db1p", "PQ")
            case 2: return (hevcCodecs, dv + "/db2g", "SDR")
            default: return (hevcCodecs, nil, baseRange)
            }
        }
        // dvh1/dvhe sample entry (profile 5, DV-only): DV is the codec; range is PQ.
        return (dv, nil, "PQ")
    }
}

/// Encoded audio properties, independent of the Apple TV's output route.
public struct AudioInitInfo: Equatable, Sendable {
    public var channels: Int?
    public var sampleRate: Int?
    public var bitDepth: Int?
    public var jocComplexity: Int?
}

public enum MP4Init {
    /// Parses the first video sample entry of an init segment (ftyp + moov).
    public static func parse(_ data: Data) -> VideoInitInfo? {
        guard let stsd = find(path: ["moov", "trak", "mdia", "minf", "stbl", "stsd"], in: data, range: data.startIndex ..< data.endIndex)
        else { return nil }
        // stsd: version/flags (4) + entry_count (4), then sample entries.
        let entriesStart = stsd.lowerBound + 8
        guard entriesStart + 8 <= stsd.upperBound else { return nil }
        let size = Int(u32(data, entriesStart))
        let type = fourCC(data, entriesStart + 4)
        guard size >= 8, entriesStart + size <= stsd.upperBound else { return nil }
        var info = VideoInitInfo(sampleEntry: type)
        // VisualSampleEntry fields take 78 bytes after the 8-byte box header; child boxes follow.
        let childStart = entriesStart + 8 + 78
        guard childStart <= entriesStart + size else { return info }
        for (boxType, body) in boxes(in: data, range: childStart ..< entriesStart + size) {
            switch boxType {
            case "dvcC", "dvvC", "dvwC":
                guard body.count >= 5 else { continue }
                let b2 = Int(data[body.lowerBound + 2]), b3 = Int(data[body.lowerBound + 3]), b4 = Int(data[body.lowerBound + 4])
                info.dvProfile = b2 >> 1
                info.dvLevel = ((b2 & 1) << 5) | (b3 >> 3)
                info.dvCompatibility = b4 >> 4
            case "colr":
                guard body.count >= 10, ["nclx", "nclc"].contains(fourCC(data, body.lowerBound)) else { continue }
                info.transfer = Int(u16(data, body.lowerBound + 6))
            case "hvcC":
                guard body.count >= 13 else { continue }
                info.hevcProfile = Int(data[body.lowerBound + 1] & 0x1F)
                info.hevcLevel = Int(data[body.lowerBound + 12])
            default:
                break
            }
        }
        return info
    }

    /// Reads FLAC STREAMINFO or the EC3SpecificBox from an audio-only DASH init segment.
    public static func parseAudio(_ data: Data) -> AudioInitInfo? {
        guard let stsd = find(path: ["moov", "trak", "mdia", "minf", "stbl", "stsd"],
                              in: data, range: data.startIndex ..< data.endIndex),
              stsd.count >= 8,
              let (entry, body) = boxes(in: data, range: stsd.lowerBound + 8 ..< stsd.upperBound).first,
              body.count >= 28
        else { return nil }

        // ISO AudioSampleEntry version 0 has 28 bytes before codec-specific child boxes.
        let children = boxes(in: data, range: body.lowerBound + 28 ..< body.upperBound)
        switch entry.lowercased() {
        case "flac":
            guard let flac = children.first(where: { $0.0 == "dfLa" })?.1, flac.count >= 22 else { return nil }
            let header = flac.lowerBound + 4 // FullBox version and flags.
            let length = Int(u32(data, header) & 0x00FF_FFFF)
            guard data[header] & 0x7F == 0, length == 34, flac.count >= 8 + length else { return nil }
            let fields = u32(data, header + 4 + 10)
            let rate = Int(fields >> 12)
            guard rate > 0 else { return nil }
            return AudioInitInfo(channels: Int((fields >> 9) & 7) + 1, sampleRate: rate,
                                 bitDepth: Int((fields >> 4) & 31) + 1)
        case "ec-3", "ec+3":
            guard let ec3 = children.first(where: { $0.0 == "dec3" })?.1, ec3.count >= 5 else { return nil }
            return parseEC3(data, ec3)
        default:
            return nil
        }
    }

    private static func parseEC3(_ data: Data, _ range: Range<Int>) -> AudioInitInfo? {
        let count = Int(data[range.lowerBound + 1] & 7) + 1
        var cursor = range.lowerBound + 2
        var channels: Int?
        for index in 0 ..< count {
            guard range.upperBound - cursor >= 3 else { return nil }
            let mode = Int((data[cursor + 1] >> 1) & 7)
            let lfe = Int(data[cursor + 1] & 1)
            let dependentSubstreams = (data[cursor + 2] >> 1) & 0xF
            if index == 0, dependentSubstreams == 0 {
                channels = [2, 1, 2, 3, 3, 4, 4, 5][mode] + lfe
            }
            cursor += dependentSubstreams == 0 ? 3 : 4
        }
        guard cursor <= range.upperBound else { return nil }
        // The optional extension byte's low bit announces a following JOC complexity index.
        let joc = range.upperBound - cursor >= 2 && data[cursor] & 1 != 0 ? Int(data[cursor + 1]) : 0
        return AudioInitInfo(channels: channels, jocComplexity: joc > 0 ? joc : nil)
    }

    private static let containers: Set<String> = ["moov", "trak", "mdia", "minf", "stbl"]

    /// Body range of the box at `path`.
    static func find(path: [String], in data: Data, range: Range<Int>) -> Range<Int>? {
        guard let first = path.first else { return range }
        for (type, body) in boxes(in: data, range: range) where type == first {
            if path.count == 1 { return body }
            if containers.contains(type), let found = find(path: Array(path.dropFirst()), in: data, range: body) { return found }
        }
        return nil
    }

    static func boxes(in data: Data, range: Range<Int>) -> [(String, Range<Int>)] {
        var out: [(String, Range<Int>)] = []
        var i = range.lowerBound
        while i + 8 <= range.upperBound {
            var size = Int(u32(data, i))
            let type = fourCC(data, i + 4)
            var header = 8
            if size == 1, i + 16 <= range.upperBound {
                size = Int(clamping: (0 ..< 8).reduce(UInt64(0)) { $0 << 8 | UInt64(data[i + 8 + $1]) })
                header = 16
            } else if size == 0 {
                size = range.upperBound - i
            }
            // `size <= upper - i`, not `i + size <= upper`: a bogus 64-bit largesize would overflow the sum.
            guard size >= header, size <= range.upperBound - i else { break }
            out.append((type, i + header ..< i + size))
            i += size
        }
        return out
    }

    static func u32(_ d: Data, _ i: Int) -> UInt32 { d[i ..< i + 4].reduce(0) { $0 << 8 | UInt32($1) } }
    static func u16(_ d: Data, _ i: Int) -> UInt16 { d[i ..< i + 2].reduce(0) { $0 << 8 | UInt16($1) } }
    static func fourCC(_ d: Data, _ i: Int) -> String { String(decoding: d[i ..< i + 4], as: UTF8.self) }
}
