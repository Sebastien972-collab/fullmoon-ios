// Created by Sébastien DAGUIN

import SwiftUI

struct NoctisWebConsentView: View {
    let request: NoctisWebConsent.Request
    let consent: NoctisWebConsent

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text(verbatim: request.text).textSelection(.enabled)
                } footer: {
                    Text("review.web.links.detail")
                }
                Section {
                    Button("review.web.allow") { consent.resolve(request.id, allow: true) }
                    Button("common.cancel", role: .cancel) { consent.resolve(request.id, allow: false) }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("review.web.title")
        }
        .interactiveDismissDisabled()
    }
}
