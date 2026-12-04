import SwiftUI
import AVFoundation
import ImageIO
import UniformTypeIdentifiers
import CryptoKit

/// Shared, deduplicated artwork loader. Artwork is intentionally kept out of
/// LocalTrack/AlbumGroup so a cover can never invalidate the entire library.
actor ArtworkStore {
    static let shared = ArtworkStore()

    private var memory: [URL: Data] = [:]
    private var accessOrder: [URL: UInt64] = [:]
    private var accessCounter: UInt64 = 0
    private var memoryBytes = 0
    private let memoryLimitBytes = 64 * 1024 * 1024
    private var inFlight: [URL: Task<Data?, Never>] = [:]

    func data(for url: URL) async -> Data? {
        let key = url.standardizedFileURL
        if let cached = memory[key] {
            touch(key)
            return cached
        }
        if let task = inFlight[key] { return await task.value }

        let task = Task.detached(priority: .utility) {
            await Self.loadData(for: key)
        }
        inFlight[key] = task

        let result = await task.value
        inFlight[key] = nil
        if let result { insert(result, for: key) }
        return result
    }

    private func touch(_ key: URL) {
        accessCounter &+= 1
        accessOrder[key] = accessCounter
    }

    private func insert(_ data: Data, for key: URL) {
        if let old = memory.removeValue(forKey: key) {
            memoryBytes -= old.count
        }

        memory[key] = data
        memoryBytes += data.count
        touch(key)

        while memoryBytes > memoryLimitBytes,
              let victim = accessOrder.min(by: { $0.value < $1.value })?.key {
            accessOrder[victim] = nil
            if let old = memory.removeValue(forKey: victim) {
                memoryBytes -= old.count
            }
        }
    }

    nonisolated private static func loadData(for url: URL) async -> Data? {
        let cacheDirectory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ToyakoArtwork", isDirectory: true)
        try? FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)

        let cacheFile = cacheDirectory.appendingPathComponent(filename(for: url))
        let sourceFingerprint = fingerprint(for: url)
        let metadataFile = cacheFile.appendingPathExtension("meta")

        if let sourceFingerprint,
           let cachedFingerprint = try? String(contentsOf: metadataFile, encoding: .utf8),
           cachedFingerprint == sourceFingerprint,
           let data = try? Data(contentsOf: cacheFile) {
            return data
        }

        let asset = AVURLAsset(url: url)
        let metadata = (try? await asset.load(.metadata)) ?? []
        for item in metadata {
            let keys = [
                item.commonKey?.rawValue,
                item.identifier?.rawValue,
                item.key.map { String(describing: $0) }
            ]
            .compactMap { $0?.lowercased() }

            guard keys.contains(where: {
                $0 == "artwork" || $0.contains("artwork") ||
                $0.contains("covr") || $0.contains("apic") || $0.contains("picture") || $0.contains("cover")
            }) else { continue }

            var artwork: Data?
            if let data = try? await item.load(.dataValue) {
                artwork = data
            } else if let value = try? await item.load(.value), let data = value as? Data {
                artwork = data
            }

            if let artwork, let downsampled = downsample(artwork) {
                try? downsampled.write(to: cacheFile, options: .atomic)
                if let sourceFingerprint {
                    try? sourceFingerprint.write(to: metadataFile, atomically: true, encoding: .utf8)
                }
                trimDiskCache(at: cacheDirectory, limitBytes: 256 * 1024 * 1024)
                return downsampled
            }
        }
        return nil
    }

    nonisolated private static func trimDiskCache(at directory: URL, limitBytes: Int64) {
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }

        var entries: [(url: URL, size: Int64, modified: Date)] = []
        var totalBytes: Int64 = 0
        for url in files where url.pathExtension.lowercased() == "jpg" {
            guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]) else { continue }
            let size = Int64(values.fileSize ?? 0)
            entries.append((
                url,
                size,
                values.contentModificationDate ?? .distantPast
            ))
            totalBytes += size
        }

        for entry in entries.sorted(by: { $0.modified < $1.modified }) where totalBytes > limitBytes {
            try? FileManager.default.removeItem(at: entry.url)
            try? FileManager.default.removeItem(at: entry.url.appendingPathExtension("meta"))
            totalBytes -= entry.size
        }
    }

    nonisolated private static func fingerprint(for url: URL) -> String? {
        guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
              let modified = values.contentModificationDate else { return nil }
        return "\(values.fileSize ?? 0):\(modified.timeIntervalSinceReferenceDate)"
    }

    nonisolated private static func filename(for url: URL) -> String {
        let digest = SHA256.hash(data: Data(url.standardizedFileURL.path.utf8))
        return digest.map { String(format: "%02x", $0) }.joined() + ".jpg"
    }

    nonisolated private static func downsample(_ data: Data, maxPixel: Int = 512) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return data }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return data
        }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil) else {
            return data
        }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.82] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return data }
        return output as Data
    }
}

struct LazyArtwork: View {
    let url: URL?
    let size: CGFloat
    let cornerRadius: CGFloat

    @State private var decodedImage: UIImage?

    init(url: URL?, size: CGFloat, cornerRadius: CGFloat = 12, initialData: Data? = nil) {
        self.url = url
        self.size = size
        self.cornerRadius = cornerRadius
        _decodedImage = State(initialValue: initialData.flatMap(UIImage.init(data:)))
    }

    var body: some View {
        Group {
            if let decodedImage {
                Image(uiImage: decodedImage)
                    .resizable()
                    .scaledToFill()
            } else {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(.thinMaterial)
                    .overlay {
                        Image(systemName: "music.note")
                            .font(.title2)
                            .foregroundStyle(.secondary)
                    }
            }
        }
        .frame(width: size, height: size)
        .animation(.snappy(duration: 0.22), value: size)
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        // Placeholder-to-image is a content swap, not a resize, so this
        // only smooths the crossfade when artwork finishes loading — it
        // does not reflow layout or affect scroll position.
        .task(id: url) {
            guard let url else { return }
            let loaded = await ArtworkStore.shared.data(for: url)
            guard !Task.isCancelled else { return }
            decodedImage = loaded.flatMap(UIImage.init(data:))
        }
    }
}

struct LazyAlbumArtwork: View {
    let url: URL?
    let cornerRadius: CGFloat
    @State private var decodedImage: UIImage?

    init(url: URL?, cornerRadius: CGFloat = 12) {
        self.url = url
        self.cornerRadius = cornerRadius
    }

    var body: some View {
        Group {
            if let decodedImage {
                Image(uiImage: decodedImage).resizable().scaledToFill()
            } else {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(.thinMaterial)
                    .overlay { Image(systemName: "opticaldisc").font(.title).foregroundStyle(.secondary) }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .task(id: url) {
            guard let url else { return }
            let loaded = await ArtworkStore.shared.data(for: url)
            guard !Task.isCancelled else { return }
            decodedImage = loaded.flatMap(UIImage.init(data:))
        }
    }
}
