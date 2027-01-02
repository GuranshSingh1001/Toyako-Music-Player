import SwiftUI
import UniformTypeIdentifiers
import UIKit

struct DocumentPicker: UIViewControllerRepresentable {
    let onPick: (LocalLibrary.StagedImportBatch) -> Void

    func makeUIViewController(
        context: Context
    ) -> UIDocumentPickerViewController {

        // Include explicit audio UTTypes and every extension LocalLibrary scans,
        // plus lyric extensions. Some providers (and containers like MP4/OPUS/FLAC)
        // don't always report conformance to .audio.
        let extraExtensions = Array(LocalLibrary.audioExtensions) + Array(LocalLibrary.lyricExtensions)
        let extraTypes = extraExtensions.compactMap {
            UTType(filenameExtension: $0)
        }
        let contentTypes = Array(Set([.audio, .mpeg4Audio, .mp3, .wav, .aiff] + extraTypes))

        let picker = UIDocumentPickerViewController(
            forOpeningContentTypes: contentTypes,
            asCopy: true
        )

        picker.allowsMultipleSelection = true
        picker.shouldShowFileExtensions = true
        picker.delegate = context.coordinator

        return picker
    }

    func updateUIViewController(
        _ uiViewController: UIDocumentPickerViewController,
        context: Context
    ) {
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(onPick: onPick)
    }

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onPick: (LocalLibrary.StagedImportBatch) -> Void

        init(
            onPick: @escaping (LocalLibrary.StagedImportBatch) -> Void
        ) {
            self.onPick = onPick
        }

        func documentPicker(
            _ controller: UIDocumentPickerViewController,
            didPickDocumentsAt urls: [URL]
        ) {
            guard !urls.isEmpty else {
                return
            }

            // Stage immediately before returning so iOS cannot delete
            // temporary Inbox copies before the async import task runs.
            let batch = LocalLibrary.stageImportedURLs(urls)
            onPick(batch)
        }

        func documentPickerWasCancelled(
            _ controller: UIDocumentPickerViewController
        ) {
        }
    }
}
