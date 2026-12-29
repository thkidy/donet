import AuraVoice
import Foundation
import Observation

enum WakePause: Equatable {
    case notReady, window, menu, privateMode, system, otherVoice, work, pressure, cycling

    var title: String {
        switch self {
        case .notReady: "приложение ещё не готово"
        case .window: "закройте панель Donet или переключитесь в другое приложение"
        case .menu: "открыто меню Donet"
        case .privateMode: "приватный режим"
        case .system: "Mac спит, заблокирован или сеанс недоступен"
        case .otherVoice: "идёт диктовка, чтение или подготовка ресурсов"
        case .work: "Donet выполняет запрос, задачу или ждёт подтверждения"
        case .pressure: "недостаточно ресурсов Mac"
        case .cycling: "подготавливается следующий локальный сеанс"
        }
    }
}
struct WakeContext: Equatable {
    var language: String = "ru-RU"
    var pause: WakePause? = .notReady
    var canArm: Bool { pause == nil }
    var canPrompt: Bool { pause == nil || pause == .window || pause == .menu }
}

enum WakeStatus: Equatable {
    case off, paused(WakePause), authorizing(VoicePermissionKind?), preparing, listening
    case needsPermission(VoicePermissionIssue), failed(String)

    var title: String {
        switch self {
        case .off: "Выключен"
        case .paused(let reason): "Включён · пауза: \(reason.title)"
        case .authorizing(let permission): "Включён · проверка разрешений\(permission.map { ": \($0.title)" } ?? "")"
        case .preparing: "Включён · подготовка микрофона"
        case .listening: "Включён · слушаю только команду «Донет»"
        case .needsPermission(let issue): "Включён · требуется разрешение: \(issue.kind.title)"
        case .failed: "Включён · остановлен из-за ошибки"
        }
    }

    var fault: Bool {
        switch self {
        case .needsPermission, .failed: true
        default: false
        }
    }
}

@MainActor protocol WakeDriver: AnyObject {
    func authorize(requestIfNeeded: Bool, active: () -> Bool,
                   waiting: (VoicePermissionKind?) -> Void) async -> VoicePermissionOutcome
    func arm(language: String, mayStart: @escaping @MainActor () -> Bool,
             started: @escaping @MainActor () -> Void, activated: @escaping @MainActor () -> Void,
             ended: @escaping @MainActor () -> Void, blocked: @escaping @MainActor (VoicePermissionIssue) -> Void,
             failed: @escaping @MainActor (String) -> Void)
    func stopWake()
}

@MainActor final class VoiceWakeDriver: WakeDriver {
    let voice: Voice
    init(_ voice: Voice) { self.voice = voice }
    func authorize(requestIfNeeded: Bool, active: () -> Bool,
                   waiting: (VoicePermissionKind?) -> Void) async -> VoicePermissionOutcome {
        await voice.authorizeWake(requestIfNeeded: requestIfNeeded, active: active, waiting: waiting)
    }
    func arm(language: String, mayStart: @escaping @MainActor () -> Bool,
             started: @escaping @MainActor () -> Void, activated: @escaping @MainActor () -> Void,
             ended: @escaping @MainActor () -> Void, blocked: @escaping @MainActor (VoicePermissionIssue) -> Void,
             failed: @escaping @MainActor (String) -> Void) {
        guard mayStart(), !voice.captureActive, !voice.speaking else { ended(); return }
        voice.armWakePhrase(language: language, activated: activated, ended: ended, started: started,
                            requestPermissions: false, permissionBlocked: blocked, mayStartCapture: mayStart, failure: failed)
    }
    func stopWake() {
        // Never cancel a user's independent foreground recording or TTS.
        if voice.awaitingWakePhrase { voice.stop() }
    }
}

struct WakeTiming {
    var normalDelay: Duration = .milliseconds(700)
    var endGrace: Duration = .milliseconds(150)
    var rapidThreshold: Duration = .seconds(4)
    var rapidDelays: [Duration] = [.seconds(2), .seconds(4), .seconds(8)]
}

/// Persistent preference plus an ephemeral, cancellation-safe scheduler. Each
/// physical capture is bounded by Voice. The coordinator cannot grant TCC or
/// store/receive ambient text, and only an explicit UI action can request TCC.
@Observable @MainActor final class WakeControl {
    static let title = "Вызов по команде «Донет»"
    static let preferenceKey = "wakeCommandEnabled"
    private let defaults: UserDefaults
    private let driver: any WakeDriver
    private let timing: WakeTiming
    private var context = WakeContext()
    enum Activity { case idle, authorizing, scheduled, armed }
    @ObservationIgnored private var activity = Activity.idle
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var armedAt: ContinuousClock.Instant?
    @ObservationIgnored private var rapidEnds = 0
    @ObservationIgnored private var fault: WakeStatus?
    @ObservationIgnored var safeNow: @MainActor () -> Bool = { true }
    @ObservationIgnored var onActivation: (@MainActor () -> Void)?
    @ObservationIgnored var onPermission: (@MainActor (VoicePermissionIssue, Bool) -> Void)?

    private(set) var enabled: Bool
    private(set) var status: WakeStatus

    init(defaults: UserDefaults, driver: any WakeDriver, timing: WakeTiming = .init()) {
        self.defaults = defaults
        self.driver = driver
        self.timing = timing
        let restored = defaults.bool(forKey: Self.preferenceKey)
        enabled = restored
        status = restored ? .paused(.notReady) : .off
    }

    func setEnabled(_ enabled: Bool) {
        guard self.enabled != enabled else { return }
        self.enabled = enabled
        defaults.set(enabled, forKey: Self.preferenceKey)
        if enabled { retry() }
        else {
            invalidate()
            fault = nil
            rapidEnds = 0
            status = .off
        }
    }

    /// User-initiated after permission or service issues. A prompt must not be
    /// deferred into a later background rearm if the context is unsafe now.
    func retry() {
        guard enabled else { return }
        invalidate()
        fault = nil
        rapidEnds = 0
        guard context.canPrompt else {
            status = .paused(context.pause ?? .notReady)
            return
        }
        let token = generation
        activity = .authorizing
        status = .authorizing(nil)
        task = Task { [weak self] in
            guard let self, self.valid(token), self.context.canPrompt else { return }
            let result = await self.driver.authorize(requestIfNeeded: true,
                active: { [weak self] in self?.valid(token) == true && self?.context.canPrompt == true },
                waiting: { [weak self] kind in
                    if let self, self.valid(token) { self.status = .authorizing(kind) }
                })
            guard self.valid(token) else { return }
            self.task = nil
            self.activity = .idle
            switch result {
            case .ready: self.reconcile()
            case .blocked(let issue): self.block(token, issue, explicitRequest: true)
            case .cancelled: self.status = .paused(self.context.pause ?? .notReady)
            }
        }
    }

    func updateContext(_ next: WakeContext) {
        let languageChanged = context.language != next.language
        context = next
        guard enabled else { return }
        if languageChanged {
            invalidate()
            fault = nil
            rapidEnds = 0
        }
        if activity == .authorizing && context.canPrompt { return }
        if !context.canArm {
            if activity != .idle { invalidate() }
            status = fault ?? .paused(context.pause ?? .notReady)
            return
        }
        reconcile()
    }

    /// Immediate barrier before a foreground interaction or generation.
    func suspend(_ reason: WakePause) {
        var next = context
        next.pause = reason
        updateContext(next)
    }

    func permissionSettingsRequested(_ issue: VoicePermissionIssue) {
        guard enabled else { return }
        invalidate()
        let blocked = WakeStatus.needsPermission(issue)
        fault = blocked
        status = blocked
    }

    var permissionIssue: VoicePermissionIssue? {
        switch status {
        case .needsPermission(let issue): issue
        case .authorizing(let kind?): .init(kind: kind, state: .notDetermined)
        default: nil
        }
    }

    /// Quit without changing the preference. No microphone can survive app
    /// termination, but opt-in is retained for an authorized next launch.
    func shutdown() {
        invalidate()
        status = enabled ? .paused(.notReady) : .off
        context = WakeContext()
    }

    private func valid(_ token: UUID) -> Bool { enabled && generation == token }

    private func invalidate() {
        // Invalidate before stopping; Voice may synchronously call ended.
        generation = UUID()
        task?.cancel()
        task = nil
        activity = .idle
        armedAt = nil
        driver.stopWake()
    }

    private func reconcile(delay: Duration? = nil) {
        guard enabled else { status = .off; return }
        if let fault { status = fault; return }
        guard context.canArm else { status = .paused(context.pause ?? .notReady); return }
        guard activity == .idle else { return }
        generation = UUID()
        let token = generation
        activity = .scheduled
        status = .paused(.cycling)
        task = Task { [weak self] in
            guard let self else { return }
            do { try await Task.sleep(for: delay ?? self.timing.normalDelay) } catch { return }
            guard self.valid(token), self.context.canArm else { return }
            self.task = nil
            self.activity = .armed
            self.armedAt = ContinuousClock.now
            self.status = .preparing
            self.driver.arm(language: self.context.language,
                mayStart: { [weak self] in
                    guard let self else { return false }
                    return self.valid(token) && self.context.canArm && self.safeNow()
                },
                started: { [weak self] in
                    if let self, self.valid(token), self.context.canArm { self.status = .listening }
                },
                activated: { [weak self] in self?.activate(token) },
                ended: { [weak self] in self?.ended(token) },
                blocked: { [weak self] issue in self?.block(token, issue, explicitRequest: false) },
                failed: { [weak self] failure in self?.fail(token, failure) })
        }
    }

    private func activate(_ token: UUID) {
        guard valid(token), context.canArm, safeNow() else { return }
        invalidate()
        rapidEnds = 0
        context.pause = .window
        status = .paused(.window)
        // The driver ends the physical capture before activation. The app only
        // opens its panel; no ambient text or automatic command is dispatched.
        onActivation?()
    }

    private func ended(_ token: UUID) {
        guard valid(token), activity == .armed else { return }
        // Voice delivers ended before activated/blocked/failed. Allow that
        // synchronous outcome to invalidate this grace task before rearming.
        task?.cancel()
        task = Task { [weak self] in
            guard let self else { return }
            do { try await Task.sleep(for: self.timing.endGrace) } catch { return }
            guard self.valid(token) else { return }
            self.task = nil
            let elapsed = self.armedAt.map { ContinuousClock.now - $0 } ?? .zero
            self.armedAt = nil
            self.activity = .idle
            guard self.context.canArm else { self.reconcile(); return }
            if elapsed < self.timing.rapidThreshold {
                guard self.rapidEnds < self.timing.rapidDelays.count else {
                    self.fail(token, "Локальная служба слишком быстро завершает сеансы. Нажмите «Повторить» после проверки диктовки.")
                    return
                }
                let delay = self.timing.rapidDelays[self.rapidEnds]
                self.rapidEnds += 1
                self.reconcile(delay: delay)
            } else {
                self.rapidEnds = 0
                self.reconcile()
            }
        }
    }

    private func block(_ token: UUID, _ issue: VoicePermissionIssue, explicitRequest: Bool) {
        guard valid(token) else { return }
        invalidate()
        let blocked = WakeStatus.needsPermission(issue)
        fault = blocked
        status = blocked
        onPermission?(issue, explicitRequest)
    }

    private func fail(_ token: UUID, _ failure: String) {
        guard valid(token) else { return }
        invalidate()
        let blocked = WakeStatus.failed(failure)
        fault = blocked
        status = blocked
    }
}
