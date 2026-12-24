import SwiftUI

struct WhatsNewView: View {
    @Environment(\.dismiss) private var dismiss
    private let notes = ReleaseNotes.latest

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 28) {
                    VStack(spacing: 4) {
                        Text("What's New")
                            .font(.largeTitle.bold())
                        Text("Toyako \(notes.version)")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity)

                    ForEach(notes.sections) { section in
                        VStack(alignment: .leading, spacing: 12) {
                            Label(section.title, systemImage: section.icon)
                                .font(.title3.bold())
                                .foregroundStyle(ToyakoDesign.Color.accent)

                            ForEach(section.items, id: \.self) { item in
                                HStack(alignment: .firstTextBaseline, spacing: 10) {
                                    Text("•")
                                    Text(item)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                        }
                    }
                }
                .padding(32)
            }

            Button {
                dismiss()
            } label: {
                Text("Continue")
                    .font(.headline)
                    // The accent is black in Light Mode and white in Dark Mode,
                    // so the label takes the opposite colour.
                    .foregroundStyle(Color(uiColor: .systemBackground))
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .tint(ToyakoDesign.Color.accent)
            .padding(.horizontal, 32)
            .padding(.vertical, 16)
        }
    }
}
