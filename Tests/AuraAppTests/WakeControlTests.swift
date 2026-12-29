import AuraVoice
import Foundation
import Testing
@testable import AuraApp

@MainActor struct WakeControlTests {
    private let idle = WakeContext(language: "ru-RU", pause: nil)
    private let window = WakeContext(language: "ru-RU", pause: .window)
    private var fast: WakeTiming { .init(normalDelay: .milliseconds(5), endGrace: .milliseconds(2), rapidThreshold: .zero, rapidDelays: [.milliseconds(5)]) }

    private func wait(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while !condition() && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        try #require(condition())
    }

    @Test func persistentOptInSurvivesWakeAndTimeoutButOffStopsSynchronously() async throws {
        let domain = "WakeTest-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let mock = WakeMockDriver()
        let wake = WakeControl(defaults: defaults, driver: mock, timing: fast)
        defer { wake.shutdown() }
        var opened = 0
        wake.onActivation = { opened += 1 }
        wake.updateContext(idle)
        try await Task.sleep(for: .milliseconds(25))
        #expect(wake.status == .off && !wake.enabled && mock.arms == 0 && mock.authorizations.isEmpty)

        wake.updateContext(window)
        wake.setEnabled(true)
        try await wait { mock.authorizations == [true] && wake.status == .paused(.window) }
        #expect(mock.arms == 0 && defaults.bool(forKey: WakeControl.preferenceKey))
        wake.updateContext(idle)
        try await wait { mock.active }
        #expect(wake.status == .listening && mock.arms == 1)
        mock.simulateWake()
        #expect(opened == 1 && wake.enabled && !mock.active && wake.status == .paused(.window))
        wake.updateContext(window)
        try await Task.sleep(for: .milliseconds(25))
        #expect(mock.arms == 1)
        wake.updateContext(idle)
        try await wait { mock.arms == 2 }
        mock.simulateEnd()
        try await wait { mock.arms == 3 && mock.active }
        #expect(wake.enabled && mock.authorizations == [true])
        let stale = mock.lastCallbacks
        wake.setEnabled(false)
        #expect(!mock.active && !wake.enabled && wake.status == .off)
        stale?.activated()
        stale?.failed("stale")
        stale?.ended()
        try await Task.sleep(for: .milliseconds(25))
        #expect(opened == 1 && mock.arms == 3 && !defaults.bool(forKey: WakeControl.preferenceKey))
    }

    @Test func twoConsecutiveWakesRejectCallbacksFromPriorRecognizer() async throws {
        let domain = "WakeConsecutive-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let mock = WakeMockDriver()
        let wake = WakeControl(defaults: defaults, driver: mock, timing: fast)
        defer { wake.shutdown() }
        var opened = 0
        wake.onActivation = { opened += 1 }
        wake.updateContext(idle)
        wake.setEnabled(true)
        try await wait { mock.active && mock.arms == 1 }
        let firstCallbacks = try #require(mock.lastCallbacks)
        mock.simulateWake()
        #expect(opened == 1 && wake.enabled)
        wake.updateContext(window)
        wake.updateContext(idle)
        try await wait { mock.active && mock.arms == 2 }
        firstCallbacks.activated()
        firstCallbacks.failed("obsolete callback")
        firstCallbacks.ended()
        try await Task.sleep(for: .milliseconds(25))
        #expect(opened == 1 && mock.active && mock.arms == 2 && wake.status == .listening)
        mock.simulateWake()
        #expect(opened == 2 && wake.enabled && defaults.bool(forKey: WakeControl.preferenceKey))
        #expect(mock.authorizations == [true])
    }

    @Test func relaunchOnlyRearmsExistingConsentNeverRequestsPermission() async throws {
        let domain = "WakeRestore-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        defaults.set(true, forKey: WakeControl.preferenceKey)
        let mock = WakeMockDriver()
        let wake = WakeControl(defaults: defaults, driver: mock, timing: fast)
        defer { wake.shutdown() }
        #expect(wake.enabled && wake.status == .paused(.notReady) && mock.arms == 0)
        wake.updateContext(idle)
        try await wait { mock.active }
        #expect(mock.authorizations.isEmpty)
        let issue = VoicePermissionIssue(kind: .microphone, state: .notDetermined)
        mock.simulatePermission(issue)
        #expect(wake.status == .needsPermission(issue) && wake.enabled)
        try await Task.sleep(for: .milliseconds(25))
        #expect(mock.arms == 1 && mock.authorizations.isEmpty)
        wake.retry()
        try await wait { mock.active && mock.arms == 2 }
        #expect(mock.authorizations == [true])
        wake.shutdown()
        #expect(!mock.active && defaults.bool(forKey: WakeControl.preferenceKey))
    }

    @Test func privateSleepFocusVoiceWorkAndPressureSuspendWithoutTurningOff() async throws {
        let domain = "WakeSafety-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        defaults.set(true, forKey: WakeControl.preferenceKey)
        let mock = WakeMockDriver()
        let wake = WakeControl(defaults: defaults, driver: mock, timing: fast)
        defer { wake.shutdown() }
        wake.updateContext(idle)
        try await wait { mock.active }
        for pause: WakePause in [.privateMode,.system,.otherVoice,.work,.pressure,.window,.menu] {
            let arms = mock.arms
            wake.updateContext(.init(language: "ru-RU", pause: pause))
            #expect(!mock.active && wake.enabled && wake.status == .paused(pause))
            try await Task.sleep(for: .milliseconds(20))
            #expect(mock.arms == arms)
            wake.updateContext(idle)
            try await wait { mock.active && mock.arms == arms+1 }
        }
        #expect(mock.authorizations.isEmpty)
    }

    @Test func blockedAndFailedSessionsLatchUntilExplicitRetryAndBoundRapidEndings() async throws {
        let domain = "WakeError-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        defaults.set(true, forKey: WakeControl.preferenceKey)
        let mock = WakeMockDriver()
        let timing = WakeTiming(normalDelay: .milliseconds(5), endGrace: .milliseconds(2),
                                rapidThreshold: .seconds(2), rapidDelays: [.milliseconds(5), .milliseconds(8)])
        let wake = WakeControl(defaults: defaults, driver: mock, timing: timing)
        defer { wake.shutdown() }
        wake.updateContext(idle)
        try await wait { mock.active }
        mock.simulateFailure()
        #expect(wake.status == .failed("Тестовая ошибка локальной службы"))
        wake.updateContext(window)
        wake.updateContext(idle)
        try await Task.sleep(for: .milliseconds(30))
        #expect(mock.arms == 1 && !mock.active)
        wake.retry()
        try await wait { mock.arms == 2 && mock.active }
        for wanted in [3,4] {
            mock.simulateEnd()
            try await wait { mock.arms == wanted && mock.active }
        }
        mock.simulateEnd()
        try await wait { wake.status.fault }
        try await Task.sleep(for: .milliseconds(30))
        #expect(mock.arms == 4 && !mock.active && wake.enabled)
    }

    @Test func cancellationDuringExplicitPermissionCannotStartLater() async throws {
        let domain = "WakePermissionLate-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let mock = WakeMockDriver()
        mock.holdAuthorization = true
        let wake = WakeControl(defaults: defaults, driver: mock, timing: fast)
        defer { wake.shutdown() }
        wake.updateContext(window)
        wake.setEnabled(true)
        try await wait { mock.pending != nil }
        #expect(wake.status == .authorizing(.microphone))
        wake.setEnabled(false)
        mock.resolve(.ready)
        wake.updateContext(idle)
        try await Task.sleep(for: .milliseconds(30))
        #expect(wake.status == .off && mock.arms == 0)
    }
}
