import Foundation

// Only platform/UI dependencies are stubbed. The stream consumer, TestRun,
// session task lifecycle and text branch are extracted from production verbatim.
protocol ObservableObject: AnyObject {}
@propertyWrapper struct Published<Value> {
    var wrappedValue: Value
    init(wrappedValue: Value) { self.wrappedValue = wrappedValue }
}
func AppLocalized(_ s: String) -> String { s }
struct LLMModel {}
struct LLMMessage {
    enum Role { case user }
    let role: Role
    let content: String
}
struct LLMResponse {}
struct LLMUsage: Sendable {}
enum ModelQuickTestSheet {
    enum Kind: String { case text, imageGen, speechOut, transcription }
}
struct ModelEntry { let modelId = "fixture-model"; var model: Model { Model(id: modelId) }; struct Model { let id: String } }
struct FixtureLogger { func info(_ s: String) {}; func error(_ s: String) {} }
let qtLog = FixtureLogger()

final class FixtureProvider: LLMProvider {
    var name = "fixture"
    var model = LLMModel()
    var sendCalls = 0
    var streamCalls = 0
    var lastPrompt = ""
    var lastMaxTokens = 0
    var onOpen: (() async throws -> AsyncThrowingStream<LLMStreamChunk, Error>)?
    var stream: AsyncThrowingStream<LLMStreamChunk, Error>
    init(_ stream: AsyncThrowingStream<LLMStreamChunk, Error>) { self.stream = stream }
    func sendMessage(messages: [LLMMessage], systemPrompt: String?, maxTokens: Int, temperature: Double?) async throws -> LLMResponse {
        sendCalls += 1
        throw FixtureError.unexpectedNonStream
    }
    func streamMessage(messages: [LLMMessage], systemPrompt: String?, maxTokens: Int, temperature: Double?) async throws -> AsyncThrowingStream<LLMStreamChunk, Error> {
        streamCalls += 1
        lastPrompt = messages.first?.content ?? ""
        lastMaxTokens = maxTokens
        if let onOpen { return try await onOpen() }
        return stream
    }
}
enum FixtureError: Error { case expected, unexpectedNonStream }
final class TerminationFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func hit() { lock.lock(); value += 1; lock.unlock() }
    var count: Int { lock.lock(); defer { lock.unlock() }; return value }
}
func makeStream(_ chunks: [LLMStreamChunk], error: Error? = nil) -> AsyncThrowingStream<LLMStreamChunk, Error> {
    AsyncThrowingStream { c in
        for chunk in chunks { c.yield(chunk) }
        if let error { c.finish(throwing: error) } else { c.finish() }
    }
}
func pendingStream(_ flag: TerminationFlag) -> (AsyncThrowingStream<LLMStreamChunk, Error>, AsyncThrowingStream<LLMStreamChunk, Error>.Continuation) {
    var handle: AsyncThrowingStream<LLMStreamChunk, Error>.Continuation!
    let stream = AsyncThrowingStream<LLMStreamChunk, Error> { c in
        handle = c
        c.onTermination = { _ in flag.hit() }
    }
    return (stream, handle)
}
@MainActor enum FixtureEnvironment {
    static var makeProvider: () async throws -> any LLMProvider = { throw FixtureError.expected }
    static var otherTest: () async throws -> TestRun.State = { .image(Data([1])) }
}
@MainActor enum Assert {
    static var count = 0
    static func check(_ condition: @autoclosure () -> Bool, _ name: String) {
        precondition(condition(), "FAIL: \(name)")
        count += 1
        print("PASS QuickTest: \(name)")
    }
    static func wait(_ name: String, until: () -> Bool) async {
        let start = ProcessInfo.processInfo.systemUptime
        while !until(), ProcessInfo.processInfo.systemUptime - start < 3 { await Task.yield() }
        check(until(), name)
    }
}
