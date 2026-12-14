import Foundation
import _Concurrency

// Production PUMP/RAW/PARSER/DIALECT are inserted byte-for-byte. Doubles only:
// URLSession/AsyncBytes, teardown gate, diagnostics, balance sink, parser helpers
// and Task launcher.
// The launcher runs REAL Swift tasks, records completion AFTER the entire closure
// (including every finish await), and can gate the first producer before startup.
// This is controlled iterator coverage, NOT Darwin URLSession acknowledgement.
enum ProbeError: Error { case read, cancelled }
final class Barrier: @unchecked Sendable {
    private let lock = NSLock()
    private var open = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func wait() async {
        await withCheckedContinuation { continuation in
            lock.lock()
            if open { lock.unlock(); continuation.resume() }
            else { waiters.append(continuation); lock.unlock() }
        }
    }
    func release() {
        lock.lock(); open = true
        let pending = waiters; waiters.removeAll(); lock.unlock()
        for continuation in pending { continuation.resume() }
    }
}
struct WireSnapshot {
    var waits = 0, cancels = 0, invalidations = 0, iteratorExits = 0
    var registered = 0, started = 0, completed = 0
    var pending = false
    var finishes: [UInt64] = []
    var prematureFinishes = 0
}
final class ControlledTransport: @unchecked Sendable {
    private let lock = NSLock()
    private var queued: [String] = []
    private var waiter: CheckedContinuation<Result<String?, Error>, Never>?
    private var terminal: Result<String?, Error>?
    private var state = WireSnapshot()
    let holdFirstProducer: Bool
    let producerGate = Barrier()
    init(holdFirstProducer: Bool = false) { self.holdFirstProducer = holdFirstProducer }
    func next() async throws -> String? {
        let result: Result<String?, Error> = await withCheckedContinuation { continuation in
            lock.lock(); state.waits += 1
            if !queued.isEmpty {
                let value = queued.removeFirst(); lock.unlock()
                continuation.resume(returning: .success(value))
            } else if let terminal {
                lock.unlock(); continuation.resume(returning: terminal)
            } else {
                precondition(waiter == nil)
                waiter = continuation; lock.unlock()
            }
        }
        switch result {
        case .success(let line):
            if line == nil { acknowledge() }
            return line
        case .failure(let error): acknowledge(); throw error
        }
    }
    private func acknowledge() { lock.lock(); state.iteratorExits += 1; lock.unlock() }
    func send(_ line: String) {
        lock.lock(); precondition(terminal == nil)
        let pending = waiter; waiter = nil
        if pending == nil { queued.append(line) }
        lock.unlock(); pending?.resume(returning: .success(line))
    }
    func end(_ error: Error? = nil) {
        lock.lock(); precondition(terminal == nil)
        let result: Result<String?, Error> = error.map { .failure($0) } ?? .success(nil)
        terminal = result
        let pending = waiter; waiter = nil
        lock.unlock(); pending?.resume(returning: result)
    }
    // Requests never release next(); only end() supplies nil/error acknowledgement.
    func cancel() { lock.lock(); state.cancels += 1; lock.unlock() }
    func invalidate() { lock.lock(); state.invalidations += 1; lock.unlock() }
    func finish(_ id: UInt64) {
        lock.lock(); state.finishes.append(id)
        if state.iteratorExits == 0 { state.prematureFinishes += 1 }
        lock.unlock()
    }
    func registerProducer() -> Int {
        lock.lock(); defer { lock.unlock() }; state.registered += 1; return state.registered
    }
    func producerStarted() { lock.lock(); state.started += 1; lock.unlock() }
    func producerCompleted() { lock.lock(); state.completed += 1; lock.unlock() }
    var snapshot: WireSnapshot {
        lock.lock(); defer { lock.unlock() }
        var copy = state; copy.pending = waiter != nil && terminal == nil; return copy
    }
}
enum ProducerContext { @TaskLocal static var wire: ControlledTransport? }
struct Task<Success: Sendable, Failure: Error>: Sendable {
    private let underlying: _Concurrency.Task<Success, Failure>
    init(operation: @escaping @Sendable () async -> Success) where Failure == Never {
        let wire = ProducerContext.wire
        let ordinal = wire?.registerProducer()
        underlying = _Concurrency.Task {
            if let wire, ordinal == 1, wire.holdFirstProducer { await wire.producerGate.wait() }
            wire?.producerStarted()
            let result = await operation()
            wire?.producerCompleted() // not the first finish: the whole producer returned
            return result
        }
    }
    func cancel() { underlying.cancel() }
}
final class URLSession: @unchecked Sendable {
    let wire: ControlledTransport
    init(_ wire: ControlledTransport) { self.wire = wire }
    func finishTasksAndInvalidate() { wire.invalidate() }
    struct AsyncBytes: Sendable {
        let task: ControlledTransport
        var lines: ControlledLines { ControlledLines(wire: task) }
    }
}
// The handshake is ready in this double. Execute only the actual gated body;
// neither enqueue nor session invalidation synthesizes cancel or iterator EOF.
struct LLMCancelGate: Sendable {
    static let shared = LLMCancelGate()
    func enqueue(_ source: String, afterHandshakeOf task: ControlledTransport, _ op: @escaping () -> Void) {
        ProducerContext.$wire.withValue(task) { op() }
    }
}
enum NetCancelLog {
    enum Event { case streamCancelled }
    static func note(_ event: Event, site: String) {}
}
struct ProbeTrace: Sendable {
    var streamTrace: ProbeTrace? { self }
    func bytes(_ line: String) {}
    func markFirstLine() {}
}
struct ControlledLines: AsyncSequence, Sendable {
    typealias Element = String
    let wire: ControlledTransport
    struct AsyncIterator: AsyncIteratorProtocol {
        let wire: ControlledTransport
        mutating func next() async throws -> String? { try await wire.next() }
    }
    func makeAsyncIterator() -> AsyncIterator { AsyncIterator(wire: wire) }
}
struct NativeBalanceConsumption: Sendable { let stamp: UInt64; let wire: ControlledTransport }
struct LLMUsage: Sendable {}
enum LLMStreamChunk: Sendable {
    case started, text(String), usage(LLMUsage), finished(stopReason: String?)
}
enum LLMError: Error {
    case providerError(message: String), transientError(message: String)
    case accountRestricted(code: Int, retryAfter: TimeInterval?)
}
final class RaccoonAccountGate {
    static let shared = RaccoonAccountGate()
    static let suspiciousFloor: TimeInterval = 1
    static let restrictedFloor: TimeInterval = 1
    func block(instanceId: String, code: Int, retryAfter: TimeInterval?) {}
    func remaining(instanceId: String) -> TimeInterval? { nil }
}
/*@@DIALECT@@*/

final class Provider: @unchecked Sendable {
    let streamTranslator: Bool?
    var usesChatCompletionsAPI: Bool
    var isRaccoonProvider = false
    var raccoonInstanceId: String? = nil
    init(trae: Bool, responses: Bool = false) {
        streamTranslator = trae ? true : nil; usesChatCompletionsAPI = !responses
    }
    static func raccoonRestrictionCode(from: String) -> Int? { nil }
    func mapError(_ error: Error) -> Error { error }
    func parseChatCompletionsUsage(_ usage: [String: Any]) -> LLMUsage { LLMUsage() }
    func parseResponsesAPIUsage(_ event: [String: Any]) -> LLMUsage? {
        event["usage"] == nil ? nil : LLMUsage()
    }
    func parseResponsesAPITextDelta(_ event: [String: Any]) -> String? { event["delta"] as? String }
    private static func finishNativeBalanceRequest(_ value: NativeBalanceConsumption?) async {
        if let value { value.wire.finish(value.stamp) }
    }
/*@@PUMP@@*/
    func raw(_ wire: ControlledTransport, native: Bool = true) -> AsyncThrowingStream<String, Error> {
        let byteStream = URLSession.AsyncBytes(task: wire)
        let session = URLSession(wire), trace = ProbeTrace()
        let isResponsesAPI = !usesChatCompletionsAPI
        let consumption: NativeBalanceConsumption? = native ? NativeBalanceConsumption(stamp: 41, wire: wire) : nil
        return ProducerContext.$wire.withValue(wire) {
/*@@RAW@@*/
            return lineStream
        }
    }
    func parsed(_ wire: ControlledTransport, native: Bool = true) -> AsyncThrowingStream<LLMStreamChunk, Error> {
        let byteStream = URLSession.AsyncBytes(task: wire)
        let session = URLSession(wire), trace = ProbeTrace()
        let consumption: NativeBalanceConsumption? = native ? NativeBalanceConsumption(stamp: 41, wire: wire) : nil
        return ProducerContext.$wire.withValue(wire) {
/*@@PARSER@@*/
        }
    }
}

enum ErrorIdentity: Equatable {
    case read, cancelled, provider(String), transient(String), other(String)
    init(_ error: Error) {
        if let probe = error as? ProbeError {
            switch probe { case .read: self = .read; case .cancelled: self = .cancelled }
        } else if let llm = error as? LLMError {
            switch llm {
            case .providerError(let message): self = .provider(message)
            case .transientError(let message): self = .transient(message)
            default: self = .other(String(reflecting: error))
            }
        } else { self = .other(String(reflecting: error)) }
    }
}
final class Output: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String] = []
    private var reasons: [String?] = []
    private var done = false
    private var error: ErrorIdentity?
    func append<T>(_ value: T) {
        lock.lock(); defer { lock.unlock() }
        if let chunk = value as? LLMStreamChunk {
            switch chunk {
            case .started: values.append("started")
            case .text(let text): values.append("text:" + text)
            case .usage: values.append("usage")
            case .finished(let reason): reasons.append(reason); values.append("finished")
            }
        } else { values.append(String(describing: value)) }
    }
    func end(_ error: Error? = nil) {
        lock.lock(); done = true; self.error = error.map(ErrorIdentity.init); lock.unlock()
    }
    var snapshot: (values: [String], reasons: [String?], done: Bool, error: ErrorIdentity?) {
        lock.lock(); defer { lock.unlock() }; return (values, reasons, done, error)
    }
}
func collect<T>(_ stream: AsyncThrowingStream<T, Error>, output: Output,
                arrival: Barrier? = nil, beforeNext: Barrier? = nil) -> _Concurrency.Task<Void, Never> {
    _Concurrency.Task {
        arrival?.release()
        if let beforeNext { await beforeNext.wait() }
        do {
            for try await value in stream { output.append(value) }
            output.end()
        } catch { output.end(error) }
    }
}
struct CheckFailure: Error, CustomStringConvertible { let description: String }
func check(_ value: Bool, _ message: String) throws {
    if !value { throw CheckFailure(description: message) }
}
func eventually(_ predicate: () -> Bool) async throws {
    for _ in 0..<2000 {
        if predicate() { return }
        try await _Concurrency.Task<Never, Never>.sleep(nanoseconds: 1_000_000)
    }
    throw CheckFailure(description: "timed out waiting for controlled handshake")
}
func openPump(_ wire: ControlledTransport, parserWaiting: Bool = false) async throws {
    // Cancellation stops the outer consumer, not the parser Task. Until the
    // iterator acknowledges, that parser is still waiting on its inner stream.
    // Count whole producer closures so a finish-on-cancel mutant cannot race us.
    let blocked = parserWaiting ? 2 : 1
    try await eventually {
        let s = wire.snapshot
        return s.pending && s.started == s.registered && s.completed == s.registered - blocked
    }
    try check(wire.snapshot.finishes.isEmpty, "finish occurred before iterator acknowledgement")
}
func completed(_ wire: ControlledTransport, native: Bool = true) async throws {
    try await eventually {
        let s = wire.snapshot; return s.registered > 0 && s.completed == s.registered
    }
    // Completion is AFTER the entire production Task closure, so a delayed second
    // finish cannot race this assertion (duplicate-finish mutant included).
    let s = wire.snapshot
    try check(s.iteratorExits == 1 && s.prematureFinishes == 0, "finish preceded iterator nil/error")
    try check(s.finishes == (native ? [41] : []), "finish not exactly once with original stamp/nil no-op")
}

@main struct Regression {
    static func openMarker(trae: Bool, parsed: Bool, native: Bool = true, lateError: Bool = false) async throws {
        let wire = ControlledTransport(), output = Output()
        let provider = Provider(trae: trae)
        let consumer: _Concurrency.Task<Void, Never>
        if parsed { consumer = collect(provider.parsed(wire, native: native), output: output) }
        else { consumer = collect(provider.raw(wire, native: native), output: output) }
        try await eventually { wire.snapshot.pending }
        wire.send("data: [DONE]")
        if parsed {
            try await eventually { output.snapshot.done }
            await consumer.value
            try check(output.snapshot.error == nil, "DONE did not immediately succeed")
            try check(output.snapshot.reasons == [trae ? "stop" : nil], "finished count/reason before EOF changed")
            try await openPump(wire)
            try check(wire.snapshot.cancels > 0, "parsed completion did not cancel actual byte task")
        } else {
            try await eventually { wire.snapshot.waits >= 2 || output.snapshot.done }
            try check(!output.snapshot.done, "raw DONE closed before EOF")
            try await openPump(wire)
        }
        // Duplicate marker and late business content cannot duplicate parsed finish.
        wire.send("data: [DONE]")
        wire.send("event: output")
        wire.send("data: {\"response\":\"late-content\"}")
        try await eventually { wire.snapshot.waits >= 5 || wire.snapshot.completed == wire.snapshot.registered }
        try await openPump(wire)
        wire.end(lateError ? ProbeError.read : nil)
        await consumer.value
        try await completed(wire, native: native)
        try check(output.snapshot.error == nil, "late transport error reversed business success")
        if parsed {
            try check(output.snapshot.reasons == [trae ? "stop" : nil], "duplicate finished escaped")
        }
        if trae || parsed {
            try check(!output.snapshot.values.joined().contains("late-content"), "late business payload escaped")
        } else {
            try check(output.snapshot.values.joined().contains("late-content"), "non-TRAE raw passthrough changed")
        }
    }
    static func terminal(trae: Bool, parsed: Bool, cancel: Bool) async throws {
        let wire = ControlledTransport(), output = Output()
        let provider = Provider(trae: trae)
        let consumer: _Concurrency.Task<Void, Never>
        if parsed { consumer = collect(provider.parsed(wire), output: output) }
        else { consumer = collect(provider.raw(wire), output: output) }
        try await eventually { wire.snapshot.pending }
        if cancel {
            consumer.cancel(); await consumer.value
            try await eventually { wire.snapshot.cancels > 0 }
            try await openPump(wire, parserWaiting: parsed)
            wire.end(ProbeError.cancelled)
        } else { wire.end(ProbeError.read) }
        await consumer.value
        try await completed(wire)
        if !cancel { try check(output.snapshot.error == .read, "read failure type was changed/swallowed") }
    }
    static func beforeFirstNext(trae: Bool) async throws {
        let wire = ControlledTransport(holdFirstProducer: true), output = Output()
        let arrival = Barrier(), beforeNext = Barrier()
        let consumer = collect(Provider(trae: trae).parsed(wire), output: output,
                               arrival: arrival, beforeNext: beforeNext)
        await arrival.wait() // consumer parked, outer producer still barred
        consumer.cancel(); beforeNext.release()
        await consumer.value
        try await eventually { wire.snapshot.cancels > 0 }
        try check(wire.snapshot.started == 0 && wire.snapshot.waits == 0,
                  "first-next cancellation was not tested before parser startup")
        try check(wire.snapshot.finishes.isEmpty, "first-next cancellation finished balance")
        wire.producerGate.release()
        try await eventually { wire.snapshot.pending }
        try await openPump(wire, parserWaiting: true)
        wire.end(ProbeError.cancelled)
        try await completed(wire)
    }
    static func translationFailure(parsed: Bool) async throws {
        let wire = ControlledTransport(), output = Output(), provider = Provider(trae: true)
        let consumer: _Concurrency.Task<Void, Never>
        if parsed { consumer = collect(provider.parsed(wire), output: output) }
        else { consumer = collect(provider.raw(wire), output: output) }
        try await eventually { wire.snapshot.pending }
        wire.send("event: error")
        wire.send("data: {\"message\":\"synthetic rejection\"}")
        try await eventually { output.snapshot.done && wire.snapshot.cancels > 0 && wire.snapshot.pending }
        await consumer.value
        try await openPump(wire)
        let expected = ErrorIdentity.provider("Trae rejected the streaming request. The upstream details were withheld to protect account credentials.")
        try check(output.snapshot.error == expected, "translation error was not delivered before transport EOF")
        // Already buffered lines must still be drained after signalling the error.
        let waits = wire.snapshot.waits
        wire.send("data: [DONE]")
        try await eventually { wire.snapshot.waits > waits && wire.snapshot.pending }
        try await openPump(wire)
        wire.end(ProbeError.cancelled)
        try await completed(wire)
        try check(output.snapshot.error == expected,
                  "original translated provider error was replaced by cancellation/read error")
    }
    static func response(_ kind: String) async throws {
        let wire = ControlledTransport(), output = Output()
        let consumer = collect(Provider(trae: false, responses: true).parsed(wire), output: output)
        try await eventually { wire.snapshot.pending }
        wire.send("data: {\"type\":\"response.\(kind)\",\"usage\":{},\"response\":{\"error\":{\"code\":\"server_error\",\"message\":\"synthetic upstream\"},\"incomplete_details\":{\"reason\":\"max_output_tokens\"}}}")
        try await eventually { output.snapshot.done }
        await consumer.value
        try await openPump(wire)
        if kind == "completed" {
            try check(output.snapshot.error == nil && output.snapshot.reasons == ["completed"], "Responses completed did not succeed immediately once")
            try check(output.snapshot.values == ["started", "usage", "finished"], "Responses usage/finish ordering changed")
        } else if kind == "failed" {
            try check(output.snapshot.error == .transient("[server_error] synthetic upstream"), "Responses failed classification/timing changed")
            try check(output.snapshot.reasons.isEmpty, "failed emitted success finish")
        } else {
            try check(output.snapshot.error == .provider("Response ended incomplete (reason: max_output_tokens) — output hit max_output_tokens; raise the model's Max Output Tokens or shorten the request."), "Responses incomplete error/timing changed")
            try check(output.snapshot.reasons.isEmpty, "incomplete emitted success finish")
        }
        let original = output.snapshot.error
        wire.end(ProbeError.read)
        try await completed(wire)
        try check(output.snapshot.error == original, "late transport error replaced Responses terminal result")
    }

    static func main() async {
        let selected = CommandLine.arguments.dropFirst().first
        var passed = 0, failed = 0, matched = 0
        func run(_ name: String, _ body: () async throws -> Void) async {
            guard selected == nil || selected == name else { return }
            matched += 1
            do {
                try await body()
                passed += 1
                print("PASS runtime: \(name)")
            } catch {
                failed += 1
                print("FAIL runtime: \(name): \(error)")
            }
        }
        await run("TRAE raw DONE waits for EOF") { try await openMarker(trae: true, parsed: false) }
        await run("normal raw DONE waits for EOF") { try await openMarker(trae: false, parsed: false) }
        await run("TRAE parsed DONE succeeds before EOF") { try await openMarker(trae: true, parsed: true) }
        await run("normal parsed DONE succeeds before EOF") { try await openMarker(trae: false, parsed: true) }
        await run("nil-native raw preserves passthrough") { try await openMarker(trae: false, parsed: false, native: false) }
        await run("nil-native parsed DONE succeeds before EOF") { try await openMarker(trae: false, parsed: true, native: false) }
        await run("nil-native DONE late read error preserves success") { try await openMarker(trae: false, parsed: true, native: false, lateError: true) }
        await run("normal DONE late read error preserves success") { try await openMarker(trae: false, parsed: true, lateError: true) }
        await run("TRAE DONE late read error preserves success") { try await openMarker(trae: true, parsed: true, lateError: true) }
        await run("TRAE raw read failure finishes once") { try await terminal(trae: true, parsed: false, cancel: false) }
        await run("normal raw read failure finishes once") { try await terminal(trae: false, parsed: false, cancel: false) }
        await run("TRAE parsed read failure finishes once") { try await terminal(trae: true, parsed: true, cancel: false) }
        await run("normal parsed read failure finishes once") { try await terminal(trae: false, parsed: true, cancel: false) }
        await run("TRAE raw cancellation waits for acknowledgement") { try await terminal(trae: true, parsed: false, cancel: true) }
        await run("normal raw cancellation waits for acknowledgement") { try await terminal(trae: false, parsed: false, cancel: true) }
        await run("TRAE parsed cancellation waits for acknowledgement") { try await terminal(trae: true, parsed: true, cancel: true) }
        await run("normal parsed cancellation waits for acknowledgement") { try await terminal(trae: false, parsed: true, cancel: true) }
        await run("TRAE cancellation before first next reaches byte task") { try await beforeFirstNext(trae: true) }
        await run("normal cancellation before first next reaches byte task") { try await beforeFirstNext(trae: false) }
        await run("TRAE raw translation error preserves original") { try await translationFailure(parsed: false) }
        await run("TRAE parsed translation error preserves original") { try await translationFailure(parsed: true) }
        await run("Responses completed before EOF") { try await response("completed") }
        await run("Responses failed before EOF") { try await response("failed") }
        await run("Responses incomplete before EOF") { try await response("incomplete") }
        if matched == 0 {
            failed += 1
            print("FAIL runtime: unknown case selection: \(selected ?? "nil")")
        }
        print("SUMMARY runtime: \(passed) PASS, \(failed) FAIL")
        if failed != 0 { exit(1) }
    }
}
