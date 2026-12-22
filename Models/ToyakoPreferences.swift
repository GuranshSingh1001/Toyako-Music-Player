import SwiftUI

struct ToyakoPreferences {
    static let showRomanizationKey = "Toyako.Lyrics.ShowRomanization"
    static let karaokeGlowKey = "Toyako.Lyrics.KaraokeGlow"
    static let lyricsFontScaleKey = "Toyako.Lyrics.FontScale"
    static let lyricsLineSpacingKey = "Toyako.Lyrics.LineSpacing"
    static let lyricsAnimationStyleKey = "Toyako.Lyrics.AnimationStyle"
    static let lyricsHighlightKey = "Toyako.Lyrics.Highlight"
    static let showAudioInfoKey = "Toyako.NowPlaying.ShowAudioInfo"
    static let translationKey = "Toyako.Lyrics.Translation"
    static let automaticArtistArtworkKey = "Toyako.ArtistArtwork.AutomaticDownloads"
    // Bump the preference key so the artwork bleed is restored as enabled
    // for installs that previously saved the effect as disabled.
    static let bleedingEffectKey = "Toyako.Appearance.BleedingEffect.Restored"
    static let libraryArtworkSizeKey = "Toyako.Appearance.LibraryArtworkSize"
    static let appearanceKey = "Toyako.Appearance.ColorScheme"
    static let liquidGlassKey = "Toyako.Appearance.LiquidGlass"

    static func registerDefaults() {
        UserDefaults.standard.register(defaults: [
            showRomanizationKey: true,
            karaokeGlowKey: true,
            lyricsFontScaleKey: 1.0,
            lyricsLineSpacingKey: 30.0,
            lyricsAnimationStyleKey: "flow",
            lyricsHighlightKey: "word",
            showAudioInfoKey: true,
            translationKey: false,
            automaticArtistArtworkKey: false,
            bleedingEffectKey: true,
            libraryArtworkSizeKey: 180.0,
            appearanceKey: "system",
            liquidGlassKey: true
        ])

        // Classic was removed because it was visually too close to Smooth.
        if UserDefaults.standard.string(forKey: lyricsAnimationStyleKey) == "classic" {
            UserDefaults.standard.set("smooth", forKey: lyricsAnimationStyleKey)
        }
    }
}

enum LyricsAnimationStyle: String, CaseIterable, Identifiable {
    case flow
    case dynamic
    case smooth
    case minimal

    var id: String { rawValue }

    var title: String {
        switch self {
        case .flow: "Flow"
        case .dynamic: "Dynamic"
        case .smooth: "Smooth"
        case .minimal: "Minimal"
        }
    }
}

enum LyricsHighlightMode: String, CaseIterable, Identifiable {
    case word
    case line

    var id: String { rawValue }

    var title: String {
        switch self {
        case .word: "Word by Word"
        case .line: "Line by Line"
        }
    }
}
