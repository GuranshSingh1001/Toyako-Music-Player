import SwiftUI
import AVFoundation
import UIKit

/// Removes generic desktop-style menus from the main menu bar.
/// UIKit calls this override while building the app's main menu.
@MainActor
final class ToyakoAppDelegate: UIResponder, UIApplicationDelegate {
    override func buildMenu(with builder: UIMenuBuilder) {
        super.buildMenu(with: builder)
        guard builder.system == .main else { return }

        builder.remove(menu: .file)
        builder.remove(menu: .edit)
        builder.remove(menu: .view)
    }
}

@main
struct OfflineMusicApp: App {
    @UIApplicationDelegateAdaptor(ToyakoAppDelegate.self) private var appDelegate
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var audioManager = AudioEngineManager()
    @StateObject private var remoteServer = RemoteServer()
    @State private var systemVolume: Float = AVAudioSession.sharedInstance().outputVolume
    @AppStorage(ToyakoPreferences.appearanceKey) private var appearance = AppAppearance.system.rawValue

    init() {
        ToyakoPreferences.registerDefaults()
        // Check before creating the folder: it only exists already if
        // Toyako has been launched on this device before.
        WhatsNew.prepare(isExistingInstall: Self.hasUserMusicFolder())
        Self.createUserMusicFolder()
    }

    private static func hasUserMusicFolder() -> Bool {
        guard let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return false }
        return FileManager.default.fileExists(atPath: documents.appendingPathComponent("Music").path)
    }

    private static func createUserMusicFolder() {
        let fileManager = FileManager.default
        guard let documents = fileManager.urls(for: .documentDirectory, in: .userDomainMask).first else { return }

        let musicFolder = documents.appendingPathComponent("Music", isDirectory: true)
        try? fileManager.createDirectory(at: musicFolder, withIntermediateDirectories: true)

        // Keep a real user-visible file in the folder so Files has something to
        // display immediately after the app is launched. It is harmless and can
        // be deleted by the user.
        let readme = musicFolder.appendingPathComponent("Drop Music Here.txt")
        if !fileManager.fileExists(atPath: readme.path) {
            let contents = "Put your MP3, M4A, FLAC, WAV or other music files in this folder.\n"
            try? contents.write(to: readme, atomically: true, encoding: .utf8)
        }
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .toyakoOnChange(of: appearance, initial: true) { value in
                    AppAppearance(rawValue: value)?.apply()
                }
                .background(
                    AppSystemVolumeBridge(value: $systemVolume)
                        .frame(width: 1, height: 1)
                        .opacity(0.01)
                )
                .environmentObject(audioManager)
                .environmentObject(audioManager.clock)
                .environmentObject(remoteServer)
                .onAppear {
                    // Keep system-volume observation live without taking audio
                    // focus away from another app. The ambient + mixWithOthers
                    // session is non-interrupting; Toyako switches to playback
                    // only when its own player is explicitly started.
                    if audioManager.currentTrack == nil {
                        let session = AVAudioSession.sharedInstance()
                        do {
                            try session.setCategory(.ambient, mode: .default, options: [.mixWithOthers])
                            try session.setActive(true)
                        } catch {
                            print("Unable to activate non-interrupting volume observation session: \(error)")
                        }
                    }

                    remoteServer.attach(to: audioManager)
                    remoteServer.autoStartIfEnabled()
                }
                .toyakoOnChange(of: scenePhase) { phase in
                    if phase == .background && audioManager.isPlaying {
                        // The .playback audio session keeps the app eligible to
                        // continue running while music is playing in the background.
                        let session = AVAudioSession.sharedInstance()
                        try? session.setCategory(.playback, mode: .default, options: [])
                        try? session.setActive(true)
                    }
                }
        }
        // Replace SwiftUI's default command set instead of appending to it.
        // This prevents SwiftUI from adding the standard File/Edit/View menus
        // before Toyako's custom Playback, Library, and Settings menus.
        .commandsReplaced {
            ToyakoStandardCommandReplacements()
            ToyakoCommands()
            ToyakoSettingsCommands()
        }
    }
}
