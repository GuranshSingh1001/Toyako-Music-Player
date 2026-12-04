import SwiftUI
import UniformTypeIdentifiers
import UIKit

struct DocumentPicker: UIViewControllerRepresentable {
    let onPick: ([URL]) -> Void

    func makeUIViewController(
        context: Context
    ) -> UIDocumentPickerViewController {

        // Accept audio plus matching LRC/TTML sidecars in the same import
        // operation. Keeping the sidecars beside the copied audio file lets
        // AudioEngineManager discover them using the existing filename rules.
        let sidecarTypes = [
            UTType(filenameExtension: "lrc", conformingTo: .text),
            UTType(filenameExtension: "ttml", conformingTo: .xml)
        ].compactMap { $0 }
        let picker = UIDocumentPickerViewController(
            forOpeningContentTypes: [.audio] + sidecarTypes,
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
        let onPick: ([URL]) -> Void

        init(
            onPick: @escaping ([URL]) -> Void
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

            onPick(urls)
        }

        func documentPickerWasCancelled(
            _ controller: UIDocumentPickerViewController
        ) {
        }
    }
}
