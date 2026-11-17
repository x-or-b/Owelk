import SwiftUI

/// Every service's models, grouped by company as the desktop's picker groups them, with a search; a service not set
/// up says what it needs. Choosing one is the choice for every chat, as on the desktop.
struct ModelPicker: View {
    @ObservedObject private var catalog = AiModels.shared
    @Environment(\.dismiss) private var dismiss
    let service: AiService
    let model: String
    let choose: (AiService, String) -> Void
    @State private var filter = ""

    var body: some View {
        VStack(spacing: 0) {
            TextField("Search Models", text: $filter)
                .textFieldStyle(.roundedBorder)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .padding(12)
            List {
                ForEach(AiService.allCases) { section($0) }
            }
            .listStyle(.plain)
        }
        .frame(width: 320, height: 460)
        .tint(.primary)
        .task { await catalog.load(.openai) }
    }

    @ViewBuilder
    private func section(_ company: AiService) -> some View {
        let needle = filter.trimmingCharacters(in: .whitespaces).lowercased()
        let ready = AiSettings.ready(company)
        let listed = catalog.models(for: company)
        // A company that lists nothing (yet) still offers the model in use, or its default (as the desktop does).
        let models = (listed.isEmpty && !catalog.loading.contains(company)
                      ? [catalog.model(company == service ? model : company.defaultModel, of: company)] : listed)
            .filter { needle.isEmpty || "\($0.name) \($0.id) \(company.company)".lowercased().contains(needle) }
        if needle.isEmpty || (ready && !models.isEmpty) {
            Section(company.company) {
                if !ready {
                    Text(company.needsKey ? "Add your \(company.name) key in Settings (the gear in the library)."
                                          : AppleModel.state.text)
                        .font(.footnote).foregroundStyle(.secondary)
                } else {
                    if models.isEmpty, catalog.loading.contains(company) {
                        ProgressView().frame(maxWidth: .infinity)
                    } else if listed.isEmpty, let failure = catalog.failures[company] {
                        Text(failure).font(.footnote).foregroundStyle(.secondary)
                    }
                    ForEach(models) { row($0, of: company) }
                }
            }
        }
    }

    private func row(_ item: AiModel, of company: AiService) -> some View {
        let current = company == service && item.id == model
        return Button {
            choose(company, item.id)
            dismiss()
        } label: {
            HStack {
                Text(item.name).lineLimit(1)
                Spacer(minLength: 8)
                if current { Image(systemName: "checkmark").foregroundStyle(Theme.accent) }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(current ? .isSelected : [])
    }
}
