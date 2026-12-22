import SwiftUI

struct PM5WarningText: View {
    let text: String

    init(_ text: String) { self.text = text }

    var body: some View {
        Label(text, systemImage: "exclamationmark.triangle.fill")
            .font(.caption).foregroundStyle(.orange)
            .accessibilityLabel("Warning: \(text)")
    }
}
