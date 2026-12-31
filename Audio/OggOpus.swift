import Foundation
import CryptoKit

/// `.opus` files are Opus audio in an Ogg wrapper, which AVFoundation does not
/// open. Core Audio does play Opus inside CAF, so the packets are copied into a
/// cached CAF file. Nothing is decoded or re-encoded.
enum OggOpus {
    struct Info {
        var channels = 2
        var preSkip = 0
        var duration: TimeInterval = 0
        /// Vorbis comments, keys lowercased.
        var tags: [String: String] = [:]
    }

    private static let cacheLimit = 30
    private static let lock = NSLock()

    static func isOpus(_ url: URL) -> Bool {
        url.pathExtension.lowercased() == "opus"
    }

    /// The URL to hand to AVFoundation. Other formats pass through unchanged.
    static func playableURL(for url: URL) -> URL {
        guard isOpus(url) else { return url }

        lock.lock()
        defer { lock.unlock() }

        let manager = FileManager.default
        let directory = manager.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ToyakoOpus", isDirectory: true)
        try? manager.createDirectory(at: directory, withIntermediateDirectories: true)

        let attributes = try? manager.attributesOfItem(atPath: url.path)
        let size = (attributes?[.size] as? NSNumber)?.int64Value ?? 0
        let modified = (attributes?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let key = SHA256.hash(data: Data("v2|\(url.path)|\(size)|\(modified)".utf8))
            .map { String(format: "%02x", $0) }
            .joined()
        let output = directory.appendingPathComponent(key).appendingPathExtension("caf")

        if manager.fileExists(atPath: output.path) { return output }

        guard let caf = makeCAF(from: url),
              (try? caf.write(to: output, options: .atomic)) != nil else {
            return url
        }

        trimCache(directory)
        return output
    }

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

    // MARK: - CAF

    /// Length of one Opus packet in 48 kHz frames, read from its TOC byte.
    private static func frameCount(of packet: Data) -> Int? {
        let bytes = [UInt8](packet.prefix(2))
        guard let toc = bytes.first else { return nil }

        let config = Int(toc >> 3)
        let size: Int
        if config < 12 {
            size = [480, 960, 1920, 2880][config & 3]
        } else if config < 16 {
            size = [480, 960][config & 1]
        } else {
            size = [120, 240, 480, 960][config & 3]
        }

        switch toc & 3 {
        case 0: return size
        case 1, 2: return size * 2
        default:
            guard bytes.count > 1 else { return nil }
            return size * Int(bytes[1] & 0x3F)
        }
    }

    private static func makeCAF(from url: URL) -> Data? {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }

        var info = Info()
        var serial: UInt32?
        var count = 0
        var audio = Data()
        var packets: [(bytes: Int, frames: Int)] = []

        forEachPacket(in: data) { packet, stream in
            if count == 0 {
                guard readHead(packet, into: &info) else { return false }
                serial = stream
            } else if count > 1, let frames = frameCount(of: packet) {
                audio.append(packet)
                packets.append((packet.count, frames))
            }
            count += 1
            return true
        }

        guard let serial, !packets.isEmpty else { return nil }

        let total = packets.reduce(0) { $0 + $1.frames }
        // The last granule position trims the padding of the final packet.
        let granule = lastGranule(in: data, serial: serial).map { Int($0) } ?? total
        let end = granule > info.preSkip ? min(granule, total) : total
        let valid = max(0, end - info.preSkip)
        let remainder = max(0, total - info.preSkip - valid)

        let constant = packets.allSatisfy { $0.frames == packets[0].frames }

        var description = Data()
        append(&description, Double(48_000).bitPattern)
        description.append(contentsOf: "opus".utf8)
        append(&description, UInt32(0))                                   // flags
        append(&description, UInt32(0))                                   // bytes per packet: varies
        append(&description, UInt32(constant ? packets[0].frames : 0))    // frames per packet
        append(&description, UInt32(info.channels))
        append(&description, UInt32(0))                                   // bits per channel

        // Opus magic cookie, in the layout Apple's afconvert writes.
        var cookie = Data()
        for value: Int32 in [2048, 48_000, Int32(constant ? packets[0].frames : 0),
                             -1000, Int32(info.channels), 0, 0] {
            append(&cookie, value)
        }

        var table = Data()
        append(&table, UInt64(packets.count))
        append(&table, UInt64(valid))
        append(&table, UInt32(info.preSkip))
        append(&table, UInt32(remainder))
        for packet in packets {
            appendVariable(&table, packet.bytes)
            if !constant { appendVariable(&table, packet.frames) }
        }

        var body = Data()
        append(&body, UInt32(0))                                          // edit count
        body.append(audio)

        var caf = Data("caff".utf8)
        append(&caf, UInt16(1))
        append(&caf, UInt16(0))
        for (name, chunk) in [("desc", description), ("kuki", cookie), ("pakt", table), ("data", body)] {
            caf.append(contentsOf: name.utf8)
            append(&caf, UInt64(chunk.count))
            caf.append(chunk)
        }
        return caf
    }

    private static func append<T: FixedWidthInteger>(_ data: inout Data, _ value: T) {
        withUnsafeBytes(of: value.bigEndian) { data.append(contentsOf: $0) }
    }

    /// CAF variable-length integer: 7 bits per byte, high bit means "more".
    private static func appendVariable(_ data: inout Data, _ value: Int) {
        var bytes = [UInt8(value & 0x7F)]
        var rest = value >> 7
        while rest > 0 {
            bytes.insert(UInt8(rest & 0x7F) | 0x80, at: 0)
            rest >>= 7
        }
        data.append(contentsOf: bytes)
    }

    private static func trimCache(_ directory: URL) {
        let manager = FileManager.default
        guard let files = try? manager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey]
        ), files.count > cacheLimit else { return }

        func date(_ url: URL) -> Date {
            (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?
                .contentModificationDate ?? .distantPast
        }

        for url in files.sorted(by: { date($0) > date($1) }).dropFirst(cacheLimit) {
            try? manager.removeItem(at: url)
        }
    }
}
