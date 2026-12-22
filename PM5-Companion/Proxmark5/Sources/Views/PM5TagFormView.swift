import SwiftUI

@MainActor
struct PM5TagFormView: View {
    @Binding var draft: PM5TagDraft
    @State private var showsPassword = false
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker("Tag type", selection: $draft.form) {
                ForEach(PM5TagDraft.Form.allCases) { form in Text(form.rawValue).tag(form) }
            }
            .pickerStyle(.menu)
            .onChange(of: draft.form) { _, _ in showsPassword = false }
            switch draft.form {
            case .link:
                TextField("Link", text: $draft.link)
                    .keyboardType(.URL).textContentType(.URL)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
            case .text:
                TextField("Text", text: $draft.text, axis: .vertical)
                    .textInputAutocapitalization(.sentences)
            case .phone:
                TextField("Phone number", text: $draft.phone)
                    .keyboardType(.phonePad).textContentType(.telephoneNumber)
            case .email:
                TextField("Email address", text: $draft.address)
                    .keyboardType(.emailAddress).textContentType(.emailAddress)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                TextField("Subject (optional)", text: $draft.subject)
                TextField("Message (optional)", text: $draft.message, axis: .vertical)
            case .map:
                TextField("Address, place or coordinates", text: $draft.place)
                    .textContentType(.fullStreetAddress)
            case .wifi:
                TextField("Network name", text: $draft.network)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                Group {
                    if showsPassword {
                        TextField("Wi-Fi password (optional)", text: $draft.password)
                    } else {
                        SecureField("Wi-Fi password (optional)", text: $draft.password)
                    }
                }
                .textContentType(.password).textInputAutocapitalization(.never).autocorrectionDisabled()
                Button { showsPassword.toggle() } label: {
                    Label(showsPassword ? "Hide Password" : "Show Password",
                          systemImage: showsPassword ? "eye.slash" : "eye")
                }
                .buttonStyle(.borderless)
            }
            if let note = draft.note { PM5WarningText(note) }
            if let problem = draft.problem { PM5WarningText(problem) }
            if let content = draft.content, let smallest = PM5NTAGModel.smallest(for: content) {
                LabeledContent("Smallest tag that fits", value: smallest.name)
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .textFieldStyle(.roundedBorder)
        .onChange(of: draft.password.isEmpty) { _, empty in if empty { showsPassword = false } }
        .onChange(of: scenePhase) { _, phase in if phase == .background { clearPassword() } }
        .onDisappear { clearPassword() }
    }

    private func clearPassword() {
        draft.password = ""
        showsPassword = false
    }
}

@MainActor
struct PM5Type2Confirmation<Explanation: View>: View {
    @ObservedObject var model: PM5ViewModel
    let target: PM5ViewModel.Type2Target
    let title: String
    let actionTitle: String
    let consent: String
    var blocker: String?
    @ViewBuilder let explanation: () -> Explanation
    let confirm: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var authorized = false

    var body: some View {
        let writing = target.details?.facts.first { $0.title == "Writing" }?.value
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    LabeledContent("Model", value: target.details?.model ?? "NFC Type 2")
                    LabeledContent("UID", value: target.uid)
                    LabeledContent("Writing", value: writing ?? "Not reported")
                    explanation()
                    if let blocker { PM5WarningText(blocker) }
                    Toggle(consent, isOn: $authorized)
                    Button(actionTitle, role: .destructive) {
                        confirm()
                        dismiss()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(blocker != nil || !authorized || !model.canUseRF || model.isBusy)
                }
                .padding()
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        }
    }
}
