import SwiftUI
import AVFoundation

private let qtLog = AppLogger(category: "QuickTest")

/// [T-ios-model-quick-test] A lightweight half-sheet that fires modality-matched
/// smoke tests against one model so the user can confirm "this model + credential
/// actually works" without leaving the provider screen.
///
/// A model can have several modalities (e.g. text output + image generation +
/// image input). We run up to the top-3 most distinctive applicable tests
/// CONCURRENTLY and lay their results out side by side (stacked cards), each with
/// its own running / success / failure state. All prompts are short + Minis-themed.
struct ModelQuickTestSheet: View {
    let entry: ModelEntry
    @Environment(\.dismiss) private var dismiss

    enum Kind: String, CaseIterable {
        case text, imageGen, speechOut, transcription
        var title: LocalizedStringKey {
            switch self {
            case .text: return "Text"
            case .imageGen: return "Image generation"
            case .speechOut: return "Speech output"
            case .transcription: return "Transcription"
            }
        }
        var icon: String {
            switch self {
            case .text: return "text.bubble"
            case .imageGen: return "photo.badge.plus"
            case .speechOut: return "speaker.wave.2"
            case .transcription: return "waveform.badge.mic"
            }
        }
    }

    @StateObject private var model: TestSession
    @State private var audioPlayer: AVAudioPlayer?

    init(entry: ModelEntry) {
        self.entry = entry
        _model = StateObject(wrappedValue: TestSession(entry: entry))
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    header
                    ForEach(model.runs) { run in
                        TestCard(run: run, onPlay: playAudio)
                    }
                }
                .padding()
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .navigationTitle("Quick Test")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Done") {
                        model.cancelAll()
                        dismiss()
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        model.runAll()
                    } label: {
                        Label("Run again", systemImage: "arrow.clockwise")
                    }
                    .disabled(model.isRunning)
                }
            }
        }
        .onAppear { model.runAllIfNeeded() }
        .onDisappear { model.cancelAll() }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: "bolt.badge.checkmark")
                .font(.title3)
                .foregroundStyle(.tint)
                .frame(width: 34, height: 34)
                .background(Color.accentColor.opacity(0.12))
                .clipShape(RoundedRectangle(cornerRadius: 8))
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.model.displayName).font(.headline)
                Text(entry.model.id).font(.caption2).foregroundStyle(.secondary)
            }
            Spacer()
        }
    }

    private func playAudio(_ data: Data) {
        do {
            #if os(iOS)
            // macOS has no audio session to configure (AudioSessionPlatform).
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio, options: [.duckOthers])
            try AVAudioSession.sharedInstance().setActive(true)
            #endif
            let player = try AVAudioPlayer(data: data)
            player.volume = 1.0
            player.prepareToPlay()
            let ok = player.play()
            audioPlayer = player  // retain — MUST outlive playback
            qtLog.info("[QuickTest] play bytes=\(data.count) dur=\(String(format: "%.2f", player.duration))s started=\(ok)")
        } catch {
            qtLog.error("[QuickTest] playback failed: \(error.localizedDescription)")
        }
    }
}

// BEGIN QuickTestTextStream
/// Text smoke tests use the same streaming API as chat, never a stream=false
/// probe or an automatic replay. Both timings include provider setup and use a
/// monotonic clock. Only non-whitespace .text deltas count as first text; this
/// layer relies on each provider to distinguish model prose from reasoning.
@MainActor
enum QuickTestTextStream {
    struct Progress {
        var text = ""
        var firstTextLatency: TimeInterval?
        var elapsed: TimeInterval = 0
        var sawFinished = false
    }

    enum Failure: LocalizedError {
        case incomplete
        var errorDescription: String? {
            AppLocalized("The test stream ended without a completion event. The reply may be incomplete.")
        }
    }

    static func perform(
        start: TimeInterval,
        now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        makeProvider: () async throws -> any LLMProvider,
        onProgress: (Progress) -> Void = { _ in }
    ) async throws -> Progress {
        try Task.checkCancellation()
        let provider = try await makeProvider()
        try Task.checkCancellation()
        let messages = [LLMMessage(
            role: .user,
            content: "Hi! I'm setting you up in Minis. Say hello back in one short, friendly sentence.")]
        let stream = try await provider.streamMessage(
            messages: messages, systemPrompt: nil, maxTokens: 128, temperature: nil)
        try Task.checkCancellation()
        var progress = Progress()
        for try await chunk in stream {
            try Task.checkCancellation()
            switch chunk {
            case .text(let delta):
                guard !progress.sawFinished, !delta.isEmpty else { continue }
                // Preserve whitespace while concatenating; never trim each delta.
                progress.text += delta
                if progress.firstTextLatency == nil,
                   !delta.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    progress.firstTextLatency = max(0, now() - start)
                }
                onProgress(progress)
            case .finished:
                // nil is a valid stop reason (e.g. Chat Completions [DONE]).
                // Keep draining to release the stream and observe late errors.
                progress.sawFinished = true
            case .started, .usage:
                break
            }
        }
        // Cancellation can turn an AsyncThrowingStream iterator into normal EOF.
        try Task.checkCancellation()
        guard progress.sawFinished else { throw Failure.incomplete }
        progress.elapsed = max(0, now() - start)
        return progress
    }
}
// END QuickTestTextStream

// MARK: - One test's lifecycle

@MainActor
final class TestRun: ObservableObject, Identifiable {
    enum State: Equatable {
        case running
        case cancelled
        case text(String)
        case image(Data)
        case audio(Data)
        case transcript(spoken: String, heard: String)
        case failure(String)
    }

    let id: String
    let kind: ModelQuickTestSheet.Kind
    @Published var state: State = .running
    @Published var elapsed: Double = 0
    @Published var firstTextLatency: Double?
    @Published var streamingText = ""
    var startedAt: TimeInterval?

    init(kind: ModelQuickTestSheet.Kind) {
        self.kind = kind
        self.id = kind.rawValue
    }
}

// MARK: - Concurrent session of up to 3 tests

@MainActor
final class TestSession: ObservableObject {
    let entry: ModelEntry
    @Published private(set) var runs: [TestRun] = []
    @Published private(set) var isRunning = false
    private var started = false
    private var generation = UUID()
    private var tasks: [String: Task<Void, Never>] = [:]

    init(entry: ModelEntry) {
        self.entry = entry
        self.runs = Self.applicableKinds(for: entry).map { TestRun(kind: $0) }
    }

    /// Top-3 most distinctive applicable test kinds. A model is testable for a
    /// kind when its effective modality exposes that capability. Priority:
    /// image generation > speech output > transcription > text. Text is always
    /// included as a baseline if the model has text output (almost all do).
    private static func applicableKinds(for entry: ModelEntry) -> [ModelQuickTestSheet.Kind] {
        let m = entry.model.modalityOverride ?? entry.model.capabilities.supportedModalities
        var kinds: [ModelQuickTestSheet.Kind] = []
        if m.contains(.imageOutput) { kinds.append(.imageGen) }
        if m.contains(.audioOutput) { kinds.append(.speechOut) }
        if m.contains(.audioInput) { kinds.append(.transcription) }
        if m.contains(.textOutput) { kinds.append(.text) }
        if kinds.isEmpty { kinds = [.text] }  // fallback so there's always one test
        return Array(kinds.prefix(3))
    }

    func runAllIfNeeded() {
        guard !started else { return }
        started = true
        runAll()
    }

    func runAll() {
        // Invalidate before cancelling: an old stream may unwind after a rerun.
        cancelAll()
        let token = generation
        for run in runs {
            run.state = .running
            run.elapsed = 0
            run.firstTextLatency = nil
            run.streamingText = ""
            run.startedAt = nil
        }
        isRunning = !runs.isEmpty
        let entry = self.entry
        for run in runs {
            let kind = run.kind
            qtLog.info("[QuickTest] start model=\(entry.model.id) kind=\(kind.rawValue)")
            tasks[run.id] = Task { @MainActor [weak self] in
                // Start before the provider factory: TTFT and total share a
                // monotonic origin and include credential/provider setup.
                let start = ProcessInfo.processInfo.systemUptime
                // Cleanup is installed before any early return, or a cancelled
                // task would leave its handle in `tasks` and pin isRunning.
                defer { self?.finished(run.id, generation: token) }
                guard self?.generation == token, !Task.isCancelled else { return }
                run.startedAt = start
                do {
                    let state = try await Self.performTest(kind, entry: entry, start: start) { [weak self] progress in
                        guard let self, self.generation == token, !Task.isCancelled else { return }
                        run.streamingText = progress.text
                        run.firstTextLatency = progress.firstTextLatency
                    }
                    try Task.checkCancellation()
                    guard let self, self.generation == token else { return }
                    run.elapsed = ProcessInfo.processInfo.systemUptime - start
                    run.state = state
                    qtLog.info("[QuickTest] OK model=\(entry.model.id) kind=\(kind.rawValue) in \(String(format: "%.1f", run.elapsed))s")
                } catch {
                    guard let self, self.generation == token else { return }
                    run.elapsed = ProcessInfo.processInfo.systemUptime - start
                    if Task.isCancelled || error is CancellationError {
                        run.state = .cancelled
                    } else {
                        // Keep the received text and TTFT even if the stream fails.
                        run.state = .failure(error.localizedDescription)
                        qtLog.error("[QuickTest] FAIL model=\(entry.model.id) kind=\(kind.rawValue): \(error.localizedDescription)")
                    }
                }
            }
        }
    }

    func cancelAll() {
        generation = UUID()
        for task in tasks.values { task.cancel() }
        tasks.removeAll()
        isRunning = false
        for run in runs where run.state == .running {
            if let start = run.startedAt {
                run.elapsed = max(0, ProcessInfo.processInfo.systemUptime - start)
            }
            run.state = .cancelled
        }
    }

    private func finished(_ id: String, generation token: UUID) {
        guard generation == token else { return }
        tasks.removeValue(forKey: id)
        isRunning = !tasks.isEmpty
    }

    // MARK: - Per-kind test

    /// Exposed as `performTestStatic` for the debug server Quick Test endpoint.
    static func performTestStatic(_ kind: ModelQuickTestSheet.Kind, entry: ModelEntry) async throws -> TestRun.State {
        try await performTest(kind, entry: entry)
    }
    /// [T-quicktest-opencode-session] A Quick Test belongs to no chat, so it
    /// used to build its provider with no session id. OpenCode Go routes by
    /// `x-opencode-session` and rejects a request without one
    /// ("400 Request is missing x-opencode-session and cannot be routed"), so
    /// every Quick Test of an OpenCode Go model failed. A Quick Test is a
    /// one-off conversation of its own: it gets a fresh id per run. Only an
    /// instance on the OpenCode channel turns the id into a header
    /// (LLMProviderFactory gates on `isOpenCodeChannel`); nothing changes for
    /// any other provider.
    static func quickTestSessionId() -> String { UUID().uuidString }

    static func quickTestProvider(for entry: ModelEntry) async throws -> any LLMProvider {
        try await LLMProviderFactory.makeProvider(for: entry, sessionId: quickTestSessionId())
    }

    private static func performTest(
        _ kind: ModelQuickTestSheet.Kind,
        entry: ModelEntry,
        start: TimeInterval = ProcessInfo.processInfo.systemUptime,
        onTextProgress: (QuickTestTextStream.Progress) -> Void = { _ in }
    ) async throws -> TestRun.State {
        switch kind {
        case .text:
            let result = try await QuickTestTextStream.perform(
                start: start,
                makeProvider: { try await quickTestProvider(for: entry) },
                onProgress: onTextProgress)
            let text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
            return .text(text.isEmpty ? AppLocalized("(empty reply)") : text)

        case .imageGen:
            let provider = try await quickTestProvider(for: entry)
            guard let openAI = provider as? OpenAIProvider else {
                throw QuickTestError.unsupported(AppLocalized("This model's provider doesn't support image generation via Quick Test."))
            }
            let resp = try await openAI.generateImage(
                prompt: "A friendly cute mascot logo for an app called Minis, minimalist, centered, soft colors",
                n: 1, size: "1024x1024", quality: nil)
            guard let img = resp.mediaAttachments.first(where: { $0.type == .image }) else {
                throw QuickTestError.noOutput(AppLocalized("No image was returned."))
            }
            return .image(img.data)

        case .speechOut:
            // Built-in System voices have no real ProviderInstance — route them to
            // the offline SystemVoiceProvider directly, passing the selected voice
            // identifier so the test speaks in THAT voice (not the language default).
            if VoiceProviderResolver.isSystemEntry(entry.providerInstanceId) {
                let voiceId = VoiceProviderResolver.selectedSystemVoiceId(entry.id) ?? entry.model.id
                // Speak native sample text matching the voice's language (a zh voice
                // reading English sounds wrong).
                let lang = AVSpeechSynthesisVoice(identifier: voiceId)?.language
                let sample = SystemVoiceProvider.sampleText(forLanguage: lang)
                let req = VoiceOutputRequest(
                    input: sample,
                    model: voiceId, voice: voiceId, speed: nil, responseFormat: .wav)
                let data = try await SystemVoiceProvider.shared.synthesize(req)
                guard !data.isEmpty else { throw QuickTestError.noOutput(AppLocalized("No audio was returned.")) }
                return .audio(data)
            }
            guard let instance = ProviderConfigStore.shared.instance(for: entry.providerInstanceId),
                  let voice = VoiceProviderFactory.make(for: instance), voice.supportsVoiceOutput else {
                throw QuickTestError.unsupported(AppLocalized("This model can't be used for speech output."))
            }
            let req = VoiceOutputRequest(
                input: "Hi! This is Minis testing text to speech.",
                model: entry.model.id, voice: entry.model.id, speed: nil, responseFormat: .mp3,
                resolvedModel: entry.model)
            let data = try await voice.synthesize(req)
            guard !data.isEmpty else { throw QuickTestError.noOutput(AppLocalized("No audio was returned.")) }
            return .audio(data)

        case .transcription:
            guard let instance = ProviderConfigStore.shared.instance(for: entry.providerInstanceId),
                  let voice = VoiceProviderFactory.make(for: instance), voice.supportsVoiceInput else {
                throw QuickTestError.unsupported(AppLocalized("This model can't be used for transcription."))
            }
            let spoken = "Hello from Minis, testing speech to text."
            let wav = try await synthesizeTestWAV(spoken)
            // `resolvedModel` is what `VoiceProvider.transcribe` gates
            // chat-based ASR on (`if let model = request.resolvedModel`).
            // Omitting it made that branch unreachable from Quick Test, so
            // every audio-capable CHAT model was sent to the Whisper-style
            // REST endpoint regardless of provider — on OpenRouter that is the
            // "Model … does not exist" 400.
            let req = VoiceInputRequest(audioData: wav, model: entry.model.id, language: "en",
                                        responseFormat: .json, prompt: nil,
                                        resolvedModel: entry.model)
            let resp = try await voice.transcribe(req)
            let heard = resp.text.trimmingCharacters(in: .whitespacesAndNewlines)
            return .transcript(spoken: spoken, heard: heard.isEmpty ? AppLocalized("(empty transcription)") : heard)
        }
    }

    // MARK: - On-device test-clip synthesis (for transcription test)

    /// Synthesize `text` to 16 kHz mono PCM WAV via AVSpeechSynthesizer's
    /// buffer-callback API (iOS 16+). Self-contained — no bundled audio asset.
    private static func synthesizeTestWAV(_ text: String) async throws -> Data {
        // AVSpeechSynthesizer must be kept alive until the write callback
        // delivers the end-of-stream sentinel (frameLength == 0). A local
        // `let synth` inside the continuation closure can be ARC-released
        // before the callback fires → continuation leaks → Task hangs.
        let synth = AVSpeechSynthesizer()
        return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Data, Error>) in
            let utterance = AVSpeechUtterance(string: text)
            utterance.voice = AVSpeechSynthesisVoice(language: "en-US")
            var pcmChunks: [AVAudioPCMBuffer] = []
            var resumed = false
            synth.write(utterance) { buffer in
                guard let pcm = buffer as? AVAudioPCMBuffer else { return }
                if pcm.frameLength == 0 {
                    guard !resumed else { return }
                    resumed = true
                    do { cont.resume(returning: try makeWAV(from: pcmChunks)) }
                    catch { cont.resume(throwing: error) }
                    return
                }
                pcmChunks.append(pcm)
            }
        }
    }

    private static func makeWAV(from buffers: [AVAudioPCMBuffer]) throws -> Data {
        guard let first = buffers.first else {
            throw QuickTestError.noOutput("No audio was synthesized for the test clip.")
        }
        let srcFormat = first.format
        guard let dstFormat = AVAudioFormat(
            commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: true) else {
            throw QuickTestError.noOutput("Couldn't build target audio format.")
        }
        guard let converter = AVAudioConverter(from: srcFormat, to: dstFormat) else {
            throw QuickTestError.noOutput("Couldn't build audio converter.")
        }
        let tmpURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("minis-quicktest-\(UUID().uuidString).wav")
        do {
            let outFile = try AVAudioFile(forWriting: tmpURL,
                                          settings: dstFormat.settings,
                                          commonFormat: .pcmFormatInt16, interleaved: true)
            for buf in buffers {
                let ratio = dstFormat.sampleRate / srcFormat.sampleRate
                let capacity = AVAudioFrameCount(Double(buf.frameLength) * ratio) + 1024
                guard let outBuf = AVAudioPCMBuffer(pcmFormat: dstFormat, frameCapacity: capacity) else { continue }
                var fed = false
                var convError: NSError?
                converter.convert(to: outBuf, error: &convError) { _, status in
                    if fed { status.pointee = .noDataNow; return nil }
                    fed = true
                    status.pointee = .haveData
                    return buf
                }
                if let convError { throw convError }
                if outBuf.frameLength > 0 { try outFile.write(from: outBuf) }
            }
        }
        let data = try Data(contentsOf: tmpURL)
        try? FileManager.default.removeItem(at: tmpURL)
        return data
    }

    enum QuickTestError: LocalizedError {
        case unsupported(String)
        case noOutput(String)
        var errorDescription: String? {
            switch self {
            case .unsupported(let s): return s
            case .noOutput(let s): return s
            }
        }
    }
}

// MARK: - One result card

private struct TestCard: View {
    @ObservedObject var run: TestRun
    let onPlay: (Data) -> Void
    /// Guards one-shot auto-play so a re-render doesn't replay the clip.
    @State private var autoPlayed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: run.kind.icon).foregroundStyle(.tint)
                Text(run.kind.title).font(.subheadline.weight(.semibold))
                Spacer()
                statusBadge
            }
            if run.kind == .text { textTimings }
            content
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(UIColor.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 12))
        // Auto-play the speech result the moment it arrives, so a voice Quick Test
        // speaks on its own (no manual Play tap) — matching the "tap Quick Test →
        // hear the voice" expectation. The Play button remains for replays. A
        // fresh "Run again" resets the run to .running, re-arming the one-shot.
        .onChange(of: run.state) { newState in
            if case .audio(let data) = newState, !autoPlayed {
                autoPlayed = true
                onPlay(data)
            }
            if case .running = newState { autoPlayed = false }
        }
        .onAppear {
            if case .audio(let data) = run.state, !autoPlayed {
                autoPlayed = true
                onPlay(data)
            }
        }
    }

    @ViewBuilder private var statusBadge: some View {
        switch run.state {
        case .running:
            ProgressView()
        case .failure:
            Image(systemName: "xmark.octagon.fill").foregroundStyle(.red)
        case .cancelled:
            Image(systemName: "minus.circle").foregroundStyle(.secondary)
        default:
            HStack(spacing: 4) {
                Image(systemName: "checkmark.seal.fill").foregroundStyle(.green)
                if run.kind != .text, run.elapsed > 0 {
                    Text(String(format: "%.1fs", run.elapsed))
                        .font(.caption2).foregroundStyle(.tertiary)
                }
            }
        }
    }

    private var textTimings: some View {
        HStack(spacing: 14) {
            HStack(spacing: 4) {
                Text("First text")
                Text(verbatim: run.firstTextLatency.map { String(format: "%.2fs", $0) } ?? "—")
            }
            HStack(spacing: 4) {
                Text("Total time")
                // Not a running timer: freeze only when the test ends.
                Text(verbatim: run.state == .running || run.elapsed == 0
                     ? "—" : String(format: "%.2fs", run.elapsed))
            }
        }
        .font(.caption2)
        .monospacedDigit()
        .foregroundStyle(.secondary)
    }

    @ViewBuilder private var content: some View {
        switch run.state {
        case .running:
            if run.kind == .text, !run.streamingText.isEmpty {
                replyText(run.streamingText)
            } else {
                Text("Testing…").font(.caption).foregroundStyle(.secondary)
            }

        case .cancelled:
            if !run.streamingText.isEmpty { replyText(run.streamingText) }
            Text("Cancelled").font(.caption).foregroundStyle(.secondary)

        case .text(let reply):
            Text(reply).font(.subheadline).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)

        case .image(let data):
            if let img = PlatformImage(data: data) {
                Image(platformImage: img).resizable().scaledToFit()
                    .frame(maxHeight: 220)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
            } else {
                Text("Received \(data.count) bytes (couldn't decode preview)")
                    .font(.caption).foregroundStyle(.secondary)
            }

        case .audio(let data):
            Button {
                onPlay(data)
            } label: {
                Label("Play", systemImage: "play.circle.fill").font(.title3)
            }
            .buttonStyle(.borderless)

        case .transcript(let spoken, let heard):
            labeled("Spoken (test clip)", spoken)
            labeled("Transcribed", heard)

        case .failure(let message):
            if !run.streamingText.isEmpty { replyText(run.streamingText) }
            Text(message).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
        }
    }

    private func replyText(_ text: String) -> some View {
        Text(text).font(.subheadline).textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func labeled(_ title: LocalizedStringKey, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption2.weight(.medium)).foregroundStyle(.secondary)
            Text(text).font(.subheadline).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
