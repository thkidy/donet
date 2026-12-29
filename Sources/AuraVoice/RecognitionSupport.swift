import AVFoundation
import Foundation
import Speech

/// Only the framework's domain and numeric code are retained. NSError.userInfo
/// and localizedDescription may contain private text and are never logged.
enum RecognitionFailure: Equatable, Sendable {
    case assetsMissing, dictationDisabled, noSpeech, noInput, audioRoute, busy, denied, cancelled
    case service(String, Int), other(String, Int)

    init(_ domain: String, _ code: Int) {
        switch (domain, code) {
        case ("kLSRErrorDomain", 102): self = .assetsMissing
        case ("kLSRErrorDomain", 201): self = .dictationDisabled
        case ("kLSRErrorDomain", 301), (NSCocoaErrorDomain, NSUserCancelledError): self = .cancelled
        case ("kAFAssistantErrorDomain", 1110): self = .noSpeech
        case ("kAFAssistantErrorDomain", 1700): self = .denied
        case ("kAFAssistantErrorDomain", 1100): self = .busy
        case ("kLSRErrorDomain", 300), ("kAFAssistantErrorDomain", 1101), ("kAFAssistantErrorDomain", 1107),
             ("kAFAssistantErrorDomain", 203): self = .service(domain, code)
        default: self = .other(domain, code)
        }
    }
    init(_ error: any Error) {
        if error is CancellationError { self = .cancelled; return }
        let nsError = error as NSError
        if nsError.domain == SFSpeechError.errorDomain {
            switch nsError.code {
            case SFSpeechError.Code.noModel.rawValue,
                 SFSpeechError.Code.assetLocaleNotAllocated.rawValue: self = .assetsMissing; return
            case SFSpeechError.Code.unexpectedAudioFormat.rawValue,
                 SFSpeechError.Code.incompatibleAudioFormats.rawValue: self = .audioRoute; return
            default: break
            }
        }
        self.init(nsError.domain, nsError.code)
    }

    func message(language: String, hadDraft: Bool = false) -> String {
        let name = language.hasPrefix("ru") ? "русского" : "английского"
        let details: String
        switch self {
        case .assetsMissing:
            details = "На Mac отсутствуют готовые локальные ресурсы для \(name) языка. В Donet → Настройки → Голос на Mac нажмите «Подготовить локальную диктовку…»."
        case .dictationDisabled:
            details = "Системная диктовка выключена. Включите её в Системных настройках → Клавиатура → Диктовка или подготовьте локальную диктовку в Donet."
        case .noSpeech:
            details = "Речь не распознана. Нажмите микрофон, дождитесь «Слушаю…» и произнесите короткую фразу ближе к микрофону."
        case .noInput:
            details = "Микрофон не передал аудио. Проверьте Системные настройки → Звук → Вход: выберите микрофон Mac и проверьте уровень входного сигнала."
        case .audioRoute:
            details = "Аудиоустройство изменилось или передало неподдерживаемый формат. Выберите микрофон Mac в Системных настройках → Звук → Вход и повторите."
        case .busy:
            details = "Системное распознавание ещё завершает предыдущий сеанс (1100). Подождите несколько секунд и повторите."
        case .denied:
            details = "macOS отклонила запрос распознавания (1700). Проверьте разрешение «Распознавание речи» для Donet."
        case .cancelled:
            details = "macOS завершила распознавание раньше времени. Повторите диктовку."
        case let .service(_, code):
            details = "Системная служба локальной диктовки прервала соединение (\(code)). Повторите; если ошибка сохраняется, подготовьте локальную диктовку в Donet → Настройки → Голос на Mac."
        case let .other(domain, code):
            // Only print a known system domain, not arbitrary error descriptions.
            let source = ["kLSRErrorDomain", "kAFAssistantErrorDomain", SFSpeechError.errorDomain, NSOSStatusErrorDomain].contains(domain)
                ? domain + ", " : ""
            details = "Локальное распознавание прервано (\(source)код \(code)). Повторите диктовку; если ошибка повторяется, сообщите код."
        }
        return hadDraft ? "Уже распознанный черновик сохранён. " + details : details
    }
}

/// Audio taps must close before either recognition engine is finalized. We
/// convert the actual hardware PCM into the recognizer's preferred PCM format
/// (normally 16 kHz mono) rather than modifying the input node's bus format.
/// The converter and receiver run synchronously on the serial tap.
final class SpeechAudioSink: @unchecked Sendable {
    private let lock = NSLock()
    private let converter: AVAudioConverter?
    private let inputFormat: AVAudioFormat
    private let targetFormat: AVAudioFormat
    private let receive: (AVAudioPCMBuffer) -> Bool
    private var closed = false
    private var frames = 0
    private var invalid = false

    init?(input: AVAudioFormat, target: AVAudioFormat, receive: @escaping (AVAudioPCMBuffer) -> Bool) {
        guard input.channelCount > 0, target.channelCount > 0, input.sampleRate > 0, target.sampleRate > 0 else { return nil }
        inputFormat = input
        targetFormat = target
        converter = input == target ? nil : AVAudioConverter(from: input, to: target)
        if input != target && converter == nil { return nil }
        self.receive = receive
    }

    // Tests use a synthetic PCM buffer with no audio content and exercise the
    // same conversion/accounting code without a microphone or recognizer.
    func append(_ buffer: AVAudioPCMBuffer) {
        lock.lock()
        defer { lock.unlock() }
        guard !closed, !invalid, buffer.frameLength > 0 else { return }
        guard buffer.format == inputFormat else { invalid = true; return }
        if let converter {
            let capacity = AVAudioFrameCount(ceil(Double(buffer.frameLength) * targetFormat.sampleRate / inputFormat.sampleRate)) + 32
            guard let converted = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: capacity) else { invalid = true; return }
            var supplied = false
            var error: NSError?
            let status = converter.convert(to: converted, error: &error) { _, flag in
                if supplied {
                    flag.pointee = .noDataNow
                    return nil
                }
                supplied = true
                flag.pointee = .haveData
                return buffer
            }
            guard status != .error, error == nil else { invalid = true; return }
            guard converted.frameLength > 0 else { return }
            guard receive(converted) else { invalid = true; return }
            frames += Int(converted.frameLength)
        } else {
            // A tap's buffer may be reused. The receiver is synchronous; the
            // analyzer stream always receives independently owned buffers.
            guard receive(buffer) else { invalid = true; return }
            frames += Int(buffer.frameLength)
        }
    }

    func attach(to node: AVAudioInputNode) {
        node.installTap(onBus: 0, bufferSize: 1024, format: inputFormat) { [self] buffer, _ in append(buffer) }
    }

    func close() {
        lock.lock()
        closed = true
        lock.unlock()
    }

    var state: (frames: Int, invalid: Bool) {
        lock.lock()
        defer { lock.unlock() }
        return (frames, invalid)
    }
}
