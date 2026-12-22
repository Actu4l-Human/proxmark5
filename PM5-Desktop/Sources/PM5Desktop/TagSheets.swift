import PM5DesktopCore
import PM5Wire
import SwiftUI

/// The fields for one kind of tag, with what is still wrong or good to know.
struct TagFormFields: View {
    @Binding var draft: PM5TagDraft
    @State private var showsPassword = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Picker("Kind of tag", selection: $draft.form) {
                ForEach(PM5TagDraft.Form.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented).labelsHidden()
            fields
                .textFieldStyle(.roundedBorder)
            if let problem = draft.problem { Caution(problem) }
            if let note = draft.note {
                Text(note).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if let content = draft.content, let model = PM5NTAGModel.smallest(for: content), model != .ntag213 {
                Text(model == .ntag215 ? "Needs an NTAG215 or 216." : "Needs an NTAG216.").font(.callout).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder private var fields: some View {
        switch draft.form {
        case .link: TextField("Link", text: $draft.link, prompt: Text("https://example.com"))
        case .text: TextField("Text", text: $draft.text, axis: .vertical).lineLimit(3...6)
        case .phone: TextField("Phone number", text: $draft.phone, prompt: Text("+31 20 123 4567"))
        case .email:
            TextField("Email address", text: $draft.address, prompt: Text("name@example.com"))
            TextField("Subject", text: $draft.subject, prompt: Text("Subject (optional)"))
            TextField("Message", text: $draft.message, prompt: Text("Message (optional)"), axis: .vertical).lineLimit(2...5)
        case .map: TextField("Place", text: $draft.place, prompt: Text("Address, place or coordinates"))
        case .wifi:
            TextField("Network name", text: $draft.network, prompt: Text("Network name"))
            HStack {
                if showsPassword {
                    TextField("Password", text: $draft.password, prompt: Text("Password (empty for an open network)"))
                } else {
                    SecureField("Password", text: $draft.password, prompt: Text("Password (empty for an open network)"))
                }
                Toggle("Show", isOn: $showsPassword).toggleStyle(.checkbox).accessibilityLabel("Show password")
            }
        }
    }
}

/// The frame every tag confirmation shares: what happens, to which tag, and a consent that starts off.
private struct TagSheet<Content: View>: View {
    let title: String
    var uid: String?
    let explanation: String
    let consent: String
    let action: String
    var isDestructive = false
    var isReady = true
    @ViewBuilder let content: () -> Content
    let perform: () -> Void
    @State private var isAuthorized = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
                if let uid {
                    Text("UID \(uid)").font(.callout.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                }
            }
            content()
            Text(explanation).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Toggle(consent, isOn: $isAuthorized)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(action, role: isDestructive ? .destructive : nil) {
                    perform()
                    dismiss()
                }
                .buttonStyle(.borderedProminent).tint(isDestructive ? .red : nil)
                .disabled(!isAuthorized || !isReady)
            }
        }
        .padding(22)
        .frame(width: 480)
    }
}

private let ownTag = "This is my tag, or I have permission to change it"

struct WriteSheet: View {
    let uid: String
    let write: (PM5NDEFContent) -> Void
    @State private var draft = PM5TagDraft()

    var body: some View {
        TagSheet(title: "Write to this tag", uid: uid,
                 explanation: "This replaces what phones read from the tag. Its current memory is saved on this Mac first, and the result "
                     + "is read back. Works with NTAG213, 215 and 216.",
                 consent: ownTag, action: "Write Tag", isReady: draft.content != nil) {
            TagFormFields(draft: $draft)
        } perform: {
            if let content = draft.content { write(content) }
        }
    }
}

struct LockSheet: View {
    let uid: String
    let lock: () -> Void

    var body: some View {
        TagSheet(title: "Lock this tag for good?", uid: uid,
                 explanation: "Phones can still read the tag, but nobody can ever change it again, including you. There is no way to undo this.",
                 consent: "I understand this can’t be undone", action: "Lock for Good", isDestructive: true) {
            EmptyView()
        } perform: { lock() }
    }
}

struct RestoreSheet: View {
    let copy: MemoryFile
    let uid: String
    let restore: () -> Void

    private var isSameTag: Bool { PM5Type2Saved.isSameTag(copy.uid, uid) }
    /// A single saved page belongs to one tag. It would overwrite a page of another tag's message.
    private var isForeignPage: Bool {
        guard let saved = PM5Type2Saved(family: copy.family, bytes: copy.bytes, notes: copy.notes) else { return false }
        if case .page = saved { return !isSameTag }
        return false
    }

    var body: some View {
        TagSheet(title: "Write this copy to the tag?", uid: uid,
                 explanation: (isForeignPage ? "This copy is a single page, so it can only go back to the tag it was read from."
                    : isSameTag ? "This is the tag the copy came from."
                    : "This is another tag. It gets the copy’s content, but keeps its own UID.")
                     + " Its current memory is saved on this Mac first, and the result is read back.",
                 consent: ownTag, action: "Write Copy", isReady: !isForeignPage) {
            VStack(alignment: .leading, spacing: 8) {
                DashboardFact(title: "Copy", value: "\(copy.name) · \(copy.createdAt.formatted(date: .abbreviated, time: .shortened))")
                if let records = copy.records { RecordList(records: records) }
            }
        } perform: { restore() }
    }
}

struct CopyFobSheet: View {
    let fob: PM5LFTag
    let start: () -> Void

    var body: some View {
        TagSheet(title: "Copy this fob to a blank",
                 explanation: "The blank’s old content is overwritten and can’t be saved first. The PM5 checks that the original is gone, "
                     + "writes the ID, then reads the blank back.",
                 consent: "The blank is on the PM5, and this is my fob or I have permission to copy it", action: "Copy to Blank") {
            VStack(alignment: .leading, spacing: 8) {
                DashboardFact(title: "\(fob.format.name) ID", value: fob.id, monospaced: true)
                if let detail = fob.detail { DashboardFact(title: "Decoded", value: detail) }
                Text("1. Take the original away from the PM5.\n2. Put a T5577 there. That’s the rewritable kind sold for fob copies.")
                    .fixedSize(horizontal: false, vertical: true)
            }
        } perform: { start() }
    }
}
