import Foundation
import Yams

/// Lyricsfile: YAML lyrics that can be plain, line-synced or word-synced.
/// https://github.com/tranxuanthang/lrcget/blob/main/LYRICSFILE_CONCEPT.md
struct LyricsfileParser {
    /// Longest a word can last when the file gives it no end time.
    static let maxOpenWordDuration: TimeInterval = 4

    private struct RawWord {
        let text: String
        let start: TimeInterval
        let end: TimeInterval?
    }

    private struct RawLine {
        let text: String
        let start: TimeInterval
        let end: TimeInterval?
        let words: [RawWord]
    }

    static func parse(content: String) -> [LyricLine] {
        guard let root = (try? Yams.compose(yaml: content))?.mapping,
              // Other YAML files have no version and are ignored.
              root["version"]?.scalar != nil else {
            return []
        }

        // As with the LRC convention, a positive offset shows lyrics earlier.
        let offset = seconds(root["metadata"]?.mapping?["offset_ms"]) ?? 0
        func shifted(_ time: TimeInterval) -> TimeInterval { max(0, time - offset) }

        var raw: [RawLine] = []
        if let nodes = root["lines"]?.sequence {
            for node in nodes {
                guard let line = node.mapping,
                      let start = seconds(line["start_ms"]) else { continue }

                var words: [RawWord] = []
                if let wordNodes = line["words"]?.sequence {
                    for wordNode in wordNodes {
                        guard let word = wordNode.mapping,
                              let text = word["text"]?.scalar?.string,
                              let wordStart = seconds(word["start_ms"]) else { continue }
                        words.append(RawWord(
                            text: text,
                            start: shifted(wordStart),
                            end: seconds(word["end_ms"]).map(shifted)
                        ))
                    }
                }

                raw.append(RawLine(
                    text: line["text"]?.scalar?.string ?? words.map(\.text).joined(),
                    start: shifted(start),
                    end: seconds(line["end_ms"]).map(shifted),
                    words: words
                ))
            }
        }

        if raw.isEmpty {
            return plainLines(root["plain"]?.scalar?.string)
        }

        raw.sort { $0.start < $1.start }

        return raw.enumerated().map { index, line -> LyricLine in
            let nextStart = raw[(index + 1)...].first { $0.start > line.start }?.start

            guard !line.words.isEmpty else {
                return LyricLine(time: line.start, text: line.text, endTime: line.end)
            }

            let fragments = line.words.enumerated().map { position, word -> (text: String, start: TimeInterval, end: TimeInterval) in
                var end = word.end
                if end == nil, position + 1 < line.words.count {
                    end = line.words[position + 1].start
                }
                let limit = word.start + maxOpenWordDuration
                var fallback = limit
                if let nextStart, nextStart > word.start {
                    fallback = min(nextStart, limit)
                }
                // The last word must not stretch across an instrumental just
                // because its line stays on screen until the next one.
                if end == nil, let lineEnd = line.end {
                    fallback = min(lineEnd, limit)
                }
                return (text: word.text, start: word.start, end: max(word.start, end ?? fallback))
            }

            return wordSyncedLine(
                time: line.start,
                text: line.text,
                fragments: fragments,
                endTime: line.end
            )
        }
    }

    /// Builds a karaoke line from timed text fragments. Also used by
    /// Enhanced LRC.
    static func wordSyncedLine(
        time: TimeInterval,
        text: String,
        fragments: [(text: String, start: TimeInterval, end: TimeInterval)],
        endTime: TimeInterval?
    ) -> LyricLine {
        var words: [LyricWord] = []
        var pendingText = ""
        var pendingStart = time
        var pendingEnd = time

        func flush() {
            guard !pendingText.isEmpty else { return }
            words.append(
                LyricWord(
                    text: pendingText,
                    startTime: pendingStart,
                    endTime: pendingEnd,
                    generateRomanization: false
                )
            )
            pendingText = ""
        }

        for fragment in fragments {
            // Japanese units keep their own timing. Latin syllables with no
            // space between them merge into one word, as in TTMLParser.
            let japanese = containsJapaneseCharacters(fragment.text)
            if japanese || fragment.text.first?.isWhitespace == true {
                flush()
            }

            let pieces = fragment.text.split(whereSeparator: { $0.isWhitespace })
            for (index, piece) in pieces.enumerated() {
                if index > 0 { flush() }
                if pendingText.isEmpty { pendingStart = fragment.start }
                pendingText += piece
                pendingEnd = fragment.end
            }

            if japanese || fragment.text.last?.isWhitespace == true {
                flush()
            }
        }
        flush()

        let cleanText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let romanized = containsJapaneseCharacters(cleanText) ? cleanText.toJapaneseRomaji() : nil

        return LyricLine(
            time: time,
            text: cleanText,
            endTime: endTime ?? words.last?.endTime,
            words: JapaneseLyricMapper.timedWordsWithRomanization(
                words,
                lineText: cleanText,
                romanized: romanized
            ),
            generateRomanization: false,
            romanizedOverride: romanized
        )
    }

    private static func seconds(_ node: Node?) -> TimeInterval? {
        guard let string = node?.scalar?.string,
              let milliseconds = Double(string),
              milliseconds.isFinite else { return nil }
        return milliseconds / 1000
    }

    /// Unsynced lyrics, spaced out the same way as an untimed LRC file.
    private static func plainLines(_ plain: String?) -> [LyricLine] {
        (plain ?? "")
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && $0 != "null" && $0 != "~" }
            .enumerated()
            .map { LyricLine(time: Double($0.offset) * 4, text: $0.element) }
    }
}
