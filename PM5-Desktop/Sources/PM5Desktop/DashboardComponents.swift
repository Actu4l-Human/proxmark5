import AppKit
import PM5DesktopCore
import SwiftUI
import UniformTypeIdentifiers

struct TextReport: FileDocument {
    static let readableContentTypes: [UTType] = []
    static let writableContentTypes: [UTType] = [.plainText, .json]
    let text: String
    init(text: String) { self.text = text }
    init(configuration: ReadConfiguration) throws { throw CocoaError(.fileReadUnsupportedScheme) }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: Data(text.utf8))
    }
}

struct WorkbenchSection<Content: View>: View {
    var title: String?
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let title { Text(title).font(.headline).accessibilityAddTraits(.isHeader) }
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
        .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(.quaternary) }
    }
}

/// The one thing a page has to say, with the action that follows from it.
struct Headline<Actions: View>: View {
    let title: String
    let detail: String
    @ViewBuilder let actions: Actions

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .top, spacing: 16) {
                text.frame(minWidth: 320, maxWidth: .infinity, alignment: .leading)
                HStack { actions }
            }
            VStack(alignment: .leading, spacing: 12) {
                text
                HStack { actions }
            }
        }
    }

    private var text: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
            Text(detail).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
        }
    }
}

struct DashboardFact: View {
    let title: String
    let value: String
    var monospaced = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(value).font(monospaced ? .callout.monospaced() : .callout)
                .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

/// Says what went wrong or needs care, without relying on color.
struct Caution: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Label { Text(text).fixedSize(horizontal: false, vertical: true).textSelection(.enabled) }
            icon: { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange) }
            .font(.callout)
            .accessibilityElement(children: .combine)
    }
}

struct LogView: View {
    let lines: [String]

    var body: some View {
        DisclosureGroup("Show log") {
            VStack(alignment: .leading, spacing: 8) {
                ScrollView {
                    Text(lines.joined(separator: "\n")).font(.caption.monospaced()).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(8)
                }
                .defaultScrollAnchor(.bottom)
                .frame(height: 190)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                Button("Copy Log") { NSPasteboard.general.copy(lines.joined(separator: "\n")) }.controlSize(.small)
            }
            .padding(.top, 6)
        }
    }
}

extension NSPasteboard {
    func copy(_ text: String) {
        clearContents()
        setString(text, forType: .string)
    }
}

struct ActivityView: View {
    let activity: DesktopModel.Activity
    let cancel: () -> Void

    var body: some View {
        WorkbenchSection {
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text(activity.title).font(.headline)
                Spacer()
                Text(activity.startedAt, style: .timer).font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                    .accessibilityLabel("Elapsed time")
                if activity.canCancel { Button("Cancel", action: cancel) }
            }
            if let update = activity.update {
                UpdateSteps(progress: update)
                Text("Keep the PM5 plugged in. It restarts along the way. You can’t close this window until the update finishes.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            if let line = activity.log.last {
                Text(line).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                LogView(lines: activity.log)
            }
        }
    }
}

struct OutcomeView: View {
    let outcome: DesktopModel.Outcome
    let dismiss: () -> Void

    var body: some View {
        WorkbenchSection {
            HStack(spacing: 8) {
                switch outcome.kind {
                case .success: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).accessibilityLabel("Done")
                case .failure: Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange).accessibilityLabel("Problem")
                case .cancelled: Image(systemName: "xmark.circle").foregroundStyle(.secondary).accessibilityHidden(true)
                }
                Text(outcome.title).font(.headline)
                Spacer()
                Button("Dismiss", action: dismiss)
            }
            if let detail = outcome.detail {
                Text(detail).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
            if !outcome.log.isEmpty { LogView(lines: outcome.log) }
        }
    }
}

private struct UpdateSteps: View {
    let progress: UpdateProgress

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            ForEach(progress.steps) { step in
                VStack(spacing: 5) {
                    icon(progress.state(of: step)).font(.title3)
                    Text(step.rawValue).font(.caption).multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(step.rawValue): \(description(progress.state(of: step)))")
            }
        }
    }

    @ViewBuilder private func icon(_ state: UpdateProgress.State) -> some View {
        switch state {
        case .pending: Image(systemName: "circle").foregroundStyle(.tertiary)
        case .active: Image(systemName: "circle.dotted.circle").foregroundStyle(Color.accentColor)
        case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case .skipped: Image(systemName: "minus.circle").foregroundStyle(.secondary)
        }
    }

    private func description(_ state: UpdateProgress.State) -> String {
        switch state {
        case .pending: return "waiting"
        case .active: return "in progress"
        case .done: return "done"
        case .skipped: return "not needed"
        }
    }
}
