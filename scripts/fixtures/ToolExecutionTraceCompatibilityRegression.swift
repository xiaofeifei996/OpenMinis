// Offline harness, NOT production code. Tokens below receive byte-extracted source.
// Only the extracted availability expression is replaced by a fixture Bool.
// Real structured TaskGroup children run that closure; no detached task/global trace.
// Signals (not sleeps) establish cancellation and concurrent-await ordering.
import Foundation

enum ToolExecutionTrace {
/*@@TASKLOCAL@@*/
}

struct ToolUse: Sendable { let id: String; let name: String }
enum ResultPart: Sendable, Equatable {
    case toolResult(id: String, name: String, content: String, isError: Bool)
}
struct ToolExecOutcome: Sendable, Equatable {
    let toolId: String
    let toolName: String
    let resultPart: ResultPart
    let snapshotEntry: String?
    let snapshotItem: String?
    let cancelled: Bool
}
struct BatchBudget: Sendable { let token: String }

actor Signal {
    private var opened = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func wait() async {
        if opened { return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func open() {
        opened = true
        let pending = waiters
        waiters.removeAll()
        for waiter in pending { waiter.resume() }
    }
}
struct Observation: Sendable {
    let id: String
    let beforeID: UUID?
    let afterID: UUID?
    let beforeCancelled: Bool
    let afterCancelled: Bool
    let msgIdx: Int
    let tools: [String]
    let budget: String
}
actor Probe {
    private var observations: [Observation] = []
    func record(_ item: Observation) { observations.append(item) }
    func all() -> [Observation] { observations }
}

typealias Operation = @Sendable () async -> (Int, ToolExecOutcome)
final class FixtureVM: @unchecked Sendable {
    // Immutable references; all shared mutable state is actor-owned.
    let probe: Probe
    let entered: Signal
    let release: Signal
    init(probe: Probe, entered: Signal, release: Signal) {
        self.probe = probe; self.entered = entered; self.release = release
    }
    func executeSingleToolUse(tu: ToolUse, msgIdx: Int, tools: [String],
                              batchBudget: BatchBudget) async -> ToolExecOutcome {
        let beforeID = ToolExecutionTrace.toolID
        let beforeCancelled = Task.isCancelled
        await entered.open()
        await release.wait()
        let afterID = ToolExecutionTrace.toolID
        let afterCancelled = Task.isCancelled
        await probe.record(Observation(id: tu.id, beforeID: beforeID, afterID: afterID,
            beforeCancelled: beforeCancelled, afterCancelled: afterCancelled,
            msgIdx: msgIdx, tools: tools, budget: batchBudget.token))
        return expectedOutcome(tu, cancelled: afterCancelled)
    }
    func makeOperation(idx: Int, tu: ToolUse, msgIdx: Int, toolsSnapshot: [String],
                       imageBudgetActor: BatchBudget, toolTraceID: UUID,
                       fixtureModernAvailability: Bool) -> Operation {
        // The complete original weak-self dispatch closure is injected here.
        // Production's group.addTask wrapper is checked statically, not simulated.
        return /*@@DISPATCH_CLOSURE@@*/
    }
}

func expectedOutcome(_ tu: ToolUse, cancelled: Bool) -> ToolExecOutcome {
    ToolExecOutcome(toolId: tu.id, toolName: tu.name,
        resultPart: .toolResult(id: tu.id, name: tu.name,
            content: "result:" + tu.id, isError: false),
        snapshotEntry: "snapshot:" + tu.id, snapshotItem: "item:" + tu.id,
        cancelled: cancelled)
}
struct RunResult: Sendable {
    let pair: (Int, ToolExecOutcome)
    let before: UUID?
    let after: UUID?
    let parentScopeRestored: Bool
}
func structuredRun(_ operation: @escaping Operation) async -> RunResult {
    let parentBefore = ToolExecutionTrace.toolID
    let child = await withTaskGroup(of: RunResult.self) { group in
        group.addTask {
            // Observe the *same child's* enclosing scope, immediately around
            // the extracted closure's withValue, not just its parent's scope.
            let before = ToolExecutionTrace.toolID
            let pair = await operation()
            return RunResult(pair: pair, before: before, after: ToolExecutionTrace.toolID,
                parentScopeRestored: true)
        }
        return await group.next()!
    }
    return RunResult(pair: child.pair, before: child.before, after: child.after,
        parentScopeRestored: parentBefore == ToolExecutionTrace.toolID)
}
struct Failure: Error { let message: String }
func require(_ condition: Bool, _ message: String) throws {
    if !condition { throw Failure(message: message) }
}
func operation(_ vm: FixtureVM, _ id: String, _ trace: UUID, _ modern: Bool,
               index: Int = 7) -> Operation {
    vm.makeOperation(idx: index, tu: ToolUse(id: id, name: "fixture-tool"),
        msgIdx: 31, toolsSnapshot: ["tool-snapshot"],
        imageBudgetActor: BatchBudget(token: "budget-snapshot"),
        toolTraceID: trace, fixtureModernAvailability: modern)
}
func validate(_ observations: [Observation], id: String, trace: UUID?,
              beforeCancelled: Bool, afterCancelled: Bool) throws {
    let items = observations.filter { $0.id == id }
    try require(items.count == 1, "handler must execute exactly once for \(id)")
    let item = items[0]
    try require(item.beforeID == trace && item.afterID == trace,
        "TaskLocal before/after await must match expected inherited or bound scope")
    try require(item.beforeCancelled == beforeCancelled && item.afterCancelled == afterCancelled,
        "structured child must inherit cancellation before/after await")
    try require(item.msgIdx == 31 && item.tools == ["tool-snapshot"] && item.budget == "budget-snapshot",
        "handler must receive unchanged snapshot/budget arguments")
}

func normalCase(_ modern: Bool, nested: Bool) async throws {
    let probe = Probe(), entered = Signal(), release = Signal()
    let vm = FixtureVM(probe: probe, entered: entered, release: release)
    let trace = UUID(), parent = nested ? UUID() : nil
    let op = operation(vm, "normal", trace, modern)
    await release.open()
    let outside = ToolExecutionTrace.toolID
    let result = await ToolExecutionTrace.$toolID.withValue(parent) {
        await structuredRun(op)
    }
    try require(result.pair.0 == 7 && result.pair.1 == expectedOutcome(
        ToolUse(id: "normal", name: "fixture-tool"), cancelled: false), "index/outcome mismatch")
    try require(result.before == parent && result.after == parent && result.parentScopeRestored && ToolExecutionTrace.toolID == outside,
        "binding must restore enclosing scope after group and after outer scope")
    try validate(await probe.all(), id: "normal", trace: modern ? trace : parent,
        beforeCancelled: false, afterCancelled: false)
    // Keep the weakly captured owner alive across the child's execution.
    withExtendedLifetime(vm) {}
}

func cancelledCase(_ modern: Bool, beforeDispatch: Bool) async throws {
    let probe = Probe(), entered = Signal(), release = Signal(), start = Signal()
    let vm = FixtureVM(probe: probe, entered: entered, release: release)
    let trace = UUID(), parent = UUID()
    let op = operation(vm, "cancel", trace, modern)
    let task = Task {
        await start.wait()
        return await ToolExecutionTrace.$toolID.withValue(parent) { await structuredRun(op) }
    }
    if beforeDispatch {
        // Parent is cancelled before group creation/addTask and handler invocation.
        task.cancel()
        await release.open()
        await start.open()
    } else {
        await start.open()
        // Handler has taken its before snapshot and is inside the await region.
        await entered.wait()
        task.cancel()
        await release.open()
    }
    let result = await task.value
    try require(result.pair.0 == 7 && result.pair.1 == expectedOutcome(
        ToolUse(id: "cancel", name: "fixture-tool"), cancelled: true), "cancelled outcome/index mismatch")
    try require(result.before == parent && result.after == parent && result.parentScopeRestored, "cancelled scope must restore")
    try validate(await probe.all(), id: "cancel", trace: modern ? trace : parent,
        beforeCancelled: beforeDispatch, afterCancelled: true)
    withExtendedLifetime(vm) {}
}

func concurrentCase(_ modern: Bool) async throws {
    let probe = Probe(), firstEntered = Signal(), secondEntered = Signal(), release = Signal()
    let first = FixtureVM(probe: probe, entered: firstEntered, release: release)
    let second = FixtureVM(probe: probe, entered: secondEntered, release: release)
    let trace1 = UUID(), trace2 = UUID(), parent = UUID()
    let op1 = operation(first, "first", trace1, modern, index: 4)
    let op2 = operation(second, "second", trace2, modern, index: 9)
    let task = Task {
        await ToolExecutionTrace.$toolID.withValue(parent) {
            await withTaskGroup(of: (Int, ToolExecOutcome).self) { group in
                group.addTask(operation: op1)
                group.addTask(operation: op2)
                var results: [Int: ToolExecOutcome] = [:]
                for await pair in group { results[pair.0] = pair.1 }
                return results
            }
        }
    }
    // Both children must be suspended in their handler before either can finish.
    await firstEntered.wait()
    await secondEntered.wait()
    await release.open()
    let results = await task.value
    try require(results.count == 2 && results[4] == expectedOutcome(
        ToolUse(id: "first", name: "fixture-tool"), cancelled: false)
        && results[9] == expectedOutcome(ToolUse(id: "second", name: "fixture-tool"), cancelled: false),
        "concurrent indexed results mismatch")
    let observations = await probe.all()
    try require(observations.count == 2, "concurrent handlers must each execute exactly once")
    try validate(observations, id: "first", trace: modern ? trace1 : parent,
        beforeCancelled: false, afterCancelled: false)
    try validate(observations, id: "second", trace: modern ? trace2 : parent,
        beforeCancelled: false, afterCancelled: false)
    withExtendedLifetime((first, second)) {}
}

func teardownCase(_ modern: Bool) async throws {
    let probe = Probe(), entered = Signal(), release = Signal()
    var owner: FixtureVM? = FixtureVM(probe: probe, entered: entered, release: release)
    weak var weakOwner = owner
    let op = operation(owner!, "teardown", UUID(), modern, index: 12)
    owner = nil
    try require(weakOwner == nil, "dispatch closure must not retain VM before execution")
    // Invoke the exact extracted closure only after owner destruction: deterministic.
    let result = await structuredRun(op)
    let message = "<system-reminder>The session was torn down before this tool could execute.</system-reminder>"
    let expected = ToolExecOutcome(toolId: "teardown", toolName: "fixture-tool",
        resultPart: .toolResult(id: "teardown", name: "fixture-tool", content: message, isError: true),
        snapshotEntry: nil, snapshotItem: nil, cancelled: true)
    try require(result.pair.0 == 12 && result.pair.1 == expected, "weak-self fallback outcome changed")
    let observations = await probe.all()
    try require(observations.isEmpty, "teardown must not invoke handler")
}

@main struct ToolExecutionTraceCompatibilityRegression {
    static func main() async {
        var passed = 0
        for modern in [true, false] {
            let mode = modern ? "modern" : "legacy"
            for name in ["exactly-once-result-and-scope", "nested-inheritance-and-restore",
                         "cancel-before-dispatch", "cancel-during-await",
                         "concurrent-uuid-isolation", "weak-self-teardown"] {
                do {
                    switch name {
                    case "exactly-once-result-and-scope": try await normalCase(modern, nested: false)
                    case "nested-inheritance-and-restore": try await normalCase(modern, nested: true)
                    case "cancel-before-dispatch": try await cancelledCase(modern, beforeDispatch: true)
                    case "cancel-during-await": try await cancelledCase(modern, beforeDispatch: false)
                    case "concurrent-uuid-isolation": try await concurrentCase(modern)
                    default: try await teardownCase(modern)
                    }
                    print("PASS runtime: \(mode)/\(name)")
                    passed += 1
                } catch {
                    print("FAIL runtime: \(mode)/\(name): \(error)")
                    print("SUMMARY runtime: \(passed) PASS, 1 FAIL")
                    exit(1)
                }
            }
        }
        print("SUMMARY runtime: \(passed) PASS, 0 FAIL")
    }
}
