import AVFoundation
import Foundation
import Observation
import Speech

/// The user's optional system-managed model installation. The only operation
/// that downloads anything is the explicit install button; checking a locale,
/// preparing capture and opening Settings never invoke installation.
@Observable @MainActor public final class LocalDictationAssets {
    public private(set) var installing = false
    public private(set) var message = ""
    public private(set) var fraction: Double?
    public private(set) var language: String?
    @ObservationIgnored private var checkID = UUID()
    @ObservationIgnored private var job: Task<Void, Never>?
    @ObservationIgnored private var progressTask: Task<Void, Never>?

    public init() {}

    static func module(language: String) async -> DictationTranscriber? {
        guard let locale = await DictationTranscriber.supportedLocale(equivalentTo: Locale(identifier: language)) else { return nil }
        return DictationTranscriber(locale: locale, preset: .progressiveShortDictation)
    }

    public func check(language: String) async {
        guard !installing else { return }
        let id = UUID()
        checkID = id
        self.language = language
        message = "Проверяю готовность локальной диктовки…"
        let module = await Self.module(language: language)
        guard !Task.isCancelled, !installing, checkID == id else { return }
        guard let module else {
            message = "Для этого языка новый локальный модуль macOS недоступен."
            return
        }
        let status = await AssetInventory.status(forModules: [module])
        guard !Task.isCancelled, !installing, checkID == id else { return }
        message = switch status {
        case .installed: "Локальный модуль установлен. Микрофон можно использовать без интернета."
        case .supported: "Модуль поддерживается; его ресурсы пока не готовы. Можно подготовить их вручную."
        case .downloading: "macOS уже загружает ресурсы модуля."
        case .unsupported: "Локальный модуль недоступен для этого языка."
        @unknown default: "macOS не сообщила состояние локального модуля."
        }
    }

    /// Caller must show confirmation of the system download first. No audio or
    /// user transcript is involved. The system owns and shares these assets.
    public func install(language: String) {
        guard !installing else { return }
        installing = true
        checkID = UUID()
        self.language = language
        message = "Проверяю ресурсы локальной диктовки…"
        fraction = nil
        job = Task { [weak self] in
            guard let self else { return }
            defer {
                self.progressTask?.cancel()
                self.progressTask = nil
                self.installing = false
                self.fraction = nil
                self.job = nil
            }
            do {
                guard let module = await Self.module(language: language) else {
                    self.message = "Локальный модуль не поддерживает этот язык."
                    return
                }
                try Task.checkCancellation()
                if await AssetInventory.status(forModules: [module]) != .installed {
                    if let request = try await AssetInventory.assetInstallationRequest(supporting: [module]) {
                        try Task.checkCancellation()
                        self.message = "macOS устанавливает локальные ресурсы. Размер определяет система."
                        self.progressTask = Task { [weak self] in
                            while !Task.isCancelled {
                                guard let self else { return }
                                self.fraction = request.progress.totalUnitCount > 0 ? request.progress.fractionCompleted : nil
                                do { try await Task.sleep(for: .milliseconds(400)) } catch { return }
                            }
                        }
                        try await request.downloadAndInstall()
                    }
                }
                try Task.checkCancellation()
                if await AssetInventory.status(forModules: [module]) == .installed {
                    self.message = "Готово. Нажмите микрофон и продиктуйте короткую фразу."
                } else {
                    self.message = "macOS пока не подтвердила готовность ресурсов. Повторите проверку позже."
                }
            } catch is CancellationError {
                self.message = "Подготовка отменена (macOS может завершить уже начатую системную загрузку)."
            } catch {
                let code = (error as NSError).code
                self.message = "Не удалось подготовить локальные ресурсы (код \(code)). Проверьте интернет и свободное место, затем повторите."
            }
        }
    }

    public func cancelInstall() { job?.cancel(); progressTask?.cancel() }
}

enum DictationAssembly {
    /// SpeechAnalyzer results describe segments, unlike SFSpeechRecognizer's
    /// cumulative result. Keep finalized segments and replace only the current
    /// tentative segment.
    struct Transcript {
        private(set) var finalized = ""
        private(set) var tentative = ""
        mutating func add(_ current: String, final: Bool) -> String {
            if final {
                finalized = Self.join(finalized, current)
                tentative = ""
            } else {
                tentative = current
            }
            return Self.join(finalized, tentative)
        }
        private static func join(_ first: String, _ second: String) -> String {
            if first.isEmpty { return second }
            if second.isEmpty { return first }
            return first + (first.last?.isWhitespace == true || second.first?.isWhitespace == true ? "" : " ") + second
        }
    }
}

/// New on-device SpeechAnalyzer pathway for installed DictationTranscriber
/// assets on macOS 26+. Do not install/reserve assets during a recording press.
/// Only the currently requested speech is held in memory, never a file.
@MainActor final class ModernDictation {
    let analyzer: SpeechAnalyzer
    let module: DictationTranscriber
    let format: AVAudioFormat
    private let input: AsyncStream<AnalyzerInput>
    private let continuation: AsyncStream<AnalyzerInput>.Continuation
    private var consume: Task<Void, Never>?
    private var analyze: Task<Void, Never>?
    private var ended = false

    static func ready(language: String) async throws -> ModernDictation? {
        guard let module = await LocalDictationAssets.module(language: language),
              await AssetInventory.status(forModules: [module]) == .installed else { return nil }
        try Task.checkCancellation()
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [module]) else { return nil }
        let analyzer = SpeechAnalyzer(modules: [module], options: .init(priority: .userInitiated, modelRetention: .whileInUse))
        try await analyzer.prepareToAnalyze(in: format)
        try Task.checkCancellation()
        return ModernDictation(analyzer: analyzer, module: module, format: format)
    }

    private init(analyzer: SpeechAnalyzer, module: DictationTranscriber, format: AVAudioFormat) {
        self.analyzer = analyzer
        self.module = module
        self.format = format
        // Up to 256 small chunks; if a consumer is stuck, fail rather than
        // grow memory or silently omit speech.
        (input, continuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingOldest(256))
    }

    func sink(for inputFormat: AVAudioFormat) -> SpeechAudioSink? {
        let continuation = self.continuation
        return SpeechAudioSink(input: inputFormat, target: format) { buffer in
            // Copy even if the converter had nothing to do: AVAudioEngine can
            // reuse a tap-owned PCM buffer as soon as this callback returns.
            guard let copy = AVAudioPCMBuffer(pcmFormat: buffer.format, frameCapacity: buffer.frameLength) else { return false }
            copy.frameLength = buffer.frameLength
            let source = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)
            let destination = UnsafeMutableAudioBufferListPointer(copy.mutableAudioBufferList)
            guard source.count == destination.count else { return false }
            for index in source.indices {
                guard let from = source[index].mData, let to = destination[index].mData,
                      destination[index].mDataByteSize >= source[index].mDataByteSize else { return false }
                memcpy(to, from, Int(source[index].mDataByteSize))
            }
            if case .enqueued = continuation.yield(AnalyzerInput(buffer: copy)) { return true }
            return false
        }
    }

    func start(update: @escaping @MainActor (String) -> Void,
               done: @escaping @MainActor (RecognitionFailure?) -> Void) {
        consume = Task { [weak self] in
            guard let self else { return }
            var transcript = DictationAssembly.Transcript()
            do {
                for try await result in self.module.results {
                    guard !Task.isCancelled, !self.ended else { return }
                    let current = transcript.add(String(result.text.characters), final: result.isFinal)
                    if !current.isEmpty { update(current) }
                }
                self.complete(nil, done: done)
            } catch {
                self.complete(RecognitionFailure(error), done: done)
            }
        }
        analyze = Task { [weak self] in
            guard let self else { return }
            do {
                if let last = try await self.analyzer.analyzeSequence(self.input) {
                    try await self.analyzer.finalizeAndFinish(through: last)
                } else {
                    await self.analyzer.cancelAndFinishNow()
                }
            } catch {
                self.complete(RecognitionFailure(error), done: done)
            }
        }
    }

    private func complete(_ error: RecognitionFailure?, done: @escaping @MainActor (RecognitionFailure?) -> Void) {
        guard !ended else { return }
        ended = true
        continuation.finish()
        done(error)
    }

    func finishInput() { continuation.finish() }

    func cancel() {
        ended = true
        continuation.finish()
        analyze?.cancel()
        consume?.cancel()
        let analyzer = self.analyzer
        Task { await analyzer.cancelAndFinishNow() }
    }
}
