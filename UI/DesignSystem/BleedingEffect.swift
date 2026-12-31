import SwiftUI
import UIKit
import CoreImage

// MARK: - Album Artwork Bleeding Background
//
// Cloudy artwork bleed with smooth track transitions.
//
// Important:
// • Keeps the soft, cloudy blob appearance of the original version.
// • The background is derived from the artwork palette instead of pure black.
// • Track changes interpolate the palette itself, rather than crossfading two
//   complete bright backgrounds. This prevents the "flash-bang" effect.
// • White/near-white artwork pixels are excluded from the dominant palette.
// • The artwork texture remains very subtle and downsampled for Metal safety.

struct ColorfulArtworkBleedBackground: View {
    let artworkData: Data?
    let accentColor: Color
    var isPaused = false

    @Environment(\.colorScheme) private var colorScheme
    @AppStorage(ToyakoPreferences.bleedingEffectKey) private var bleedingEffect = true

    @State private var currentPalette = ArtworkBleedPalette.fallback
    @State private var targetPalette = ArtworkBleedPalette.fallback
    @State private var transitionStartTime: TimeInterval = 0
    @State private var artworkImage: UIImage?

    private let transitionDuration: TimeInterval = 1.10

    var body: some View {
        GeometryReader { geometry in
            if !bleedingEffect {
                Color(uiColor: .systemBackground)
                    .frame(width: geometry.size.width, height: geometry.size.height)
            } else {
                TimelineView(.animation(minimumInterval: 1.0 / 24.0, paused: isPaused)) { timeline in
                    let time = timeline.date.timeIntervalSinceReferenceDate
                    let size = geometry.size
                    let progress = easedTransitionProgress(at: time)

                    // Interpolate the colours themselves on every frame using the
                    // timeline clock so no post-animation timer mutates state.
                    //
                    // We do NOT stack the old and new cloudy fields. This is what
                    // prevents bright artwork from causing a transition flash.
                    // Light Mode blends between pastel versions, so it opens
                    // white instead of passing through the dark blue fallback.
                    let isLight = colorScheme == .light
                    let palette = ArtworkBleedPalette.interpolate(
                        from: isLight ? currentPalette.pastel() : currentPalette,
                        to: isLight ? targetPalette.pastel() : targetPalette,
                        progress: progress
                    )

                    ZStack {
                        palette.baseColor

                        animatedColorField(
                            colors: palette.colors.map(\.swiftColor),
                            time: time,
                            size: size
                        )

                        // Very faint downsampled artwork texture. Using a small
                        // thumbnail avoids oversized Metal blur textures.
                        if let artworkImage {
                            Image(uiImage: artworkImage)
                                .resizable()
                                .scaledToFill()
                                .frame(
                                    width: size.width * 1.35,
                                    height: size.height * 1.35
                                )
                                .saturation(1.25)
                                .brightness(colorScheme == .dark ? -0.28 : 0.05)
                                .opacity(colorScheme == .dark ? 0.045 : 0.025)
                                .scaleEffect(1.06)
                        }

                        // Keep the artwork atmosphere visible in both appearances
                        // without forcing a dark veil over Light Mode.
                        RadialGradient(
                            colors: colorScheme == .dark ? [
                                Color.black.opacity(0.015),
                                Color.black.opacity(0.08),
                                Color.black.opacity(0.26)
                            ] : [
                                Color.white.opacity(0.08),
                                Color.clear,
                                Color.black.opacity(0.035)
                            ],
                            center: .center,
                            startRadius: min(size.width, size.height) * 0.10,
                            endRadius: max(size.width, size.height) * 0.82
                        )
                    }
                    .frame(width: size.width, height: size.height)
                    .clipped()
                }
            }
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .task(id: artworkData) {
            // Brief debounce when artworkData temporarily becomes nil during track switches.
            if artworkData == nil {
                try? await Task.sleep(nanoseconds: 600_000_000)
                guard !Task.isCancelled else { return }
            }

            let dataSnapshot = artworkData
            let result = await Task.detached(priority: .userInitiated) {
                let palette = ArtworkBleedPalette.extract(from: dataSnapshot)
                let thumbnail = ArtworkBleedPalette.makeBlurredThumbnail(
                    from: dataSnapshot,
                    maxDimension: 72
                )
                return (palette, thumbnail)
            }.value

            guard !Task.isCancelled else { return }
            updatePalette(to: result.0, newImage: result.1)
        }
    }

    // MARK: - Cloudy Colour Field

    @ViewBuilder
    private func animatedColorField(
        colors: [Color],
        time: TimeInterval,
        size: CGSize
    ) -> some View {
        let count = min(colors.count, 6)

        ZStack {
            ForEach(0..<count, id: \.self) { index in
                let phase = Double(index) * 1.73
                let speed = 0.055 + Double(index % 3) * 0.012

                let x =
                    sin(time * speed + phase) * size.width * 0.34 +
                    cos(time * speed * 0.61 + phase * 1.7)
                    * size.width * 0.14

                let y =
                    cos(time * speed * 0.82 + phase) * size.height * 0.30 +
                    sin(time * speed * 0.47 + phase * 0.8)
                    * size.height * 0.15

                let blobWidth =
                    size.width * (0.72 + CGFloat(index % 3) * 0.10)

                let blobHeight =
                    size.height * (0.62 + CGFloat((index + 1) % 3) * 0.09)

                // Fades out fully inside its frame, so it needs no costly blur.
                EllipticalGradient(
                    colors: [
                        colors[index].opacity(0.72),
                        colors[index].opacity(0.40),
                        colors[index].opacity(0.0)
                    ],
                    center: .center,
                    startRadiusFraction: 0,
                    endRadiusFraction: 0.5
                )
                .frame(
                    width: blobWidth,
                    height: blobHeight
                )
                .offset(x: x, y: y)
            }
        }
        .saturation(1.18)
    }

    // MARK: - Palette Transition

    private func easedTransitionProgress(at time: TimeInterval) -> CGFloat {
        guard transitionStartTime > 0 else { return 1.0 }
        let raw = min(max((time - transitionStartTime) / transitionDuration, 0), 1)
        let eased = raw * raw * (3.0 - 2.0 * raw)
        return CGFloat(eased)
    }

    private func updatePalette(to newPalette: ArtworkBleedPalette, newImage: UIImage?) {
        let now = Date.timeIntervalSinceReferenceDate

        // Ignore duplicate palette updates while keeping the latest thumbnail.
        if newPalette == targetPalette {
            artworkImage = newImage
            return
        }

        // Snapshot the exact palette currently visible on screen so interrupted
        // transitions continue smoothly without jumping or needing asyncAfter.
        let currentProgress = easedTransitionProgress(at: now)
        let visiblePalette = ArtworkBleedPalette.interpolate(
            from: currentPalette,
            to: targetPalette,
            progress: currentProgress
        )

        currentPalette = visiblePalette
        targetPalette = newPalette
        artworkImage = newImage
        transitionStartTime = now
    }
}

// MARK: - Artwork Palette

private struct ArtworkBleedPalette: Equatable {
    struct PaletteColor: Equatable {
        let r: Double
        let g: Double
        let b: Double

        var swiftColor: Color {
            Color(
                red: r,
                green: g,
                blue: b
            )
        }

        var uiColor: UIColor {
            UIColor(
                red: r,
                green: g,
                blue: b,
                alpha: 1
            )
        }
    }

    let colors: [PaletteColor]
    let baseColor: Color

    static let fallback = ArtworkBleedPalette(
        colors: [
            PaletteColor(r: 0.20, g: 0.25, b: 0.34),
            PaletteColor(r: 0.16, g: 0.22, b: 0.30),
            PaletteColor(r: 0.13, g: 0.18, b: 0.25),
            PaletteColor(r: 0.11, g: 0.15, b: 0.21),
            PaletteColor(r: 0.09, g: 0.13, b: 0.18),
            PaletteColor(r: 0.075, g: 0.10, b: 0.15)
        ],
        baseColor: Color(
            red: 0.055,
            green: 0.065,
            blue: 0.085
        )
    )

    static func makeBlurredThumbnail(from data: Data?, maxDimension: CGFloat) -> UIImage? {
        guard let data, let image = UIImage(data: data) else { return nil }
        let size = image.size
        guard size.width > 0, size.height > 0 else { return nil }

        let scale = min(maxDimension / max(size.width, size.height), 1.0)
        let targetSize = CGSize(
            width: max(1, floor(size.width * scale)),
            height: max(1, floor(size.height * scale))
        )

        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        format.opaque = true

        let renderer = UIGraphicsImageRenderer(size: targetSize, format: format)
        let thumbnail = renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: targetSize))
        }

        // Blur once here instead of with a SwiftUI .blur on every frame.
        guard let input = CIImage(image: thumbnail) else { return thumbnail }
        let blurred = input
            .clampedToExtent()
            .applyingGaussianBlur(sigma: Double(maxDimension) / 24)
            .cropped(to: input.extent)
        guard let output = CIContext().createCGImage(blurred, from: input.extent) else {
            return thumbnail
        }
        return UIImage(cgImage: output)
    }

    // Keep all palettes the same length so each cloudy blob has a matching
    // colour during a track transition.
    static func interpolate(
        from: ArtworkBleedPalette,
        to: ArtworkBleedPalette,
        progress: CGFloat
    ) -> ArtworkBleedPalette {
        let p = min(max(Double(progress), 0), 1)

        let source = normalizedColors(from.colors, count: 6)
        let destination = normalizedColors(to.colors, count: 6)

        let colors = zip(source, destination).map { a, b in
            PaletteColor(
                r: a.r + (b.r - a.r) * p,
                g: a.g + (b.g - a.g) * p,
                b: a.b + (b.b - a.b) * p
            )
        }

        let baseA = from.baseRGB
        let baseB = to.baseRGB

        let base = PaletteColor(
            r: baseA.r + (baseB.r - baseA.r) * p,
            g: baseA.g + (baseB.g - baseA.g) * p,
            b: baseA.b + (baseB.b - baseA.b) * p
        )

        return ArtworkBleedPalette(
            colors: colors,
            baseColor: base.swiftColor
        )
    }

    private var baseRGB: PaletteColor {
        let ui = UIColor(baseColor)

        var r: CGFloat = 0
        var g: CGFloat = 0
        var b: CGFloat = 0
        var a: CGFloat = 0

        if ui.getRed(&r, green: &g, blue: &b, alpha: &a) {
            return PaletteColor(
                r: Double(r),
                g: Double(g),
                b: Double(b)
            )
        }

        return PaletteColor(
            r: 0.055,
            g: 0.065,
            b: 0.085
        )
    }

    private static func normalizedColors(
        _ colors: [PaletteColor],
        count: Int
    ) -> [PaletteColor] {
        guard !colors.isEmpty else {
            return Array(
                repeating: PaletteColor(r: 0.12, g: 0.16, b: 0.22),
                count: count
            )
        }

        if colors.count >= count {
            return Array(colors.prefix(count))
        }

        var result = colors

        while result.count < count {
            result.append(result[result.count % colors.count])
        }

        return result
    }

    // MARK: Light Mode

    /// The same hues lifted to pastels so black text stays readable.
    /// The fallback palette becomes plain white.
    func pastel() -> ArtworkBleedPalette {
        // Compare only the blob colours: interpolate() rebuilds baseColor,
        // which then no longer equals the original and let the blue through.
        guard colors != Self.fallback.colors else {
            let white = PaletteColor(r: 1, g: 1, b: 1)
            return ArtworkBleedPalette(
                colors: Array(repeating: white, count: 6),
                baseColor: white.swiftColor
            )
        }

        func lift(_ color: PaletteColor, saturation scale: CGFloat, brightness: CGFloat) -> PaletteColor {
            var h: CGFloat = 0
            var s: CGFloat = 0
            var v: CGFloat = 0
            var a: CGFloat = 0
            color.uiColor.getHue(&h, saturation: &s, brightness: &v, alpha: &a)

            var r: CGFloat = 0
            var g: CGFloat = 0
            var b: CGFloat = 0
            UIColor(hue: h, saturation: min(s * scale, 0.50), brightness: brightness, alpha: 1)
                .getRed(&r, green: &g, blue: &b, alpha: &a)
            return PaletteColor(r: Double(r), g: Double(g), b: Double(b))
        }

        return ArtworkBleedPalette(
            colors: colors.map { lift($0, saturation: 0.90, brightness: 0.94) },
            baseColor: lift(baseRGB, saturation: 0.25, brightness: 0.98).swiftColor
        )
    }

    // MARK: Extraction

    static func extract(from data: Data?) -> ArtworkBleedPalette {
        guard
            let data,
            let image = UIImage(data: data),
            let cgImage = image.cgImage
        else {
            return fallback
        }

        let targetSize = 28
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bytesPerPixel = 4
        let bytesPerRow = targetSize * bytesPerPixel
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue

        guard let context = CGContext(
            data: nil,
            width: targetSize,
            height: targetSize,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return fallback
        }

        context.interpolationQuality = .low
        context.draw(
            cgImage,
            in: CGRect(
                x: 0,
                y: 0,
                width: targetSize,
                height: targetSize
            )
        )

        guard
            let buffer = context.data?.assumingMemoryBound(to: UInt8.self)
        else {
            return fallback
        }

        struct Sample {
            let r: CGFloat
            let g: CGFloat
            let b: CGFloat
            let weight: CGFloat
        }

        var samples: [Sample] = []
        samples.reserveCapacity(targetSize * targetSize)

        for y in 0..<targetSize {
            for x in 0..<targetSize {
                let offset = (y * targetSize + x) * bytesPerPixel

                let r = CGFloat(buffer[offset]) / 255
                let g = CGFloat(buffer[offset + 1]) / 255
                let b = CGFloat(buffer[offset + 2]) / 255
                let a = CGFloat(buffer[offset + 3]) / 255

                guard a > 0.15 else { continue }

                let maxValue = max(r, max(g, b))
                let minValue = min(r, min(g, b))
                let brightness = (maxValue + minValue) * 0.5
                let spread = maxValue - minValue

                // Exclude the white parts which caused the flash-bang.
                // Keep a little more mid-tone range than the previous version
                // so the cloudy effect still has enough colour information.
                guard brightness < 0.88 else { continue }
                guard brightness > 0.045 else { continue }
                guard spread > 0.045 else { continue }

                let weight =
                    0.65 + min(spread * 2.2, 0.90)

                samples.append(
                    Sample(
                        r: r,
                        g: g,
                        b: b,
                        weight: weight
                    )
                )
            }
        }

        guard !samples.isEmpty else {
            return fallback
        }

        var buckets: [
            Int: (
                r: CGFloat,
                g: CGFloat,
                b: CGFloat,
                weight: CGFloat
            )
        ] = [:]

        for sample in samples {
            let qr = Int(sample.r * 5)
            let qg = Int(sample.g * 5)
            let qb = Int(sample.b * 5)

            let key = qr * 36 + qg * 6 + qb

            if let existing = buckets[key] {
                buckets[key] = (
                    existing.r + sample.r * sample.weight,
                    existing.g + sample.g * sample.weight,
                    existing.b + sample.b * sample.weight,
                    existing.weight + sample.weight
                )
            } else {
                buckets[key] = (
                    sample.r * sample.weight,
                    sample.g * sample.weight,
                    sample.b * sample.weight,
                    sample.weight
                )
            }
        }

        let ranked = buckets.values
            .sorted { $0.weight > $1.weight }
            .prefix(8)

        var extracted: [PaletteColor] = []

        for bucket in ranked {
            let r = bucket.r / bucket.weight
            let g = bucket.g / bucket.weight
            let b = bucket.b / bucket.weight

            // Limit the luminance of extracted colours. This keeps the
            // original cloudy look without turning the screen neon.
            let controlled = controlColor(
                r: r,
                g: g,
                b: b
            )

            extracted.append(controlled)
        }

        guard !extracted.isEmpty else {
            return fallback
        }

        let normalized = normalizedColors(
            extracted,
            count: 6
        )

        let average = normalized.reduce(
            (r: 0.0, g: 0.0, b: 0.0)
        ) { result, color in
            (
                result.r + color.r,
                result.g + color.g,
                result.b + color.b
            )
        }

        let count = Double(normalized.count)

        let base = PaletteColor(
            r: max((average.r / count) * 0.42, 0.035),
            g: max((average.g / count) * 0.42, 0.040),
            b: max((average.b / count) * 0.42, 0.045)
        )

        return ArtworkBleedPalette(
            colors: normalized,
            baseColor: base.swiftColor
        )
    }

    private static func controlColor(
        r: CGFloat,
        g: CGFloat,
        b: CGFloat
    ) -> PaletteColor {
        let maxValue = max(r, max(g, b))
        let minValue = min(r, min(g, b))
        let spread = maxValue - minValue

        let luminance =
            0.2126 * r +
            0.7152 * g +
            0.0722 * b

        // Keep the colour's hue/saturation, but pull very bright colours
        // down before they enter the cloudy field.
        let brightnessScale: CGFloat

        if luminance > 0.68 {
            brightnessScale = 0.68 / luminance
        } else {
            brightnessScale = 0.92
        }

        let saturationBoost: CGFloat =
            spread > 0.20 ? 1.04 : 0.96

        let centreR = (r - luminance) * saturationBoost + luminance
        let centreG = (g - luminance) * saturationBoost + luminance
        let centreB = (b - luminance) * saturationBoost + luminance

        return PaletteColor(
            r: Double(min(max(centreR * brightnessScale, 0.035), 0.72)),
            g: Double(min(max(centreG * brightnessScale, 0.035), 0.72)),
            b: Double(min(max(centreB * brightnessScale, 0.035), 0.72))
        )
    }
}

// MARK: - Shared page artwork bleed

@MainActor
private final class ArtworkBleedPageBackgroundStore: ObservableObject {
    static let shared = ArtworkBleedPageBackgroundStore()

    // Keep the outgoing artwork visible underneath the incoming artwork.
    @Published private(set) var image: UIImage?
    @Published private(set) var previousImage: UIImage?
    @Published private(set) var incomingOpacity: Double = 1
    @Published private(set) var outgoingOpacity: Double = 0
    @Published private(set) var imageURL: URL?

    private var loadingURL: URL?
    private var transitionID = 0

    func load(_ url: URL?) async {
        guard let url, url != imageURL, url != loadingURL else { return }
        loadingURL = url
        let data = await ArtworkStore.shared.data(for: url)
        guard !Task.isCancelled else {
            if loadingURL == url { loadingURL = nil }
            return
        }

        // Downsample off the main thread so large blur radii never fail Metal limits.
        let decoded = await Task.detached(priority: .userInitiated) {
            ArtworkBleedPalette.makeBlurredThumbnail(from: data, maxDimension: 160)
        }.value

        guard !Task.isCancelled,
              let decoded,
              loadingURL == url else {
            if loadingURL == url { loadingURL = nil }
            return
        }

        transitionID += 1
        let id = transitionID
        previousImage = image
        image = decoded
        imageURL = url
        incomingOpacity = 0
        outgoingOpacity = previousImage == nil ? 0 : 1
        loadingURL = nil

        // Crossfade outgoing out as incoming fades in so removing previousImage
        // after completion never causes a sudden brightness/opacity drop.
        withAnimation(.easeInOut(duration: 1.15)) {
            incomingOpacity = 1
            outgoingOpacity = 0
        }

        try? await Task.sleep(nanoseconds: 1_200_000_000)
        guard id == transitionID else { return }
        previousImage = nil
    }
}

struct ArtworkBleedPageBackground: View {
    let artworkURL: URL?

    @Environment(\.colorScheme) private var colorScheme
    @AppStorage(ToyakoPreferences.bleedingEffectKey) private var bleedingEffect = true
    @ObservedObject private var artworkStore = ArtworkBleedPageBackgroundStore.shared

    @ViewBuilder
    private func artworkLayer(_ image: UIImage, size: CGSize) -> some View {
        ZStack {
            Image(uiImage: image)
                .resizable()
                .scaledToFill()
                .frame(width: size.width * 1.18, height: size.height * 1.18)
                .blur(radius: colorScheme == .dark ? 56 : 68)
                .saturation(colorScheme == .dark ? 1.10 : 1.80)
                // Lifts dark covers so Light Mode gets a pastel tint, not grey.
                .brightness(colorScheme == .dark ? 0 : 0.50)
                .opacity(colorScheme == .dark ? 0.22 : 0.36)
                .scaleEffect(1.08)

            Image(uiImage: image)
                .resizable()
                .scaledToFill()
                .frame(width: size.width * 1.04, height: size.height * 1.04)
                .blur(radius: colorScheme == .dark ? 88 : 100)
                .saturation(colorScheme == .dark ? 1.05 : 1.50)
                .brightness(colorScheme == .dark ? 0 : 0.50)
                .opacity(colorScheme == .dark ? 0.13 : 0.18)
        }
        .frame(width: size.width, height: size.height)
        .clipped()
    }

    var body: some View {
        GeometryReader { proxy in
            ZStack {
                // The page background is appearance-aware. The previous
                // implementation always started with black and then added
                // dark artwork veils, which made Light Mode look like a
                // dimmed Dark Mode screen.
                Color(uiColor: .systemBackground)

                if bleedingEffect {
                    ZStack {
                        if let outgoingImage = artworkStore.previousImage {
                            artworkLayer(outgoingImage, size: proxy.size)
                                .opacity(artworkStore.outgoingOpacity)
                        }
                        if let incomingImage = artworkStore.image {
                            artworkLayer(incomingImage, size: proxy.size)
                                .opacity(artworkStore.incomingOpacity)
                        }

                        // One persistent veil above the complete artwork
                        // crossfade. It never participates in image animation.
                        // Dark Mode only: over white it turns the page grey.
                        if colorScheme == .dark {
                            Color.black.opacity(0.40)
                                .allowsHitTesting(false)
                        }
                    }
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
            .clipped()
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .task(id: artworkURL) {
            await artworkStore.load(artworkURL)
        }
    }
}