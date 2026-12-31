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
        version: "2.2.7",
        sections: [
            Section(title: "New", icon: "sparkles", items: [
                "Ogg Opus (.opus) playback with tags, cover art, exact duration and seeking",
                "Enhanced LRC word-by-word timing support",
                "Lyricsfile (YAML) support for plain, line-synced and word-synced lyrics"
            ]),
            Section(title: "Improved", icon: "arrow.up.circle", items: [
                "Opus files stream directly in real time with no temporary file conversion",
                "Cleaner project structure under the hood"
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
