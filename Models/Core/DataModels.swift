import Foundation
import UIKit
import CoreFoundation

enum RepeatMode: String, CaseIterable, Codable {
    case off
    case all
    case one
}

struct LocalTrack: Identifiable, Hashable, Codable {
    let id: UUID
    let url: URL
    let title: String
    let artist: String
    let album: String
    let genre: String
    let duration: TimeInterval
    var artworkData: Data?

    // Explicitly omit artworkData from the JSON keys to keep the file size tiny
    enum CodingKeys: String, CodingKey {
        case id, url, title, artist, album, genre, duration
    }

    init(id: UUID = UUID(), url: URL, title: String, artist: String = "Unknown Artist", album: String = "Unknown Album", genre: String = "Unknown Genre", duration: TimeInterval = 0.0, artworkData: Data? = nil) {
        self.id = id
        self.url = url
        self.title = title
        self.artist = artist
        self.album = album
        self.genre = genre
        self.duration = duration
        self.artworkData = artworkData
    }

    // Custom Decoder: Loads text instantly, leaves artwork blank until background scan finishes
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(UUID.self, forKey: .id)
        self.url = try container.decode(URL.self, forKey: .url)
        self.title = try container.decode(String.self, forKey: .title)
        self.artist = try container.decode(String.self, forKey: .artist)
        self.album = try container.decode(String.self, forKey: .album)
        self.genre = try container.decode(String.self, forKey: .genre)
        self.duration = try container.decode(TimeInterval.self, forKey: .duration)
        self.artworkData = nil 
    }

    // Custom Encoder: Skips encoding the massive image data array into the JSON file
    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(url, forKey: .url)
        try container.encode(title, forKey: .title)
        try container.encode(artist, forKey: .artist)
        try container.encode(album, forKey: .album)
        try container.encode(genre, forKey: .genre)
        try container.encode(duration, forKey: .duration)
    }
}

struct AlbumGroup: Identifiable, Hashable {
    var id: String { "\(name)_\(artist)" }
    let name: String
    let artist: String
    let artworkURL: URL?
    let tracks: [LocalTrack]
}

struct ArtistGroup: Identifiable, Hashable {
    var id: String { name }
    let name: String
    let tracks: [LocalTrack]
}

struct Playlist: Identifiable, Codable {
    let id: UUID
    var name: String
    var trackURLs: [URL]
    /// Optional checksum map (`canonicalPath` -> `"size:sha256"`) so playlist
    /// entries remain recoverable even if a file is moved across multiple scans
    /// or its old track record is no longer in `cachedTracks`.
    var trackChecksums: [String: String]?

    init(
        id: UUID = UUID(),
        name: String,
        trackURLs: [URL] = [],
        trackChecksums: [String: String]? = nil
    ) {
        self.id = id
        self.name = name
        self.trackURLs = trackURLs
        self.trackChecksums = trackChecksums
    }
}

struct LyricUnit: Identifiable, Equatable {
    let id = UUID()
    let text: String
    let romanized: String?
    let startTime: TimeInterval
    let endTime: TimeInterval
    let isAtomicWord: Bool

    init(
        text: String,
        romanized: String? = nil,
        startTime: TimeInterval,
        endTime: TimeInterval,
        isAtomicWord: Bool = false
    ) {
        self.text = text
        self.romanized = romanized
        self.startTime = startTime
        self.endTime = max(startTime, endTime)
        self.isAtomicWord = isAtomicWord
    }
}

struct LyricWord: Identifiable, Equatable {
    let id = UUID()
    let text: String
    let startTime: TimeInterval
    let endTime: TimeInterval
    let units: [LyricUnit]

    init(
        text: String,
        startTime: TimeInterval,
        endTime: TimeInterval,
        units: [LyricUnit]? = nil,
        generateRomanization: Bool = true
    ) {
        self.text = text
        self.startTime = startTime
        self.endTime = max(startTime, endTime)
        self.units = units ?? JapaneseLyricMapper.units(
            for: text,
            startTime: startTime,
            endTime: endTime,
            generateRomanization: generateRomanization
        )
    }
}

struct LyricLine: Identifiable, Equatable {
    let id = UUID()
    let time: TimeInterval
    let text: String
    let romanized: String?
    let endTime: TimeInterval
    let words: [LyricWord]

    init(
        time: TimeInterval,
        text: String,
        endTime: TimeInterval? = nil,
        words: [LyricWord] = [],
        generateRomanization: Bool = true,
        romanizedOverride: String? = nil
    ) {
        self.time = time
        self.text = text
        self.romanized = romanizedOverride ?? (generateRomanization ? text.toJapaneseRomaji() : nil)
        self.endTime = max(
            time,
            endTime ?? words.last?.endTime ?? time
        )
        self.words = words
    }

    var hasWordTiming: Bool {
        !words.isEmpty
    }

    /// True when this line has an actual interval rather than only an LRC-style
    /// start timestamp. TTML uses this interval to keep overlapping singers
    /// visually active until their own paragraph ends.
    var hasTimedInterval: Bool {
        hasWordTiming || endTime > time + 0.001
    }

    var containsJapanese: Bool {
        containsJapaneseCharacters(text)
    }
}

func containsJapaneseCharacters(_ text: String) -> Bool {
    text.unicodeScalars.contains { scalar in
        switch scalar.value {
        case 0x3040...0x309F, // Hiragana
             0x30A0...0x30FF, // Katakana
             0x31F0...0x31FF, // Katakana extensions
             0x3400...0x4DBF, // CJK extension A
             0x4E00...0x9FFF, // CJK Unified Ideographs
             0xF900...0xFAFF, // CJK compatibility ideographs
             0xFF66...0xFF9D: // Half-width Katakana
            return true
        default:
            return false
        }
    }
}

// CFStringTokenizer's Japanese transliteration path is kept for its accurate
// kanji readings, but access is serialized because the tokenizer/ICU stack can
// be entered concurrently while TTML lyrics are being prepared for playback.
enum JapaneseRomajiTokenizerLock {
    static let lock = NSRecursiveLock()
}

extension String {
    func toJapaneseRomaji() -> String? {
        JapaneseRomajiTokenizerLock.lock.lock()
        defer { JapaneseRomajiTokenizerLock.lock.unlock() }

        guard self.range(of: #"[一-龯ぁ-んァ-ヶ]"#, options: .regularExpression) != nil else {
            return nil
        }

        let sanitized = self
            .replacingOccurrences(of: "、", with: ", ")
            .replacingOccurrences(of: "。", with: ". ")
            .replacingOccurrences(of: "　", with: " ")

        let cfText = sanitized as CFString
        let length = CFStringGetLength(cfText)
        guard length > 0 else { return nil }

        let localeIdentifier = CFLocaleCreateCanonicalLanguageIdentifierFromString(kCFAllocatorDefault, "ja" as CFString)
        guard let locale = CFLocaleCreate(kCFAllocatorDefault, localeIdentifier),
              let tokenizer = CFStringTokenizerCreate(
                  kCFAllocatorDefault,
                  cfText,
                  CFRangeMake(0, length),
                  kCFStringTokenizerUnitWord,
                  locale
              ) else {
            return nil
        }

        var words: [String] = []
        var tokenType = CFStringTokenizerAdvanceToNextToken(tokenizer)

        while !tokenType.isEmpty {
            if let latin = CFStringTokenizerCopyCurrentTokenAttribute(tokenizer, kCFStringTokenizerAttributeLatinTranscription) as? String {
                let cleaned = latin.trimmingCharacters(in: CharacterSet.whitespaces)
                if !cleaned.isEmpty {
                    words.append(cleaned)
                }
            } else {
                let range = CFStringTokenizerGetCurrentTokenRange(tokenizer)
                let sub = (CFStringCreateWithSubstring(kCFAllocatorDefault, cfText, range) as String)
                    .trimmingCharacters(in: CharacterSet.whitespaces)
                if !sub.isEmpty {
                    words.append(sub)
                }
            }
            tokenType = CFStringTokenizerAdvanceToNextToken(tokenizer)
        }

        var result = words.joined(separator: " ")
        result = result.replacingOccurrences(of: " ,", with: ",")
        result = result.replacingOccurrences(of: " .", with: ".")
        result = result.replacingOccurrences(of: " !", with: "!")
        result = result.replacingOccurrences(of: " ?", with: "?")
        result = result.replacingOccurrences(of: " )", with: ")")
        result = result.replacingOccurrences(of: "( ", with: "(")
        result = result.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines)

        return (result.isEmpty || result == self) ? nil : result
    }
}
