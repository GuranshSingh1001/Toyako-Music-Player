import Foundation
import AVFoundation

/// Reads `.opus` files itself. AVFoundation opens Ogg Opus but can get its
/// length wrong, which breaks seeking and lyric sync, so the packets are
/// decoded into a cached PCM file with an exact number of samples.
enum OggOpus {
    struct Info {
        var channels = 2
        var preSkip = 0
        var duration: TimeInterval = 0
        /// Vorbis comments, keys lowercased.
        var tags: [String: String] = [:]
    }

    /// Identifies an Ogg Opus file by its first logical-stream packet.
    ///
    /// The `.opus` extension alone is not sufficient: files can be renamed,
    /// and an Ogg container can hold codecs other than Opus. An Ogg Opus
    /// logical stream begins with an `OpusHead` identification packet.
    ///
    /// This intentionally checks the container/header rather than calling
    /// `readHead`, because detection should still recognize Opus streams whose
    /// channel mapping is not supported by the metadata parser or player.
    static func isOpus(_ url: URL) -> Bool {
        // An Ogg page is at most 65,307 bytes, and the OpusHead identification
        // packet is always the very first packet.
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            return false
        }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 65_536), !data.isEmpty else {
            return false
        }

        var foundOpusHead = false
        forEachPacket(in: data) { packet, _ in
            foundOpusHead = packet.count >= 19
                && packet.prefix(8).elementsEqual("OpusHead".utf8)
            // The identification packet is always the first packet. Stop
            // after inspecting it, whether it matches or not.
            return false
        }
        return foundOpusHead
    }

    /// Audio is decoded incrementally by OpusStreamPlayer. This method remains
    /// for call-site compatibility and deliberately returns the source file.
    static func playableURL(for url: URL) -> URL { url }

    /// Reads only the headers and the last page, for library indexing.
    static func info(for url: URL) -> Info? {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }

        var info = Info()
        var serial: UInt32?
        var count = 0

        forEachPacket(in: data) { packet, stream in
            if count == 0 {
                guard readHead(packet, into: &info) else { return false }
                serial = stream
            } else {
                readTags(packet, into: &info)
            }
            count += 1
            return count < 2
        }

        guard let serial else { return nil }
        if let granule = lastGranule(in: data, serial: serial) {
            info.duration = Double(max(0, granule - Int64(info.preSkip))) / 48_000
        }
        return info
    }

    /// Cover art from the METADATA_BLOCK_PICTURE comment (a FLAC picture block).
    static func artwork(for url: URL) -> Data? {
        guard let encoded = info(for: url)?.tags["metadata_block_picture"],
              let block = Data(base64Encoded: encoded, options: .ignoreUnknownCharacters) else {
            return nil
        }

        var offset = 0
        func next() -> Int? {
            guard offset + 4 <= block.count else { return nil }
            let value = block[offset..<offset + 4].reduce(0) { $0 << 8 | Int($1) }
            offset += 4
            return value
        }

        guard next() != nil, let mimeLength = next() else { return nil }
        offset += mimeLength
        guard let descriptionLength = next() else { return nil }
        offset += descriptionLength + 16
        guard let length = next(), length > 0, offset + length <= block.count else { return nil }
        return block.subdata(in: offset..<offset + length)
    }

    // MARK: - Ogg

    /// Calls `body` with each packet of the first logical stream until it
    /// returns false.
    private static func forEachPacket(in data: Data, _ body: (Data, UInt32) -> Bool) {
        var offset = 0
        var serial: UInt32?
        var packet = Data()

        while offset + 27 <= data.count,
              data[offset..<offset + 4].elementsEqual("OggS".utf8) {
            let stream = UInt32(truncatingIfNeeded: littleEndian(data, offset + 14, 4))
            let segmentCount = Int(data[offset + 26])
            var position = offset + 27 + segmentCount
            guard position <= data.count else { return }
            let lacing = data[offset + 27..<position]

            if serial == nil { serial = stream }

            for length in lacing {
                let end = position + Int(length)
                guard end <= data.count else { return }
                if stream == serial {
                    packet.append(data[position..<end])
                    // A segment shorter than 255 bytes ends the packet.
                    if length < 255 {
                        if !body(packet, stream) { return }
                        packet = Data()
                    }
                }
                position = end
            }
            offset = position
        }
    }

    private static func lastGranule(in data: Data, serial: UInt32) -> Int64? {
        // A page is at most about 65 KB, so the last one is near the end.
        let lowest = max(0, data.count - 131_072)
        var offset = data.count - 27

        while offset >= lowest {
            if data[offset] == 0x4F,
               data[offset..<offset + 4].elementsEqual("OggS".utf8),
               UInt32(truncatingIfNeeded: littleEndian(data, offset + 14, 4)) == serial {
                let granule = Int64(bitPattern: littleEndian(data, offset + 6, 8))
                if granule >= 0 { return granule }
            }
            offset -= 1
        }
        return nil
    }

    private static func littleEndian(_ data: Data, _ offset: Int, _ length: Int) -> UInt64 {
        data[offset..<offset + length].reversed().reduce(0) { $0 << 8 | UInt64($1) }
    }

    private static func readHead(_ packet: Data, into info: inout Info) -> Bool {
        let head = Data(packet)
        guard head.count >= 19, head.prefix(8).elementsEqual("OpusHead".utf8),
              // Mapping family 0 is mono or stereo. Surround is not supported.
              head[18] == 0 else { return false }
        info.channels = Int(head[9])
        info.preSkip = Int(littleEndian(head, 10, 2))
        return true
    }

    private static func readTags(_ packet: Data, into info: inout Info) {
        let data = Data(packet)
        guard data.count >= 16, data.prefix(8).elementsEqual("OpusTags".utf8) else { return }

        var offset = 8
        func next() -> Int? {
            guard offset + 4 <= data.count else { return nil }
            let value = Int(littleEndian(data, offset, 4))
            offset += 4
            return value
        }

        guard let vendorLength = next() else { return }
        offset += vendorLength
        guard let count = next() else { return }

        for _ in 0..<count {
            guard let length = next(), offset + length <= data.count else { return }
            let comment = String(decoding: data[offset..<offset + length], as: UTF8.self)
            offset += length

            guard let separator = comment.firstIndex(of: "=") else { continue }
            let key = comment[..<separator].lowercased()
            let value = String(comment[comment.index(after: separator)...])
            if info.tags[key] == nil { info.tags[key] = value }
        }
    }

}
