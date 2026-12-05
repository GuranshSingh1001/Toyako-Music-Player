import SwiftUI

struct ToyakoPreferences {
    static let showRomanizationKey = "Toyako.Lyrics.ShowRomanization"
    static let karaokeGlowKey = "Toyako.Lyrics.KaraokeGlow"
    static let lyricsFontScaleKey = "Toyako.Lyrics.FontScale"
    static let lyricsLineSpacingKey = "Toyako.Lyrics.LineSpacing"
    static let lyricsAnimationStyleKey = "Toyako.Lyrics.AnimationStyle"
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
            lyricsAnimationStyleKey: "apple",
            showAudioInfoKey: true,
            translationKey: false,
            automaticArtistArtworkKey: false,
            bleedingEffectKey: true,
            libraryArtworkSizeKey: 180.0,
            appearanceKey: "system",
            liquidGlassKey: true
        ])

        // Replace the retired Dynamic/Smooth/Minimal styles with Apple's
        // word-reveal animation. Keep existing installs on a valid style.
        let savedLyricsStyle = UserDefaults.standard.string(forKey: lyricsAnimationStyleKey)
        if savedLyricsStyle == nil || ["dynamic", "smooth", "minimal", "classic"].contains(savedLyricsStyle ?? "") {
            UserDefaults.standard.set("apple", forKey: lyricsAnimationStyleKey)
        }
    }
}

enum LyricsAnimationStyle: String, CaseIterable, Identifiable {
    case apple
    case expressive

    var id: String { rawValue }

    var title: String {
        switch self {
        case .apple: "Apple"
        case .expressive: "Expressive"
        }
    }
}
