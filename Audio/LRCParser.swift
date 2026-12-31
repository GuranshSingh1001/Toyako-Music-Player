import Foundation

struct LRCParser {
    /// One `<mm:ss.xx>` tag of Enhanced LRC and the text that follows it.
    private struct Segment {
        let start: TimeInterval?
        let text: String
    }

    /// Longest a word can last when the file gives it no end tag.
    private static let maxOpenWordDuration: TimeInterval = 4

    static func parse(content: String) -> [LyricLine] {
        var lines: [LyricLine] = []
        var entries: [(time: TimeInterval, segments: [Segment])] = []
        let pattern = #"\[(\d{1,3}):(\d{2}(?:\.\d{1,6})?)\]"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }

        for rawLine in content.components(separatedBy: .newlines) {
            let nsLine = rawLine as NSString
            let matches = regex.matches(
                in: rawLine,
                options: [],
                range: NSRange(location: 0, length: nsLine.length)
            )
            guard !matches.isEmpty else { continue }

            let lastTimeTagEnd = matches.reduce(0) { max($0, NSMaxRange($1.range)) }
            let body = nsLine.substring(from: lastTimeTagEnd)
            let segments = wordSegments(body)
            guard !segments.allSatisfy({ $0.text.trimmingCharacters(in: .whitespaces).isEmpty }) else { continue }

            var firstTimestamp: TimeInterval?

            for match in matches {
                guard match.numberOfRanges == 3 else { continue }
                let minute = Double(nsLine.substring(with: match.range(at: 1))) ?? 0
                let second = Double(nsLine.substring(with: match.range(at: 2))) ?? 0
                let timestamp = minute * 60 + second

                // A repeated line ("[00:10.00][01:10.00]...") carries word
                // tags for its first occurrence only, so shift the others.
                let first = firstTimestamp ?? timestamp
                firstTimestamp = first
                let shifted = segments.map {
                    Segment(start: $0.start.map { $0 + timestamp - first }, text: $0.text)
                }
                entries.append((max(0, timestamp), shifted))
            }
        }

        entries.sort { $0.time < $1.time }

        var nextStart: TimeInterval?
        var followingTime: TimeInterval?
        for entry in entries.reversed() {
            if let followingTime, followingTime > entry.time {
                nextStart = followingTime
            }
            followingTime = entry.time
            lines.append(makeLine(time: entry.time, segments: entry.segments, nextStart: nextStart))
        }

        if lines.isEmpty {
            var offset: TimeInterval = 0
            for line in content.components(separatedBy: .newlines) {
                let clean = line.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !clean.isEmpty else { continue }
                lines.append(LyricLine(time: offset, text: clean))
                offset += 4.0
            }
        }

        return lines.sorted {
            if $0.time == $1.time { return $0.id.uuidString < $1.id.uuidString }
            return $0.time < $1.time
        }
    }

    private static func wordSegments(_ body: String) -> [Segment] {
        let pattern = #"<(\d{1,3}):(\d{2}(?:\.\d{1,6})?)>"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else {
            return [Segment(start: nil, text: body)]
        }

        let nsBody = body as NSString
        var segments: [Segment] = []
        var start: TimeInterval?
        var cursor = 0

        for match in regex.matches(in: body, range: NSRange(location: 0, length: nsBody.length)) {
            let text = nsBody.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
            segments.append(Segment(start: start, text: text))

            let minute = Double(nsBody.substring(with: match.range(at: 1))) ?? 0
            let second = Double(nsBody.substring(with: match.range(at: 2))) ?? 0
            start = minute * 60 + second
            cursor = NSMaxRange(match.range)
        }

        segments.append(Segment(start: start, text: nsBody.substring(from: cursor)))
        return segments
    }

    private static func makeLine(
        time: TimeInterval,
        segments: [Segment],
        nextStart: TimeInterval?
    ) -> LyricLine {
        let text = segments.map(\.text).joined()
            .trimmingCharacters(in: .whitespacesAndNewlines)

        // No word tags: an ordinary LRC line, exactly as before.
        guard segments.contains(where: { $0.start != nil }) else {
            return LyricLine(time: time, text: text)
        }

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

        for (index, segment) in segments.enumerated() {
            let start = segment.start ?? time

            // A word ends at the next tag. Without one, stop at the next
            // line, but never let it stretch across a long instrumental.
            let end: TimeInterval
            if index + 1 < segments.count, let tagged = segments[index + 1].start {
                end = max(start, tagged)
            } else {
                let limit = start + maxOpenWordDuration
                if let nextStart, nextStart > start {
                    end = min(nextStart, limit)
                } else {
                    end = limit
                }
            }

            // Japanese units keep their own timing. Latin syllables with no
            // space between them merge into one word, as in TTMLParser.
            let japanese = containsJapaneseCharacters(segment.text)
            if japanese || segment.text.first?.isWhitespace == true {
                flush()
            }

            let pieces = segment.text.split(whereSeparator: { $0.isWhitespace })
            for (pieceIndex, piece) in pieces.enumerated() {
                if pieceIndex > 0 { flush() }
                if pendingText.isEmpty { pendingStart = start }
                pendingText += piece
                pendingEnd = end
            }

            if japanese || segment.text.last?.isWhitespace == true {
                flush()
            }
        }
        flush()

        let romanized = containsJapaneseCharacters(text) ? text.toJapaneseRomaji() : nil

        // A closing tag sets the line's end, which also allows two
        // overlapping lines to stay active together.
        return LyricLine(
            time: time,
            text: text,
            endTime: words.last?.endTime,
            words: JapaneseLyricMapper.timedWordsWithRomanization(
                words,
                lineText: text,
                romanized: romanized
            ),
            generateRomanization: false,
            romanizedOverride: romanized
        )
    }
}
