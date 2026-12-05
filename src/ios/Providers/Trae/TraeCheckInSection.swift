import SwiftUI

/// Fixed layout, including unsupported international/legacy records. No
/// Keychain access in body, no invented balance/reward labels or local day cache.
struct TraeCheckInSection: View {
    let instance: ProviderInstance
    @ObservedObject private var store = TraeCheckInStore.shared
    @ObservedObject private var configStore = ProviderConfigStore.shared
    @Environment(\.scenePhase) private var scenePhase

    private var observationKey: String {
        // authRevision publishes redraws, but is global: key the task by this
        // instance's credential epoch so another account cannot cancel it.
        _ = configStore.authRevision
        return instance.id + ":" + TraeCheckInCredentialGate.shared.stamp(instance.id).generation.uuidString + ":"
            + (store.configurationGeneration(instance.id)?.uuidString ?? "unsupported")
            + (scenePhase == .active ? ":active" : ":inactive")
    }

    var body: some View {
        let record = store.engine.record(instance.id)
        let busy = store.engine.busy(instance.id) || store.loading(instance.id)
        let available = store.available(instance.id)
        let automatic = store.engine.automatic[instance.id] ?? false
        Section {
            // No established pack/endpoint aggregation is available yet. Never
            // alias check-in credits/extra_credits to entitlement balances.
            creditRow("Plan credits")
            creditRow("Extra credits")
            HStack {
                Text("Remaining credits").lineLimit(1)
                Spacer()
                Text(verbatim: "—").bold().monospacedDigit()
            }
            .frame(minHeight: 36)
            Button {
                Task { await store.run(instance.id, intent: .manual) }
            } label: {
                HStack {
                    Text("Daily check-in")
                    Spacer()
                    Text(status(record)).foregroundStyle(.secondary).lineLimit(1)
                }
                .frame(minHeight: 36)
                .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .disabled(!available || busy || !instance.isEnabled || record?.checkedIn == true)
            Toggle("Automatic daily check-in", isOn: Binding(
                get: { store.engine.automatic[instance.id] ?? false },
                set: { store.setAutomatic($0, id: instance.id) }
            ))
            .frame(minHeight: 36)
            .disabled(!available && !automatic)
        } header: {
            HStack {
                Text("Credits")
                Spacer()
                Button {
                    Task { await store.run(instance.id, intent: .status) }
                } label: {
                    ZStack {
                        Image(systemName: "arrow.clockwise").opacity(busy ? 0 : 1)
                        ProgressView().controlSize(.small).opacity(busy ? 1 : 0)
                    }
                    .frame(width: 24, height: 24)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(Text("Refresh TRAE check-in status"))
                .disabled(busy || !available || !instance.isEnabled)
            }
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                Text("Queries when this detail page is visible in the foreground; checks in automatically if enabled and not checked in.")
                    .lineLimit(2, reservesSpace: true)
                Text(message(record)).foregroundStyle(record?.error == nil ? Color.secondary : .orange)
                    .lineLimit(2, reservesSpace: true)
            }
            .font(.footnote)
        }
        .task(id: observationKey) {
            if scenePhase == .active { await store.enterForeground(instance.id) }
        }
        .onChange(of: scenePhase) { phase in
            if phase != .active { store.clear(instance.id) }
        }
        .onDisappear { store.clear(instance.id) }
    }
    private func creditRow(_ title: LocalizedStringKey) -> some View {
        HStack {
            Text(title).lineLimit(1)
            Spacer()
            Text(verbatim: "—").foregroundStyle(.secondary).monospacedDigit()
                .lineLimit(1).minimumScaleFactor(0.8)
        }
        .frame(minHeight: 44)
    }
    private func status(_ record: TraeCheckInEngine.Record?) -> String {
        guard let value = record?.checkedIn else { return "—" }
        return value ? String(localized: "Checked in") : String(localized: "Not checked in")
    }
    private func message(_ record: TraeCheckInEngine.Record?) -> String {
        if instance.providerType == .traeInternational {
            return String(localized: "Check-in is not available for TRAE international yet.")
        }
        if let error = record?.error {
            switch error {
            case .authentication: return String(localized: "TRAE authentication failed. Sign in again.")
            case .unsupportedAccount: return String(localized: "Sign in with a supported TRAE China account to check in.")
            case .network: return String(localized: "Unable to connect to TRAE. Please retry.")
            case .offline: return String(localized: "Network unavailable. Check your connection.")
            case .timeout: return String(localized: "TRAE request timed out. Please retry.")
            case .tls: return String(localized: "Could not establish a secure connection to TRAE.")
            case .server: return String(localized: "TRAE request failed. Please retry later.")
            case .invalidResponse: return String(localized: "Unable to read TRAE check-in status. Please refresh.")
            case .unconfirmed: return String(localized: "Check-in has not been confirmed by the server. Refresh to verify.")
            }
        }
        if store.loading(instance.id) { return String(localized: "Loading account…") }
        if !store.available(instance.id) {
            return String(localized: "Sign in with a supported TRAE China account to check in.")
        }
        return String(localized: "Credit details are not available yet.")
    }
}
