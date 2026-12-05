import SwiftUI

/// Native provider-details section, immediately below the existing quota area.
/// International trial is deliberately labelled as one-time, never as daily.
struct WorkBuddyCheckInSection: View {
    let instance: ProviderInstance
    @ObservedObject private var store = WorkBuddyCheckInStore.shared

    var body: some View {
        if WorkBuddyCheckInStore.supports(instance) {
            let engine = store.engine
            let record = engine.record(instance.id)
            let international = instance.providerType == .workBuddyAI
            Section {
                if international {
                    Text("WorkBuddy AI offers a one-time trial, not daily check-in.")
                        .font(.footnote).foregroundStyle(.secondary)
                } else {
                    Toggle("Automatic daily check-in", isOn: Binding(
                        get: { engine.record(instance.id)?.automatic ?? false },
                        set: { engine.setAutomatic($0, id: instance.id) }
                    ))
                    .disabled(!instance.isEnabled || !store.authenticated(instance.id))
                }
                if engine.checkedToday(instance.id) && !international {
                    Label("Checked in today", systemImage: "checkmark.circle")
                    if let credit = record?.credit {
                        Text(String(format: String(localized: "Today's reward: +%@ credits"), Self.amount(credit)))
                    } else {
                        Text("Reward not reported by server")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if let streak = record?.streak {
                        Text(String(format: String(localized: "Check-in streak: %lld days"), Int64(streak)))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                if let balance = record?.balance {
                    Text(String(format: String(localized: "WorkBuddy balance: %@ credits"), Self.amount(balance)))
                }
                if let error = record?.error {
                    Text(Self.message(error)).font(.footnote).foregroundStyle(.orange)
                }
                HStack {
                    Button {
                        Task { await engine.run(instance.id, intent: .manual) }
                    } label: {
                        if international {
                            if record?.trialClaimed == true { Text("Trial already claimed") }
                            else { Text("Claim one-time trial") }
                        } else {
                            if engine.checkedToday(instance.id) { Text("Checked in today") }
                            else { Text("Daily check-in") }
                        }
                    }
                    .disabled(!instance.isEnabled || engine.busy(instance.id) || !store.authenticated(instance.id)
                              || (international ? record?.trialClaimed == true : engine.checkedToday(instance.id)))
                    Spacer()
                    if engine.busy(instance.id) {
                        ProgressView().controlSize(.small)
                    } else {
                        Button {
                            Task { await engine.run(instance.id, intent: .status) }
                        } label: { Image(systemName: "arrow.clockwise") }
                        .accessibilityLabel(Text("Refresh check-in status and balance"))
                        .disabled(!instance.isEnabled)
                    }
                }
                .buttonStyle(.borderless)
                if !store.authenticated(instance.id) {
                    Text("Sign in to WorkBuddy to check in.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            } header: {
                if international { Text("WorkBuddy trial") }
                else { Text("WorkBuddy check-in") }
            } footer: {
                if !international {
                    Text("Runs on foreground entry for this account only when enabled. Resets at China time midnight; errors can be retried manually.")
                }
            }
            .task(id: instance.id) {
                store.start()
                await engine.run(instance.id, intent: .status)
            }
        }
    }

    private static func amount(_ value: Double) -> String { String(format: "%.2f", value) }
    private static func message(_ error: WorkBuddyCheckInEngine.Failure) -> LocalizedStringKey {
        switch error {
        case .authentication: return "WorkBuddy login expired. Please sign in again."
        case .network: return "WorkBuddy connection failed. Please retry."
        case .server: return "WorkBuddy request failed. Please retry later."
        case .invalidResponse: return "WorkBuddy returned an invalid billing response."
        case .unconfirmed: return "Check-in has not been confirmed by the server. Refresh to verify."
        }
    }
}
