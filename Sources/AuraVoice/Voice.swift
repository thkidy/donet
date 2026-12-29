import AVFoundation
import Foundation
import Observation
import Speech

/// A microphone is opened only in response to a user's explicit press.
public enum DictationMode: Sendable {
    case toggle
    case pushToTalk
}

private enum CaptureKind: Sendable {
    case toggle, pushToTalk, wakePhrase
}

/// The token invalidates delayed authorization and recognition callbacks from
/// a cancelled capture; finishing still accepts that capture's final result.
struct CaptureLifecycle {
    enum Stage: Equatable {
        case idle
        case starting(UUID)
        case listening(UUID)
        case finishing(UUID)
    }

    private(set) var stage: Stage = .idle

    var token: UUID? {
        switch stage {
        case .idle: nil
        case .starting(let id), .listening(let id), .finishing(let id): id
        }
    }

    mutating func begin() -> UUID {
        let id = UUID()
        stage = .starting(id)
        return id
    }

    mutating func activate(_ id: UUID) -> Bool {
        guard stage == .starting(id) else { return false }
        stage = .listening(id)
        return true
    }

    mutating func finish() -> UUID? {
        guard case .listening(let id) = stage else { return nil }
        stage = .finishing(id)
        return id
    }

    func acceptsResult(_ id: UUID) -> Bool {
        stage == .listening(id) || stage == .finishing(id)
    }

    mutating func end() { stage = .idle }
}

/// A draft appends to the existing input and replaces only the speech portion
/// when an updated partial result arrives. Manual changes invalidate it.
public struct DictationDraft {
    private let base: String
    private var expected: String

    public init(_ text: String) { base = text; expected = text }

    public mutating func merge(_ transcript: String, current: String) -> String? {
        guard current == expected else { return nil }
        let separator = base.isEmpty || base.last?.isWhitespace == true ? "" : " "
        expected = base + separator + transcript
        return expected
    }
}

@Observable @MainActor public final class Voice: NSObject, AVSpeechSynthesizerDelegate {
    private var capture = CaptureLifecycle()
    private let permissionSource: any VoicePermissionSource
    private let audioInputAvailable: @MainActor () -> Bool
    public private(set) var pendingPermission: VoicePermissionKind?
    public let assets = LocalDictationAssets()

    public override init() {
        permissionSource = SystemVoicePermissionSource()
        audioInputAvailable = Self.hasAudioInput
        super.init()
    }

    // Allows isolated authorization-flow tests without requesting TCC.
    public init(permissionSource: any VoicePermissionSource, audioInputAvailable: @escaping @MainActor () -> Bool = Voice.hasAudioInput) {
        self.permissionSource = permissionSource
        self.audioInputAvailable = audioInputAvailable
        super.init()
    }

    public static func hasAudioInput() -> Bool {
        guard let device = AVCaptureDevice.default(for: .audio) else { return false }
        return device.isConnected && !device.isSuspended
    }
    public var starting: Bool { if case .starting = capture.stage { true } else { false } }
    public var listening: Bool { if case .listening = capture.stage { true } else { false } }
    public var finishing: Bool { if case .finishing = capture.stage { true } else { false } }
    public var captureActive: Bool { capture.token != nil }
    public private(set) var speaking = false
    /// One bounded capture. Persistence/rearming belongs to the explicit app-level switch.
    public private(set) var awaitingWakePhrase = false

    @ObservationIgnored private var wakeEnded: (@MainActor () -> Void)?

    @ObservationIgnored private var audio: AVAudioEngine?
    @ObservationIgnored private var hasTap = false
    @ObservationIgnored private var sink: SpeechAudioSink?
    @ObservationIgnored private var modern: ModernDictation?
    @ObservationIgnored private var inputHealth: Task<Void, Never>?
    @ObservationIgnored private var reportFinishTimeout: (@MainActor () -> Void)?
    @ObservationIgnored private var request: SFSpeechAudioBufferRecognitionRequest?
    @ObservationIgnored private var speech: SFSpeechRecognitionTask?
    @ObservationIgnored private var recognizer: SFSpeechRecognizer?
    @ObservationIgnored private var deviceChange: NSObjectProtocol?
    @ObservationIgnored private var startup: Task<Void, Never>?
    @ObservationIgnored private var silence: Task<Void, Never>?
    @ObservationIgnored private var maximum: Task<Void, Never>?
    @ObservationIgnored private var drain: Task<Void, Never>?
    @ObservationIgnored private var lastTranscript = ""
    @ObservationIgnored private var synthesizer: AVSpeechSynthesizer?
    @ObservationIgnored private var utteranceID: ObjectIdentifier?

    public static func voices(_ lang: String) -> [AVSpeechSynthesisVoice] {
        let prefix = String(lang.lowercased().prefix(2))
        guard prefix.count == 2 else { return [] }
        return AVSpeechSynthesisVoice.speechVoices()
            .filter { $0.language.lowercased().hasPrefix(prefix) && !$0.voiceTraits.contains(.isPersonalVoice) }
            .sorted { ($0.language, $0.name, $0.identifier) < ($1.language, $1.name, $1.identifier) }
    }

    static func speechRate(_ rate: Double) -> Float {
        Float(rate.isFinite ? min(0.65, max(rate, 0.3)) : 0.48)
    }

    /// Returns false before speaking if no non-personal installed voice
    /// matches the selected language or the supplied text is empty.
    @discardableResult
    public func read(_ text: String, language: String, voice: String, rate: Double) -> Bool {
        stop()
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let available = Self.voices(language)
        let defaultVoice = AVSpeechSynthesisVoice(language: language)
        guard !text.isEmpty,
              let selected = available.first(where: { $0.identifier == voice })
                ?? available.first(where: { $0.identifier == defaultVoice?.identifier })
                ?? available.first(where: { $0.language.caseInsensitiveCompare(language) == .orderedSame })
                ?? available.first else { return false }
        if synthesizer == nil { synthesizer = AVSpeechSynthesizer(); synthesizer?.delegate = self }
        let line = AVSpeechUtterance(string: text)
        line.voice = selected
        line.rate = Self.speechRate(rate)
        utteranceID = ObjectIdentifier(line)
        speaking = true
        synthesizer?.speak(line)
        return true
    }

    nonisolated public func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        let id = ObjectIdentifier(utterance)
        Task { @MainActor in self.finishSpeaking(id) }
    }

    nonisolated public func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        let id = ObjectIdentifier(utterance)
        Task { @MainActor in self.finishSpeaking(id) }
    }

    private func finishSpeaking(_ id: ObjectIdentifier) {
        guard utteranceID == id else { return }
        utteranceID = nil
        speaking = false
    }

    /// Cancel synchronously, including pending permission requests. A late
    /// callback from the previous capture must not restart or update a draft.
    public func stop() {
        endCapture(cancelTask: true)
        utteranceID = nil
        synthesizer?.stopSpeaking(at: .immediate)
        speaking = false
    }

    /// Stop recording immediately and let Speech finalize its accepted audio.
    /// Used on key release or silence. Never opens or restarts the microphone.
    public func finish() {
        if starting || awaitingWakePhrase {
            endCapture(cancelTask: true)
            return
        }
        guard let token = capture.finish() else { return }
        silence?.cancel()
        silence = nil
        maximum?.cancel()
        maximum = nil
        stopInput()
        // endAudio is the one end-of-input signal; allowing the recognizer to
        // finalize before cancelling avoids dropping the tail of a phrase.
        request?.endAudio()
        modern?.finishInput()
        // A missing final callback must not leave the UI permanently active.
        drain = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
            guard let self, self.capture.stage == .finishing(token) else { return }
            self.reportFinishTimeout?()
        }
    }

    private func stopInput() {
        if let deviceChange { NotificationCenter.default.removeObserver(deviceChange) }
        deviceChange = nil
        if let audio {
            audio.stop()
            if hasTap { audio.inputNode.removeTap(onBus: 0) }
        }
        // The sink's lock waits for a tap already in progress; no append may
        // race endAudio / finishInput even if the device stops asynchronously.
        sink?.close()
        inputHealth?.cancel()
        inputHealth = nil
        hasTap = false
        audio = nil
    }

    private func endCapture(cancelTask: Bool) {
        capture.end()
        pendingPermission = nil
        startup?.cancel()
        startup = nil
        silence?.cancel()
        silence = nil
        maximum?.cancel()
        maximum = nil
        drain?.cancel()
        drain = nil
        stopInput()
        if cancelTask {
            speech?.cancel()
            modern?.cancel()
        }
        modern = nil
        sink = nil
        reportFinishTimeout = nil
        speech = nil
        request = nil
        recognizer = nil
        lastTranscript = ""
        awaitingWakePhrase = false
        let ended = wakeEnded
        wakeEnded = nil
        ended?()
    }

    private func silenceDeadline(for token: UUID, seconds: Double) {
        silence?.cancel()
        silence = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
            guard let self, self.capture.stage == .listening(token) else { return }
            self.finish()
        }
    }

    /// Reserve the capture token synchronously before any permission prompt or
    /// asynchronous operation, so a rapid key-up can cancel a pending start.
    public func start(language: String, mode: DictationMode = .toggle,
                      update: @escaping @MainActor (String) -> Void,
                      permissionBlocked: (@MainActor (VoicePermissionIssue) -> Void)? = nil,
                      mayStartCapture: (@MainActor () -> Bool)? = nil,
                      failure: @escaping @MainActor (String) -> Void) {
        beginCapture(language: language, kind: mode == .toggle ? .toggle : .pushToTalk,
                     update: update, activated: nil, ended: nil, started: nil, requestPermissions: true,
                     permissionBlocked: permissionBlocked, mayStartCapture: mayStartCapture, failure: failure)
    }

    /// Check or explicitly request authorization without constructing Speech
    /// recognition, opening the microphone, or starting a wake session.
    public func authorizeWake(requestIfNeeded: Bool,
                              active: () -> Bool,
                              waiting: (VoicePermissionKind?) -> Void) async -> VoicePermissionOutcome {
        await VoicePermissionFlow.authorize(source: permissionSource, requestIfNeeded: requestIfNeeded,
                                            active: active, waiting: waiting)
    }

    /// One bounded on-device wake window. Repeated windows require an explicit
    /// persistent opt-in managed by the caller. Automatic rearming must use
    /// requestPermissions=false, so a launch never silently prompts for TCC.
    public func armWakePhrase(language: String, activated: @escaping @MainActor () -> Void,
                              ended: @escaping @MainActor () -> Void,
                              started: (@MainActor () -> Void)? = nil,
                              requestPermissions: Bool = true,
                              permissionBlocked: (@MainActor (VoicePermissionIssue) -> Void)? = nil,
                              mayStartCapture: (@MainActor () -> Bool)? = nil,
                              failure: @escaping @MainActor (String) -> Void) {
        beginCapture(language: language, kind: .wakePhrase, update: nil, activated: activated,
                     ended: ended, started: started, requestPermissions: requestPermissions,
                     permissionBlocked: permissionBlocked, mayStartCapture: mayStartCapture, failure: failure)
    }

    private func beginCapture(language: String, kind: CaptureKind,
                              update: (@MainActor (String) -> Void)?,
                              activated: (@MainActor () -> Void)?,
                              ended: (@MainActor () -> Void)?,
                              started: (@MainActor () -> Void)?,
                              requestPermissions: Bool,
                              permissionBlocked: (@MainActor (VoicePermissionIssue) -> Void)?,
                              mayStartCapture: (@MainActor () -> Bool)?,
                              failure: @escaping @MainActor (String) -> Void) {
        stop()
        awaitingWakePhrase = kind == .wakePhrase
        wakeEnded = ended
        let token = capture.begin()
        // The time limit starts at the beginning of this bounded window, not
        // after model initialization or permissions return.
        if kind == .wakePhrase {
            maximum = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(55)) } catch { return }
                guard let self, self.capture.token == token else { return }
                self.endCapture(cancelTask: true)
            }
        }
        startup = Task { [weak self] in
            guard let self, !Task.isCancelled, self.capture.stage == .starting(token) else { return }
            await self.prepare(language: language, kind: kind, token: token, update: update,
                               activated: activated, started: started, requestPermissions: requestPermissions,
                               permissionBlocked: permissionBlocked, mayStartCapture: mayStartCapture, failure: failure)
        }
    }

    private func prepare(language: String, kind: CaptureKind, token: UUID,
                         update: (@MainActor (String) -> Void)?,
                         activated: (@MainActor () -> Void)?,
                         started: (@MainActor () -> Void)?,
                         requestPermissions: Bool,
                         permissionBlocked: (@MainActor (VoicePermissionIssue) -> Void)?,
                         mayStartCapture: (@MainActor () -> Bool)?,
                         failure: @escaping @MainActor (String) -> Void) async {
        func fail(_ message: String) {
            guard capture.token == token else { return }
            endCapture(cancelTask: true)
            failure(message)
        }
        defer { if capture.token == token { startup = nil } }

        let result = await VoicePermissionFlow.authorize(
            source: permissionSource,
            requestIfNeeded: requestPermissions,
            active: { self.capture.stage == .starting(token) },
            waiting: { kind in
                if self.capture.stage == .starting(token) { self.pendingPermission = kind }
            }
        )
        guard !Task.isCancelled, capture.stage == .starting(token) else { return }
        switch result {
        case .cancelled: return
        case .blocked(let issue):
            endCapture(cancelTask: true)
            if let permissionBlocked { permissionBlocked(issue) } else { failure(issue.message) }
            return
        case .ready: break
        }

        // Allow the foreground window to regain focus after dismissal of the
        // system prompt. Do not begin dictation in a different app.
        if let mayStartCapture {
            for _ in 0..<6 where !mayStartCapture() {
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
                guard capture.stage == .starting(token) else { return }
            }
            guard mayStartCapture() else {
                fail("Разрешения проверены. Вернитесь в Donet и снова нажмите микрофон.")
                return
            }
        }
        // Read the presence of the default device only after explicit access;
        // a missing or suspended input cannot produce a recognition result.
        guard audioInputAvailable() else {
            fail(RecognitionFailure.noInput.message(language: language))
            return
        }
        // Prefer the current on-device API for dictation when its complete
        // language resources are already installed. Never download assets as
        // a side effect of pressing the microphone. The old path remains local.
        var modern: ModernDictation?
        if kind != .wakePhrase {
            do { modern = try await ModernDictation.ready(language: language) }
            catch { /* fall back before any input has been opened */ }
        }
        guard !Task.isCancelled, capture.stage == .starting(token) else {
            modern?.cancel()
            return
        }
        guard mayStartCapture?() != false else {
            modern?.cancel()
            fail("Вернитесь в Donet и снова нажмите микрофон.")
            return
        }
        // Check the two permissions again after asynchronous model preparation.
        for permission in VoicePermissionKind.allCases {
            let state = permissionSource.state(permission)
            guard state == .authorized else {
                modern?.cancel()
                endCapture(cancelTask: true)
                let issue = VoicePermissionIssue(kind: permission, state: state)
                if let permissionBlocked { permissionBlocked(issue) } else { failure(issue.message) }
                return
            }
        }

        let recognizer: SFSpeechRecognizer?
        if modern == nil {
            guard let legacy = SFSpeechRecognizer(locale: Locale(identifier: language)),
                  legacy.supportsOnDeviceRecognition else {
                fail("Локальная диктовка этого языка недоступна. Проверьте ресурсы в Donet → Настройки → Голос на Mac.")
                return
            }
            guard legacy.isAvailable else {
                fail("Системная служба локальной диктовки сейчас недоступна. Повторите через несколько секунд; можно подготовить локальную диктовку в настройках Donet.")
                return
            }
            recognizer = legacy
        } else { recognizer = nil }

        // Recording and playback are mutually exclusive. Do not force Voice
        // Processing I/O (AEC), which can reconfigure the hardware/device or
        // introduce a mismatched/silent input route. Use its actual output
        // format, then convert to the recognizer's preferred PCM off the bus.
        guard audioInputAvailable() else {
            modern?.cancel()
            fail(RecognitionFailure.noInput.message(language: language))
            return
        }
        let engine = AVAudioEngine()
        let node = engine.inputNode
        let input = node.inputFormat(forBus: 0)
        let output = node.outputFormat(forBus: 0)
        guard input.sampleRate > 0, input.channelCount > 0, output.sampleRate > 0, output.channelCount > 0 else {
            modern?.cancel()
            fail(RecognitionFailure.noInput.message(language: language))
            return
        }

        self.modern = modern
        self.recognizer = recognizer
        audio = engine
        // All callback types, including Swift Speech's segmented stream, share
        // the same cancellation token and partial-draft handling.
        let partial: @MainActor (String) -> Void = { [weak self] text in
            guard let self, self.capture.acceptsResult(token),
                  !text.isEmpty, text != self.lastTranscript else { return }
            self.lastTranscript = text
            update?(text)
            guard self.capture.acceptsResult(token) else { return }
            if kind == .toggle, self.listening { self.silenceDeadline(for: token, seconds: 3) }
        }
        let completed: @MainActor (RecognitionFailure?) -> Void = { [weak self] reason in
            guard let self, self.capture.acceptsResult(token) else { return }
            let haveDraft = !self.lastTranscript.isEmpty
            let observed = self.sink?.state
            var problem = reason
            if observed?.invalid == true { problem = .audioRoute }
            else if observed?.frames == 0 && (problem == nil || problem == .noSpeech) { problem = .noInput }
            else if problem == nil && !haveDraft && kind != .wakePhrase { problem = .noSpeech }
            self.endCapture(cancelTask: problem != nil)

            if problem == .denied {
                let state = self.permissionSource.state(.speechRecognition)
                if state != .authorized, let permissionBlocked {
                    permissionBlocked(.init(kind: .speechRecognition, state: state))
                    return
                }
            }
            // A wake window ending without the wake word is ordinary, not a
            // failure. No transcript from the ambient session is stored.
            if let problem, !(kind == .wakePhrase && problem == .noSpeech) {
                failure(problem.message(language: language, hadDraft: haveDraft))
            }
        }
        reportFinishTimeout = { completed(.cancelled) }

        let selectedSink: SpeechAudioSink?
        if let modern {
            selectedSink = modern.sink(for: output)
        } else {
            let request = SFSpeechAudioBufferRecognitionRequest()
            request.requiresOnDeviceRecognition = true
            request.shouldReportPartialResults = true
            request.taskHint = kind == .wakePhrase ? .unspecified : .dictation
            request.addsPunctuation = kind != .wakePhrase
            if kind == .wakePhrase {
                request.contextualStrings = [language.hasPrefix("ru") ? "Донет" : "Donet"]
            }
            self.request = request
            // Unlike a changed input tap format, converting in the sink
            // neither changes the hardware format nor discards extra channels.
            selectedSink = SpeechAudioSink(input: output, target: request.nativeAudioFormat) { buffer in
                request.append(buffer)
                return true
            }
        }
        guard let selectedSink else {
            fail(RecognitionFailure.audioRoute.message(language: language)); return
        }
        sink = selectedSink
        selectedSink.attach(to: node)
        hasTap = true

        // Create recognition before opening input, then start the engine, so
        // the first buffers are not lost. Callback handling occurs on MainActor.
        if let modern {
            modern.start(update: partial, done: completed)
        } else if let recognizer, let request {
            speech = recognizer.recognitionTask(with: request) { [weak self] result, error in
                let matched = kind == .wakePhrase && WakePhrase.matches(result?.bestTranscription.formattedString)
                let text = kind == .wakePhrase ? nil : result?.bestTranscription.formattedString
                let done = result?.isFinal == true
                let problem = error.map(RecognitionFailure.init)
                Task { @MainActor [weak self] in
                    guard let self, self.capture.acceptsResult(token) else { return }
                    if kind == .wakePhrase {
                        switch WakePhrase.decision(active: self.capture.stage == .listening(token),
                                                   matched: matched, isFinal: done, failed: problem != nil) {
                        case .ignore: break
                        case .end: completed(nil)
                        case .fail: completed(problem)
                        case .activate:
                            self.endCapture(cancelTask: true)
                            activated?()
                        }
                        return
                    }
                    if let text { partial(text) }
                    guard self.capture.acceptsResult(token) else { return }
                    if let problem { completed(problem) }
                    else if done { completed(nil) }
                }
            }
        }
        do {
            engine.prepare()
            try engine.start()
            guard capture.activate(token) else { endCapture(cancelTask: true); return }
            started?()
            guard capture.stage == .listening(token) else { return }
            // Observe changes only after successful startup; a notification
            // from constructing/configuring the engine is not a route failure.
            deviceChange = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange,
                                                                   object: engine, queue: nil) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, self.capture.stage == .listening(token) else { return }
                    completed(.audioRoute)
                }
            }
            inputHealth = Task { [weak self] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(2)) } catch { return }
                    guard let self, self.capture.stage == .listening(token), let state = self.sink?.state else { return }
                    if state.invalid { completed(.audioRoute); return }
                    if state.frames == 0 { completed(.noInput); return }
                }
            }
            if kind == .toggle { silenceDeadline(for: token, seconds: 12) }
            // The wake path already has a deadline, including time in TCC.
            guard kind != .wakePhrase else { return }
            maximum = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(55)) } catch { return }
                guard let self, self.capture.stage == .listening(token) else { return }
                self.finish()
            }
        } catch {
            let code = (error as NSError).code
            fail("Не удалось запустить аудиовход (код \(code)). Проверьте Системные настройки → Звук → Вход и выберите микрофон Mac.")
        }
    }
}
