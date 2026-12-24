import Foundation

/// The notes shown once after an update. For every release, change
/// `version` to match MARKETING_VERSION in project.yml and edit `sections`.
struct ReleaseNotes {
    struct Section: Identifiable {
        let title: String
        let icon: String
        let items: [String]
        var id: String { title }
    }

    let version: String
    let sections: [Section]

    static let latest = ReleaseNotes(
        version: "2.2.4",
        sections: [
            Section(title: "New", icon: "sparkles", items: [
                "Flow lyrics animation, now the default, with word-by-word highlighting for word-synced lyrics and full-line highlighting for others",
                "Word-synced (TTML) lyrics in Toyako Remote",
                "Toyako Remote follows your app's lyric style, glow, text size and spacing",
                "A What's New screen after each update"
            ]),
            Section(title: "Improved", icon: "arrow.up.circle", items: [
                "Smoother opening and closing of Now Playing, with artwork colours appearing as it opens",
                "Smoother play/pause and artwork grow/shrink animations",
                "Smoother mini player animations",
                "Smoother lyric animation and line changes",
                "Smoother, faster lyrics in Toyako Remote, with the same look on phone and desktop",
                "Better lyric spacing and centred artwork in Toyako Remote"
            ]),
            Section(title: "Fixed", icon: "wrench.and.screwdriver", items: [
                "Scrolling lyrics no longer closes Now Playing",
                "Auto-scroll now pauses briefly while you scroll lyrics yourself",
                "Volume slider stays in closer sync with the iPad volume",
                "Smoother volume control in Toyako Remote",
                "Playback shows as paused when headphones disconnect",
                "Controls no longer shift when switching between artwork and lyrics in Toyako Remote"
            ]),
            Section(title: "Removed", icon: "minus.circle", items: [
                "Smooth lyrics style (anyone using it moves to Dynamic)"
            ])
        ]
    )
}

/// Remembers which version's notes the user has already seen.
enum WhatsNew {
    private static let lastSeenKey = "Toyako.WhatsNew.LastSeenVersion"

    static var currentVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
    }

    /// Call at launch. A fresh install has nothing "new" to announce.
    static func prepare(isExistingInstall: Bool) {
        if !isExistingInstall && UserDefaults.standard.string(forKey: lastSeenKey) == nil {
            markSeen()
        }
    }

    static var shouldShow: Bool {
        ReleaseNotes.latest.version == currentVersion
            && UserDefaults.standard.string(forKey: lastSeenKey) != currentVersion
    }

    static func markSeen() {
        UserDefaults.standard.set(currentVersion, forKey: lastSeenKey)
    }
}
