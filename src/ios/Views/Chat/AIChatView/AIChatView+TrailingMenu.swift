//
//  AIChatView+TrailingMenu.swift
//  Minis - chat page (AIChatView)
//
//  AIChatView, the navigation bar's "..." menu: builds ChatTrailingMenu with
//  this page's actions, opens the share picker, starts a New Chat (confirming
//  first while a task runs) and runs Force Sync / Force Pull.
//
//  Map of the AIChatView files: AIChatView/AIChatView.swift.
//

import AVFoundation
import AVKit
import Combine
import PhotosUI
import QuickLook
import QuickLook
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import WebKit

extension AIChatView {
    // MARK: - Toolbar Trailing Menu

    var displayedCustomCompactRoundLimit: Int {
        // Register the shared @AppStorage dependency, but let the core's live
        // getter reject incorrectly typed defaults (e.g. Bool/String) and
        // fractional numbers instead of displaying an Int coerced by AppStorage.
        _ = customCompactRoundLimit
        return vm.customCompactRoundLimit
    }

    @ViewBuilder
    var trailingMenu: some View {
        trailingMenuButton
    }

    /// [T-ios-navbar-menu-baritem] The menu with this page's actions; shown
    /// either inside the SwiftUI toolbar (`trailingMenu`) or as a real bar
    /// button by ChatNavMenuBarItemInstaller (`navBarMenuInstaller`).
    var trailingMenuButton: ChatTrailingMenuButton {
        // [T-ios-navbar-uikit-menu] FINAL: UIKit-owned button+menu. The
        // SwiftUI route is exhausted — with .equatable() the toolbar host
        // provably stopped ALL ToolbarContent rebuilds (device log
        // 2026-07-18 01:33: toolbarHostEval=1 across an entire session)
        // and the open menu STILL refreshed on tool-render/streaming
        // passes: SwiftUI's toolbar bridge re-pushes bar items on host
        // updates unconditionally, independent of content diffing. Only a
        // persistent UIKit anchor (the UIButton instance survives SwiftUI
        // updates; the presented UIMenu hangs off it) is immune — user-
        // verified to stop the refresh on 2026-07-17. sizeThatFits reports
        // the intrinsic icon size so the system wraps it in the same round
        // glass as a plain toolbar icon (fixes the earlier capsule).
        return ChatTrailingMenuButton(
            messagesEmpty: vm.messages.isEmpty,
            hasSession: vm.sessionId != nil,
            isForcePulling: isForcePulling,
            iCloudSyncEnabled: iCloudSyncEnabled,
            memoryEnabled: vm.memoryEnabled,
            autoCompactBefore100TurnsEnabled: autoCompactBefore100TurnsEnabled,
            customCompactRoundLimit: displayedCustomCompactRoundLimit,
            speakEnabled: cached.vm.speakEnabled,
            showEnhancedCacheToggle: cached.vm.showEnhancedCacheToggle,
            enhancedCacheEnabled: cached.vm.enhancedCacheEnabled,
            showFastModeToggle: activeModelSupportsFastMode,
            speedTier: displayedSpeedTier,
            showUltrafast: activeModelSupportsUltrafast,
            keepAwakeEnabled: keepAwakeThisChat,
            screenSaverNowEnabled: screenSaverNowThisChat,
            // [T-ios-crash-navmenu-installer-uaf] Every action goes through
            // composerActions: these closures are stored by
            // ChatNavMenuBarItemInstaller / ChatTrailingMenuButton, and one
            // that captured AIChatView dragged a whole copy into its context.
            // Releasing it during graph teardown destroyed that stale copy
            // after its @State boxes were gone (1.16(4), iOS 16.2: `destroy
            // for ChatNavMenuBarItemInstaller` -> AIChatView field destroy ->
            // jump into freed memory). See ComposerActionChannel.
            onNewChat: { [composerActions] in _ = composerActions.send(.menu(.newChat)) },
            onCompact: { [composerActions] in _ = composerActions.send(.menu(.compact)) },
            onCustomCompactRounds: { [presented = $showCustomCompactRounds] in presented.wrappedValue = true },
            onClearChat: { [composerActions] in _ = composerActions.send(.menu(.clearChat)) },
            onForceSync: { [composerActions] in _ = composerActions.send(.menu(.forceSync)) },
            onForcePull: { [composerActions] in _ = composerActions.send(.menu(.forcePull)) },
            onOpenTerminal: { [composerActions] in _ = composerActions.send(.menu(.openTerminal)) },
            onOpenBrowser: { [composerActions] in _ = composerActions.send(.menu(.openBrowser)) },
            onBrowseFiles: { [composerActions] in _ = composerActions.send(.menu(.browseFiles)) },
            onSkills: { [composerActions] in _ = composerActions.send(.menu(.skills)) },
            onMCPs: { [composerActions] in _ = composerActions.send(.menu(.mcps)) },
            onMemories: { [composerActions] in _ = composerActions.send(.menu(.memories)) },
            setSpeakEnabled: { [composerActions] on in _ = composerActions.send(.menu(.setSpeak(on))) },
            setEnhancedCache: { [composerActions] on in _ = composerActions.send(.menu(.setEnhancedCache(on))) },
            setSpeedTier: { [composerActions] tier in _ = composerActions.send(.menu(.setSpeedTier(tier))) },
            setKeepAwake: { [composerActions] on in _ = composerActions.send(.menu(.setKeepAwake(on))) },
            setScreenSaverNow: { [composerActions] on in _ = composerActions.send(.menu(.setScreenSaverNow(on))) },
            onTokenUsage: { [composerActions] in _ = composerActions.send(.menu(.tokenUsage)) },
            onCopyRequests: { [composerActions] in _ = composerActions.send(.menu(.copyRequests)) },
            onCopySessionData: { [composerActions] in _ = composerActions.send(.menu(.copySessionData)) },
            onShare: { [composerActions] in _ = composerActions.send(.menu(.share)) },
            // [T-in-chat-search]
            onSearchInChat: { [composerActions] in _ = composerActions.send(.menu(.searchInChat)) }
        )
    }

    /// [T-ios-crash-navmenu-installer-uaf] The "..." menu's actions, run by
    /// the composerActions handler (wireComposerActions) so the menu's stored
    /// closures never capture AIChatView.
    func handleMenuAction(_ action: ChatMenuAction) {
        switch action {
        case .newChat: requestNewChatFromMenu()
        // [T-chat-menu-compact-entry] Same effect as the /compact slash
        // command (AIChatViewModel+SlashCommands case "compact").
        case .compact: vm.compactAll()
        case .clearChat: showClearChatConfirm = true
        case .forceSync: runForceSync()
        case .forcePull: showForcePullConfirm = true
        case .openTerminal: showTerminal = true
        case .openBrowser: showBrowserSheet = true
        case .browseFiles: showFileBrowser = true
        case .skills: showSessionSkills = true
        case .mcps: showSessionMCPs = true
        case .memories: showSessionMemory = true
        case .setSpeak(let enabled):
            cached.vm.speakEnabled = enabled
            // Keep the persisted "Read replies" preference in lockstep.
            VoiceOutputPreferences.isEnabled = enabled
            if enabled {
                // Explicit enable from the "…" menu → open expanded.
                cached.vm.speechPlayerExpanded = true
            } else {
                cached.vm.stopSpeech()
            }
        case .setEnhancedCache(let newValue):
            if newValue && !UserDefaults.standard.bool(forKey: "enhancedCacheConfirmed") {
                showEnhancedCacheAlert = true
            } else {
                cached.vm.enhancedCacheEnabled = newValue
            }
        // [T-codex-fast-mode] Persisted in UserDefaults; the providers read
        // it at request-build time, so a change applies to the very next
        // request. [T-codex-speed-tier] Tier + legacy Bool together.
        case .setSpeedTier(let tier): SpeedTierSettings.setTier(tier)
        // [T-always-on] This chat only, in memory; cleared when the user
        // leaves the chat (ContentView).
        case .setKeepAwake(let on):
            if let key = vm.sessionId ?? vm.draftId {
                AlwaysOnController.shared.setSessionOverride(on, for: key)
            }
        // [T-always-on-now] This chat, any time ([T-keepawake-submenu]):
        // lasts until unchecked or the user leaves the chat.
        case .setScreenSaverNow(let on):
            if let key = vm.sessionId ?? vm.draftId {
                AlwaysOnController.shared.setScreenSaverNow(on, for: key)
            }
        case .tokenUsage: showTokenUsage = true
        // LastAPIRequestBody + copySessionDataToClipboard are DEBUG-only (so
        // are the menu buttons that send these); Release keeps them no-ops.
        case .copyRequests:
            #if DEBUG
            let requests = LastAPIRequestBody.shared.getAll()
            if requests.isEmpty {
                UIPasteboard.general.string = "(no requests captured)"
            } else {
                let all = requests.enumerated().map { idx, req in
                    req.formatted(index: idx + 1)
                }.joined(separator: "\n\n")
                UIPasteboard.general.string = all
            }
            #endif
        case .copySessionData:
            #if DEBUG
            copySessionDataToClipboard()
            #endif
        case .share: openSharePicker(selecting: nil)
        case .searchInChat: vm.chatSearch.activate(prefill: nil)
        }
    }

    /// [T-ios-navbar-menu-baritem] Zero-size view that keeps the "..." on the
    /// navigation item as a UIBarButtonItem (see ChatNavMenuBarItemInstaller).
    @ViewBuilder
    var navBarMenuInstaller: some View {
        if ChatNavMenuBarItem.isEnabled {
            ChatNavMenuBarItemInstaller(menu: trailingMenuButton,
                                        onFallbackNeeded: { navMenuFallbackShown = $0 })
                .frame(width: 0, height: 0)
                .allowsHitTesting(false)
        }
    }

    /// [UI-261025-03] The vertical bar's bottom group (ChatVerticalBarItems):
    /// what it shows, from the view model and the read-aloud state.
    var chatVerticalBarKey: ChatVerticalBarKey {
        let offBottom = !vm.messages.isEmpty && !vm.isNearBottom
        return ChatVerticalBarKey(
            usesVerticalBar: chatUsesVerticalBar,
            showsScrollUp: offBottom && !vm.isAtFirstTurn,
            showsScrollDown: offBottom,
            sessionId: vm.sessionId)
    }

    /// [UI-261025-03] The bottom group itself. Its closures capture the view
    /// model or singletons, never `self` (the stale AIChatView copy crash
    /// family). Turning read replies on / off goes through the same three
    /// writes as the composer's read-replies toggle.
    var chatVerticalBarItems: some View {
        ChatVerticalBarItems(
            key: chatVerticalBarKey,
            onScrollUp: { [vm] in vm.forceScrollToTop.send() },
            onScrollDown: { [vm] in vm.forceScrollToBottom.send() },
            // [UI-261025-05] The rest of read replies' controls are the
            // shared panel's (ReadRepliesBarItem), on the global state.
            onSetReadReplies: { [vm] on in
                VoiceOutputState.shared.isMuted = false
                vm.speakEnabled = on
                VoiceOutputPreferences.isEnabled = on
            })
            .equatable()
    }

    /// [T-multi-select-share] Opens the share picker over this chat's messages as they
    /// are now, with the question or reply containing `messageId` selected (its text,
    /// not its tool calls or thinking; nil: nothing selected).
    func openSharePicker(selecting messageId: UUID?) {
        let messages = vm.messages
        let cells = ChatExportContent.cells(for: messages)
        guard !cells.isEmpty else { return }
        // [T-share-fold-tools] The same rows with tool runs folded the way the
        // chat folds them (and only as far, for a reply still being written).
        let folded = ChatExportContent.cells(for: messages, foldTools: true,
                                             runningMessageId: vm.toolFoldRunningMessageId,
                                             separators: vm.toolFoldSeparators,
                                             resumedFloor: vm.toolFoldResumedFloor)
        let startsFolded = ToolFoldPlanner.isEnabled
        let units = ChatShareUnits.group(messages.map(ChatShareUnitSource.init(message:)))
        let unit = messageId.flatMap { ChatShareUnits.unit(containing: $0, in: units)?.id }
        let title = titlePillSession?.title?.trimmingCharacters(in: .whitespacesAndNewlines)
        shareRequest = ChatShareRequest(
            cells: cells, foldedCells: folded, startsFolded: startsFolded, messages: messages,
            initialSelection: ChatShareCells.roundSelection(unit: unit, in: startsFolded ? folded : cells),
            title: (title?.isEmpty == false ? title : nil) ?? AppLocalized("New Chat"),
            vm: vm)
    }

    // MARK: - New Chat (menu entry)

    /// [T-new-chat-menu-entry] "New Chat" from the "…" menu. Streaming sessions
    /// get a confirm first (stopping the task is destructive); idle sessions go
    /// straight to the shared `.newChatRequested` path, which replaces the
    /// current chat with a fresh draft. Drafts aren't persisted until the first
    /// message, so leaving an empty/draft session this way leaves no residue,
    /// and a double-tap just re-mints the draft instead of creating two rows.
    private func requestNewChatFromMenu() {
        if vm.isProcessing {
            newChatStopHasBackground = !vm.backgroundWorkSnapshot().isEmpty
            showNewChatStopConfirm = true
        } else {
            NotificationCenter.default.post(name: .newChatRequested, object: nil)
        }
    }

    // MARK: - Force Sync / Pull

    private func runForceSync() {
        guard let sid = vm.sessionId, !isForcePulling else { return }
        isForcePulling = true
        forcePullToast = AppLocalized("Marking for upload…")
        Task {
            let n = await ChatStore.shared.forceSyncSession(sid)
            if #available(iOS 17.0, *) {
                await MainActor.run { SyncCore.shared.scheduleSend(delay: 0.5) }
            }
            await MainActor.run {
                isForcePulling = false
                forcePullToast = AppLocalized("Marked \(n) records for sync. iCloud is uploading now.")
                DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
                    forcePullToast = nil
                }
            }
        }
    }

    func runForcePull() {
        guard let sid = vm.sessionId, !isForcePulling else { return }
        isForcePulling = true
        forcePullToast = AppLocalized("Pulling from iCloud…")
        Task {
            let outcome = await ChatStore.shared.forcePullSession(sessionId: sid)
            // Inbound hydration runs asynchronously after applyPortables
            // hands batches off to MainActor.processInbound, so wait a
            // beat before reloading. Two reloads cover the case where
            // the first one lands mid-batch.
            try? await Task.sleep(nanoseconds: 800_000_000)
            await vm.reloadMessagesFromDB(reason: "forcePull-tick1")
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            await vm.reloadMessagesFromDB(reason: "forcePull-tick2")
            await MainActor.run {
                isForcePulling = false
                switch outcome {
                case .applied(let pulled, let deleted):
                    forcePullToast = AppLocalized("Pulled \(pulled) records · removed \(deleted) local")
                case .cloudEmpty:
                    forcePullToast = AppLocalized("iCloud has no records for this chat — local messages preserved")
                case .failed(let msg):
                    forcePullToast = AppLocalized("Force Pull failed: \(msg) — local messages preserved")
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
                    forcePullToast = nil
                }
            }
        }
    }
}

// MARK: - Shared round-limit display + edit-only sheet

enum CustomCompactRoundsDisplay {
    static func summary(for limit: Int) -> String {
        let value = CustomCompactRoundPolicy.validatedValue(limit)
        guard value > 0 else { return AppLocalized("Off") }
        return String(format: AppLocalized("%lld-round limit"), Int64(value))
    }
}

/// Keeps the already-large chat body to one non-generic modifier expression.
/// Read the VM on presentation, not when the menu's display snapshot was built.
struct CustomCompactRoundsSheetModifier: ViewModifier {
    @Binding var isPresented: Bool
    let currentLimit: () -> Int
    let currentModel: () -> ModelEntry?
    let currentBefore100Turns: () -> Bool
    let onSave: (Int) -> Void
    let onToggleBefore100Turns: (Bool) -> Void

    func body(content: Content) -> some View {
        content.sheet(isPresented: $isPresented) {
            CustomCompactRoundsSheet(
                initialLimit: currentLimit(),
                initialModel: currentModel(),
                initialBefore100Turns: currentBefore100Turns(),
                onSave: onSave,
                onToggleBefore100Turns: onToggleBefore100Turns
            )
        }
    }
}

/// [T-chat-menu-auto-compact-sheet] One page for both automatic-compaction
/// controls, so the menu holds a single "Auto-Compact" row. The round limit
/// stays draft-and-Save; the 100-turn guard applies immediately (it is a
/// preference only and never compacts, sends or clears by itself).
private struct CustomCompactRoundsSheet: View {
    @Environment(\.dismiss) private var dismiss
    // nil selects the custom field; zero is the explicit Off option.
    @State private var selection: Int?
    @State private var customText: String
    @State private var before100Turns: Bool
    @State private var modelDraft: CompactModelDraft
    @FocusState private var customFieldFocused: Bool
    let onSave: (Int) -> Void
    let onToggleBefore100Turns: (Bool) -> Void

    init(initialLimit: Int,
         initialModel: ModelEntry?,
         initialBefore100Turns: Bool,
         onSave: @escaping (Int) -> Void,
         onToggleBefore100Turns: @escaping (Bool) -> Void) {
        let value = CustomCompactRoundPolicy.validatedValue(initialLimit)
        let isPreset = [0, 20, 30, 50].contains(value)
        _selection = State(initialValue: isPreset ? value : nil)
        _customText = State(initialValue: value > 0 ? String(value) : "")
        _before100Turns = State(initialValue: initialBefore100Turns)
        _modelDraft = State(initialValue: CompactModelDraft(entry: initialModel, globalLimit: value))
        self.onSave = onSave
        self.onToggleBefore100Turns = onToggleBefore100Turns
    }

    /// Strict decimal input: no sign, fraction, exponent, whitespace or overflow.
    /// Never normalize an invalid custom draft to Off (or a hidden preset).
    private var customValue: Int? {
        guard !customText.isEmpty,
              customText.utf8.allSatisfy({ $0 >= 48 && $0 <= 57 }),
              let value = Int(customText),
              CustomCompactRoundPolicy.range.contains(value) else { return nil }
        return value
    }

    private var valueToSave: Int? { modelDraft.isValid ? (selection ?? customValue) : nil }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    roundLimitPicker

                    // Keep a custom draft hidden unless Custom is selected.
                    // Changing a menu option never persists the round limit.
                    if selection == nil {
                        TextField(AppLocalized("User rounds (1–1000)"), text: $customText)
                            .keyboardType(.numberPad)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .focused($customFieldFocused)
                            .accessibilityLabel(AppLocalized("User rounds (1–1000)"))
                            .accessibilityIdentifier("auto-compact-custom-rounds")
                        if customValue == nil {
                            Text(AppLocalized("Enter a whole number from 1 to 1000."))
                                .font(.footnote)
                                .foregroundStyle(.red)
                        }
                    }

                    Text(AppLocalized("After the round limit is reached, compaction is attempted at the next send boundary."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } header: {
                    Text(AppLocalized("Compaction Frequency"))
                } footer: {
                    Text(AppLocalized("Default for models without an override. Off disables only the round limit."))
                }

                CompactModelSection(draft: $modelDraft)

                // The independent guard still commits on tap, even if the
                // draft round limit is subsequently cancelled or invalid.
                Section {
                    Toggle(isOn: Binding(
                        get: { before100Turns },
                        set: { newValue in
                            before100Turns = newValue
                            onToggleBefore100Turns(newValue)
                        }
                    )) {
                        HStack(spacing: 12) {
                            Image(systemName: "checkmark.shield")
                                .font(.system(size: 17, weight: .medium))
                                .foregroundStyle(Color.accentColor)
                                .frame(width: 32, height: 34)
                                .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 9))
                                .accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(AppLocalized("Before-100-Turn Protection"))
                                Text(AppLocalized("Independent of the round limit. This switch applies immediately."))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                    .tint(.green)
                    .accessibilityLabel(AppLocalized("Auto-Compact Before 100 Turns"))
                    .accessibilityHint(AppLocalized("A separate safety net, unaffected by the round limit above. This switch takes effect immediately; it never compacts, sends or clears on its own."))
                    .accessibilityIdentifier("auto-compact-before-100-turns")
                } header: {
                    Text(AppLocalized("Extra Protection"))
                }

                Section {
                    behaviorRow(AppLocalized("Round Limit Takes Effect"), value: AppLocalized("At the Next Send Boundary"))
                    behaviorRow(AppLocalized("Round Counting"), value: AppLocalized("Successfully Completed User Rounds"))
                    detailsDisclosure
                } header: {
                    Text(AppLocalized("How It Works"))
                } footer: {
                    Text(AppLocalized("Saving does not compact or clear messages."))
                }
            }
            .scrollContentBackground(.hidden)
            .background(Color(uiColor: .systemGroupedBackground))
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle(AppLocalized("Auto-Compact"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(AppLocalized("Cancel"), role: .cancel) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(AppLocalized("Save")) {
                        guard let value = valueToSave else { return }
                        onSave(value)
                        modelDraft.save()
                        dismiss()
                    }
                    .disabled(valueToSave == nil)
                }
            }
        }
    }

    private var roundLimitPicker: some View {
        Picker(AppLocalized("Auto-Compact Rounds"), selection: $selection) {
            Text(AppLocalized("Off")).tag(0 as Int?)
            ForEach([20, 30, 50], id: \.self) { limit in
                Text(String(format: AppLocalized("%lld rounds"), Int64(limit)))
                    .tag(limit as Int?)
            }
            Text(AppLocalized("Custom…")).tag(nil as Int?)
        }
        .pickerStyle(.menu)
        .tint(Color.accentColor)
        .accessibilityIdentifier("auto-compact-round-limit")
        .onChange(of: selection) { value in
            customFieldFocused = value == nil
        }
    }

    private func behaviorRow(_ title: String, value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 16) {
            Text(title)
            Spacer(minLength: 8)
            Text(value)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.trailing)
        }
        .font(.subheadline)
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }

    private var detailsDisclosure: some View {
        // Retain all of the original caveats without crowding the main page.
        // DisclosureGroup starts collapsed and contains no preference writes.
        DisclosureGroup {
            Text(AppLocalized("Model settings apply across chats for this account. Changes take effect at the next send; saving does not compact or clear messages."))
            Text(AppLocalized("A round is a real user prompt with a completed assistant reply, not a tool entry. Tool calls, callbacks and retries do not add rounds."))
            Text(AppLocalized("Existing token-based and before-100-turn safety protections remain independent. Turning this off disables only the custom round limit."))
            Text(AppLocalized("Before-100-turn protection checks serialized model-request entries, not the completed user rounds above."))
            Text(AppLocalized("If this mechanism fails to compact, it will not automatically keep retrying with the same chat, summary boundary and limit. Manual compaction, a limit change, or a new summary boundary allows another attempt."))
            Text(AppLocalized("Only replies with a recorded successful completion count. Older or imported replies without that record are not counted."))
        } label: {
            Text(AppLocalized("Compaction Details"))
                .font(.subheadline)
                .foregroundStyle(.primary)
        }
        .font(.footnote)
        .foregroundStyle(.secondary)
        .accessibilityIdentifier("auto-compact-details")
    }
}


// Keep the identity fixed for the lifetime of the draft: an automatic model
// switch behind the sheet must not apply the draft to a different account.
private struct CompactModelDraft {
    enum Mode: Hashable { case inheritDefault, off, custom }
    let entryID: String?
    let label: String
    var mode: Mode
    var text: String

    @MainActor init(entry: ModelEntry?, globalLimit: Int) {
        entryID = entry?.id
        if let entry {
            let account = ProviderConfigStore.shared.instance(for: entry.providerInstanceId)?.label
            label = [account, entry.model.displayName].compactMap { $0 }.joined(separator: " · ")
        } else {
            label = ""
        }
        let limit = CustomCompactRoundPolicy.overrideValue(for: entry?.id)
        mode = limit == nil ? .inheritDefault : (limit == 0 ? .off : .custom)
        let seed = (limit ?? 0) > 0 ? (limit ?? 0) : globalLimit
        text = seed > 0 ? String(seed) : ""
    }

    var isValid: Bool { mode != .custom || CustomCompactRoundPolicy.parseLimit(text) != nil }
    func save() {
        guard let entryID, isValid else { return }
        let value: Int?
        switch mode {
        case .inheritDefault: value = nil
        case .off: value = 0
        case .custom: value = CustomCompactRoundPolicy.parseLimit(text)
        }
        CustomCompactRoundPolicy.setOverride(value, for: entryID)
    }
}

private struct CompactModelSection: View {
    @Binding var draft: CompactModelDraft
    var body: some View {
        if draft.entryID != nil {
            Section {
                Text(draft.label).font(.subheadline).foregroundStyle(.secondary)
                Picker(AppLocalized("Model round limit"), selection: $draft.mode) {
                    Text(AppLocalized("Use global default")).tag(CompactModelDraft.Mode.inheritDefault)
                    Text(AppLocalized("Off")).tag(CompactModelDraft.Mode.off)
                    Text(AppLocalized("Custom…")).tag(CompactModelDraft.Mode.custom)
                }
                .pickerStyle(.menu)
                .accessibilityIdentifier("auto-compact-model-mode")
                if draft.mode == .custom {
                    TextField(AppLocalized("User rounds (1–1000)"), text: $draft.text)
                        .keyboardType(.numberPad)
                        .accessibilityIdentifier("auto-compact-model-limit")
                    if !draft.isValid {
                        Text(AppLocalized("Enter a whole number from 1 to 1000."))
                            .font(.footnote).foregroundStyle(.red)
                    }
                }
            } header: {
                Text(AppLocalized("Current model"))
            } footer: {
                Text(AppLocalized("Applies only to this model on this account. Other models keep their own settings."))
            }
        }
    }
}
