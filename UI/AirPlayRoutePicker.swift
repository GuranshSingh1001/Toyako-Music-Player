import SwiftUI
import AVKit

/// Presents Apple's system route picker for AirPlay and other audio outputs.
/// iOS manages route discovery, selection, and connection state.
struct AirPlayRoutePicker: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let picker = AVRoutePickerView(frame: .zero)
        picker.prioritizesVideoDevices = false
        picker.activeTintColor = .label
        picker.tintColor = .secondaryLabel
        picker.backgroundColor = .clear
        return picker
    }

    func updateUIView(_ picker: AVRoutePickerView, context: Context) {}
}
