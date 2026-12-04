import Foundation

struct SmartLibrarySearch {
    static func rank(_ tracks: [LocalTrack], query: String) -> [LocalTrack] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return tracks }
        let normalizedQuery = normalize(q)
        let queryTokens = Set(normalizedQuery.split(separator: " ").map(String.init))

        return tracks.compactMap { track in
            let fields: [(String, Double)] = [
                (track.title, 100),
                (track.artist, 75),
                (track.album, 60),
                (track.genre, 40),
                (track.url.deletingPathExtension().lastPathComponent, 30)
            ]
            var best = 0.0
            for (field, weight) in fields {
                let value = normalize(field)
                if value == normalizedQuery { best = max(best, weight + 40) }
                else if value.hasPrefix(normalizedQuery) { best = max(best, weight + 25) }
                else if value.contains(normalizedQuery) { best = max(best, weight + 15) }
                let tokens = Set(value.split(separator: " ").map(String.init))
                let overlap = queryTokens.intersection(tokens).count
                if !queryTokens.isEmpty { best = max(best, weight * Double(overlap) / Double(queryTokens.count)) }
                if normalizedQuery.count >= 3 {
                    let maxLen = max(normalizedQuery.count, value.count)
                    if maxLen > 0 {
                        // A match below 0.72 similarity cannot contribute to the
                        // ranking. Bound edit distance to that threshold so long
                        // metadata fields do not allocate and fill a full matrix.
                        let maximumUsefulDistance = Int(floor(Double(maxLen) * 0.28))
                        let distance = levenshtein(
                            normalizedQuery,
                            value,
                            maximumDistance: maximumUsefulDistance
                        )
                        if distance <= maximumUsefulDistance {
                            let similarity = 1.0 - Double(distance) / Double(maxLen)
                            best = max(best, weight * similarity)
                        }
                    }
                }
            }
            return best > 0 ? (best, track) : nil
        }
        .sorted { $0.0 > $1.0 }
        .map(\.1)
    }

    private static func normalize(_ value: String) -> String {
        value.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
            .replacingOccurrences(of: "[_-]", with: " ", options: .regularExpression)
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
    }

    private static func levenshtein(
        _ lhs: String,
        _ rhs: String,
        maximumDistance: Int
    ) -> Int {
        let a = Array(lhs)
        let b = Array(rhs)
        if a.isEmpty { return b.count }
        if b.isEmpty { return a.count }
        if abs(a.count - b.count) > maximumDistance {
            return maximumDistance + 1
        }

        let sentinel = maximumDistance + 1
        var previous = Array(0...b.count)

        for i in 1...a.count {
            var current = Array(repeating: sentinel, count: b.count + 1)
            current[0] = i
            var rowMinimum = current[0]

            let lowerBound = max(1, i - maximumDistance)
            let upperBound = min(b.count, i + maximumDistance)
            if lowerBound <= upperBound {
                for j in lowerBound...upperBound {
                    current[j] = min(
                        previous[j] + 1,
                        current[j - 1] + 1,
                        previous[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1)
                    )
                    rowMinimum = min(rowMinimum, current[j])
                }
            }

            if rowMinimum > maximumDistance {
                return sentinel
            }
            previous = current
        }

        return previous[b.count]
    }
}
