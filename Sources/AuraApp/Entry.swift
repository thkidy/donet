import AppKit
import SwiftUI
import Carbon.HIToolbox
import AuraMemory
import AuraAI
import AuraVoice
import CoreGraphics
import Observation

@main
@MainActor struct AuraApp {
    static func main() {
        let app = NSApplication.shared
        if CommandLine.arguments.contains("--light") { app.appearance = NSAppearance(named: .aqua) }
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        withExtendedLifetime(delegate) { app.run() }
    }
}

final class Popup: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    override func cancelOperation(_ sender: Any?) { orderOut(nil) }
}

@MainActor final class Hotkey {
    private var registered: EventHotKeyRef?
    private var handler: EventHandlerRef?
    var action: ((Bool) -> Void)?

    init() {
        var types = [EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
                     EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased))]
        InstallEventHandler(GetApplicationEventTarget(), { _, event, ref in
            guard let event, let ref else { return OSStatus(eventNotHandledErr) }
            var identifier = EventHotKeyID()
            guard GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                    nil, MemoryLayout<EventHotKeyID>.size, nil, &identifier) == noErr,
                  identifier.signature == 0x41555241, identifier.id == 1 else { return OSStatus(eventNotHandledErr) }
            let pressed = GetEventKind(event) == UInt32(kEventHotKeyPressed)
            MainActor.assumeIsolated {
                Unmanaged<Hotkey>.fromOpaque(ref).takeUnretainedValue().action?(pressed)
            }
            return noErr
        }, types.count, &types, Unmanaged.passUnretained(self).toOpaque(), &handler)
    }
    func register(_ key: Shortcut) -> Bool {
        if let registered { UnregisterEventHotKey(registered); self.registered = nil }
        let modifiers: Int = switch key {
        case .option: optionKey
        case .control: controlKey
        case .both: controlKey | optionKey
        case .shift: shiftKey | optionKey
        }
        let id = EventHotKeyID(signature: 0x41555241, id: 1)
        return handler != nil && RegisterEventHotKey(UInt32(kVK_Space), UInt32(modifiers), id,
                                                     GetApplicationEventTarget(), 0, &registered) == noErr
    }
    func stop() {
        if let registered { UnregisterEventHotKey(registered) }
        if let handler { RemoveEventHandler(handler) }
    }
}

@MainActor final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuDelegate {
    private var session: Session!
    private var item: NSStatusItem!
    private let hotkey = Hotkey()
    private var panel: Popup?
    private var main: NSWindow?
    private var keyboard: Any?
    private var hold: Task<Void, Never>?
    private var held = false
    private var previouslyVisible = false
    private var pressure: DispatchSourceMemoryPressure?
    private enum WakeBarrier: Hashable { case sleeping, displaySleeping, inactiveSession, locked, pressure }
    private var wakeBarriers = Set<WakeBarrier>()
    private var wakeMenuTracking = false
    private var wakeFinished = false
    private var wakeWatchdog: Task<Void, Never>?
    private var wakeSmokeDriver: WakeMockDriver?
    private var sleepObservers: [NSObjectProtocol] = []
    private var lockObservers: [NSObjectProtocol] = []
    private let testing = CommandLine.arguments.contains("--ui-test")
    private let testID = UUID().uuidString
    private var permissionSmokeProbe: PermissionSmokeProbe?
    private var webSmokeProvider: WebSearchMockProvider?
    private var wikiSmokeProvider: WikipediaSupplementMock?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let folder = testing ? FileManager.default.temporaryDirectory.appending(path: testID) : DonetStorage.root
        let defaults = testing ? UserDefaults(suiteName: testID)! : .standard
        if testing { defaults.removePersistentDomain(forName: testID) }
        if testing && CommandLine.arguments.contains("--ui-web-search") && !CommandLine.arguments.contains("--ui-web-live") {
            let mock = WebSearchMockProvider()
            webSmokeProvider = mock
            let wiki = WikipediaSupplementMock()
            wikiSmokeProvider = wiki
            let weather: any CurrentWeatherProviding =
                CommandLine.arguments.contains("--ui-weather-live") && CommandLine.arguments.contains("--ui-weather")
                ? OpenMeteoWeatherProvider() : WeatherSmokeProvider()
            session = Session(directory: folder, defaults: defaults, webSearchProvider: mock,
                              supplementalSearchProvider: wiki, weatherProvider: weather, webPageEvidence: WebPageMockProvider())
        } else if testing && CommandLine.arguments.contains("--ui-wake") {
            let mock = WakeMockDriver()
            wakeSmokeDriver = mock
            session = Session(directory: folder, defaults: defaults, wakeDriver: mock, settingsOpener: { _ in false })
        } else if testing && CommandLine.arguments.contains("--ui-permissions") {
            let probe = PermissionSmokeProbe()
            permissionSmokeProbe = probe
            session = Session(directory: folder, defaults: defaults, voice: Voice(permissionSource: probe, audioInputAvailable: probe.hasInput), settingsOpener: probe.open)
        } else {
            // The independent anonymous RU encyclopedia is a production
            // capability; existing isolated tests never acquire it by default.
            let wiki: (any WebSearchProvider)? = (!testing || CommandLine.arguments.contains("--ui-web-live")) ? WikipediaSearchProvider() : nil
            session = Session(directory: folder, defaults: defaults, supplementalSearchProvider: wiki)
        }
        session.canBeginDictation = { [weak self] in
            guard let self, NSApp.isActive else { return false }
            return self.panel?.isKeyWindow == true || (self.main?.isKeyWindow == true && self.session.page == .chats)
        }
        session.openMain = { [weak self] page in self?.open(page) }
        session.changeShortcut = { [weak self] key in self?.register(key) }
        session.closePopup = { [weak self] in self?.hide() }
        session.showPopup = { [weak self] in self?.show() }
        session.resize = { [weak self] in self?.resize() }
        session.wake.safeNow = { [weak self] in self?.wakeContext().canArm == true }
        session.wake.onActivation = { [weak self] in self?.show() }
        session.wake.onPermission = { [weak self] issue, explicit in
            guard let self, explicit else { return }
            // Preserve the earlier explicit permission UX, but a background
            // rearm never opens System Settings or modifies a chat draft.
            let pane = PrivacyPane(issue.kind)
            if self.session.automaticallyOpenedPanes.insert(pane).inserted {
                _ = pane.open(using: self.session.settingsOpener)
            }
        }
        installMenu()
        if !testing {
            installWakeSafetyObservers()
            hotkey.action = { [weak self] flag in self?.hotkeyChanged(flag) }
            register(session.shortcut)
        }
        keyboard = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { [weak self] event in
            let down = event.type == .keyDown
            let space = event.keyCode == kVK_Space
            let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
            let paste = down && flags == .command && event.charactersIgnoringModifiers?.lowercased() == "v"
            guard paste || space || (down && event.keyCode == kVK_Escape) else { return event }
            let handled = MainActor.assumeIsolated {
                guard let self else { return false }
                if paste { return self.pasteInComposer() }
                // Some input sources send the combination to the focused text field
                // instead of routing it through the Carbon global handler.
                if space {
                    let expected: NSEvent.ModifierFlags = switch self.session.shortcut {
                    case .option: .option
                    case .control: .control
                    case .both: [.option, .control]
                    case .shift: [.option, .shift]
                    }
                    guard down ? flags == expected : self.hold != nil else { return false }
                    self.hotkeyChanged(down)
                    return true
                }
                if self.session.voice.captureActive &&
                    (self.panel?.isKeyWindow == true || self.main?.isKeyWindow == true) {
                    self.session.voice.stop()
                    return true
                }
                guard self.panel?.isKeyWindow == true else { return false }
                if self.session.busy || self.session.approval != nil { self.session.cancel() }
                else { self.hide() }
                return true
            }
            return handled ? nil : event
        }
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.normal, .warning, .critical], queue: .main)
        source.setEventHandler { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                let severe = !(self.pressure?.data ?? []).intersection([.warning, .critical]).isEmpty
                self.setWakeBarrier(.pressure, active: severe)
                if severe {
                    if self.panel?.isVisible == false { self.panel = nil }
                    if self.main?.isVisible == false { self.main = nil }
                    await self.session.archive?.releaseModels()
                }
            }
        }
        pressure = source
        source.resume()
        if testing {
            Task { await self.testUI(folder, defaults: defaults) }
        } else if CommandLine.arguments.contains("--panel") && session.onboarded {
            show()
        } else if !session.onboarded || CommandLine.arguments.contains("--window") {
            open(.chats)
        } else {
            // Warm the lightweight input surface. A previously saved wake
            // opt-in may rearm later, but it will never request TCC on launch.
            _ = makePanel()
        }
        observeWakeContext()
        observeWakeIndicator()
    }

    private func installMenu() {
        let bar = NSMenu()
        let app = bar.addItem(withTitle: "Donet", action: nil, keyEquivalent: "")
        let menu = NSMenu()
        menu.addItem(withTitle: "Настройки…", action: #selector(settings), keyEquivalent: ",").target = self
        menu.addItem(withTitle: "Закрыть окно", action: #selector(closeKey), keyEquivalent: "w").target = self
        menu.addItem(withTitle: "Завершить Donet", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        app.submenu = menu
        let edit = bar.addItem(withTitle: "Правка", action: nil, keyEquivalent: "")
        let editMenu = NSMenu(title: "Правка")
        for (name, selector, key) in [("Отменить", "undo:", "z"), ("Вернуть", "redo:", "Z"), ("Вырезать", "cut:", "x"),
                                       ("Копировать", "copy:", "c"), ("Вставить", "paste:", "v"), ("Выбрать всё", "selectAll:", "a")] {
            let item = editMenu.addItem(withTitle: name, action: Selector(selector), keyEquivalent: key)
            if selector == "paste:" { item.action = #selector(pasteKey); item.target = self }
        }
        edit.submenu = editMenu
        NSApp.mainMenu = bar
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        updateWakeIndicator()
        item.button?.target = self
        item.button?.action = #selector(menuClick)
        item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
    }

    private func updateWakeIndicator() {
        let status = session.wake.status
        let title = "Donet · " + WakeControl.title + " · " + status.title
        let symbol: String = switch status {
        case .listening: "mic.fill"
        case .preparing, .authorizing: "mic.circle"
        case .paused, .needsPermission, .failed: "mic.slash"
        case .off: "d.circle"
        }
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
            ?? NSImage(systemSymbolName: "atom", accessibilityDescription: title)
        image?.isTemplate = true
        item.button?.image = image
        item.button?.setAccessibilityLabel(title)
        item.button?.toolTip = title + " · правый клик для меню"
    }

    private func observeWakeIndicator() {
        guard !wakeFinished else { return }
        let watch = withObservationTracking {
            updateWakeIndicator()
            return session.wake.enabled && (session.wake.status == .listening || session.wake.status == .preparing || session.wake.status == .paused(.system) || session.wake.status == .paused(.work))
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.observeWakeIndicator() }
        }
        if watch && wakeWatchdog == nil {
            wakeWatchdog = Task { [weak self] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(1)) } catch { return }
                    guard let self, self.session.wake.enabled else { return }
                    self.refreshWakeContext()
                }
            }
        } else if !watch {
            wakeWatchdog?.cancel()
            wakeWatchdog = nil
        }
    }

    /// Public session/sleep notifications plus a lock check on each attempt.
    /// The lock events and dictionary flag are supplemental, best-effort macOS
    /// signals; a missing console session fails closed. No desktop capture.
    private func consoleUsable() -> Bool {
        guard let info = CGSessionCopyCurrentDictionary() as? [String:Any],
              info[kCGSessionOnConsoleKey as String] as? Bool == true else { return false }
        return info["CGSSessionScreenIsLocked"] as? Bool != true && CGDisplayIsAsleep(CGMainDisplayID()) == 0
    }

    private func wakeContext() -> WakeContext {
        let language = session.language
        let reason: WakePause?
        if wakeFinished || !session.onboarded || (testing && !CommandLine.arguments.contains("--ui-wake")) { reason = .notReady }
        else if session.privateMode { reason = .privateMode }
        else if !wakeBarriers.subtracting([.pressure]).isEmpty || (!testing && !consoleUsable()) { reason = .system }
        else if wakeBarriers.contains(.pressure) { reason = .pressure }
        else if session.voice.speaking || session.voice.assets.installing ||
                    (session.voice.captureActive && !session.voice.awaitingWakePhrase) { reason = .otherVoice }
        else if session.busy || session.approval != nil || session.loadingAttachment ||
                    session.queue.laneOccupied || session.queue.runningCount > 0 || session.queue.draftingWorkflow ||
                    session.engine.hasActiveGeneration { reason = .work }
        else if wakeMenuTracking { reason = .menu }
        else if panel?.isVisible == true || main?.isKeyWindow == true || NSApp.modalWindow != nil || hold != nil { reason = .window }
        else { reason = nil }
        return WakeContext(language: language, pause: reason)
    }

    private func refreshWakeContext() {
        guard session != nil, !wakeFinished else { return }
        session.wake.updateContext(wakeContext())
    }

    private func observeWakeContext() {
        guard !wakeFinished else { return }
        let context = withObservationTracking {
            wakeContext()
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.observeWakeContext() }
        }
        session.wake.updateContext(context)
    }

    private func setWakeBarrier(_ barrier: WakeBarrier, active: Bool) {
        if active { wakeBarriers.insert(barrier) }
        else { wakeBarriers.remove(barrier) }
        refreshWakeContext()
        // Existing foreground dictation also stops on sleep, lock or user
        // session deactivation. Memory pressure only suspends wake.
        if active && barrier != .pressure { session.voice.stop() }
    }

    private func installWakeSafetyObservers() {
        let center = NSWorkspace.shared.notificationCenter
        let events: [(Notification.Name, WakeBarrier, Bool)] = [
            (NSWorkspace.willSleepNotification, .sleeping, true),
            (NSWorkspace.didWakeNotification, .sleeping, false),
            (NSWorkspace.screensDidSleepNotification, .displaySleeping, true),
            (NSWorkspace.screensDidWakeNotification, .displaySleeping, false),
            (NSWorkspace.sessionDidResignActiveNotification, .inactiveSession, true),
            (NSWorkspace.sessionDidBecomeActiveNotification, .inactiveSession, false)
        ]
        for (name, barrier, active) in events {
            sleepObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.setWakeBarrier(barrier, active: active) }
            })
        }
        let distributed = DistributedNotificationCenter.default()
        for (name, active) in [("com.apple.screenIsLocked", true), ("com.apple.screenIsUnlocked", false)] {
            lockObservers.append(distributed.addObserver(forName: .init(name), object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.setWakeBarrier(.locked, active: active) }
            })
        }
    }

    @objc private func toggleWakePhrase() {
        refreshWakeContext()
        session.wake.setEnabled(!session.wake.enabled)
    }

    @objc private func retryWakePhrase() {
        refreshWakeContext()
        session.wake.retry()
    }
    @objc private func openWakePermission() { session.openWakePermissionSettings() }

    private func makeStatusMenu() -> NSMenu {
        let menu = NSMenu()
        menu.delegate = self
        menu.autoenablesItems = false
        let wake = menu.addItem(withTitle: WakeControl.title, action: #selector(toggleWakePhrase), keyEquivalent: "")
        wake.target = self
        wake.state = session.wake.enabled ? .on : .off
        wake.isEnabled = true
        wake.toolTip = "Постоянное включение до отключения, сохраняется при перезапуске. На Mac, без истории/облака."
        menu.addItem(withTitle: session.wake.status.title, action: nil, keyEquivalent: "").isEnabled = false
        if case .failed(let reason) = session.wake.status {
            menu.addItem(withTitle: reason, action: nil, keyEquivalent: "").isEnabled = false
        }
        if session.wake.enabled && session.wake.status.fault {
            let retry = menu.addItem(withTitle: "Повторить голосовую активацию", action: #selector(retryWakePhrase), keyEquivalent: "")
            retry.target = self
            retry.isEnabled = true
        }
        if let issue = session.wake.permissionIssue {
            let open = menu.addItem(withTitle: "Открыть «\(issue.kind.title)»…", action: #selector(openWakePermission), keyEquivalent: "")
            open.target = self
            open.isEnabled = true
        } else if let permissionPane = session.voice.pendingPermission.map(PrivacyPane.init) ?? session.permissionGuidance?.pane {
            let open = menu.addItem(withTitle: "Открыть «\(permissionPane.title)»…", action: #selector(openPermissionSettings), keyEquivalent: "")
            open.target = self
            open.isEnabled = true
        }
        menu.addItem(.separator())
        menu.addItem(withTitle: "Открыть Donet", action: #selector(home), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Настройки…", action: #selector(settings), keyEquivalent: ",").target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: "Завершить Donet", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        return menu
    }

    @objc private func menuClick() {
        if NSApp.currentEvent?.type == .rightMouseUp || NSApp.currentEvent?.modifierFlags.contains(.control) == true {
            wakeMenuTracking = true
            refreshWakeContext()
            item.menu = makeStatusMenu()
            item.button?.performClick(nil)
        } else if panel?.isVisible == true { hide() } else { show() }
    }

    func menuDidClose(_ menu: NSMenu) {
        item.menu = nil
        wakeMenuTracking = false
        refreshWakeContext()
    }
    @objc private func settings() { open(.settings) }
    @objc private func openPermissionSettings() { session.openCurrentPermissionSettings() }
    @objc private func home() { open(.chats) }
    // Only a user-invoked paste in the focused compose input inspects the clipboard.
    private func pasteInComposer() -> Bool {
        let compact = panel?.isKeyWindow == true && session.compactComposerFocused
        let regular = main?.isKeyWindow == true && session.mainComposerFocused && session.page == .chats && session.onboarded
        guard compact || regular else { return false }
        return session.pasteImage(NSPasteboard.general)
    }

    @objc private func pasteKey() {
        if !pasteInComposer() { NSApp.sendAction(#selector(NSText.paste(_:)), to: nil, from: self) }
    }

    @objc private func closeKey() { if panel?.isKeyWindow == true { hide() } else { NSApp.keyWindow?.performClose(nil) } }
    private func register(_ shortcut: Shortcut) {
        let ok = hotkey.register(shortcut)
        session.shortcutError = ok ? "" : "Сочетание \(shortcut.rawValue) занято. Выберите другое в настройках."
        if !ok { session.notices = session.shortcutError }
        else if session.notices.hasPrefix("Сочетание ") { session.notices = "" }
    }

    private func hotkeyChanged(_ down: Bool) {
        if down {
            guard hold == nil else { return }
            previouslyVisible = panel?.isVisible == true
            if !previouslyVisible { show() }
            held = false
            hold = Task {
                do {
                    try await Task.sleep(for: .milliseconds(480))
                    guard panel?.isKeyWindow == true, !session.busy, session.approval == nil else { return }
                    held = true
                    session.dictate(pushToTalk: true)
                } catch { }
            }
        } else {
            guard hold != nil else { return }
            hold?.cancel()
            hold = nil
            if held { session.voice.finish() }
            else if previouslyVisible { hide() }
            held = false
            refreshWakeContext()
        }
    }
    private func target() {
        if let app = NSWorkspace.shared.frontmostApplication, app.processIdentifier != getpid() { session.target = app }
    }

    private func makePanel() -> Popup {
        if let panel { return panel }
        let popup = Popup(contentRect: NSRect(x: 0, y: 0, width: 676, height: 118), styleMask: [.borderless, .fullSizeContentView],
                          backing: .buffered, defer: false)
        popup.title = "Donet · Быстрый запрос"
        popup.identifier = .init("aura.popup")
        popup.level = .floating
        popup.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        popup.isFloatingPanel = true
        popup.hidesOnDeactivate = false
        popup.isOpaque = false
        popup.backgroundColor = .clear
        popup.hasShadow = true
        popup.isMovableByWindowBackground = true
        popup.animationBehavior = .none
        popup.isReleasedWhenClosed = false
        popup.delegate = self
        let view = NSHostingView(rootView: QuickPanel(state: session))
        view.sizingOptions = []
        popup.contentView = view
        self.panel = popup
        return popup
    }
    private var height: CGFloat {
        if let preview = session.approval?.webSearchPreview {
            let available = max(140, ((panel?.screen ?? NSScreen.main)?.visibleFrame.height ?? 700) - 24)
            let desired = session.webApprovalMeasuredHeight.map { $0 + 36 } ?? preview.estimatedPanelHeight
            return min(available, max(200, desired))
        }
        if session.approval?.webAutoConsent == true {
            let available = max(140, ((panel?.screen ?? NSScreen.main)?.visibleFrame.height ?? 700) - 24)
            return min(available, max(155, (session.webApprovalMeasuredHeight ?? 164) + 36))
        }
        return (session.expanded ? 393 : 118) + (session.draftImageVisible ? 76 : 0)
            + (session.loadingAttachment || !session.attachmentIssue.isEmpty ? 48 : 0)
            + (session.voice.pendingPermission == nil ? 0 : 50)
            + ((session.webSearchEnabled || session.webAutoSearchEnabled) ? 24 : 0)
            + session.manualWebDraftAdditionalHeight
    }
    private func show() {
        session.wake.suspend(.window)
        if session.voice.awaitingWakePhrase { session.voice.stop() }
        guard session.onboarded else { open(.chats); return }
        target()
        let popup = makePanel()
        if let frame = (NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main)?.visibleFrame {
            popup.setFrame(NSRect(x: frame.midX - 338, y: max(frame.minY + 12, frame.maxY - frame.height * 0.235 - height), width: 676, height: height), display: false)
        }
        NSApp.activate(ignoringOtherApps: true)
        popup.makeKeyAndOrderFront(nil)
        popup.invalidateShadow()
        session.focus = UUID()
        refreshWakeContext()
    }

    private var panelResizeScheduled = false
    private func resize() {
        guard !panelResizeScheduled, panel?.isVisible == true else { return }
        panelResizeScheduled = true
        // Geometry and session updates can arrive together (especially while
        // a measured approval replaces its estimated height). Fit the latest
        // content once on the next actor turn, keeping the top edge stable.
        // Animating the AppKit frame itself forced the entire hosting view to
        // re-lay out on every frame, and competing callbacks restarted it.
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.panelResizeScheduled = false
            guard let panel = self.panel, panel.isVisible else { return }
            let wanted = self.height
            guard abs(panel.frame.height - wanted) >= 1 else { return }
            let bottom = panel.screen?.visibleFrame.minY ?? 0
            var frame = panel.frame
            frame.origin.y = max(bottom + 8, frame.maxY - wanted)
            frame.size.height = wanted
            panel.setFrame(frame, display: true, animate: false)
        }
    }
    private func hide() {
        if session.voice.captureActive { session.voice.stop() }
        panel?.orderOut(nil)
        refreshWakeContext()
    }
    func windowDidBecomeKey(_ notification: Notification) { refreshWakeContext() }
    func windowDidResignKey(_ notification: Notification) {
        guard (notification.object as? NSWindow) === panel else { refreshWakeContext(); return }
        // A macOS authorization sheet may temporarily take the key window.
        // Keep the pending request alive; audio starts only if the input window
        // is active again when the user finishes authorizing.
        if session.voice.pendingPermission != nil || session.webModeMenuOpen { refreshWakeContext(); return }
        // Isolated web GUI smoke is driven by posted test-window events; the
        // user's unrelated foreground activity must not dismiss those windows.
        // Normal application focus-loss behavior is unchanged.
        if testing && CommandLine.arguments.contains("--ui-web-search") { refreshWakeContext(); return }
        if NSApp.modalWindow == nil { hide() }
        refreshWakeContext()
    }
    func applicationDidBecomeActive(_ notification: Notification) {
        refreshWakeContext()
    }

    func applicationDidResignActive(_ notification: Notification) {
        if session.voice.captureActive && !session.voice.awaitingWakePhrase && session.voice.pendingPermission == nil {
            session.voice.stop()
        }
        refreshWakeContext()
    }
    private func open(_ page: Page) {
        session.wake.suspend(.window)
        target()
        hide()
        session.page = page
        if main == nil {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 996, height: 692),
                                  styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
            window.title = "Donet"
            window.toolbarStyle = .unified
            window.isReleasedWhenClosed = false
            window.delegate = self
            window.contentView = NSHostingView(rootView: Workspace(state: session))
            window.minSize = NSSize(width: 810, height: 580)
            window.center()
            main = window
        }
        NSApp.activate(ignoringOtherApps: true)
        main?.makeKeyAndOrderFront(nil)
        session.focus = UUID()
        refreshWakeContext()
    }
    func windowDidMiniaturize(_ notification: Notification) {
        if (notification.object as? NSWindow) === main, session.voice.captureActive {
            session.voice.stop()
        }
        refreshWakeContext()
    }
    func windowDidDeminiaturize(_ notification: Notification) { refreshWakeContext() }
    func windowWillClose(_ notification: Notification) {
        if (notification.object as? NSWindow) === main, session.voice.captureActive {
            session.voice.stop()
        }
        Task { @MainActor [weak self] in self?.refreshWakeContext() }
    }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        open(.chats)
        return true
    }
    func applicationWillTerminate(_ notification: Notification) {
        wakeFinished = true
        wakeWatchdog?.cancel()
        wakeWatchdog = nil
        session.wake.shutdown()
        session.cancel()
        hotkey.stop()
        if let keyboard { NSEvent.removeMonitor(keyboard) }
        pressure?.cancel()
        let center = NSWorkspace.shared.notificationCenter
        sleepObservers.forEach { center.removeObserver($0) }
        sleepObservers.removeAll()
        let distributed = DistributedNotificationCenter.default()
        lockObservers.forEach { distributed.removeObserver($0) }
        lockObservers.removeAll()
    }

    private func testUI(_ folder: URL, defaults: UserDefaults) async {
        // Temporary, isolated session. No TCC prompts, network, hotkey registration or user files.
        var failures: [String] = []
        func check(_ ok: Bool, _ label: String) { if !ok { failures.append(label) } }
        open(.chats)
        try? await Task.sleep(for: .milliseconds(300))
        check(main?.isVisible == true && session.onboarded == false, "onboarding")
        if CommandLine.arguments.contains("--ui-cloud-keys") {
            main?.orderOut(nil)
            do {
                try await CloudKeyFormSmoke.run(directory: folder.appending(path:"synthetic-cloud"), defaults: defaults)
                print("BYOK synthetic native form: PASS")
            } catch { failures.append("BYOK native form: \(error)") }
            defaults.removePersistentDomain(forName: testID)
            try? FileManager.default.removeItem(at: folder)
            print("UI failures:", failures)
            exit(failures.isEmpty ? 0 : 1)
        }
        if CommandLine.arguments.contains("--ui-performance") {
            session.onboarded = true
            main?.orderOut(nil)
            hide()
            let measured = await IdlePerformanceSmoke.run(showAndFlush: {
                self.hotkeyChanged(true)
                self.hotkeyChanged(false)
                self.panel?.display()
                CATransaction.flush()
                return self.panel?.isVisible == true
            }, hide: { self.hide() })
            defaults.removePersistentDomain(forName: testID)
            try? FileManager.default.removeItem(at: folder)
            exit(measured && failures.isEmpty ? 0 : 1)
        }
        if CommandLine.arguments.contains("--ui-fresh") {
            // Explicitly simulate a new Mac without inheriting any installed
            // MLX/GGUF path. Session's isolated engine has no system Keychain.
            var fresh = session.config
            fresh.mode = .local
            fresh.localModel = .mlx
            fresh.mlxPythonPath = folder.appending(path: "Runtime/missing-python").path
            fresh.mlxModelPath = folder.appending(path: "Models/missing-model").path
            fresh.llamaPath = folder.appending(path: "Runtime/missing-llama").path
            fresh.ggufPath = folder.appending(path: "Models/missing.gguf").path
            session.config = fresh
            let inspection = await session.engine.inspectMLX(settings: fresh)
            check(inspection.info == nil && inspection.failure != nil, "fresh-model-not-installed")
            check(!(await session.engine.hasKey(settings: fresh)), "fresh-no-keychain")
            check(DonetStorage.root(in: folder.appending(path: "ApplicationSupport")).lastPathComponent == "Donet", "fresh-donet-storage")
            print("Fresh profile: no installed model/runtime, no API key, Donet storage selected")
        }
        if CommandLine.arguments.contains("--ui-usability"), let main {
            let why = await UsabilitySmoke.run(window: main, session: session) { self.show(); return self.panel }
            if let why { failures.append(why) }
            if why == nil {
                hide(); main.orderOut(nil)
                let menu=makeStatusMenu()
                let index=menu.indexOfItem(withTitle:"Открыть Donet")
                if index >= 0 { menu.performActionForItem(at:index) }
                check(index >= 0 && main.isVisible && session.page == .chats, "menu-bar-recovery")
            }
            print("Usability UI failures",failures)
            defaults.removePersistentDomain(forName: testID)
            try? FileManager.default.removeItem(at: folder)
            exit(failures.isEmpty ? 0 : 1)
        }
        session.onboarded = true
        session.config.mode = .local
        if let failure = await DesignSmoke.inspect(main, session: session) { failures.append(failure) }
        for page in Page.allCases {
            if page == .tools { main?.appearance = NSAppearance(named: .aqua) }
            session.page = page
            try? await Task.sleep(for: .milliseconds(110))
            main?.displayIfNeeded()
            check(main?.contentView?.bounds.width ?? 0 >= 810, page.rawValue)
        }
        main?.appearance = nil // inherit --light or system appearance after tools QA
        main?.orderOut(nil)
        session.page = .chats
        var samples: [Double] = []
        for _ in 0..<6 {
            let t = CACurrentMediaTime()
            show()
            panel?.display()
            CATransaction.flush()
            samples.append((CACurrentMediaTime() - t) * 1000)
            try? await Task.sleep(for: .milliseconds(80))
            check(panel?.isVisible == true, "panel")
            hide()
        }
        show()
        try? await Task.sleep(for: .milliseconds(200))
        session.request = "который час"
        session.submit()
        try? await Task.sleep(for: .milliseconds(550))
        check(session.issue.isEmpty && !session.answer.isEmpty && (panel?.frame.height ?? 0) > 350, "local tool")
        session.newThread()
        session.request = "буфер обмена"
        session.submit()
        check(session.approval != nil && session.answer.isEmpty, "approval")
        session.cancel()
        check(session.approval == nil && !session.busy, "cancel")
        let workflowSmoke = await session.workflowSmoke(directory: folder, live: false)
        print("Workflow UI smoke", workflowSmoke ?? "PASS")
        check(workflowSmoke == nil, "manual-workflow")
        session.privateMode = true
        session.request = "запомни тест"
        session.submit()
        check(!session.issue.isEmpty && session.facts.isEmpty, "private")
        if CommandLine.arguments.contains("--ui-mlx") {
            session.config.mode = .local
            session.config.localModel = .mlx
            session.config.temperature = 0
            session.config.maxOutputTokens = 96
            session.config.reasoning = false
            var automatic = session.config
            automatic.localModel = .automatic
            let selected = await session.engine.plan(prompt: "Привет", settings: automatic, privateMode: true)
            print("Model automatic route", selected.model, "available", selected.available)
            check(selected.available && selected.model.contains("MLX"), "automatic-uses-mlx")
            if CommandLine.arguments.contains("--ui-cleanup") {
                automatic.localModel = .llama
                let legacy = await session.engine.plan(prompt: "Привет", settings: automatic, privateMode: true)
                print("Legacy GGUF available", legacy.available, legacy.reason)
                check(!legacy.available, "removed-gguf-not-reported-available")
            }
            session.newThread()
            show()

            func ask(_ request: String, expected: String, label: String) async {
                let began = CACurrentMediaTime()
                session.request = request
                session.submit()
                var first: Double?
                while session.busy && CACurrentMediaTime() - began < 245 {
                    if first == nil && !session.answer.isEmpty { first = CACurrentMediaTime() - began }
                    try? await Task.sleep(for: .milliseconds(80))
                }
                if first == nil && !session.answer.isEmpty { first = CACurrentMediaTime() - began }
                print("MLX UI", label, "first-visible-s", first ?? -1, "total-s", CACurrentMediaTime() - began,
                      "answer", session.answer.debugDescription, "error", session.issue)
                check(!session.busy && session.issue.isEmpty && session.approval == nil &&
                      session.model.contains("MLX") && session.answer.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().contains(expected), label)
                if session.busy { session.cancel() }
            }
            if CommandLine.arguments.contains("--ui-mlx-cancel") {
                // Real worker, synthetic disposable turn, no user data or microphone.
                session.request = "List the integers from 1 through 200 in order, separated by spaces."
                session.submit()
                let begin = ContinuousClock.now
                var sawStreamingWorker = false
                while session.busy && begin.duration(to: .now) < .seconds(60) {
                    if session.engine.hasActiveGeneration && !session.answer.isEmpty {
                        sawStreamingWorker = true; break
                    }
                    try? await Task.sleep(for: .milliseconds(20))
                }
                session.cancel()
                let stop = ContinuousClock.now
                while session.engine.hasActiveGeneration && stop.duration(to: .now) < .seconds(8) {
                    try? await Task.sleep(for: .milliseconds(25))
                }
                check(sawStreamingWorker && !session.busy && !session.engine.hasActiveGeneration && session.turns.isEmpty,
                      "live-cancel-releases-worker-no-archived-turn")
                print("MLX live-cancel", "streaming:", sawStreamingWorker, "drained:", !session.engine.hasActiveGeneration,
                      "elapsed:", stop.duration(to: .now))
                session.newThread()
            }
            await ask("Сколько будет два плюс три? Ответь только одной цифрой.", expected: "5", label: "mlx-cold-russian")
            if !CommandLine.arguments.contains("--ui-mlx-quick") {
                await ask("Add four to your previous answer. Reply with one digit only.", expected: "9", label: "mlx-second-english")
                session.privateMode = false
                let started = CACurrentMediaTime()
                let workflowLive = await session.workflowSmoke(directory: folder, live: true)
                print("Workflow MLX UI", workflowLive ?? "PASS", "total-s", CACurrentMediaTime() - started)
                check(workflowLive == nil, "local-model-workflow")
            }
            // A synthetic crop proves the ephemeral local-only image route even
            // in CLOUD mode. No actual screen capture or TCC request is made.
            session.privateMode = false
            session.config.mode = .cloud
            session.newThread()
            if let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 256, pixelsHigh: 256,
                                             bitsPerSample: 8, samplesPerPixel: 3, hasAlpha: false, isPlanar: false,
                                             colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
               let pixels = bitmap.bitmapData {
                for row in 0..<bitmap.pixelsHigh {
                    for column in 0..<bitmap.pixelsWide {
                        let i = row * bitmap.bytesPerRow + column * 3
                        pixels[i] = 255
                        pixels[i + 1] = 0
                        pixels[i + 2] = 0
                    }
                }
                session.image = bitmap.representation(using: .png, properties: [:])
                check(session.image != nil, "synthetic-image")
                session.imageMustStayLocal = true
                await ask("What is the dominant color in this image? Answer with a single English color word.", expected: "red", label: "mlx-local-image")
                check(session.image == nil && !session.imageMustStayLocal && session.turns.isEmpty, "ephemeral-region-no-history")
            } else { check(false, "synthetic-image") }
        }
        if let permissionSmokeProbe {
            session.privateMode = false
            session.newThread()
            open(.chats)
            let result = await session.permissionSmoke(permissionSmokeProbe)
            main?.displayIfNeeded()
            print("Permission UI mock", result ?? "PASS")
            check(result == nil, "permission-routing")
        }
        if CommandLine.arguments.contains("--ui-web-search") {
            let live = CommandLine.arguments.contains("--ui-web-live")
            // Real local model + synthetic providers; never usable with the
            // real-network flag. Tests the model's typed uncertainty response.
            let modelProbe = !live && CommandLine.arguments.contains("--ui-web-auto-model-probe")
            func waitWeb(_ predicate: @escaping @MainActor () async -> Bool, seconds: Double = 8) async -> Bool {
                let deadline = ContinuousClock.now.advanced(by: .seconds(seconds))
                while !(await predicate()) && ContinuousClock.now < deadline {
                    try? await Task.sleep(for: .milliseconds(40))
                }
                return await predicate()
            }
            session.privateMode = false
            session.newThread()
            do {
                if live || modelProbe {
                    var configuration = AISettings()
                    configuration.mode = .local
                    configuration.localModel = .automatic
                    configuration.reasoning = false
                    configuration.temperature = 0
                    configuration.maxOutputTokens = 512
                    session.config = configuration
                } else {
                    session.config = try WebSearchSmokeFixture.settings(directory: folder, from: session.config)
                }
                hide()
                open(.chats)
                main?.setContentSize(NSSize(width: 810, height: 580))
                try? await Task.sleep(for: .milliseconds(350))
                if !live && !modelProbe && CommandLine.arguments.contains("--ui-web-menu-timing") {
                    for label in ["main", "quick"] {
                        if label == "quick" {
                            show()
                            try? await Task.sleep(for: .milliseconds(240))
                        }
                        for _ in 0..<8 {
                            let opened = await SearchModeMenuSmoke.drive(nil, in: label == "main" ? main : panel)
                            check(opened && !session.webModeMenuOpen && !session.webSearchEnabled &&
                                  !session.webAutoSearchEnabled && session.approval == nil, "native-menu-repeat-" + label)
                        }
                        let activeWindow = label == "main" ? main : panel
                        check(await SearchModeMenuSmoke.drive(.modeManual, in: activeWindow) &&
                              session.webSearchEnabled && !session.webAutoSearchEnabled && session.approval == nil,
                              "native-menu-manual-" + label)
                        check(await SearchModeMenuSmoke.drive(.modeOff, in: activeWindow) &&
                              !session.webSearchEnabled && !session.webAutoSearchEnabled && session.approval == nil,
                              "native-menu-off-" + label)
                    }
                    hide()
                    open(.chats)
                    try? await Task.sleep(for: .milliseconds(170))
                }
                if CommandLine.arguments.contains("--ui-weather") {
                    let real = CommandLine.arguments.contains("--ui-weather-live")
                    var missing = session.config
                    missing.mlxPythonPath = folder.appending(path: "missing-python").path
                    missing.mlxModelPath = folder.appending(path: "missing-model").path
                    session.config = missing
                    check(await SearchModeMenuSmoke.drive(.modeAuto, in: main), "weather-auto-menu")
                    check(await waitWeb { WebSearchClickAnchor.locate(.autoConsentConfirm, in: self.main) != nil }, "weather-permission-shown")
                    check(session.approval?.essentialSummary?.contains("Open-Meteo") == true, "weather-destination-shown")
                    check(WebSearchClickAnchor.press(.autoConsentConfirm, in: main) != nil, "weather-enable")
                    check(await waitWeb { self.session.webAutoSearchEnabled }, "weather-enabled")
                    let prompt = real ? "current weather in Helsinki, Finland" : "сколько градусов в тестограде?"
                    session.request = prompt
                    let start = ContinuousClock.now
                    check(await waitWeb { WebSearchClickAnchor.fullyVisible(.send, in: self.main) }, "weather-send-visible")
                    check(WebSearchClickAnchor.press(.send, in: main) != nil, "weather-send")
                    check(await waitWeb({ !self.session.busy && (!self.session.answer.isEmpty || !self.session.issue.isEmpty) }, seconds: 12), "weather-finished")
                    let done = !session.answer.isEmpty && session.issue.isEmpty && session.webSources.first?.evidence == .weatherData
                    check(done && !session.engine.hasActiveGeneration, "weather-provider-answer")
                    print("Weather main", real ? "LIVE synthetic city" : "mock", "ok:", done, "elapsed:", ContinuousClock.now - start,
                          "output:", session.answer, "issue:", session.issue)
                    if let mock = webSmokeProvider { check(await mock.queries.isEmpty, "weather-no-general-search") }
                    if !real {
                        // Every surface uses the *same* Russian utterances, the
                        // same opted-in Session and actual Send controls. A
                        // model-less fixture detects any accidental fallthrough
                        // to MLX, and the mock accepts only the explicit test city.
                        let forms = ["какая щас погода в Хельсинки?", "какая сейчас погода в Хельсинки?", "сколько градусов в Хельсинки?"]
                        func weatherForms(_ label: String, in window: NSWindow?) async {
                            for (index, text) in forms.enumerated() {
                                session.newThread()
                                check(session.webAutoSearchEnabled, "weather-auto-persist-" + label)
                                session.request = text
                                let began = ContinuousClock.now
                                check(await waitWeb { WebSearchClickAnchor.fullyVisible(.send, in: window) }, "weather-send-visible-\(label)-\(index)")
                                check(WebSearchClickAnchor.press(.send, in: window) != nil, "weather-send-\(label)-\(index)")
                                let completed = await waitWeb {
                                    !self.session.busy && (!self.session.answer.isEmpty || !self.session.issue.isEmpty)
                                }
                                let matched = completed && session.issue.isEmpty &&
                                    session.turns.last?.question == text &&
                                    session.turns.last?.webSources?.first?.evidence == .weatherData &&
                                    session.answer.contains("Хельсинки") && session.answer.contains("°C") &&
                                    !session.engine.hasActiveGeneration
                                check(matched, "weather-matched-\(label)-\(index)")
                                print("Weather forms", label, "case", index, "ok:", matched,
                                      "elapsed:", ContinuousClock.now - began, "issue:", session.issue)
                            }
                        }
                        await weatherForms("main-window", in: main)
                        // The user may call either a maximized or a native
                        // macOS full-screen window "full screen". Test true
                        // full-screen when the isolated window supports it;
                        // if not, at least exercise maximal window geometry.
                        if let window = main, CommandLine.arguments.contains("--ui-weather-layout") {
                            let original = window.frame
                            window.collectionBehavior.insert(.fullScreenPrimary)
                            window.toggleFullScreen(nil)
                            let entered = await waitWeb({ window.styleMask.contains(.fullScreen) }, seconds: 5)
                            print("Weather full screen transition:", entered)
                            if entered {
                                try? await Task.sleep(for: .milliseconds(550))
                                await weatherForms("native-fullscreen", in: window)
                                window.toggleFullScreen(nil)
                                check(await waitWeb({ !window.styleMask.contains(.fullScreen) }, seconds: 5), "weather-exit-fullscreen")
                                try? await Task.sleep(for: .milliseconds(550))
                            } else {
                                // Some isolated AppKit/Space configurations can
                                // refuse full-screen. This is reported verbatim,
                                // and the enlarged state is independently tested.
                                if let screen = window.screen {
                                    window.setFrame(screen.visibleFrame, display: true)
                                    await weatherForms("maximized-window", in: window)
                                } else { check(false, "weather-no-screen") }
                            }
                            window.setFrame(original, display: true)
                        }
                        session.newThread()
                        main?.orderOut(nil); show()
                        check(await waitWeb { WebSearchClickAnchor.fullyVisible(.toggle, in: self.panel) }, "weather-compact")
                        await weatherForms("compact-panel", in: panel)
                        // Manual selection and disclosure must remain separately
                        // functional, including with the colloquial formulation.
                        session.turnWebSearchOff(); session.newThread()
                        check(await waitWeb { !self.panelResizeScheduled &&
                            abs((self.panel?.frame.height ?? 0) - self.height) < 1 &&
                            WebSearchClickAnchor.fullyVisible(.toggle, in: self.panel) }, "weather-manual-toggle-rendered")
                        check(WebSearchClickAnchor.press(.toggle, in: panel) != nil, "weather-manual-enable")
                        check(await waitWeb { self.session.webSearchEnabled }, "weather-manual-selected")
                        session.request = forms[0]
                        check(await waitWeb { self.session.webManualPresentedDraft?.preview.isWeather == true &&
                            WebSearchClickAnchor.fullyVisible(.send, in: self.panel) }, "weather-compact-disclosure")
                        check(WebSearchClickAnchor.press(.send, in: panel) != nil, "weather-compact-send")
                        check(await waitWeb { self.session.webSources.first?.evidence == .weatherData && !self.session.busy }, "weather-compact-result")
                        check(session.approval == nil && session.issue.isEmpty && session.answer.contains("°C"), "weather-compact-answer")
                        if let mock = webSmokeProvider { check(await mock.queries.isEmpty, "weather-forms-no-general-search") }
                    }
                } else if modelProbe || (live && CommandLine.arguments.contains("--ui-web-auto-live")) {
                    check(await SearchModeMenuSmoke.drive(.modeAuto, in: main), "live-auto-native-menu")
                    check(await waitWeb { self.session.approval?.webAutoConsent == true }, "live-auto-consent-screen")
                    main?.displayIfNeeded()
                    check(await waitWeb({ WebSearchClickAnchor.locate(.autoConsentConfirm, in: self.main) != nil }, seconds: 4), "live-auto-consent-rendered")
                    check(WebSearchClickAnchor.press(.autoConsentConfirm, in: main) != nil, "live-auto-consent-button")
                    check(await waitWeb { self.session.webAutoSearchEnabled && self.session.approval == nil }, "live-auto-consented")
                    let query = modelProbe ? "Чё такое вообще фравелонтный фотосинтез?" :
                        (CommandLine.arguments.first(where: { $0.hasPrefix("--web-query=") }).map { String($0.dropFirst(12)) }
                        ?? "Найди историю жлезнодорожного транспорта")
                    if session.webAutoSearchEnabled && session.isEligibleAutoSearch(query) &&
                        (modelProbe ? !WebAutoSearchPolicy.needsFreshSearch(query) : WebAutoSearchPolicy.needsFreshSearch(query)) {
                        session.request = query
                        session.submit()
                        check(await waitWeb({ !self.session.busy }, seconds: 120), "live-auto-finished")
                        let success = session.issue.isEmpty && !session.answer.isEmpty && !session.webSources.isEmpty && session.model.contains("MLX")
                        if modelProbe, let web = webSmokeProvider {
                            let queries = await web.queries
                            check(queries.count == 1 && success && session.approval == nil &&
                                !session.answer.contains(WebAutoSearchPolicy.signal) && !session.answer.isEmpty && session.issue.isEmpty,
                                "live-auto-model-probe")
                            let rewritten = session.webAutoTransportPreview?.refinementNote?.contains("локальной моделью") == true
                            let planned = session.webAutoTransportPreview?.primary.query
                            print("LOCAL MODEL PROBE", "mock search calls:", queries.count, "rewrite accepted:", rewritten,
                                  "planned:", planned ?? "-", "answer:", session.answer.prefix(1200), "issue:", session.issue)
                            if CommandLine.arguments.contains("--ui-query-planner-real") {
                                // A real checkpoint can choose the honest
                                // fallback instead of a control object; verify
                                // the actual shorter payload and preserve its
                                // separately logged provenance without treating
                                // fallback as a model-authored rewrite.
                                check(planned != nil && planned != query && queries.first == planned &&
                                      session.turns.last?.question == query, "local-query-planner-real")
                            }
                        } else { check(success && session.approval == nil, "live-auto-grounded") }
                        print("LIVE AUTO WEB", "query:", query, "actual:", session.webAutoTransportPreview?.recipients.map { ($0.name, $0.query) } ?? [],
                              "success:", success, "answer:", session.answer.prefix(1400), "issue:", session.issue)
                        print("LIVE AUTO WEB SOURCES", session.webSources.map { ($0.title, $0.url.absoluteString, $0.evidence?.rawValue ?? "-") })
                    } else { check(false, "live-auto-not-authorized-or-eligible") }
                    session.turnWebSearchOff()
                } else {
                let width = WebSearchClickAnchor.press(.toggle, in: main)
                check(await waitWeb { self.session.webSearchEnabled }, "web-main-toggle")
                check(width != nil, "web-main-layout")
                let query = live ? (CommandLine.arguments.first(where: { $0.hasPrefix("--web-query=") }).map { String($0.dropFirst(12)) }
                    ?? "Официальная документация Swift язык программирования") : "Что такое Swift"
                session.request = query
                main?.displayIfNeeded()
                check(await waitWeb({ self.session.webManualPresentedDraft != nil &&
                    WebSearchClickAnchor.fullyVisible(.draft, in: self.main) &&
                    WebSearchClickAnchor.fullyVisible(.send, in: self.main) }, seconds: 4), "web-inline-draft-visible")
                let before = session.manualWebDraft
                check(before?.preview.primary.query == query || before?.original == query, "web-preview-exact")
                if let mock = webSmokeProvider {
                    check(await mock.queries.isEmpty, "web-no-network-before-send")
                    if let wiki = wikiSmokeProvider {
                        check(await wiki.queries.isEmpty, "wiki-no-network-before-send")
                        check(before?.preview.supplemental?.endpoint == wiki.previewDestination, "wiki-inline-destination")
                    }
                }
                if !live {
                    check(before?.direct == true && before?.preview.groups.map(\.query) == [query, "Swift"] &&
                          WebSearchClickAnchor.fullyVisible(.draftQuery, in: main), "web-main-inline-exact-topic")
                    check(session.approval == nil && WebSearchClickAnchor.locate(.confirm, in: main) == nil, "web-main-no-blocking-card")
                    WebSearchClickAnchor.snapshot("main-inline", in: main)
                }
                let send = WebSearchClickAnchor.press(.send, in: main)
                check(send != nil, "web-main-send")
                check(await waitWeb { self.session.webSearchTurn && !self.session.webSearchEnabled }, "web-main-send-started")
                if before?.direct == false {
                    // Only the legacy risk-review route may need a second click.
                    check(await waitWeb { self.session.approval?.webSearchPreview != nil }, "web-ambiguous-review")
                    check(WebSearchClickAnchor.press(.confirm, in: main) != nil, "web-ambiguous-confirm")
                } else {
                    check(session.approval == nil, "web-direct-no-confirmation")
                }
                check(await waitWeb({ !self.session.busy && self.session.approval == nil }, seconds: live ? 120 : 8), "web-request-finished")
                let success = session.issue.isEmpty && !session.answer.isEmpty && !session.webSources.isEmpty && session.model.contains("MLX")
                check(success && !session.webSearchEnabled, "web-local-answer")
                if live {
                    print("LIVE WEB", "query:", query, "success:", success, "answer:", session.answer.prefix(1400), "issue:", session.issue)
                    print("LIVE WEB SOURCES", session.webSources.map { ($0.title, $0.url.absoluteString, $0.evidence?.rawValue ?? "-") })
                } else if let mock = webSmokeProvider {
                    let queries = await mock.queries
                    check(session.answer == WebSearchSmokeFixture.expected && queries == [query], "web-synthetic-main-payload")
                    if let wiki = wikiSmokeProvider {
                        check(await wiki.queries == [WebDiscovery.encyclopediaTopic(query)], "wiki-exact-approved-topic")
                        check(session.webSources.first?.provider == wiki.displayName &&
                              session.webSources.contains { $0.provider == mock.displayName }, "web-wiki-attribution")
                    }
                    if let stored = try await session.archive?.history(thread: session.thread).first {
                        await session.select(stored)
                        try? await Task.sleep(for: .milliseconds(200))
                        main?.displayIfNeeded()
                        check(session.turns.first?.webSources?.count == 3 && WebSearchClickAnchor.locate(.sources, in: main) != nil,
                              "web-restored-sources-visible")
                    } else { check(false, "web-archive") }
                    session.newThread()
                    main?.orderOut(nil)
                    show()
                    try? await Task.sleep(for: .milliseconds(350))
                    check(await waitWeb({ WebSearchClickAnchor.fullyVisible(.toggle, in: self.panel) }, seconds: 4), "web-compact-toggle-rendered")
                    let compactWidth = WebSearchClickAnchor.press(.toggle, in: panel)
                    check(await waitWeb { self.session.webSearchEnabled }, "web-compact-toggle")
                    check(compactWidth != nil, "web-compact-layout")
                    session.request = "public programming documentation"
                    panel?.displayIfNeeded()
                    check(await waitWeb({ self.session.webManualPresentedDraft != nil && !self.panelResizeScheduled &&
                        abs((self.panel?.frame.height ?? 0) - self.height) < 1 &&
                        WebSearchClickAnchor.fullyVisible(.draft, in: self.panel) &&
                        WebSearchClickAnchor.fullyVisible(.send, in: self.panel) }, seconds: 4), "web-compact-inline")
                    let compactShortHeight = panel?.frame.height ?? 0
                    check(session.manualWebDraft?.direct == true && session.approval == nil && compactShortHeight < 340, "web-compact-no-card")
                    check(await mock.queries.count == 1, "web-compact-draft-no-network")
                    WebSearchClickAnchor.snapshot("compact-inline", in: panel)
                    let compactSend = WebSearchClickAnchor.press(.send, in: panel)
                    check(compactSend != nil, "web-compact-send")
                    check(await waitWeb { self.session.webSearchTurn && !self.session.webSearchEnabled }, "web-compact-started")
                    check(await waitWeb { !self.session.busy && self.session.approval == nil }, "web-compact-finished")
                    check(session.approval == nil && WebSearchClickAnchor.locate(.confirm, in: panel) == nil, "web-compact-no-confirmation")
                    check(session.answer == WebSearchSmokeFixture.expected && !session.webSearchEnabled, "web-compact-answer")
                    check(await mock.queries == [query, "public programming documentation"], "web-exact-two-mock-requests")
                    if let wiki = wikiSmokeProvider { check(await wiki.queries == [WebDiscovery.encyclopediaTopic(query)], "wiki-not-sent-for-english") }
                    print("Web UI mock", "main width:", width ?? 0, "compact width:", compactWidth ?? 0,
                          "sources:", session.webSources.count, "answer:", session.answer)
                    // Long public drafts remain inline; no hidden abbreviation,
                    // giant confirmation, or provider call before Send.
                    session.newThread()
                    show()
                    check(await waitWeb({ WebSearchClickAnchor.fullyVisible(.toggle, in: self.panel) }, seconds: 4), "web-long-toggle-rendered")
                    check(WebSearchClickAnchor.press(.toggle, in: panel) != nil, "web-long-toggle")
                    check(await waitWeb { self.session.webSearchEnabled }, "web-long-enabled")
                    let longQuery = String(("Почему происходит " + String(repeating: "исследование железных дорог и транспорта ", count: 12)).prefix(399))
                        .trimmingCharacters(in: .whitespaces)
                    session.request = longQuery
                    panel?.displayIfNeeded()
                    check(await waitWeb({ self.session.webManualPresentedDraft?.original == longQuery &&
                        WebSearchClickAnchor.fullyVisible(.draft, in: self.panel) }, seconds: 4), "web-long-inline-rendered")
                    check(session.manualWebDraft?.direct == true && session.manualWebDraft?.preview.groups.map(\.query) == [longQuery] &&
                        session.approval == nil, "web-long-exact-unmodified")
                    check(await mock.queries.count == 2, "web-long-no-network")
                    check(WebSearchClickAnchor.press(.toggle, in: panel) != nil, "web-long-off")
                    check(await waitWeb { !self.session.webSearchEnabled && self.session.request == longQuery }, "web-long-draft-preserved")
                    // A named-person synthetic query remains on the explicit
                    // risk-review boundary, with real Cancel and zero network.
                    check(WebSearchClickAnchor.press(.toggle, in: panel) != nil, "web-risk-toggle")
                    check(await waitWeb { self.session.webSearchEnabled }, "web-risk-enabled")
                    let risk = "Кто такой Вымышленный Испытатель?"
                    session.request = risk
                    check(await waitWeb({ self.session.manualWebDraft?.direct == false && !self.panelResizeScheduled &&
                        abs((self.panel?.frame.height ?? 0) - self.height) < 1 &&
                        WebSearchClickAnchor.fullyVisible(.send, in: self.panel) }, seconds: 4), "web-risk-inline")
                    check(WebSearchClickAnchor.press(.send, in: panel) != nil, "web-risk-send")
                    check(await waitWeb { self.session.approval?.webSearchPreview != nil }, "web-risk-review-retained")
                    check(session.approval?.webSearchPreview?.groups.map(\.query) == [risk], "web-risk-exact")
                    check(await mock.queries.count == 2, "web-risk-before-approval-no-network")
                    check(await waitWeb({ WebSearchClickAnchor.fullyVisible(.cancel, in: self.panel) }, seconds: 4), "web-risk-cancel-rendered")
                    check(WebSearchClickAnchor.press(.cancel, in: panel) != nil, "web-risk-cancel")
                    check(await waitWeb { self.session.approval == nil && self.session.request == risk }, "web-risk-cancel-restores-draft")
                    check(await mock.queries.count == 2, "web-risk-cancel-no-network")
                    print("Manual web inline compact height:", compactShortHeight, "ordinary sends start directly; risk review retained")
                    session.newThread()
                    // Compact real UI: mode chooser -> explicit enablement.
                    show()
                    try? await Task.sleep(for: .milliseconds(300))
                    panel?.displayIfNeeded()
                    check(await waitWeb({ WebSearchClickAnchor.fullyVisible(.modes, in: self.panel) }, seconds: 4), "web-auto-menu-rendered")
                    check(await SearchModeMenuSmoke.drive(.modeAuto, in: panel), "web-auto-native-menu")
                    check(await waitWeb { self.session.approval?.webAutoConsent == true }, "web-auto-consent-visible")
                    check(!session.webAutoSearchEnabled, "web-auto-before-consent-off")
                    check(await mock.queries.count == 2, "web-auto-before-consent-no-network")
                    panel?.displayIfNeeded()
                    check(await waitWeb({ self.session.webApprovalMeasuredHeight != nil &&
                        !self.panelResizeScheduled && abs((self.panel?.frame.height ?? 0) - self.height) < 1 &&
                        WebSearchClickAnchor.fullyVisible(.autoConsentConfirm, in: self.panel) }, seconds: 4), "web-auto-card-visible")
                    let autoConsentHeight = panel?.frame.height ?? 0
                    check(autoConsentHeight > 0 && autoConsentHeight < 290, "web-auto-card-compact")
                    print("Compact auto opt-in height:", autoConsentHeight)
                    WebSearchClickAnchor.snapshot("compact-auto-consent", in: panel)
                    check(WebSearchClickAnchor.press(.autoConsentConfirm, in: panel) != nil, "web-auto-consent-button")
                    check(await waitWeb { self.session.webAutoSearchEnabled && self.session.approval == nil }, "web-auto-enabled")
                    session.request = "Что такое фотосинтез?"
                    session.submit()
                    check(await waitWeb { !self.session.busy }, "web-auto-known-complete")
                    check(session.answer == "Обычный локальный ответ.", "web-auto-known-local")
                    check(await mock.queries.count == 2, "web-auto-known-no-search")
                    let spoken = "Ну подскажи, чё вообще такое синтетический неизвестный термин?"
                    session.request = spoken
                    check(await waitWeb { WebSearchClickAnchor.fullyVisible(.send, in: self.panel) }, "web-auto-planner-send-visible")
                    check(WebSearchClickAnchor.press(.send, in: panel) != nil, "web-auto-planner-send")
                    check(await waitWeb { !self.session.busy && self.session.turns.last?.question == spoken }, "web-auto-planner-complete")
                    check(session.answer == WebSearchSmokeFixture.expected && session.approval == nil &&
                          session.webAutoTransportPreview?.primary.query == "синтетический неизвестный термин" &&
                          session.webAutoTransportPreview?.refinementNote?.contains("локальной моделью") == true,
                          "web-auto-planner-grounded")
                    check(await mock.queries.count == 3 && !session.answer.contains("donet_search") &&
                          !session.answer.contains(WebAutoSearchPolicy.signal), "web-auto-planner-exact-once")
                    check(await mock.queries.last == "синтетический неизвестный термин", "web-auto-planner-exact-query")
                    print("Local query planner GUI fixture:", session.webAutoTransportPreview?.primary.query ?? "-", "original preserved:", session.turns.last?.question == spoken)
                    // Switch to main chat for real failure/recovery buttons.
                    session.newThread()
                    hide()
                    open(.chats)
                    try? await Task.sleep(for: .milliseconds(300))
                    await mock.setResults([])
                    session.request = "Find public information about railway history"
                    session.submit()
                    check(await waitWeb { !self.session.busy && self.session.canEditFailedWebQuery }, "web-auto-empty")
                    check(session.answer.isEmpty && session.webSources.isEmpty, "web-auto-empty-no-fabrication")
                    main?.displayIfNeeded()
                    try? await Task.sleep(for: .milliseconds(250))
                    check(WebSearchClickAnchor.press(.editFailed, in: main) != nil, "web-auto-edit-button")
                    check(await waitWeb { self.session.webSearchEnabled && self.session.approval == nil && self.session.issue.isEmpty }, "web-auto-edit-draft")
                    check(await mock.queries.count == 4, "web-auto-edit-no-network")
                    session.request = "Напиши историю жлезнодорожной промышленности"
                    main?.displayIfNeeded()
                    check(await waitWeb({ self.session.webManualPresentedDraft?.preview.primary.query == "история железнодорожной промышленности" &&
                        WebSearchClickAnchor.fullyVisible(.draftQuery, in: self.main) }, seconds: 4), "web-refine-inline-exact")
                    check(session.approval == nil && session.manualWebDraft?.direct == true, "web-refine-no-card")
                    check(WebSearchClickAnchor.press(.draftOriginal, in: main) != nil, "web-refine-original-button")
                    check(await waitWeb { self.session.webManualPresentedDraft?.preview.primary.query == "Напиши историю жлезнодорожной промышленности" }, "web-refine-original-inline")
                    check(await mock.queries.count == 4, "web-refine-no-network")
                    session.cancel()
                    session.request = "Find public information about railway history"
                    session.submit()
                    check(await waitWeb { !self.session.busy && self.session.canAnswerFailedSearchLocally }, "web-auto-second-explicit-draft")
                    main?.displayIfNeeded()
                    try? await Task.sleep(for: .milliseconds(250))
                    check(WebSearchClickAnchor.press(.offlineAnswer, in: main) != nil, "web-auto-offline-button")
                    check(await waitWeb { !self.session.busy && !self.session.answer.isEmpty }, "web-auto-offline-complete")
                    check(session.answer == WebSearchSmokeFixture.offlineExpected && session.model.contains("без интернет-проверки") &&
                          session.webSources.isEmpty, "web-auto-offline-labeled")
                    check(await mock.queries.count == 5, "web-auto-offline-no-network")
                    check(await SearchModeMenuSmoke.drive(.modeOff, in: main), "web-auto-main-native-menu")
                    check(await waitWeb { !self.session.webAutoSearchEnabled && !self.session.webSearchEnabled }, "web-auto-off")
                    session.newThread()
                    print("Web auto / refinement / recovery UI smoke complete")
                }
                }
            } catch {
                print("Web UI setup failed", error.localizedDescription)
                check(false, "web-smoke-setup")
            }
        }
        if let mock = wakeSmokeDriver {
            func waitWake(_ predicate: () -> Bool, seconds: Double = 4) async -> Bool {
                let deadline = ContinuousClock.now.advanced(by: .seconds(seconds))
                while !predicate() && ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(25)) }
                return predicate()
            }
            check(!session.wake.enabled && mock.arms == 0 && mock.authorizations.isEmpty, "wake-off-at-launch")
            session.privateMode = false
            session.newThread()
            hide()
            open(.settings)
            try? await Task.sleep(for: .milliseconds(300))
            WakeToggleTestAnchor.reveal(in: main)
            try? await Task.sleep(for: .milliseconds(200))
            let settingsPress = WakeToggleTestAnchor.press(in: main)
            let settingEnabled = await waitWake { self.session.wake.enabled && mock.authorizations == [true] }
            check(settingsPress && settingEnabled && !mock.active, "wake-settings-on")
            var menu = makeStatusMenu()
            check(menu.item(at: 0)?.title == WakeControl.title && menu.item(at: 0)?.state == .on, "wake-menu-name-state")
            menu.performActionForItem(at: 0)
            check(!session.wake.enabled, "wake-menu-off")
            main?.orderOut(nil)
            hide()
            refreshWakeContext()
            menu = makeStatusMenu()
            menu.performActionForItem(at: 0)
            check(await waitWake { mock.active && self.session.wake.status == .listening }, "wake-menu-on-listening")
            let first = mock.arms
            mock.simulateWake()
            check(session.wake.enabled && !mock.active && panel?.isVisible == true, "wake-opens-panel-and-keeps-opt-in")
            hide()
            check(await waitWake { mock.active && mock.arms > first }, "wake-rearms-after-panel")
            let second = mock.arms
            mock.simulateEnd()
            check(await waitWake({ mock.active && mock.arms > second }, seconds: 5), "wake-rearms-after-natural-end")
            session.privateMode = true
            check(!mock.active && session.wake.enabled, "wake-private-stops")
            session.privateMode = false
            check(await waitWake { mock.active }, "wake-private-restores")
            setWakeBarrier(.locked, active: true)
            check(!mock.active && session.wake.enabled, "wake-locked-stops")
            setWakeBarrier(.locked, active: false)
            check(await waitWake { mock.active }, "wake-unlock-restores")
            session.busy = true
            check(!mock.active && session.wake.enabled, "wake-generation-stops")
            session.busy = false
            check(await waitWake { mock.active }, "wake-idle-restores")
            mock.simulateFailure()
            let failedArms = mock.arms
            try? await Task.sleep(for: .seconds(1))
            check(!mock.active && session.wake.status.fault && mock.arms == failedArms, "wake-fault-latched")
            menu = makeStatusMenu()
            check(menu.items.contains { $0.title == "Повторить голосовую активацию" }, "wake-retry-menu")
            menu.performActionForItem(at: 0)
            check(!session.wake.enabled && !mock.active, "wake-final-off")
            print("Wake UI", "Settings press:", settingsPress, "arms:", mock.arms, "explicit authorization attempts:", mock.authorizations.count, "final:", session.wake.status.title)
        }
        if CommandLine.arguments.contains("--ui-reasoning") {
            session.privateMode = false
            session.newThread()
            do {
                let live = CommandLine.arguments.contains("--ui-reasoning-live")
                var initial: AISettings
                if live {
                    initial = AISettings()
                    initial.mode = .local
                    initial.localModel = .automatic
                    initial.reasoning = false
                    initial.temperature = 0
                    initial.maxOutputTokens = 512
                } else {
                    initial = try ReasoningSmokeFixture.settings(directory: folder, from: session.config)
                }
                session.config = initial
                hide()
                open(.chats)
                main?.setContentSize(NSSize(width: 810, height: 580))
                try? await Task.sleep(for: .milliseconds(350))
                main?.displayIfNeeded()
                let mainWidth = ReasoningSmokeFixture.press(window: main)
                try? await Task.sleep(for: .milliseconds(250))
                let mainChanged = mainWidth != nil && session.config.reasoning == true
                check(mainChanged, "reasoning-main-press")
                if mainChanged {
                    let passed = live ? await ReasoningSmokeFixture.askLive(session, label: "on") :
                        await ReasoningSmokeFixture.ask(session, expecting: ReasoningSmokeFixture.on)
                    check(passed, "reasoning-next-chat-on")
                }
                session.newThread()
                main?.orderOut(nil)
                show()
                try? await Task.sleep(for: .milliseconds(350))
                panel?.displayIfNeeded()
                let compactWidth = ReasoningSmokeFixture.press(window: panel)
                try? await Task.sleep(for: .milliseconds(250))
                let compactChanged = compactWidth != nil && session.config.reasoning == false
                check(compactChanged && mainChanged, "reasoning-compact-press")
                if compactChanged {
                    let passed = live ? await ReasoningSmokeFixture.askLive(session, label: "off") :
                        await ReasoningSmokeFixture.ask(session, expecting: ReasoningSmokeFixture.off)
                    check(passed, "reasoning-next-chat-off")
                }
                check(mainWidth != nil && compactWidth != nil, "reasoning-composer-controls")
                check(session.config == initial, "reasoning-saved-setting-only")
                print("Reasoning UI", "main press:", mainChanged, "width:", mainWidth ?? 0, "compact press:", compactChanged, "width:", compactWidth ?? 0, "Auto:", session.config.localModel == .automatic)
            } catch { check(false, "reasoning-smoke-fixture") }
        }
        if CommandLine.arguments.contains("--ui-attachment") {
            // Same explicit selection, submit, user bubble and archive reopening paths as the window.
            // Generated in the temporary test directory, never from the user's pictures.
            session.privateMode = false
            session.config.mode = .local
            session.config.localModel = .mlx
            session.config.temperature = 0
            session.config.reasoning = false
            session.config.maxOutputTokens = 96
            session.newThread()
            hide()
            open(.chats)
            let time = CACurrentMediaTime()
            let failure = await session.sentAttachmentSmoke(directory: folder)
            main?.displayIfNeeded()
            print("Sent attachment UI", failure ?? "PASS", "total-s", CACurrentMediaTime() - time)
            check(failure == nil, "sent-attachment-history")
        }
        hide()
        print("panel order/display/flush ms (cold then warm)", samples)
        print("UI failures", failures)
        defaults.removePersistentDomain(forName: testID)
        try? FileManager.default.removeItem(at: folder)
        exit(failures.isEmpty ? 0 : 1)
    }
}
