import SwiftUI

/// Unified fixed-structure credits card, replacing generic quota for WorkBuddy.
/// International trial is deliberately labelled as one-time, never as daily.
struct WorkBuddyCheckInSection: View {
    let instance: ProviderInstance
    @ObservedObject private var store = WorkBuddyCheckInStore.shared
    // Drives only local display invalidation at the server-confirmed reset.
    // No network request or periodic polling is scheduled by this view state.
    @State private var displayDate = Date()

    var body: some View {
        if WorkBuddyCheckInStore.supports(instance) {
            let engine = store.engine
            let record = engine.record(instance.id)
            let international = instance.providerType == .workBuddyAI
            let checkedToday = engine.checkedToday(instance.id)
                && (record?.confirmedUntil.map { displayDate < $0 } ?? false)
            let ready = store.resolved(instance.id)
            let authenticated = store.authenticated(instance.id)
            let busy = engine.busy(instance.id) || !ready
            Section {
                // Always present, even before identity/status resolves. Missing
                // fields are unknown (—), never zero or total-minus-remaining.
                creditRow("Plan credits", detail: "Base + plan bonus", metrics: record?.credits?.plan)
                creditRow("Extra credits", detail: "Purchased + platform rewards", metrics: record?.credits?.extra)
                HStack {
                    Text("Remaining credits").lineLimit(1)
                    Spacer()
                    Text(Self.amount(record?.balance)).bold().monospacedDigit()
                        .lineLimit(1).minimumScaleFactor(0.8)
                }
                .frame(minHeight: 36)
                Button {
                    Task { await store.run(instance.id, intent: .manual) }
                } label: {
                    HStack {
                        if international {
                            if record?.trialClaimed == true { Text("Trial already claimed") }
                            else { Text("Claim one-time trial") }
                        } else {
                            if checkedToday { Text("Checked in today") }
                            else { Text("Daily check-in") }
                        }
                        Spacer()
                    }
                    .frame(minHeight: 36)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .disabled(!instance.isEnabled || busy || !authenticated
                          || (international ? record?.trialClaimed == true : checkedToday))
                if !international {
                    Toggle("Automatic daily check-in", isOn: Binding(
                        get: { record?.automatic ?? false },
                        set: { engine.setAutomatic($0, id: instance.id) }
                    ))
                    .frame(minHeight: 36)
                    .disabled(!instance.isEnabled || !authenticated)
                }
            } header: {
                HStack {
                    Text("Credits")
                    Spacer()
                    Button {
                        Task { await store.run(instance.id, intent: .status) }
                    } label: {
                        // Reserve one stable slot; do not replace whole rows.
                        ZStack {
                            Image(systemName: "arrow.clockwise").opacity(busy ? 0 : 1)
                            ProgressView().controlSize(.small).opacity(busy ? 1 : 0)
                        }
                        .frame(width: 24, height: 24)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(Text("Refresh check-in status and balance"))
                    .disabled(!instance.isEnabled || engine.busy(instance.id))
                }
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    if international {
                        Text("WorkBuddy AI offers a one-time trial, not daily check-in.")
                            .lineLimit(2, reservesSpace: true)
                    } else {
                        Text("Runs on foreground entry for this account only when enabled. Resets at China time midnight; errors can be retried manually.")
                            .lineLimit(2, reservesSpace: true)
                        Text(Self.reward(record, checkedToday: checkedToday))
                            .lineLimit(1, reservesSpace: true)
                        Text(Self.streak(record?.streak))
                            .lineLimit(1, reservesSpace: true)
                    }
                    Text(Self.status(record, ready: ready, authenticated: authenticated))
                        .foregroundStyle(record?.error == nil ? Color.secondary : .orange)
                        .lineLimit(2, reservesSpace: true)
                }
                .font(.footnote)
            }
            .task(id: record?.confirmedUntil) {
                displayDate = Date()
                guard !international, let expiry = record?.confirmedUntil else { return }
                let remaining = expiry.timeIntervalSinceNow
                guard remaining > 0 else { return }
                do {
                    // One cancellable local wake-up, not an automatic claim.
                    // Changing account/reset or leaving the page cancels it.
                    try await Task.sleep(for: .seconds(remaining))
                    try Task.checkCancellation()
                    displayDate = Date()
                } catch {
                    // Cancellation must not publish a stale view update.
                }
            }
            .task(id: instance.id) {
                store.start()
                await store.run(instance.id, intent: .status)
            }
        }
    }

    private func creditRow(_ title: LocalizedStringKey, detail: LocalizedStringKey,
                           metrics: WorkBuddyCreditSummary.Metrics?) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).lineLimit(1)
                Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            Text(String(format: String(localized: "Used %@ / %@"),
                        Self.amount(metrics?.used), Self.amount(metrics?.total)))
                .foregroundStyle(.secondary).monospacedDigit()
                .lineLimit(1).minimumScaleFactor(0.8)
        }
        .frame(minHeight: 44)
    }

    private static func amount(_ value: Double?) -> String {
        guard let value, value.isFinite, value >= 0 else { return "—" }
        return value.formatted(.number.precision(.fractionLength(0...2)))
    }
    private static func reward(_ record: WorkBuddyCheckInEngine.Record?, checkedToday: Bool) -> String {
        if checkedToday {
            guard let credit = record?.credit, credit.isFinite, credit >= 0 else {
                return String(localized: "Reward not reported by server")
            }
            return String(format: String(localized: "Today's reward: +%@ credits"), amount(credit))
        }
        return String(localized: "Today's reward: —")
    }
    private static func streak(_ value: Int?) -> String {
        guard let value, value >= 0 else { return String(localized: "Check-in streak: —") }
        return String(format: String(localized: "Check-in streak: %lld days"), Int64(value))
    }
    private static func status(_ record: WorkBuddyCheckInEngine.Record?, ready: Bool, authenticated: Bool) -> String {
        if let error = record?.error { return message(error) }
        if !ready { return String(localized: "Loading account…") }
        if !authenticated { return String(localized: "Sign in to WorkBuddy to check in.") }
        return " "
    }
    private static func message(_ error: WorkBuddyCheckInEngine.Failure) -> String {
        switch error {
        case .authentication: return String(localized: "WorkBuddy login expired. Please sign in again.")
        case .network: return String(localized: "WorkBuddy connection failed. Please retry.")
        case .server: return String(localized: "WorkBuddy request failed. Please retry later.")
        case .invalidResponse: return String(localized: "WorkBuddy returned an invalid billing response.")
        case .unconfirmed: return String(localized: "Check-in has not been confirmed by the server. Refresh to verify.")
        }
    }
}
