// Created by Sébastien DAGUIN

#if os(macOS)
import AppKit
import SwiftUI

struct MacModelImportButton: View {
    let viewModel: ChatView.ViewModel
    @State private var choosingFolder = false

    var body: some View {
        Button("model.import.choose", action: selectRepository)
            .disabled(choosingFolder || viewModel.isLoading)
    }

    private func selectRepository() {
        guard !choosingFolder else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.showsHiddenFiles = true
        panel.directoryURL = MacModelImport.suggestedRepositoryURL
        panel.message = String(localized: "model.import.folder_hint")
        panel.prompt = String(localized: "model.import.confirm")
        choosingFolder = true
        panel.begin { response in
            choosingFolder = false
            guard response == .OK, let repository = panel.url else { return }
            Task {
                await viewModel.loadModel {
                    let scoped = repository.startAccessingSecurityScopedResource()
                    defer { if scoped { repository.stopAccessingSecurityScopedResource() } }
                    try await MacModelImport.install(from: repository)
                }
            }
        }
    }
}
#endif
