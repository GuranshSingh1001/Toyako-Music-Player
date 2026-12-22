import SwiftUI

/// The "Flow" lyrics animation, used for both TTML and LRC.
/// Word by word: each word fills from left to right as it is sung.
/// Line by line, and any line without word timing: the whole line lights up at once.
struct FlowLyricLine: View {
    let line: LyricLine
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

    init(line: LyricLine, isActive: Bool, isPast: Bool,
         currentTime: TimeInterval, isPlaying: Bool, compact: Bool, translatedText: String?) {
        self.line = line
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

    private var wordByWord: Bool {
        line.hasWordTiming && highlight == LyricsHighlightMode.word.rawValue
    }
    private var fontSize: CGFloat { (compact ? 42 : 50) * fontScale }

    var body: some View {
        let pieces = makePieces()
        let hasUnitRomaji = pieces.contains { $0.romanized != nil }

        VStack(alignment: .leading, spacing: 6) {
            TimelineView(.animation(minimumInterval: 1.0 / 60.0, paused: !(isActive && isPlaying && wordByWord))) { timeline in
                let time = playbackTime(at: timeline.date)

                if line.hasWordTiming {
                    FlowLayout(horizontalSpacing: 0, verticalSpacing: 6) {
                        ForEach(pieces) { piece in
                            pieceView(piece, time: time)
                        }
                    }
                } else {
                    Text(line.text)
                        .font(.system(size: fontSize, weight: .bold, design: .rounded))
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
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
        .offset(y: lift)
        .animation(.spring(response: 0.4, dampingFraction: 0.8), value: isActive)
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
        guard line.containsJapanese else {
            return line.words.enumerated().map { index, word in
                Piece(id: index, text: word.text, romanized: nil,
                      start: word.startTime, end: word.endTime, spaceAfter: true)
            }
        }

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
}
