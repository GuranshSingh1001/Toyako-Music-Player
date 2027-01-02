import SwiftUI
import Foundation

/// Commands exposed through the native iPadOS 26 menu bar.
/// On iPad, the system reveals this menu bar when the user swipes down from
/// the top edge while using Windowed Apps or Stage Manager.
struct ToyakoCommands: Commands {
    @AppStorage("Toyako.NowPlayingPresented") private var isNowPlayingPresented = false

    var body: some Commands {
        CommandMenu("File") {
            Button {
                NotificationCenter.default.post(name: .toyakoCommandImportSongs, object: nil)
            } label: {
                Label("Import Songs…", systemImage: "square.and.arrow.down")
            }
            .keyboardShortcut("i", modifiers: [.command])

            Divider()

            Button {
                NotificationCenter.default.post(name: .toyakoCommandNewPlaylist, object: nil)
            } label: {
                Label("New Playlist…", systemImage: "plus")
            }
            .keyboardShortcut("n", modifiers: [.command, .option])
        }

        CommandMenu("Playback") {
            Button {
                NotificationCenter.default.post(name: .toyakoCommandTogglePlayback, object: nil)
            } label: {
                Label("Play / Pause", systemImage: "playpause.fill")
            }
            .keyboardShortcut(.space, modifiers: [])

            Button {
                NotificationCenter.default.post(name: .toyakoCommandPreviousTrack, object: nil)
            } label: {
                Label("Previous Track", systemImage: "backward.end.fill")
            }
            .keyboardShortcut(.leftArrow, modifiers: [.command])

            Button {
                NotificationCenter.default.post(name: .toyakoCommandNextTrack, object: nil)
            } label: {
                Label("Next Track", systemImage: "forward.end.fill")
            }
            .keyboardShortcut(.rightArrow, modifiers: [.command])

            Divider()

            Button {
                NotificationCenter.default.post(name: .toyakoCommandRaiseVolume, object: nil)
            } label: {
                Label("Increase Volume", systemImage: "speaker.plus")
            }
            .keyboardShortcut(.upArrow, modifiers: [.command])

            Button {
                NotificationCenter.default.post(name: .toyakoCommandLowerVolume, object: nil)
            } label: {
                Label("Decrease Volume", systemImage: "speaker.minus")
            }
            .keyboardShortcut(.downArrow, modifiers: [.command])

            Divider()

            Button {
                NotificationCenter.default.post(name: .toyakoCommandToggleNowPlaying, object: nil)
            } label: {
                Label(
                    isNowPlayingPresented ? "Hide Now Playing" : "Show Now Playing",
                    systemImage: "music.note"
                )
            }
            .keyboardShortcut("n", modifiers: [.command, .shift])

            Button {
                NotificationCenter.default.post(name: .toyakoCommandShowQueue, object: nil)
            } label: {
                Label("Show Queue", systemImage: "list.bullet")
            }
            .keyboardShortcut("q", modifiers: [.command, .shift])
        }

        CommandMenu("Library") {
            Button {
                NotificationCenter.default.post(name: .toyakoCommandNavigate, object: "home")
            } label: {
                Label("Home", systemImage: "house")
            }
            .keyboardShortcut("1", modifiers: [.command])

            Button {
                NotificationCenter.default.post(name: .toyakoCommandNavigate, object: "tracks")
            } label: {
                Label("Tracks", systemImage: "music.note.list")
            }
            .keyboardShortcut("2", modifiers: [.command])

            Button {
                NotificationCenter.default.post(name: .toyakoCommandNavigate, object: "albums")
            } label: {
                Label("Albums", systemImage: "square.stack")
            }
            .keyboardShortcut("3", modifiers: [.command])

            Button {
                NotificationCenter.default.post(name: .toyakoCommandNavigate, object: "artists")
            } label: {
                Label("Artists", systemImage: "music.mic")
            }
            .keyboardShortcut("4", modifiers: [.command])

            Button {
                NotificationCenter.default.post(name: .toyakoCommandNavigate, object: "playlists")
            } label: {
                Label("Playlists", systemImage: "music.note.list")
            }
            .keyboardShortcut("5", modifiers: [.command])
        }
    }
}


/// Keeps standard editing/window command groups disabled without increasing
/// the number of children in the main custom-menu builder.
struct ToyakoStandardCommandReplacements: Commands {
    var body: some Commands {
        CommandGroup(replacing: .newItem) { }
        CommandGroup(replacing: .undoRedo) { }
        CommandGroup(replacing: .pasteboard) { }
        CommandGroup(replacing: .textEditing) { }
        CommandGroup(replacing: .textFormatting) { }
        CommandGroup(replacing: .toolbar) { }
        CommandGroup(replacing: .sidebar) { }
    }
}

/// Settings commands are separate so the primary command builder stays well
/// below SwiftUI's command-builder arity limit.
struct ToyakoSettingsCommands: Commands {
    @AppStorage(ToyakoPreferences.translationKey) private var showTranslation = false
    @AppStorage(ToyakoPreferences.showRomanizationKey) private var showRomanization = true
    @AppStorage(ToyakoPreferences.karaokeGlowKey) private var karaokeGlow = true
    @AppStorage(ToyakoPreferences.showAudioInfoKey) private var showAudioInfo = true

    var body: some Commands {
        CommandMenu("Settings") {
            if #available(iOS 18.0, *) {
                Toggle("Translate Japanese Lyrics", isOn: $showTranslation)
            }
            Toggle("Romanization", isOn: $showRomanization)
            Toggle("Karaoke Glow", isOn: $karaokeGlow)
            Toggle("Show Audio Information", isOn: $showAudioInfo)
            Divider()
            Button {
                NotificationCenter.default.post(name: .toyakoCommandOpenSettings, object: nil)
            } label: {
                Label("Open Settings…", systemImage: "gearshape")
            }
        }
    }
}

extension Notification.Name {
    static let toyakoCommandTogglePlayback = Notification.Name("Toyako.Command.TogglePlayback")
    static let toyakoCommandPreviousTrack = Notification.Name("Toyako.Command.PreviousTrack")
    static let toyakoCommandNextTrack = Notification.Name("Toyako.Command.NextTrack")
    static let toyakoCommandShowNowPlaying = Notification.Name("Toyako.Command.ShowNowPlaying")
    static let toyakoCommandToggleNowPlaying = Notification.Name("Toyako.Command.ToggleNowPlaying")
    static let toyakoCommandImportSongs = Notification.Name("Toyako.Command.ImportSongs")
    static let toyakoCommandNewPlaylist = Notification.Name("Toyako.Command.NewPlaylist")
    static let toyakoCommandRaiseVolume = Notification.Name("Toyako.Command.RaiseVolume")
    static let toyakoCommandLowerVolume = Notification.Name("Toyako.Command.LowerVolume")
    static let toyakoCommandShowQueue = Notification.Name("Toyako.Command.ShowQueue")
    static let toyakoCommandOpenSettings = Notification.Name("Toyako.Command.OpenSettings")
    static let toyakoCommandNavigate = Notification.Name("Toyako.Command.Navigate")
}
