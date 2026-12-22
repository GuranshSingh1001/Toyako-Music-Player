import SwiftUI

struct SettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var audioManager: AudioEngineManager
    @EnvironmentObject private var remoteServer: RemoteServer
    @EnvironmentObject private var library: LocalLibrary

    private var appVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "Unknown"
    }

    @AppStorage(ToyakoPreferences.showRomanizationKey) private var showRomanization = true
    @AppStorage(ToyakoPreferences.karaokeGlowKey) private var karaokeGlow = true
    @AppStorage(ToyakoPreferences.translationKey) private var showTranslation = false
    @AppStorage(ToyakoPreferences.lyricsFontScaleKey) private var lyricsFontScale = 1.0
    @AppStorage(ToyakoPreferences.lyricsLineSpacingKey) private var lyricsLineSpacing = 30.0
    @AppStorage(ToyakoPreferences.lyricsHighlightKey) private var lyricsHighlight = LyricsHighlightMode.word.rawValue
    @AppStorage(ToyakoPreferences.lyricsAnimationStyleKey) private var lyricsAnimationStyle = LyricsAnimationStyle.dynamic.rawValue
    @AppStorage(ToyakoPreferences.showAudioInfoKey) private var showAudioInfo = true
    @AppStorage(ToyakoPreferences.automaticArtistArtworkKey) private var automaticArtistArtwork = false
    @AppStorage(ToyakoPreferences.bleedingEffectKey) private var bleedingEffect = true
    @AppStorage(ToyakoPreferences.libraryArtworkSizeKey) private var libraryArtworkSize = 180.0
    @State private var artworkSizeDraft = 180.0
    @State private var lyricsFontScaleDraft = 1.0
    @State private var lyricsLineSpacingDraft = 30.0
    @AppStorage(ToyakoPreferences.appearanceKey) private var appearance = AppAppearance.system.rawValue
    @AppStorage(ToyakoPreferences.liquidGlassKey) private var liquidGlassEnabled = true
    @State private var showClearArtistArtworkConfirmation = false
    @State private var artistArtworkStatus: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("Appearance") {
                    Picker("Theme", selection: $appearance) {
                        ForEach(AppAppearance.allCases) { option in
                            Text(option.title).tag(option.rawValue)
                        }
                    }

                    Toggle("Artwork Bleeding Effect", isOn: $bleedingEffect)
                        .tint(.green)

                    Text("Uses album artwork to create a soft blurred background on Home, Tracks, Albums, Playlists, and other artwork-driven screens.")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("Library Cover Art Size")
                            Spacer()
                            Text("\(Int(artworkSizeDraft)) pt")
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        }

                        Slider(
                            value: $artworkSizeDraft,
                            in: 120...220,
                            step: 5
                        ) {
                            Text("Library Cover Art Size")
                        } minimumValueLabel: {
                            Text("120")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        } maximumValueLabel: {
                            Text("220")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        } onEditingChanged: { editing in
                            if !editing {
                                libraryArtworkSize = artworkSizeDraft
                            }
                        }

                        Text("Controls the square cover size on Home, Tracks, Albums, and Playlists.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Section("Lyrics") {
                    Toggle("Show Romanization", isOn: $showRomanization)
                        .tint(.green)
                    Toggle("Karaoke Glow", isOn: $karaokeGlow)
                        .tint(.green)
                    Toggle("Translate Japanese Lyrics", isOn: $showTranslation)
                        .tint(.green)

                    Picker("Animation", selection: $lyricsAnimationStyle) {
                        ForEach(LyricsAnimationStyle.allCases) { style in
                            Text(style.title).tag(style.rawValue)
                        }
                    }

                    if lyricsAnimationStyle == LyricsAnimationStyle.flow.rawValue {
                        Picker("Highlight", selection: $lyricsHighlight) {
                            ForEach(LyricsHighlightMode.allCases) { mode in
                                Text(mode.title).tag(mode.rawValue)
                            }
                        }
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("Text Size")
                            Spacer()
                            Text("\(Int(lyricsFontScaleDraft * 100))%")
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        }

                        Slider(
                            value: $lyricsFontScaleDraft,
                            in: 0.82...1.18,
                            step: 0.01
                        ) {
                            Text("Text Size")
                        } onEditingChanged: { editing in
                            if !editing {
                                lyricsFontScale = lyricsFontScaleDraft
                            }
                        }
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("Line Spacing")
                            Spacer()
                            Text("\(Int(lyricsLineSpacingDraft)) pt")
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        }
                        Slider(
                            value: $lyricsLineSpacingDraft,
                            in: 8...60,
                            step: 1
                        ) {
                            Text("Line Spacing")
                        } onEditingChanged: { editing in
                            if !editing {
                                lyricsLineSpacing = lyricsLineSpacingDraft
                            }
                        }
                    }
                }

                Section("Now Playing") {
                    Toggle("Show Audio Quality", isOn: $showAudioInfo)
                        .tint(.green)
                }

                Section("Artist Artwork") {
                    Toggle("Automatically Download Artist Artwork", isOn: $automaticArtistArtwork)
                        .tint(.green)

                    Text("When enabled, Toyako automatically finds and downloads artist artwork. Removing downloaded artist artwork also turns this setting off.")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    Button("Remove All Downloaded Artist Artwork", role: .destructive) {
                        showClearArtistArtworkConfirmation = true
                    }

                    Text("Downloaded artist artwork is saved in Toyako's cache on this device.")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    if let artistArtworkStatus {
                        Text(artistArtworkStatus)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Section("Remote Control") {
                    Toggle("Allow Local Network Remote", isOn: Binding(
                        get: { remoteServer.isRunning },
                        set: { enabled in
                            remoteServer.setEnabled(enabled)
                        }
                    ))
                    .tint(.green)

                    if remoteServer.isRunning, let address = remoteServer.address, remoteServer.port > 0 {
                        LabeledContent("Web Remote", value: "http://\(address):\(remoteServer.port)")
                            .textSelection(.enabled)

                    } else if let error = remoteServer.lastError {
                        Text("Remote server error: \(error)")
                            .font(.caption)
                            .foregroundStyle(.red)
                    }

                }

                Section("Library Checksum") {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: 8) {
                            Text("File recognition")
                                .font(.body)
                            Spacer(minLength: 8)

                            if library.isChecksumComplete {
                                Label("Complete", systemImage: "checkmark.circle.fill")
                                    .foregroundStyle(.green)
                                    .font(.subheadline.weight(.medium))
                            } else if library.isChecksumWorking {
                                ProgressView()
                                    .controlSize(.small)
                                Text("Working")
                                    .foregroundStyle(.secondary)
                                    .font(.subheadline)
                            } else if library.checksumTotalCount == 0 {
                                Text("Waiting")
                                    .foregroundStyle(.secondary)
                                    .font(.subheadline)
                            } else {
                                Text("Not complete")
                                    .foregroundStyle(.secondary)
                                    .font(.subheadline)
                            }
                        }

                        if library.checksumTotalCount > 0 {
                            ProgressView(
                                value: min(
                                    Double(library.checksumCompletedCount),
                                    Double(library.checksumTotalCount)
                                ),
                                total: Double(library.checksumTotalCount)
                            )
                            .tint(library.isChecksumComplete ? .green : ToyakoDesign.Color.accent)

                            HStack {
                                Text("\(library.checksumCompletedCount) of \(library.checksumTotalCount) tracks")
                                Spacer()
                                Text("\(Int((Double(library.checksumCompletedCount) / Double(library.checksumTotalCount) * 100).rounded()))%")
                                    .monospacedDigit()
                            }
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        } else {
                            Text("Progress appears after Toyako indexes your music.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }

                        Text("Toyako uses these checksums to recognize your music if files are moved.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 2)
                }

                Section("About") {
                    LabeledContent("App", value: "Toyako")
                    LabeledContent("Version", value: appVersion)
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toggleStyle(.automatic)
            .confirmationDialog("Remove all downloaded artist artwork and turn off automatic downloads?", isPresented: $showClearArtistArtworkConfirmation, titleVisibility: .visible) {
                Button("Remove Artwork", role: .destructive) {
                    Task {
                        automaticArtistArtwork = false
                        let count = await ArtistArtworkService.shared.clearCache()
                        artistArtworkStatus = count == 0
                            ? "Automatic downloads are off. No downloaded artist artwork was found."
                            : "Removed \(count) downloaded artist artwork files. Automatic downloads are now off."
                    }
                }
                Button("Cancel", role: .cancel) {}
            }
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .tint(ToyakoDesign.Color.accent)
        .onAppear {
            ToyakoPreferences.registerDefaults()
            artworkSizeDraft = libraryArtworkSize
            lyricsFontScaleDraft = lyricsFontScale
            lyricsLineSpacingDraft = lyricsLineSpacing
        }
    }
}
