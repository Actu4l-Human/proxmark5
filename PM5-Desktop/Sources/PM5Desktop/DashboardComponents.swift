import SwiftUI

struct PageHeader: View {
    let title: String
    let icon: String
    let detail: String

    init(_ title: String, icon: String, detail: String) {
        self.title = title
        self.icon = icon
        self.detail = detail
    }

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: icon)
                .font(.system(size: 23, weight: .medium))
                .foregroundStyle(Color.accentColor)
                .frame(width: 46, height: 46)
                .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 5) {
                Text(title).font(.largeTitle.weight(.semibold)).accessibilityAddTraits(.isHeader)
                Text(detail).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.bottom, 4)
    }
}

struct WorkbenchSection<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.headline).accessibilityAddTraits(.isHeader)
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
        .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(.quaternary) }
    }
}

struct StatusBadge: View {
    let title: String
    let positive: Bool

    var body: some View {
        Label(title, systemImage: positive ? "checkmark.circle.fill" : "circle.dotted")
            .font(.caption.weight(.semibold))
            .foregroundStyle(positive ? Color.green : Color.secondary)
    }
}

struct DashboardFact: View {
    let title: String
    let value: String
    var monospaced = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(value).font(monospaced ? .callout.monospaced() : .callout.weight(.medium))
                .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

struct DashboardEmpty: View {
    let title: String
    let icon: String
    let description: String

    var body: some View {
        ContentUnavailableView(title, systemImage: icon, description: Text(description))
            .frame(maxWidth: .infinity, minHeight: 180)
    }
}
