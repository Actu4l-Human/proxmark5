import SwiftUI

@main
@MainActor
struct Proxmark5CompanionApp: App {
    @StateObject private var viewModel: PM5ViewModel
    @State private var incoming = PM5IncomingFiles()

    init() {
        if let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first {
            PM5IncomingFile.sweepInbox(in: documents)
        }
        #if DEBUG
        _viewModel = StateObject(wrappedValue: PM5UITestFixture.makeViewModel() ?? PM5ViewModel())
        #else
        _viewModel = StateObject(wrappedValue: PM5ViewModel())
        #endif
    }

    var body: some Scene {
        WindowGroup {
            RootView(model: viewModel, incoming: incoming)
                .onOpenURL { viewModel.receiveIncomingFile($0, in: incoming) }
        }
    }
}
