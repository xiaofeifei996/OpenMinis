import Foundation

// Observation/animation boundary only. No scheduler or Task implementation is
// faked. Hint payload is deliberately a tiny Equatable value: this suite tests
// ownership/timing, not the production localized formatter or SwiftUI layout.
protocol ObservableObject: AnyObject {}
@MainActor
@propertyWrapper struct Published<Value> {
    var wrappedValue: Value {
        didSet {
            // Record every nonnil publication, so a brief erroneous replay
            // cannot hide behind the final nil after awaiting task.value.
            let hint = wrappedValue as? ContextUsageHint
            HintWrites.transitions.append(HintTransition(hint: hint, at: ProcessInfo.processInfo.systemUptime))
            if let hint { HintWrites.shown.append(hint) }
        }
    }
    init(wrappedValue: Value) { self.wrappedValue = wrappedValue }
}
struct Animation {
    static func easeInOut(duration: TimeInterval) -> Animation { Animation() }
}
func withAnimation<Result>(_ animation: Animation?, _ body: () -> Result) -> Result { body() }
struct ContextUsageHint: Equatable {
    let generation: Int
    let text: String
}
struct HintTransition {
    let hint: ContextUsageHint?
    let at: TimeInterval
}
@MainActor enum HintWrites {
    static var shown: [ContextUsageHint] = []
    static var transitions: [HintTransition] = []
}

/*@@PRESENTATION@@*/

// Same-file extension can READ private production state without instrumenting
// announce, changing its sleeps, or manufacturing a pending/visible state.
extension VoiceUsageHintPresentation {
    fileprivate func regressionPending(_ generation: Int) -> Bool {
        activeWindow != nil && handledGeneration == generation
            && latestHint?.generation == generation && visibleHint == nil
    }
    fileprivate func regressionStarted(_ generation: Int) -> Bool {
        handledGeneration == generation
    }
}

struct RegressionFailure: Error, CustomStringConvertible {
    let description: String
}

@MainActor
@main
struct VoiceUsageHintRegression {
    static var passed = 0
    static var failed = 0

    static func report(_ message: String) {
        // fatalError can terminate before piped stdout is flushed. Preserve
        // each real case result and the summary in CI even on runtime failure.
        FileHandle.standardError.write(Data((message + "\n").utf8))
    }

    static func require(_ ok: Bool, _ message: String) throws {
        if !ok { throw RegressionFailure(description: message) }
    }
    static func pause(_ seconds: TimeInterval) async throws {
        try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }
    static func hint(_ generation: Int = 1, _ text: String = "context + old balance") -> ContextUsageHint {
        ContextUsageHint(generation: generation, text: text)
    }
    // All unstructured children, including tasks whose case throws early, are
    // joined by run before the next case is allowed to clear either recorder.
    static var children: [Task<Void, Never>] = []

    static func launch(_ owner: VoiceUsageHintPresentation, _ value: ContextUsageHint?,
                       debounce: TimeInterval = 0.06, duration: TimeInterval = 0.24,
                       recording: Bool = false) -> Task<Void, Never> {
        let child = Task { @MainActor in
            await owner.announce(value, debounce: debounce, duration: duration, isRecording: recording)
        }
        children.append(child)
        return child
    }
    static func joinChildren() async {
        for child in children { child.cancel() }
        for child in children { await child.value }
        children.removeAll()
    }
    // Observe real startup, not elapsed time since Task creation. The check and
    // operation are one MainActor turn: returning to the caller first would
    // introduce another suspension at which debounce could finish. Yield only
    // while not started; a missed/invalid pending boundary fails explicitly.
    static func whilePending<Result>(_ owner: VoiceUsageHintPresentation, generation: Int = 1,
                                     _ operation: @MainActor () throws -> Result) async throws -> Result {
        let deadline = ProcessInfo.processInfo.systemUptime + 0.6
        while !owner.regressionStarted(generation) && ProcessInfo.processInfo.systemUptime < deadline {
            await Task.yield()
        }
        try require(owner.regressionPending(generation), "active generation never observed pending before operation")
        return try operation()
    }
    // Poll only for actual visibility, never simulate production sleep/timer.
    // The deadline turns missing-show regressions into failures, not hangs.
    static func visible(_ owner: VoiceUsageHintPresentation) async throws {
        let deadline = Date().addingTimeInterval(0.6)
        while owner.visibleHint == nil && Date() < deadline { try await pause(0.005) }
        try require(owner.visibleHint != nil, "hint never became visible within 0.6s")
    }
    static func run(_ name: String, _ body: @MainActor () async throws -> Void) async {
        precondition(children.isEmpty, "previous case left an unjoined child")
        HintWrites.shown = []
        HintWrites.transitions = []
        report("RUN runtime: \(name)")
        var failure: String?
        do { try await body() }
        catch { failure = String(describing: error) }
        // Swift defer cannot await. Keep the join outside do/catch so both
        // success and thrown assertions drain children before reporting/return.
        await joinChildren()
        if let failure {
            failed += 1
            report("FAIL runtime: \(name): \(failure)")
        } else {
            passed += 1
            report("PASS runtime: \(name)")
        }
    }

    static func latestDuringDebounce() async throws {
        let owner = VoiceUsageHintPresentation()
        let task = launch(owner, hint())
        try await whilePending(owner) {
            try require(owner.visibleHint == nil, "debounce was bypassed")
            owner.refresh(hint(1, "context + refreshed balance"))
        }
        try await visible(owner)
        try require(owner.visibleHint == hint(1, "context + refreshed balance"), "captured stale debounce payload")
        await task.value
        try require(owner.visibleHint == nil, "window did not expire")
        try require(HintWrites.shown == [hint(1, "context + refreshed balance")], "stale debounce content was briefly published")
    }
    static func visibleRefreshDoesNotExtend() async throws {
        let owner = VoiceUsageHintPresentation()
        let task = launch(owner, hint(), duration: 0.40)
        // Observe the real publication, not the continuation after a fixed
        // visibility sleep. All three waits use the real monotonic clock and
        // yield the MainActor, keeping expiry runnable instead of putting both
        // the observer and producer to sleep until competing timer callbacks.
        let publicationDeadline = ProcessInfo.processInfo.systemUptime + 0.6
        while owner.visibleHint == nil && ProcessInfo.processInfo.systemUptime < publicationDeadline {
            await Task.yield()
        }
        guard let original = HintWrites.transitions.first(where: { $0.hint == hint() }) else {
            throw RegressionFailure(description: "original hint never published within 0.6s")
        }
        let originalDeadline = original.at + 0.40
        let refreshTarget = original.at + 0.24
        // Preserve the full 0.24s real delay, now relative to publication.
        // A missed window fails; it is never retried or manufactured.
        while ProcessInfo.processInfo.systemUptime < refreshTarget { await Task.yield() }
        let refreshed = hint(1, "context only; quota removed")
        try require(ProcessInfo.processInfo.systemUptime < originalDeadline, "missed original window before refresh boundary")
        // The live check, refresh and immediate publication check are atomic
        // on MainActor: no await may be inserted between them.
        try require(owner.visibleHint == hint(), "original window expired before refresh boundary")
        owner.refresh(refreshed)
        try require(owner.visibleHint == refreshed, "visible content was not replaced immediately")
        let refreshedIndex = HintWrites.transitions.count - 1
        try require(HintWrites.transitions[refreshedIndex].hint == refreshed, "refresh publication not recorded")
        let refreshedAt = HintWrites.transitions[refreshedIndex].at
        try require(refreshedAt >= refreshTarget && refreshedAt < originalDeadline, "refresh missed the real delayed live boundary")
        // Keep the same strict <0.30s bound. Original expiry is ~0.16s
        // away; a refreshed full window cannot end until >=0.40s from now.
        // Observe expiry BEFORE awaiting the producer or runner cancel/join:
        // neither late task continuations nor cleanup can provide a passing nil.
        let expiryDeadline = refreshedAt + 0.30
        while owner.visibleHint != nil && ProcessInfo.processInfo.systemUptime < expiryDeadline {
            await Task.yield()
        }
        guard let cleared = HintWrites.transitions.dropFirst(refreshedIndex + 1).first(where: { $0.hint == nil }) else {
            throw RegressionFailure(description: "no clear publication before original-window observation bound")
        }
        try require(cleared.at >= originalDeadline, "original visible duration was shortened")
        try require(cleared.at - refreshedAt < 0.30, "refresh extended original visible deadline")
        try require(owner.visibleHint == nil, "refresh left content visible beyond original deadline")
        try require(!task.isCancelled, "cancellation supplied expiry evidence")
        await task.value
        // Joining the uncancelled task drains its defer; it may not replay or
        // replace the expiry evidence that was checked above.
        try require(owner.visibleHint == nil, "task completion revived expired content")
        try require(HintWrites.shown == [hint(), refreshed], "refresh publication history changed")
    }
    static func consumedRefreshNeverRevives() async throws {
        let owner = VoiceUsageHintPresentation()
        let task = launch(owner, hint())
        try await visible(owner)
        owner.consume()
        owner.refresh(hint(1, "late quota"))
        try require(owner.visibleHint == nil, "refresh revived consumed window")
        await owner.announce(hint(1, "late quota"), debounce: 0.01, duration: 0.02, isRecording: false)
        await task.value
        try require(owner.visibleHint == nil, "same generation replayed after consumption")
        try require(HintWrites.shown == [hint()], "consumed generation briefly reappeared")
    }
    static func nilClearsPending() async throws {
        let owner = VoiceUsageHintPresentation()
        let task = launch(owner, hint())
        try await whilePending(owner) { owner.refresh(nil) }
        await task.value
        try require(owner.visibleHint == nil, "nil did not invalidate pending debounce")
        try require(HintWrites.shown.isEmpty, "nil-cleared pending hint flashed briefly")
    }
    static func nilClearsVisible() async throws {
        let owner = VoiceUsageHintPresentation()
        let task = launch(owner, hint())
        try await visible(owner)
        owner.refresh(nil)
        try require(owner.visibleHint == nil, "nil did not clear visible content synchronously")
        await task.value
        try require(owner.visibleHint == nil, "old task revived nil-cleared content")
    }
    static func canceledOldTaskCannotClearNew() async throws {
        let owner = VoiceUsageHintPresentation()
        let old = launch(owner, hint(1), debounce: 0.30)
        let newer = try await whilePending(owner) {
            launch(owner, hint(2, "new generation"))
        }
        try await visible(owner)
        old.cancel()
        await old.value
        try require(owner.visibleHint == hint(2, "new generation"), "old cancellation/defer cleared newer window")
        await newer.value
        try require(owner.visibleHint == nil, "newer window did not expire independently")
    }
    static func expiredOldTaskCannotClearNew() async throws {
        let owner = VoiceUsageHintPresentation()
        let old = launch(owner, hint(1), debounce: 0.01, duration: 0.12)
        try await visible(owner)
        let newer = launch(owner, hint(2, "new after visible old"), debounce: 0.02, duration: 0.30)
        // Awaiting old guarantees its expiry guard AND defer ran while the
        // newer generation is alive. Cancellation alone misses this path.
        await old.value
        try require(owner.visibleHint == hint(2, "new after visible old"), "old expiry/defer cleared newer content")
        await newer.value
    }
    static func recordingConsumesPending() async throws {
        let owner = VoiceUsageHintPresentation()
        let task = launch(owner, hint())
        try await whilePending(owner) {
            owner.setRecording(true)
            owner.setRecording(false)
        }
        await task.value
        owner.refresh(hint(1, "late after recording"))
        await owner.announce(hint(), debounce: 0.01, duration: 0.02, isRecording: false)
        try require(owner.visibleHint == nil, "recording during debounce allowed delayed/replayed hint")
        try require(HintWrites.shown.isEmpty, "recording-consumed pending hint flashed briefly")
    }
    static func recordingConsumesVisible() async throws {
        let owner = VoiceUsageHintPresentation()
        let task = launch(owner, hint())
        try await visible(owner)
        owner.setRecording(true)
        try require(owner.visibleHint == nil, "recording did not consume visible window immediately")
        owner.setRecording(false)
        await task.value
        try require(owner.visibleHint == nil, "recording stop revived consumed visible window")
    }
    static func recordingAtStartRefusesShow() async throws {
        let owner = VoiceUsageHintPresentation()
        await owner.announce(hint(), debounce: 0.01, duration: 0.02, isRecording: true)
        try require(owner.visibleHint == nil, "initial recording flag was ignored")
        // The refused generation is consumed, not a delayed announcement.
        await owner.announce(hint(), debounce: 0.01, duration: 0.02, isRecording: false)
        try require(owner.visibleHint == nil, "initially recording generation replayed")
        let stateOwner = VoiceUsageHintPresentation()
        stateOwner.setRecording(true)
        await stateOwner.announce(hint(), debounce: 0.01, duration: 0.02, isRecording: false)
        try require(stateOwner.visibleHint == nil, "stored recording state was ignored")
        try require(HintWrites.shown.isEmpty, "initial recording allowed a short-lived publication")
    }
    static func restoreSameGenerationDoesNotReplay() async throws {
        let owner = VoiceUsageHintPresentation()
        let task = launch(owner, hint())
        try await visible(owner)
        owner.refresh(nil)
        owner.refresh(hint(1, "restored content"))
        await owner.announce(hint(1, "restored content"), debounce: 0.01, duration: 0.02, isRecording: false)
        await task.value
        try require(owner.visibleHint == nil, "restoring same generation replayed announcement")
        try require(HintWrites.shown == [hint()], "restored generation briefly replayed")
    }
    static func stagedChangeBeatsTaskCapture() async throws {
        let owner = VoiceUsageHintPresentation()
        owner.refresh(hint(1, "onChange newer snapshot"))
        let task = launch(owner, hint(1, "task captured old snapshot"))
        try await visible(owner)
        try require(owner.visibleHint == hint(1, "onChange newer snapshot"), "announce discarded content staged by onChange")
        await task.value
    }
    static func newGenerationIsIndependent() async throws {
        let owner = VoiceUsageHintPresentation()
        let first = launch(owner, hint(1), debounce: 0.01, duration: 0.02)
        await first.value
        owner.refresh(hint(1, "late expired update"))
        try require(owner.visibleHint == nil, "refresh revived expired generation")
        let second = launch(owner, hint(2, "independent generation"))
        try await visible(owner)
        try require(owner.visibleHint == hint(2, "independent generation"), "new generation inherited consumed state")
        await second.value
    }
    static func nilAnnounceClearsWindow() async throws {
        let owner = VoiceUsageHintPresentation()
        let task = launch(owner, hint())
        try await visible(owner)
        await owner.announce(nil, debounce: 0.01, duration: 0.02, isRecording: false)
        try require(owner.visibleHint == nil, "nil task input did not clear visible window")
        await task.value
    }
    static func activeCancellationClearsWindow() async throws {
        let owner = VoiceUsageHintPresentation()
        let task = launch(owner, hint())
        try await visible(owner)
        task.cancel()
        await task.value
        try require(owner.visibleHint == nil, "active canceled task did not clean its own window")
        owner.refresh(hint(1, "late after cancellation"))
        try require(owner.visibleHint == nil, "late refresh revived canceled window")
    }
    static func stagedNewGenerationSurvivesOldCleanup() async throws {
        let owner = VoiceUsageHintPresentation()
        let old = launch(owner, hint(1), debounce: 0.01, duration: 0.30)
        try await visible(owner)
        // SwiftUI's new task can have captured generation 2 before onChange
        // stages fresher generation-2 content and the old cancellation runs.
        let captured = hint(2, "new generation captured old balance")
        let latest = hint(2, "new generation latest balance")
        owner.refresh(latest)
        old.cancel()
        await old.value
        let newer = launch(owner, captured)
        try await visible(owner)
        try require(owner.visibleHint == latest, "old task cleanup erased staged newer-generation content")
        await newer.value
    }
    static func stagedNewGenerationSurvivesOldExpiry() async throws {
        let owner = VoiceUsageHintPresentation()
        let old = launch(owner, hint(1), debounce: 0.01, duration: 0.12)
        try await visible(owner)
        let captured = hint(2, "captured before final refresh")
        let latest = hint(2, "staged before old expiry")
        owner.refresh(latest)
        await old.value
        let newer = launch(owner, captured)
        try await visible(owner)
        try require(owner.visibleHint == latest, "old expiry erased staged next-generation content")
        await newer.value
    }
    static func main() async {
        await run("latest same-generation content during debounce", latestDuringDebounce)
        await run("visible refresh does not extend window", visibleRefreshDoesNotExtend)
        await run("consumed updates never revive", consumedRefreshNeverRevives)
        await run("nil clears pending", nilClearsPending)
        await run("nil clears visible", nilClearsVisible)
        await run("old cancellation/defer cannot clear new", canceledOldTaskCannotClearNew)
        await run("old expiry/defer cannot clear new", expiredOldTaskCannotClearNew)
        await run("recording consumes pending", recordingConsumesPending)
        await run("recording consumes visible", recordingConsumesVisible)
        await run("recording at start refuses show", recordingAtStartRefusesShow)
        await run("restore same generation does not replay", restoreSameGenerationDoesNotReplay)
        await run("onChange before announce keeps latest", stagedChangeBeatsTaskCapture)
        await run("new generation owns independent window", newGenerationIsIndependent)
        await run("nil announce clears active window", nilAnnounceClearsWindow)
        await run("active cancellation cleans own window", activeCancellationClearsWindow)
        await run("staged new generation survives old cleanup", stagedNewGenerationSurvivesOldCleanup)
        await run("staged new generation survives old expiry", stagedNewGenerationSurvivesOldExpiry)
        report("SUMMARY runtime: \(passed) PASS, \(failed) FAIL")
        if failed != 0 { fatalError("Voice hint window regression failed") }
    }
}
