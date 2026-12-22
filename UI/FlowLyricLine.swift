import SwiftUI

/// The "Flow" lyrics animation, used for both TTML and LRC.
/// Word by word: each word fills from left to right as it is sung.
/// Line by line: the words of the active line rise in one after another.
struct FlowLyricLine: View {
    let line: LyricLine
    let nextLineTime: TimeInterval?
    let isActive: Bool
    let isPast: Bool
    let currentTime: TimeInterval
    let isPlaying: Bool
    let compact: Bool
    let translatedText: String?

    @AppStorage(ToyakoPreferences.lyricsHighlightKey) private var highlight = LyricsHighlightMode.word.rawValue
    @AppStorage(ToyakoPreferences.lyricsFontScaleKey) private var fontScale = 1.0
    @AppStorage(ToyakoPreferences.showRomanizationKey) private var showRomanization = true
    @AppStorage(ToyakoPreferences.translationKey) private var showTranslation = false
    @AppStorage(ToyakoPreferences.karaokeGlowKey) private var glow = true

    @State private var anchor: (time: TimeInterval, date: Date)?

    init(line: LyricLine, nextLineTime: TimeInterval?, isActive: Bool, isPast: Bool,
         currentTime: TimeInterval, isPlaying: Bool, compact: Bool, translatedText: String?) {
        self.line = line
        self.nextLineTime = nextLineTime
        self.isActive = isActive
        self.isPast = isPast
        self.currentTime = currentTime
        self.isPlaying = isPlaying
        self.compact = compact
        self.translatedText = translatedText
    }

    private struct Piece: Identifiable {
        let id: Int
        let text: String
        let romanized: String?
        let start: TimeInterval
        let end: TimeInterval
        let spaceAfter: Bool
    }

    private var wordByWord: Bool { highlight == LyricsHighlightMode.word.rawValue }
    private var fontSize: CGFloat { (compact ? 42 : 50) * fontScale }

    var body: some View {
        let pieces = makePieces()
        let hasUnitRomaji = pieces.contains { $0.romanized != nil }

        VStack(alignment: .leading, spacing: 6) {
            TimelineView(.animation(minimumInterval: 1.0 / 60.0, paused: !(isActive && isPlaying && wordByWord))) { timeline in
                let time = playbackTime(at: timeline.date)

                FlowLayout(horizontalSpacing: 0, verticalSpacing: 6) {
                    ForEach(pieces) { piece in
                        pieceView(piece, time: time)
                    }
                }
            }

            if showRomanization, !hasUnitRomaji, line.containsJapanese,
               let romanized = line.romanized, !romanized.isEmpty {
                secondaryText(romanized, size: compact ? 18 : 22)
            }

            if showTranslation, line.containsJapanese,
               let translatedText, !translatedText.isEmpty {
                secondaryText(translatedText, size: compact ? 15 : 18)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .opacity(isActive ? 1 : (isPast ? 0.16 : 0.30))
        .blur(radius: isActive ? 0 : (isPast ? 3 : 1.4))
        .scaleEffect(isActive ? 1 : 0.94, anchor: .leading)
        .animation(.spring(response: 0.55, dampingFraction: 0.82), value: isActive)
        .onAppear { anchor = (currentTime, Date()) }
        .onChange(of: currentTime) { _, newValue in anchor = (newValue, Date()) }
        .onChange(of: isPlaying) { _, _ in anchor = (currentTime, Date()) }
    }

    private func secondaryText(_ text: String, size: CGFloat) -> some View {
        Text(text)
            .font(.system(size: size * fontScale, weight: .medium, design: .rounded))
            .foregroundStyle(.primary.opacity(0.6))
            .fixedSize(horizontal: false, vertical: true)
    }

    /// The player reports its position 4 times a second; fill in between.
    private func playbackTime(at date: Date) -> TimeInterval {
        guard isActive, isPlaying, let anchor else { return currentTime }
        return anchor.time + min(0.5, max(0, date.timeIntervalSince(anchor.date)))
    }

    private func pieceView(_ piece: Piece, time: TimeInterval) -> some View {
        let duration = max(0.05, piece.end - piece.start)
        // Inactive lines are drawn fully lit; the line opacity dims them.
        let progress: Double = isActive && wordByWord
            ? min(1, max(0, (time - piece.start) / duration))
            : 1
        // Only long, held notes glow.
        let glowStrength = glow && isActive && wordByWord && duration > 0.9 ? sin(.pi * progress) : 0
        let lift: CGFloat = isActive && wordByWord ? -3 * CGFloat(min(1, progress * 2)) : 0

        return VStack(alignment: .leading, spacing: 1) {
            sweptText(piece.text, size: fontSize, weight: .bold, progress: progress)
                .shadow(color: .primary.opacity(0.7 * glowStrength), radius: 10 * glowStrength)

            if showRomanization, let romanized = piece.romanized {
                sweptText(romanized, size: fontSize * 0.42, weight: .medium, progress: progress)
                    .opacity(0.75)
            }
        }
        .fixedSize()
        .padding(.trailing, piece.spaceAfter ? fontSize * 0.26 : 0)
        .offset(y: lift + (!wordByWord && !isActive ? 7 : 0))
        .animation(
            wordByWord
                ? .spring(response: 0.4, dampingFraction: 0.8)
                : .spring(response: 0.45, dampingFraction: 0.72).delay(isActive ? Double(min(piece.id, 14)) * 0.035 : 0),
            value: isActive
        )
    }

    private func sweptText(_ text: String, size: CGFloat, weight: Font.Weight, progress: Double) -> some View {
        let font = Font.system(size: size, weight: weight, design: .rounded)
        let edge = 0.3
        let position = progress * (1 + edge)

        return Text(text)
            .font(font)
            .foregroundStyle(.primary.opacity(0.28))
            .overlay(alignment: .leading) {
                Text(text)
                    .font(font)
                    .foregroundStyle(.primary)
                    .mask {
                        LinearGradient(
                            stops: [
                                .init(color: .black, location: max(0, position - edge)),
                                .init(color: .clear, location: min(1, position))
                            ],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                    }
            }
    }

    private func makePieces() -> [Piece] {
        if line.hasWordTiming {
            if line.containsJapanese {
                let units = line.words.flatMap(\.units)
                let complete = units
                    .filter { containsJapaneseCharacters($0.text) }
                    .allSatisfy { !($0.romanized ?? "").isEmpty }

                return units.enumerated().map { index, unit in
                    Piece(
                        id: index,
                        text: unit.text,
                        romanized: complete && containsJapaneseCharacters(unit.text) ? unit.romanized : nil,
                        start: unit.startTime,
                        end: unit.endTime,
                        spaceAfter: !containsJapaneseCharacters(unit.text)
                    )
                }
            }

            return line.words.enumerated().map { index, word in
                Piece(id: index, text: word.text, romanized: nil,
                      start: word.startTime, end: word.endTime, spaceAfter: true)
            }
        }

        return estimatedPieces()
    }

    /// LRC only stores when a line starts, so word timing is estimated by
    /// sharing the line's duration between words according to their length.
    private func estimatedPieces() -> [Piece] {
        var tokens: [(text: String, spaceAfter: Bool)] = []

        // Splitting right-to-left text would put its words in the wrong order.
        let isRightToLeft = line.text.unicodeScalars.contains { (0x0590...0x08FF).contains($0.value) }

        if isRightToLeft {
            return [Piece(id: 0, text: line.text, romanized: nil,
                          start: line.time, end: line.time + 0.4, spaceAfter: false)]
        }

        for word in line.text.split(whereSeparator: \.isWhitespace).map(String.init) {
            if containsJapaneseCharacters(word) {
                tokens.append(contentsOf: word.map { (String($0), false) })
            } else {
                tokens.append((word, true))
            }
        }

        let totalLength = max(1, tokens.reduce(0) { $0 + $1.text.count })
        var duration = max(1.2, Double(totalLength) * 0.14)
        if let nextLineTime {
            duration = min(duration, max(0.3, (nextLineTime - line.time) * 0.9))
        }

        var start = line.time
        return tokens.enumerated().map { index, token in
            let end = start + duration * Double(token.text.count) / Double(totalLength)
            defer { start = end }
            return Piece(id: index, text: token.text, romanized: nil,
                         start: start, end: end, spaceAfter: token.spaceAfter)
        }
    }
}
