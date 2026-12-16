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
        Self.createUserMusicFolder()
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
                .preferredColorScheme(AppAppearance(rawValue: appearance)?.colorScheme)
                .background(
                    AppSystemVolumeBridge(value: $systemVolume)
                        .frame(width: 1, height: 1)
                        .opacity(0.01)
                )
                .environmentObject(audioManager)
                .environmentObject(audioManager.clock)
                .environmentObject(remoteServer)
                .onAppear {
                    // Keep the remote listener attached for the lifetime of the
                    // app. Pausing playback must not stop the remote-control server.
                    remoteServer.attach(to: audioManager)
                    remoteServer.autoStartIfEnabled()

                    // Configure a non-interrupting session while idle. Once the
                    // user starts playback, AudioEngineManager switches to the
                    // .playback category and deliberately leaves it active when
                    // paused so a headset Play command can resume without first
                    // waking the display or opening the Smart Folio.
                    if !audioManager.hasStartedPlaybackSession {
                        audioManager.prepareIdleAudioSession()
                    }
                }
                .onChange(of: scenePhase) { _, phase in
                    if phase == .background {
                        // Don't deactivate or downgrade the session on pause or
                        // backgrounding. The .playback session is what permits
                        // ongoing audio playback and remote-command delivery.
                        // iPadOS may still suspend an app that is not playing;
                        // a TCP listener alone cannot obtain background runtime.
                        if audioManager.hasStartedPlaybackSession {
                            audioManager.keepPlaybackSessionActive()
                        }
                    } else if phase == .active && !audioManager.hasStartedPlaybackSession {
                        audioManager.prepareIdleAudioSession()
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
