import SwiftUI
import AVKit
import MediaPlayer

/// Presents Apple's system route picker for AirPlay and other audio outputs.
/// The system UI handles discovery, route selection, and connection state.
struct AirPlayRoutePicker: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let picker = AVRoutePickerView(frame: .zero)
        picker.prioritizesVideoDevices = false
        picker.activeTintColor = .label
        picker.tintColor = .secondaryLabel
        picker.backgroundColor = .clear
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIView(_ picker: AVRoutePickerView, context: Context) {
        picker.delegate = context.coordinator
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    final class Coordinator: NSObject, AVRoutePickerViewDelegate {
        func routePickerViewま(_ routePickerView: AVRoutePickerView,
                              didSelect route: AVAudioSessionRouteDescription) {
            // Route changes are managed by AVAudioSession / AVPlayer.
        }

        func routePickerView(_ routePickerView: AVRoutePickerView,
                             willBeginPresentingRoutes: Bool) {
            // Intentionally leave discovery and presentation to iOS.
        }

        func routePickerView(_ routePickerView: AVRoutePickerView,
                             didEndPresentingRoutes: Bool) {
            // Intentionally no app-side route cache is required.
        }
    }
}
