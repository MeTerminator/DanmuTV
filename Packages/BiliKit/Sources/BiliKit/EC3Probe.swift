import Foundation

/// Some DASH files describe only the AC-3 core in dec3. The dependent E-AC-3
/// substream carries the Atmos flag and complexity in its additional bitstream info.
enum EC3Probe {
    static func jocComplexity(in fragment: Data) -> Int? {
        var offset = fragment.startIndex
        while fragment.endIndex - offset >= 8 {
            let size = Int(MP4Init.u32(fragment, offset))
            guard size >= 8 else { return nil }
            if MP4Init.fourCC(fragment, offset + 4) == "mdat" {
                // Only a prefix of mdat is fetched. Keep all reads inside its declared bounds.
                let end = min(offset + size, fragment.endIndex)
                return probe(Array(fragment[offset + 8 ..< end]))
            }
            offset += size
        }
        return nil
    }

    private static func probe(_ bytes: [UInt8]) -> Int? {
        var start = 0
        while bytes.count - start >= 7 {
            guard bytes[start] == 0x0B, bytes[start + 1] == 0x77 else { return nil }
            let bsid = bytes[start + 5] >> 3
            if bsid <= 10 {
                // 48 kHz AC-3: 1536 samples per frame, 4 bytes per kb/s.
                let rates = [32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 384, 448, 512, 576, 640]
                let index = Int(bytes[start + 4] >> 1)
                guard rates.indices.contains(index) else { return nil }
                start += rates[index] * 4
                continue
            }
            let size = 2 * (1 + (Int(bytes[start + 2] & 7) << 8) + Int(bytes[start + 3]))
            guard bsid <= 16, size >= 7 else { return nil }
            let end = min(start + size, bytes.count)
            if let value = try? complexity(bytes[start ..< end]) { return value }
            start += size
        }
        return nil
    }

    /// Parse the common six-block E-AC-3 header. Decline unsupported metadata
    /// layouts rather than looking for a byte pattern in compressed audio.
    private static func complexity(_ frame: ArraySlice<UInt8>) throws -> Int? {
        var bit = frame.startIndex * 8
        func read(_ width: Int) throws -> Int {
            guard bit + width <= frame.endIndex * 8 else { throw ParseError.truncated }
            var value = 0
            for _ in 0 ..< width {
                value = value * 2 + Int((frame[bit / 8] >> (7 - bit % 8)) & 1)
                bit += 1
            }
            return value
        }
        bit += 16
        let kind = try read(2)
        bit += 14 // substream id and frame size
        guard kind <= 1, try read(2) < 3, try read(2) == 3 else { return nil }
        let mode = try read(3)
        guard mode > 0 else { return nil }
        bit += 11 // LFE, bsid, dialnorm
        if try read(1) == 1 { bit += 8 } // compression
        if kind == 1, try read(1) == 1 { bit += 16 } // dependent channel map
        guard try read(1) == 0 else { return nil } // mixing metadata
        if try read(1) == 1 {
            bit += 5
            if mode == 2 { bit += 4 }
            if mode >= 6 { bit += 2 }
            if try read(1) == 1 { bit += 8 }
            bit += 1
        }
        guard try read(1) == 1 else { return nil }
        let length = try read(6) + 1
        guard length >= 2, bit + length * 8 <= frame.endIndex * 8, try read(8) & 1 == 1 else { return nil }
        let index = try read(8)
        return index > 0 ? index : nil
    }

    private enum ParseError: Error { case truncated }
}
