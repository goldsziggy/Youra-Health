import SwiftUI

/// Connection settings for a private, shared Youra instance.
struct YouraCloudSettingsSection: View {
    @ObservedObject var cloud: YouraCloudSync
    let syncNow: () async -> Void
    @State private var validationError: String?
    @State private var saving = false

    var body: some View {
        Section {
            TextField("Your name", text: $cloud.displayName)
                .textContentType(.name)
                .submitLabel(.next)
                .accessibilityIdentifier("cloud-display-name")
            TextField("https://youra.example.com", text: $cloud.serverURL)
                .textContentType(.URL)
                .keyboardType(.URL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.done)
                .accessibilityLabel("Sync host URL")
                .accessibilityIdentifier("cloud-host-url")
                .onSubmit { saveAndSync() }
            Toggle("Sync to my server", isOn: Binding(
                get: { cloud.enabled },
                set: { enabled in
                    do {
                        try cloud.setEnabled(enabled)
                        validationError = nil
                        if enabled { Task { await syncNow() } }
                    } catch {
                        validationError = error.localizedDescription
                    }
                }
            ))
            .accessibilityIdentifier("cloud-enabled")
            .disabled(saving)

            Button(action: saveAndSync) {
                Label(cloud.enabled ? "Save & sync now" : "Save settings", systemImage: "arrow.triangle.2.circlepath")
            }
            .disabled(saving)
            .accessibilityIdentifier("cloud-save-sync")

            if saving || cloud.syncing {
                ProgressView("Syncing your saved data…")
            }
            if let validationError {
                Label(validationError, systemImage: "exclamationmark.circle")
                    .font(.footnote)
                    .foregroundStyle(.red)
                    .accessibilityIdentifier("cloud-validation-error")
            }
            if let lastSync = cloud.lastSync {
                LabeledContent("Last successful sync", value: lastSync.formatted(date: .abbreviated, time: .shortened))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            if !cloud.status.isEmpty {
                Text(cloud.status)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("cloud-sync-status")
            }
        } header: {
            Text("Instance sync")
        } footer: {
            Text("Use the same host on each phone and a name for each person. Everyone on this private instance can see synced measurements and scores. Save name or host changes to apply them. Saved data syncs on app open, every 5 minutes while active, and after a data refresh. Use Sync now in Compare whenever you need it.")
        }
        .id("cloud-sync-settings")
    }

    private func saveAndSync() {
        guard !saving else { return }
        do {
            try cloud.saveConfiguration()
            validationError = nil
        } catch {
            validationError = error.localizedDescription
            return
        }
        guard cloud.enabled else { return }
        saving = true
        Task {
            await syncNow()
            saving = false
        }
    }
}
