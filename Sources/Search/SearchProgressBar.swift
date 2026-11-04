import SwiftUI

/// Bottom bar of the main window while a search runs with its window closed, in the same place
/// and style as a backgrounded copy, so the walk is never going on out of sight.
struct SearchProgressBar: View {
    let model: SearchModel
    let onShow: () -> Void

    @Environment(\.uiScale) private var scale

    var body: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(.secondary)
                        .help("Searching in the background")
                    Text("Searching \u{201C}\(model.lastPattern ?? "")\u{201D}").fontWeight(.medium)
                    Text(model.currentDirectory)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 0)
                    Text(model.counts).foregroundStyle(.secondary).monospacedDigit()
                }
                ProgressView().progressViewStyle(.linear)
            }
            Button("Show", action: onShow)
                .help("Bring the search window back")
            Button("Stop", action: model.stop)
        }
        .font(.system(size: scale(11)))
        .padding(.horizontal, scale(10))
        .padding(.vertical, scale(6))
        .background(.bar)
    }
}
