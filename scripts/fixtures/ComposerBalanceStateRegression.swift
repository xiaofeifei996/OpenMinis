// Generated harness template for test_composer_balance_state.py.
// State methods, stored properties, pool helpers, fittedHint and models below
// are injected verbatim from production. Only fittedPage (text measurement /
// attributed styling), UIKit, logging, localization, token formatting, Timer
// and RunLoop are faked. No balance/provider/store/network is contacted.
// Real DispatchQueue.main debounce = 0.4s; no method or timing substitution.
import Foundation

func AppLocalized(_ text: String) -> String { text }
enum TokenCountFormatter {
    static func short(_ count: Int) -> String { String(count) }
}
struct FixtureLogger { func info(_ message: String) {} }
let hintLog = FixtureLogger()

/*@@MODELS@@*/

// UIKit has a text / attributedText mutual replacement contract. Model it
// explicitly so resetting to the default also clears old attributed figures.
final class UIFont {
    let pointSize: CGFloat
    init(_ size: CGFloat = 17) { pointSize = size }
}
final class UILabel {
    private var value: String? = "Write a message"
    private var attributed: NSAttributedString?
    var font = UIFont()
    var accessibilityLabel: String?
    var text: String? {
        get { value }
        set { value = newValue; attributed = nil }
    }
    var attributedText: NSAttributedString? {
        get { attributed }
        set { attributed = newValue; value = newValue?.string }
    }
}
// Only width is observed by the extracted coordinator. Geometry/layout stays
// outside this suite; avoid CoreGraphics overlay initializer requirements.
struct FixtureTextBounds {
    struct Size { var width: CGFloat = 320 }
    var size = Size()
    var width: CGFloat { size.width }
}
final class UITextView {
    var text = ""
    var font: UIFont? = UIFont()
    var bounds = FixtureTextBounds()
    var window: NSObject? = NSObject()
    var isFirstResponder = false
    let label = UILabel()
    func viewWithTag(_ tag: Int) -> AnyObject? { tag == 999 ? label : nil }
}
@MainActor enum UIAccessibility {
    static var isVoiceOverRunning = false
    static var isReduceMotionEnabled = false
}
@MainActor enum UIView {
    struct Options: OptionSet {
        let rawValue: Int
        static let transitionCrossDissolve = Options(rawValue: 1)
    }
    static var transitions = 0
    static func transition(with label: UILabel, duration: TimeInterval,
                           options: Options, animations: () -> Void) {
        transitions += 1
        animations()
    }
}

// Deterministic Timer/RunLoop API boundary: callbacks are production closures,
// never a hand-written state model. Tests fire them explicitly; no 5s wait.
@MainActor final class Timer {
    let timeInterval: TimeInterval
    let repeats: Bool
    private(set) var isValid = true
    private let callback: @MainActor (Timer) -> Void
    init(timeInterval: TimeInterval, repeats: Bool,
         block: @escaping @MainActor (Timer) -> Void) {
        self.timeInterval = timeInterval
        self.repeats = repeats
        callback = block
    }
    func invalidate() { isValid = false }
    func fire() { if isValid { callback(self) } }
}
@MainActor final class RunLoop {
    enum Mode { case common }
    static let main = RunLoop()
    func add(_ timer: Timer, forMode mode: Mode) {}
}
struct FixtureParent {
    var placeholder = "Write a message"
    var placeholderRotation = ["Ask anything", "Try a tool"]
    var placeholderRotatesOnFirstFocus = false
    var contextUsageHint: ContextUsageHint?
}
struct Snapshot {
    let generation: Int
    let pending: Bool
    let unconsumed: Bool
    let applied: Bool
    let onLabel: Bool
    let protectedFocus: Bool
    let page: Int
    let turns: Int
    let rounds: Int
    let finished: Bool
    let timer: Bool
    let interval: TimeInterval?
    let repeating: Bool
}

@MainActor final class Coordinator {
    var parent = FixtureParent()
    /*@@FIELDS@@*/

    /*@@METHODS@@*/

    // Measurement/styling is not under test. fittedHint itself is production:
    // it tracks width/font and selects the real page(of:at:) helper.
    private func fittedPage(_ page: ContextUsageHint.Page, in textView: UITextView,
                            fallbackFont: UIFont) -> NSAttributedString {
        NSAttributedString(string: page.text)
    }

    // Fixture-only entry points can access production private members. None
    // implement transitions or duplicate the production state machine.
    var fixtureState: Snapshot {
        Snapshot(generation: contextHintGeneration, pending: contextHintDebounce != nil,
                 unconsumed: hasUnconsumedTransientHint, applied: transientHintApplied,
                 onLabel: isTransientHintOnLabel, protectedFocus: hasProtectedFirstFocus,
                 page: transientPageIndex, turns: hintPageTurns, rounds: hintCompletedRounds,
                 finished: hintCarouselFinished, timer: hintPageTimer?.isValid == true,
                 interval: hintPageTimer?.timeInterval, repeating: hintPageTimer?.repeats == true)
    }
    func fixtureTick() { hintPageTimer?.fire() }
    func fixtureShow(_ hint: ContextUsageHint, in view: UITextView) {
        showTransientHint(hint, in: view)
    }
    func fixtureCleanup() {
        contextHintDebounce?.cancel()
        contextHintDebounce = nil
        stopHintCarousel()
    }
}

@MainActor final class Rig {
    let coordinator = Coordinator()
    let view = UITextView()
    var state: Snapshot { coordinator.fixtureState }
    var text: String { view.label.text ?? "<nil>" }
    func sync(_ hint: ContextUsageHint?) {
        coordinator.parent.contextUsageHint = hint
        coordinator.syncContextUsageHint(in: view)
    }
    func refresh() { coordinator.refreshPlaceholderText(in: view) }
    func tick() { coordinator.fixtureTick() }
    func focus() { coordinator.rotatePlaceholderOnFocus(view) }
    func consume(_ text: String = "x") {
        view.text = text
        coordinator.consumeTransientHintIfNeeded(in: view)
    }
    func clear() { view.text = ""; refresh() }
    func cleanup() { coordinator.fixtureCleanup() }
}

@MainActor enum Suite {
    static var assertions = 0
    static var failures = 0
    static var cases = 0
    static func expect(_ condition: Bool, _ label: String, line: Int = #line) {
        assertions += 1
        if !condition {
            failures += 1
            print("FAIL runtime line \(line): \(label)")
        }
    }
    static func hint(_ generation: Int = 1, used: Int = 60, quota: String? = "Balance 30") -> ContextUsageHint {
        ContextUsageHint.make(usage: ContextUsage(usedTokens: used, windowTokens: 100),
                              generation: generation,
                              quota: quota.map { .init(text: $0, highlight: $0, tier: .warning) })
    }
    static func settle() async {
        // Yield the MainActor so the *real* main-queue 0.4s work can execute.
        // 550ms gives scheduler headroom; no mocked consume/show path.
        try? await Task.sleep(nanoseconds: 550_000_000)
    }
    static func run(_ label: String, _ test: @MainActor () async -> Void) async {
        cases += 1
        UIAccessibility.isVoiceOverRunning = false
        UIAccessibility.isReduceMotionEnabled = false
        UIView.transitions = 0
        let before = failures
        await test()
        print("\(failures == before ? "PASS" : "FAIL") runtime case: \(label)")
    }

    static func normalRounds() async {
        let r = Rig(); defer { r.cleanup() }
        let h = hint()
        r.sync(h)
        expect(r.state.pending && r.state.unconsumed && !r.state.applied, "ownership claimed during debounce")
        r.refresh()
        expect(r.text == "Write a message", "refresh does not preempt debounce")
        await settle()
        expect(r.state.applied && !r.state.pending && r.state.timer, "debounce applied and carousel started")
        expect(r.state.interval == 5 && r.state.repeating, "production timer configured 5s repeating")
        for turn in 1...6 {
            r.tick()
            expect(r.state.turns == turn, "turn counter \(turn)")
            expect(r.state.rounds == turn / 2, "only complete cycles count \(turn)")
            expect(r.text == h.pages[turn % 2].text, "real turn selects alternating page \(turn)")
        }
        expect(r.state.finished && !r.state.timer && r.state.page == 0, "three rounds settle permanently on context")
        r.tick(); r.refresh()
        expect(r.state.turns == 6 && !r.state.timer, "timer stopped; refresh cannot restart")
        expect(r.view.label.accessibilityLabel == h.text, "full accessible sentence survives page turns")
    }

    static func sameGeneration() async {
        let r = Rig(); defer { r.cleanup() }
        r.sync(hint()); await settle()
        r.focus()
        for _ in 0..<3 { r.tick() }
        let before = r.state
        let updated = hint(used: 75, quota: "Balance 21")
        r.sync(updated)
        expect(r.text == updated.pages[1].text, "same generation updates currently visible quota immediately")
        expect(r.state.turns == before.turns && r.state.rounds == before.rounds && r.state.page == 1,
               "same generation preserves turns, rounds, index")
        expect(r.state.protectedFocus && !r.state.pending, "same generation preserves focus budget, no debounce")
        expect(r.view.label.accessibilityLabel == updated.text, "same generation updates full a11y label")
        for _ in 0..<3 { r.tick() }
        expect(r.state.finished && r.state.turns == 6 && r.state.rounds == 3, "content update buys no extra rounds")
    }

    static func lateQuota() async {
        let r = Rig(); defer { r.cleanup() }
        r.sync(hint(quota: nil)); await settle()
        expect(!r.state.timer && r.state.applied, "one-page context has no carousel")
        r.focus()
        let h = hint(quota: "Balance late")
        r.sync(h)
        expect(r.state.timer && !r.state.pending && r.state.protectedFocus, "late quota starts active unfinished generation without reset")
        r.tick()
        expect(r.text == h.pages[1].text && r.state.turns == 1, "late quota participates in production turn")
    }

    static func removeQuota() async {
        let r = Rig(); defer { r.cleanup() }
        r.sync(hint()); await settle()
        for _ in 0..<3 { r.tick() }
        let context = hint(used: 72, quota: nil)
        r.sync(context)
        expect(r.state.page == 0 && !r.state.timer && r.text == context.pages[0].text,
               "removing on-screen quota safely restores context")
        expect(r.state.rounds == 1 && r.state.turns == 3, "removal does not reset budget")
        r.refresh()
        r.sync(hint(used: 72, quota: "Balance restored"))
        for _ in 0..<4 { r.tick() }
        expect(r.state.finished && r.state.rounds == 3 && r.state.turns == 7,
               "re-added page uses remaining actual cycles, not page-count product")
    }

    static func finishedRefresh() async {
        let r = Rig(); defer { r.cleanup() }
        r.sync(hint()); await settle()
        for _ in 0..<6 { r.tick() }
        let update = hint(used: 85, quota: "Balance updated")
        r.sync(update); r.refresh()
        expect(r.state.finished && !r.state.timer && r.state.rounds == 3 && r.state.turns == 6,
               "finished same-generation refresh never restarts carousel")
        expect(r.text == update.pages[0].text, "finished context content still updates")
        r.sync(hint(used: 85, quota: nil))
        r.sync(hint(used: 85, quota: "Balance returned")); r.refresh()
        expect(r.state.finished && !r.state.timer && r.state.turns == 6, "finished removal/re-add cannot restart")
    }

    static func consumedRefresh() async {
        let r = Rig(); defer { r.cleanup() }
        r.sync(hint()); await settle()
        r.tick(); r.consume(); r.clear()
        r.sync(hint(used: 80, quota: "Balance newer")); r.refresh()
        await settle()
        expect(!r.state.unconsumed && !r.state.onLabel && !r.state.timer && !r.state.pending,
               "consumed generation cannot revive on quota refresh")
        expect(r.text == "Write a message" && r.view.label.accessibilityLabel == nil,
               "consumed then cleared restores ordinary default, not old usage")
    }

    static func inputDuringDebounce() async {
        let r = Rig(); defer { r.cleanup() }
        r.sync(hint())
        expect(r.state.pending, "debounce queued")
        r.consume()
        expect(!r.state.pending, "consume immediately cancels AND clears pending work")
        r.clear()
        r.sync(hint(used: 81)); r.refresh()
        await settle()
        expect(r.text == "Write a message" && !r.state.applied && !r.state.timer,
               "type + clear within 0.4s cannot let canceled work resurrect usage")
        expect(!r.state.unconsumed && r.state.generation == 1, "consumed handled generation remains handled")
    }

    static func pendingLatest() async {
        let r = Rig(); defer { r.cleanup() }
        r.sync(hint(quota: nil)); r.focus()
        let latest = hint(used: 76, quota: "Balance newest pending")
        r.sync(latest); r.refresh()
        expect(r.state.pending && !r.state.applied && r.state.protectedFocus,
               "pending same generation retains pending work and first-focus budget")
        expect(r.text == "Write a message", "pending snapshot is not shown early")
        await settle()
        expect(r.text == latest.pages[0].text && r.view.label.accessibilityLabel == latest.text,
               "work reads latest self.transientHint, not captured old hint")
        expect(r.state.timer && r.state.turns == 0, "latest quota starts carousel with no prior turns")
        r.tick()
        expect(r.text == latest.pages[1].text, "latest quota page rendered")
    }

    static func newGeneration() async {
        let r = Rig(); defer { r.cleanup() }
        let old = hint()
        let new = hint(2, used: 90, quota: "Balance generation 2")
        r.sync(old); r.focus(); r.sync(new)
        r.coordinator.fixtureShow(old, in: r.view)
        expect(!r.state.applied && r.state.generation == 2 && !r.state.protectedFocus,
               "new generation rejects stale direct show and resets focus budget")
        await settle()
        expect(r.text == new.pages[0].text && r.view.label.accessibilityLabel == new.text,
               "only newest pending generation appears")
        for _ in 0..<6 { r.tick() }
        r.sync(hint(3, used: 95))
        expect(!r.state.finished && r.state.rounds == 0 && r.state.turns == 0 && r.state.pending,
               "genuinely new generation replenishes exactly three rounds")
        await settle()
        expect(r.state.timer && r.state.generation == 3, "new generation starts after previous finished")
    }

    static func nilPending() async {
        let r = Rig(); defer { r.cleanup() }
        let h = hint()
        r.sync(h); r.sync(nil)
        expect(!r.state.pending && !r.state.unconsumed && !r.state.timer, "nil cancels pending ownership and timer")
        r.coordinator.fixtureShow(h, in: r.view)
        await settle()
        r.sync(h); r.refresh()
        expect(r.state.generation == 1 && !r.state.pending && !r.state.unconsumed,
               "nil preserves handled generation; restoring same value cannot replay")
        expect(r.text == "Write a message" && r.view.label.accessibilityLabel == nil,
               "nil invalidation prevents old pending or direct show from painting")
    }

    static func nilVisible() async {
        let r = Rig(); defer { r.cleanup() }
        r.sync(hint()); await settle(); r.tick(); r.sync(nil)
        expect(r.text == "Write a message" && !r.state.onLabel && !r.state.timer && r.state.page == 0,
               "nil clears visible quota, timer and index")
        expect(r.view.label.attributedText == nil && r.view.label.accessibilityLabel == nil,
               "nil restores plain placeholder and clears a11y label")
        r.sync(hint(2)); await settle()
        expect(r.state.applied && r.state.timer, "new generation is allowed after nil invalidation")
    }

    static func focusBudget() async {
        let r = Rig(); defer { r.cleanup() }
        r.sync(hint()); r.focus()
        expect(r.state.protectedFocus && r.state.unconsumed, "first focus during debounce is protected")
        r.sync(hint(used: 75)); r.focus()
        expect(!r.state.pending && !r.state.unconsumed && !r.state.onLabel,
               "same-gen update cannot grant extra first focus; second focus retires and cancels")
        let after = r.text
        await settle(); r.refresh()
        expect(r.text == after && !r.state.applied && !r.state.timer,
               "second focus rotation persists; canceled work does not repaint")
    }

    static func visibleFocusBudget() async {
        let r = Rig(); defer { r.cleanup() }
        let h = hint()
        r.sync(h); await settle()
        r.focus()
        expect(r.text == h.pages[0].text && r.state.protectedFocus && r.state.timer,
               "first focus after visible show keeps context line")
        r.focus()
        expect(!r.state.unconsumed && !r.state.applied && !r.state.timer,
               "second visible focus retires transient and resumes ordinary pool")
        let after = r.text
        r.refresh()
        expect(r.text == after, "refresh preserves chosen pool entry")
    }

    static func voiceOver() async {
        let r = Rig(); defer { r.cleanup() }
        UIAccessibility.isVoiceOverRunning = true
        let h = hint()
        r.sync(h); await settle()
        expect(r.state.applied && !r.state.timer && r.text == h.pages[0].text,
               "VoiceOver shows static context and never starts carousel")
        expect(r.view.label.accessibilityLabel == h.text, "VoiceOver hears context AND quota")
        r.focus()
        expect(r.state.protectedFocus && r.state.unconsumed, "VoiceOver first focus still protected")
        r.focus()
        expect(!r.state.unconsumed && !r.state.timer && r.text == "Write a message",
               "VoiceOver second focus retires stale figure before rotation opt-out")
        expect(r.view.label.accessibilityLabel == nil, "VoiceOver retirement clears full-line a11y text")
    }

    static func reduceMotion() async {
        let r = Rig(); defer { r.cleanup() }
        UIAccessibility.isReduceMotionEnabled = true
        r.sync(hint()); await settle(); r.tick()
        expect(UIView.transitions == 0 && r.state.page == 1, "Reduce Motion bypasses show AND page crossfade")
        let updated = hint(used: 87, quota: "Balance accessible update")
        r.sync(updated); r.refresh()
        expect(r.view.label.accessibilityLabel == updated.text && r.text == updated.pages[1].text,
               "updated full a11y text is independent of visual quota page")
        UIAccessibility.isReduceMotionEnabled = false
        r.tick()
        expect(UIView.transitions == 1 && r.state.page == 0, "ordinary page turn uses transition")
        r.consume(); r.clear()
        expect(r.view.label.accessibilityLabel == nil, "input clears a11y line under both motion modes")
    }

    static func offscreenAndVoiceOverResume() async {
        let r = Rig(); defer { r.cleanup() }
        r.sync(hint()); await settle(); r.tick()
        r.view.window = nil; r.tick()
        expect(!r.state.timer && r.state.turns == 1, "offscreen callback stops without spending a turn")
        r.view.window = NSObject(); r.refresh()
        expect(r.state.timer && r.state.turns == 1, "onscreen refresh resumes remaining budget")
        UIAccessibility.isVoiceOverRunning = true; r.tick()
        expect(!r.state.timer && r.state.turns == 1, "VoiceOver enabled mid-cycle stops without a turn")
        UIAccessibility.isVoiceOverRunning = false; r.refresh()
        for _ in 0..<5 { r.tick() }
        expect(r.state.finished && r.state.rounds == 3 && r.state.turns == 6,
               "pause/resume cannot reset completed-round budget")
    }

    static func snapshotGuard() async {
        let r = Rig(); defer { r.cleanup() }
        let old = hint()
        let latest = hint(used: 79, quota: "Balance guarded")
        r.sync(old); r.sync(latest)
        r.coordinator.fixtureShow(old, in: r.view)
        expect(!r.state.applied && r.text == "Write a message", "show rejects stale same-generation snapshot")
        await settle()
        expect(r.text == latest.pages[0].text, "latest owned snapshot is shown")
        r.consume(); r.clear()
        r.coordinator.fixtureShow(latest, in: r.view)
        expect(!r.state.onLabel && r.text == "Write a message", "show rejects snapshot after ownership consumed")
    }

    static func emptyPagesAndRefit() async {
        let r = Rig(); defer { r.cleanup() }
        let h = ContextUsageHint(generation: 1, text: "Legacy whole context", highlights: [], tier: .normal)
        r.sync(h); await settle()
        expect(r.text == h.text && !r.state.timer, "production page(of:) handles empty pages as whole line")
        r.view.bounds.size.width = 200
        r.view.font = UIFont(22)
        r.view.label.text = "clobbered by updateUIView"
        r.refresh()
        expect(r.text == h.text && r.view.label.accessibilityLabel == h.text,
               "refresh reasserts owned line across width/font changes")
    }

    static func pendingRemovalOverOldLabel() async {
        let r = Rig(); defer { r.cleanup() }
        r.sync(hint()); await settle(); r.tick()
        expect(r.text == "Balance 30", "older generation quota is on label")
        r.sync(hint(2, used: 73, quota: "Balance pending"))
        let latest = hint(2, used: 74, quota: nil)
        r.sync(latest)
        expect(r.state.pending && !r.state.applied && !r.state.onLabel,
               "same-generation removal during new debounce clears old label ownership")
        expect(r.text == "Write a message" && r.view.label.accessibilityLabel == nil,
               "old quota cannot linger after pending content invalidation")
        await settle()
        expect(r.text == latest.pages[0].text && !r.state.timer,
               "pending latest context replaces old quota without carousel")
    }

    static func all() async {
        await run("5s interval, three complete cycles, terminal stop", normalRounds)
        await run("same-generation values preserve counters and first focus", sameGeneration)
        await run("same-generation late quota page", lateQuota)
        await run("quota removal while on quota and cycle accounting", removeQuota)
        await run("finished same-generation refresh cannot restart", finishedRefresh)
        await run("consumed same-generation refresh cannot revive", consumedRefresh)
        await run("type and clear inside real 0.4s debounce", inputDuringDebounce)
        await run("pending same-generation work applies latest snapshot", pendingLatest)
        await run("new generation supersedes old and renews budget", newGeneration)
        await run("nil invalidates pending but keeps handled generation", nilPending)
        await run("nil invalidates visible quota; next generation allowed", nilVisible)
        await run("first/second focus inside debounce", focusBudget)
        await run("first/second focus after display", visibleFocusBudget)
        await run("VoiceOver pins pages and preserves retirement behavior", voiceOver)
        await run("Reduce Motion and full accessibility label", reduceMotion)
        await run("offscreen/VoiceOver pause-resume remaining budget", offscreenAndVoiceOverResume)
        await run("show rejects stale or consumed snapshots", snapshotGuard)
        await run("empty-page fallback and width/font reassertion", emptyPagesAndRefit)
        await run("pending quota removal clears older generation's visible quota", pendingRemovalOverOldLabel)
        print("SUMMARY runtime: \(cases) cases, \(assertions) assertions, \(failures) failures")
    }
}

@main struct ComposerBalanceStateRegression {
    @MainActor static func main() async {
        await Suite.all()
        if Suite.failures != 0 { exit(1) }
    }
}
