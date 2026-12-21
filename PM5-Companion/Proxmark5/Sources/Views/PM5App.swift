import SwiftUI

@main
@MainActor
struct Proxmark5CompanionApp: App {
    @StateObject private var viewModel: PM5ViewModel

    init() {
        #if DEBUG
        _viewModel = StateObject(wrappedValue: PM5UITestFixture.makeViewModel() ?? PM5ViewModel())
        #else
        _viewModel = StateObject(wrappedValue: PM5ViewModel())
        #endif
    }

    var body: some Scene {
        WindowGroup {
            RootView(model: viewModel)
        }
    }
}
