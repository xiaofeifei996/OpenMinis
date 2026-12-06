import SwiftUI

/// Three functional rows with the complete explanatory footer preserved.
/// Unsupported regions never expose a one-time trial as a daily check-in.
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
                // Keep exactly these three rows, including during loading.
                HStack {
                    Text("Remaining credits").lineLimit(1)
                    Spacer()
                    Text(Self.amount(record?.balance)).bold().monospacedDigit()
                        .lineLimit(1).minimumScaleFactor(0.8)
                }
                .frame(minHeight: 36)
                Button {
                    guard !international else { return }
                    Task { await store.run(instance.id, intent: .manual) }
                } label: {
                    HStack {
                        Text("Daily check-in").lineLimit(1)
                        Spacer()
                        Text(Self.checkInStatus(record, checkedToday: checkedToday, international: international))
                            .foregroundStyle(.secondary).lineLimit(1)
                    }
                    .frame(minHeight: 36)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .disabled(international || !instance.isEnabled || busy || !authenticated || checkedToday)
                Toggle("Automatic daily check-in", isOn: Binding(
                    get: { !international && (record?.automatic ?? false) },
                    set: {
                        guard !international else { return }
                        engine.setAutomatic($0, id: instance.id)
                    }
                ))
                .frame(minHeight: 36)
                .disabled(international || !instance.isEnabled || !authenticated)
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
                            .fixedSize(horizontal: false, vertical: true)
                    } else {
                        Text("Runs on foreground entry for this account only when enabled. Resets at China time midnight; errors can be retried manually.")
                            .fixedSize(horizontal: false, vertical: true)
                        Text(Self.reward(record, checkedToday: checkedToday))
                            .fixedSize(horizontal: false, vertical: true)
                        Text(Self.streak(record?.streak))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let message = Self.status(record, ready: ready, authenticated: authenticated) {
                        Text(message).foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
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
    private static func checkInStatus(_ record: WorkBuddyCheckInEngine.Record?, checkedToday: Bool,
                                      international: Bool) -> String {
        if international { return String(localized: "Daily check-in unavailable") }
        if checkedToday { return String(localized: "Checked in today") }
        guard let record, record.error == nil, record.credits != nil else { return "—" }
        return String(localized: "Not checked in")
    }
    private static func status(_ record: WorkBuddyCheckInEngine.Record?, ready: Bool, authenticated: Bool) -> String? {
        if let error = record?.error { return message(error) }
        if ready && !authenticated { return String(localized: "Sign in to WorkBuddy to check in.") }
        return nil
    }
    private static func message(_ error: WorkBuddyCheckInEngine.Failure) -> String {
        switch error {
        case .authentication: return String(localized: "WorkBuddy login expired. Please sign in again.")
        case .network: return String(localized: "WorkBuddy connection failed. Please retry.")
        case .server: return String(localized: "WorkBuddy request failed. Please retry later.")
        case .invalidResponse: return String(localized: "Unable to refresh remaining credits. Please retry.")
        case .unconfirmed: return String(localized: "Check-in has not been confirmed by the server. Refresh to verify.")
        }
    }
}
