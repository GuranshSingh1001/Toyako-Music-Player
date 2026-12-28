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
        version: "2.2.5",
        sections: [
            Section(title: "New", icon: "sparkles", items: [
                "iPhone support",
                "The mini player artwork grows into Now Playing",
                "The artwork glides into place when you show lyrics or the queue",
                "Import .lrc and .ttml lyric files from inside the app"
            ]),
            Section(title: "Improved", icon: "arrow.up.circle", items: [
                "The artwork responds to Play/Pause without the earlier pause",
                "Now Playing follows Light and Dark Mode, blending into the artwork colours"
            ]),
            Section(title: "Fixed", icon: "wrench.and.screwdriver", items: [
                "The Continue button on this screen is now readable in Dark Mode",
                "Changing the theme updates Settings straight away"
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
