// Offline test doubles only. The runner appends the SHIPPING ModelEntry,
// session source/binding types and Store methods; do not copy merge policy here.
import Foundation

struct ModelModality: OptionSet, Codable, Hashable, Sendable {
    let rawValue: Int
    static let audioInput = Self(rawValue: 1)
    static let audioOutput = Self(rawValue: 2)
    static let textOnly: Self = []
}
enum ThinkingLevel: String, Codable, Hashable, Sendable {
    case off, high
    static func decoded(_ raw: String) -> Self? { Self(rawValue: raw) }
}
struct LLMModel: Codable, Hashable {
    let id: String
    let displayName: String
    let provider: String
    var modalityOverride: ModelModality? = nil
    var contextWindow: Int? = nil
    var maxOutputTokens: Int? = nil
    var supportsReasoning: Bool? = nil
    var interleavedReasoningField: String? = nil
    var voiceRole: String? = nil
    var limitsReportedByEndpoint = false
    func withInferredModality() -> Self { self }
    func withModalityOverride(_ modality: ModelModality) -> Self {
        var copy = self; copy.modalityOverride = modality; return copy
    }
}
enum ProviderType {
    case trae, traeInternational, openAI
    var builtInModels: [LLMModel] { ModelsDevAPI.builtIn }
}
struct ProviderInstance {
    let id: String
    var providerType: ProviderType = .trae
    var label = "test"
    var effectiveCustomBaseURL: String? = nil
}
struct ModelGroup: Equatable {
    var name: String
    var memberEntryIds: [String]
    var removedMembers: [String: Date] = [:]
    var addedMembers: [String: Date] = [:]
}
struct ProviderConfig {
    var instances: [ProviderInstance] = []
    var modelEntries: [ModelEntry] = []
    var modelGroups: [ModelGroup] = []
    var agentLoopModelEntryIds: [String] = []
    var sessionBindings: [String: SessionModelBinding] = [:]
    // Sentinels: refresh must not generate explicit user-delete tombstones.
    var deletedModelEntries: [String] = ["already-deleted"]
}
struct VoiceProviderTemplate {
    var mockModels: [LLMModel]
    static var mock: Self? = nil
    static func template(forBaseURL: String?) -> Self? { mock }
}
enum ModelsDevAPI {
    static var catalog: [LLMModel] = []
    static var builtIn: [LLMModel] = []
    static var calls = 0
    static func fetchModels(forBaseURL: String) -> [LLMModel] {
        calls += 1; return catalog
    }
    static func enrichModels(_ models: [LLMModel]) -> [LLMModel] { models }
}
struct TestLogger {
    func info(_ text: String) {}
    func warning(_ text: String) {}
}
let logger = TestLogger()
enum GroupOrderLog {
    static var calls = 0
    static func noteAll(reason: String, before: [ModelGroup], after: [ModelGroup], detail: String) {
        calls += 1
    }
}

// The runner extends this double with real production Store methods.
final class ProviderConfigStore {
    var config: ProviderConfig
    var legacyUuidToCompositeKey: [String: String] = [:]
    var saveCount = 0
    static let modelAbsenceGracePeriod: TimeInterval = 7 * 24 * 60 * 60
    static var fetched: Result<[LLMModel], Error> = .success([])
    init(_ config: ProviderConfig) { self.config = config }
    func save() { saveCount += 1 }
    static func fetchModelsForInstance(_ instance: ProviderInstance, forceRefresh: Bool) async throws -> [LLMModel] {
        try fetched.get()
    }
    static func isThirdPartyOpenAICompat(_ instance: ProviderInstance) -> Bool {
        instance.effectiveCustomBaseURL != nil
    }
    static func modelsDevBaseURL(for instance: ProviderInstance) -> String? { "offline-fixture" }
    static func keptReason(_ error: Error) -> String { error.localizedDescription }
    static func vendorErrorReason(_ error: Error) -> String { error.localizedDescription }
}
