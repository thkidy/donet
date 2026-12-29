import AppKit
import SwiftUI

/// Use the system's lightweight menu surface rather than creating a second
/// SwiftUI hosting hierarchy and animating a translucent popover on each tap.
/// AppKit handles menu placement, focus, keyboard navigation and display
/// refresh (including the system's Reduce Motion behavior). No idle animation.
struct SearchModeMenuButton: NSViewRepresentable {
    @Bindable var state: Session

    func makeCoordinator() -> Controller { Controller(state: state) }

    func makeNSView(context: Context) -> NSButton {
        let button = NSButton(frame: .zero)
        button.target = context.coordinator
        button.action = #selector(Controller.openMenu(_:))
        let glyph = NSImage(systemSymbolName: "chevron.down", accessibilityDescription: "Режим поиска")
        button.image = glyph?.withSymbolConfiguration(.init(pointSize: 10, weight: .semibold)) ?? glyph
        if button.image == nil { button.title = "⌄" }
        button.isBordered = false
        button.imagePosition = button.image == nil ? .noImage : .imageOnly
        button.focusRingType = .default
        button.toolTip = "Режим поиска: выкл., автопоиск или один запрос"
        button.setAccessibilityLabel("Режим поиска")
        return button
    }

    func updateNSView(_ button: NSButton, context: Context) {
        context.coordinator.state = state
        let active = state.webSearchEnabled || state.webAutoSearchEnabled
        button.contentTintColor = active ? .controlAccentColor : .secondaryLabelColor
        button.isEnabled = state.canToggleWebSearch || state.webAutoSearchEnabled
        button.setAccessibilityValue(state.webSearchEnabled ? "Искать сейчас" : state.webAutoSearchEnabled ? "Автопоиск" : "Выключен")
    }

    @MainActor final class Controller: NSObject, NSMenuDelegate {
        var state: Session
        private let menu = NSMenu(title: "Режим поиска")
        private enum Choice: Int, CaseIterable {
            case off, auto, manual
            var title: String {
                switch self {
                case .off: "Выкл."
                case .auto: "Автопоиск"
                case .manual: "Искать сейчас"
                }
            }
        }
        private var choice: Choice?

        init(state: Session) {
            self.state = state
            super.init()
            menu.autoenablesItems = false
            menu.delegate = self
            for mode in Choice.allCases {
                let item = NSMenuItem(title: mode.title, action: #selector(selectMode(_:)), keyEquivalent: "")
                item.target = self
                item.tag = mode.rawValue
                menu.addItem(item)
            }
            menu.addItem(.separator())
            let note = NSMenuItem(title: "Авто — общедоступные темы, ответ на Mac", action: nil, keyEquivalent: "")
            note.isEnabled = false
            menu.addItem(note)
        }

        @objc func openMenu(_ sender: NSButton) {
            guard sender.window != nil, !state.webModeMenuOpen,
                  state.canToggleWebSearch || state.webAutoSearchEnabled else { return }
            let initialState = state
            let selected: Choice = state.webSearchEnabled ? .manual : state.webAutoSearchEnabled ? .auto : .off
            for mode in Choice.allCases {
                guard let item = menu.item(withTag: mode.rawValue) else { continue }
                item.state = mode == selected ? .on : .off
                item.isEnabled = mode == .off || state.canToggleWebSearch
            }
            choice = nil
            initialState.webModeMenuOpen = true
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.minY), in: sender)
            initialState.webModeMenuOpen = false
            // No mode is changed on open/hover/cancel. Deliver the explicit
            // choice only after system menu tracking (and its focus hand-off)
            // ends; eligibility is rechecked against the current state.
            let chosen = choice
            choice = nil
            if state === initialState, let chosen {
                switch chosen {
                case .off:
                    state.turnWebSearchOff()
                case .auto:
                    if state.canToggleWebSearch {
                        if state.webAutoSearchEnabled { state.webSearchEnabled = false; state.resize?() }
                        else { state.askToEnableWebAutoSearch() }
                    }
                case .manual:
                    state.chooseManualWebSearch()
                }
            }
            SearchModeMenuSmoke.didReturn(menu: menu)
        }

        @objc private func selectMode(_ sender: NSMenuItem) {
            guard sender.isEnabled else { return }
            choice = Choice(rawValue: sender.tag)
        }

        func menuWillOpen(_ menu: NSMenu) {
            SearchModeMenuSmoke.willOpen(menu)
        }
    }
}
