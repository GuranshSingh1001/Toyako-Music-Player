import Foundation

struct LRCParser {
    static func parse(content: String) -> [LyricLine] {
        var lines: [LyricLine] = []
        let pattern = #"\[(\d{1,3}):(\d{2}(?:\.\d{1,6})?)\]"#
        let metadataPattern = #"^\[(?:ar|ti|al|by|re|ve|length|offset|la|tool|id|au|kana|sign):.*\]$"#
        let offsetPattern = #"(?im)^\[offset:([+-]?\d+)\]"#

        guard let regex = try? NSRegularExpression(pattern: pattern),
              let metadataRegex = try? NSRegularExpression(pattern: metadataPattern, options: [.caseInsensitive]) else {
            return []
        }

        let fullRange = NSRange(content.startIndex..., in: content)
        let offsetMilliseconds: Double = {
            guard let offsetRegex = try? NSRegularExpression(pattern: offsetPattern),
                  let match = offsetRegex.firstMatch(in: content, range: fullRange),
                  match.numberOfRanges > 1,
                  let range = Range(match.range(at: 1), in: content),
                  let value = Double(content[range]) else {
                return 0
            }
            return value
        }()

        for rawLine in content.components(separatedBy: .newlines) {
            let cleanLine = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleanLine.isEmpty else { continue }

            let rawRange = NSRange(rawLine.startIndex..., in: rawLine)
            if metadataRegex.firstMatch(in: rawLine, range: rawRange) != nil {
                continue
            }

            let nsLine = rawLine as NSString
            let matches = regex.matches(in: rawLine, options: [], range: NSRange(location: 0, length: nsLine.length))
            guard !matches.isEmpty else { continue }

            let lastTimeTagEnd = matches.reduce(0) { max($0, NSMaxRange($1.range)) }
            let text = nsLine.substring(from: lastTimeTagEnd).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }

            for match in matches {
                guard match.numberOfRanges == 3 else { continue }
                let minute = Double(nsLine.substring(with: match.range(at: 1))) ?? 0
                let second = Double(nsLine.substring(with: match.range(at: 2))) ?? 0
                guard second >= 0, second < 60 else { continue }
                let timestamp = max(0, minute * 60 + second + offsetMilliseconds / 1000)
                lines.append(LyricLine(time: timestamp, text: text))
            }
        }

        // Keep support for plain-text sidecars, but never surface LRC metadata
        // headers as lyric lines when the file contains no timestamp tags.
        if lines.isEmpty {
            var offset: TimeInterval = 0
            for rawLine in content.components(separatedBy: .newlines) {
                let clean = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !clean.isEmpty else { continue }
                let range = NSRange(rawLine.startIndex..., in: rawLine)
                if metadataRegex.firstMatch(in: rawLine, range: range) != nil { continue }
                lines.append(LyricLine(time: offset, text: clean))
                offset += 4.0
            }
        }

        return lines.sorted {
            if $0.time == $1.time { return $0.id.uuidString < $1.id.uuidString }
            return $0.time < $1.time
        }
    }
}
