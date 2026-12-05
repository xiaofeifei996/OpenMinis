import SwiftUI

/// Fixed layout, including unsupported international/legacy records. No
/// Keychain access in body, no invented balance/reward labels or local day cache.
struct TraeCheckInSection: View {
    let instance: ProviderInstance
    @ObservedObject private var store = TraeCheckInStore.shared
    @ObservedObject private var configStore = ProviderConfigStore.shared
    @Environment(\.scenePhase) private var scenePhase

    private var observationKey: String {
        instance.id + ":" + String(configStore.authRevision) + ":"
            + (store.configurationGeneration(instance.id)?.uuidString ?? "unsupported")
    }

    var body: some View {
        let record = store.engine.record(instance.id)
        let busy = store.engine.busy(instance.id)
        let available = store.available(instance.id)
        Section {
            HStack {
                Text("TRAE check-in status")
                Spacer()
                Text(status(record)).foregroundStyle(.secondary).multilineTextAlignment(.trailing)
                    .lineLimit(2, reservesSpace: true)
            }
            .frame(minHeight: 36)
            Button {
                Task { await store.run(instance.id, intent: .manual) }
            } label: {
                HStack {
                    Text("Check in to TRAE")
                    Spacer()
                    ProgressView().controlSize(.small).opacity(busy ? 1 : 0)
                }
                .frame(minHeight: 36)
            }
            .buttonStyle(.borderless)
            // Even a previously true observation does not disable this action:
            // no reset/day semantics are known. Every click queries status first.
            .disabled(!available || busy || !instance.isEnabled)
        } header: {
            HStack {
                Text("TRAE check-in")
                Spacer()
                Button {
                    Task { await store.run(instance.id, intent: .status) }
                } label: {
                    Image(systemName: "arrow.clockwise").frame(width: 24, height: 24)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(Text("Refresh TRAE check-in status"))
                .disabled(busy || !instance.isEnabled || instance.providerType == .traeInternational)
            }
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                Text("Based on the check-in desk reference, not a verified official schema. No balance or daily reward is inferred.")
                Text("Manual only. Status is queried before claiming and confirmed again afterwards; reset time and automatic check-in are not established.")
                Text(message(record)).foregroundStyle(record?.error == nil ? Color.secondary : .orange)
                    .lineLimit(3, reservesSpace: true)
            }
            .font(.footnote)
        }
        .task(id: observationKey) {
            if scenePhase == .active { await store.run(instance.id, intent: .status) }
        }
        .onChange(of: scenePhase) { phase in
            if phase == .active {
                Task { await store.run(instance.id, intent: .status) }
            } else {
                store.clear(instance.id)
            }
        }
        .onDisappear { store.clear(instance.id) }
    }
    private func status(_ record: TraeCheckInEngine.Record?) -> String {
        guard let value = record?.checkedIn else { return String(localized: "TRAE status unknown") }
        return value ? String(localized: "TRAE server confirmed checked in")
            : String(localized: "TRAE server reports not checked in")
    }
    private func message(_ record: TraeCheckInEngine.Record?) -> String {
        if instance.providerType == .traeInternational {
            return String(localized: "TRAE international check-in is unverified; no China request will be sent.")
        }
        if let error = record?.error {
            switch error {
            case .authentication: return String(localized: "TRAE authentication failed. Sign in again.")
            case .unsupportedAccount: return String(localized: "TRAE requires native China OAuth metadata, a device ID, and no custom endpoint or manual token override.")
            case .network: return String(localized: "TRAE connection failed. Retry manually.")
            case .server: return String(localized: "TRAE request failed. No check-in success was inferred.")
            case .invalidResponse: return String(localized: "TRAE returned an unknown response. No claim was authorized by it.")
            case .unconfirmed: return String(localized: "TRAE claim was not confirmed by a second status query. Refresh to verify.")
            }
        }
        if store.loading(instance.id) { return String(localized: "Loading account…") }
        if !store.available(instance.id) {
            return String(localized: "TRAE requires native China OAuth metadata, a device ID, and no custom endpoint or manual token override.")
        }
        return String(localized: "TRAE status is a server observation, not a cached local-day result.")
    }
}
