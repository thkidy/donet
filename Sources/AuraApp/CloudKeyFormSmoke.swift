import AppKit
import SwiftUI
import AuraAI

/// Only invoked with --ui-test --ui-cloud-keys and a generated profile. All events target this
/// process's own test window. No system clipboard, screen capture, TCC, real Keychain or network.
@MainActor enum CloudKeyFormSmoke {
    private enum Issue: Error { case failed(String) }
    static let enabled = CommandLine.arguments.contains("--ui-test") && CommandLine.arguments.contains("--ui-cloud-keys")
    static func descendants(_ v:NSView) -> [NSView] { [v]+v.subviews.flatMap{descendants($0)} }
    private static func point(_ id:CloudFormControl, _ w:NSWindow) throws -> NSPoint {
        guard let root=w.contentView, let anchor=descendants(root).compactMap({$0 as? CloudFormProbe.Marker}).first(where:{$0.control==id}),
              !anchor.isHiddenOrHasHiddenAncestor, anchor.visibleRect.width>2, anchor.visibleRect.height>2 else {
            throw Issue.failed("control not visible: \(id)")
        }
        return anchor.convert(NSPoint(x:anchor.bounds.midX,y:anchor.bounds.midY),to:nil)
    }
    private static func click(_ point:NSPoint,_ window:NSWindow) async throws {
        for kind in [NSEvent.EventType.leftMouseDown,.leftMouseUp] {
            if let e=NSEvent.mouseEvent(with:kind,location:point,modifierFlags:[],timestamp:ProcessInfo.processInfo.systemUptime,
                                        windowNumber:window.windowNumber,context:nil,eventNumber:0,clickCount:1,pressure:1) {
                NSApp.postEvent(e,atStart:false)
            }
        }
        try await Task.sleep(for:.milliseconds(160))
    }
    static func run(directory: URL, defaults: UserDefaults) async throws {
        guard CommandLine.arguments.contains("--ui-test"), CommandLine.arguments.contains("--ui-cloud-keys"),
              defaults !== UserDefaults.standard else { throw Issue.failed("isolated fixture required") }
        let engine = AIEngine.syntheticCloudUIFixture(in: directory)
        let state = Session(directory:directory,defaults:defaults,engine:engine)
        state.config.mode = .cloud; state.page = .models; state.onboarded = true
        state.config.mlxPythonPath=directory.appending(path:"missing-python").path; state.config.mlxModelPath=directory.appending(path:"missing-model").path
        let w=NSWindow(contentRect:NSRect(x:120,y:100,width:900,height:740),styleMask:[.titled,.closable],backing:.buffered,defer:false)
        w.isReleasedWhenClosed=false; w.appearance = NSAppearance(named: CommandLine.arguments.contains("--light") ? .aqua : .darkAqua)
        w.title="Donet · тест API"
        w.contentView=NSHostingView(rootView:Models(state:state)); w.makeKeyAndOrderFront(nil)
        defer { w.orderOut(nil); w.close() }
        try await Task.sleep(for:.milliseconds(550))
        func typeIntoSecure(_ text:String) async throws {
            if let sv = w.contentView?.subviews.flatMap({ descendants($0) }).compactMap({ $0 as? NSSecureTextField }).first(where:{ !$0.isHiddenOrHasHiddenAncestor }) {
                let p=sv.convert(NSPoint(x:sv.bounds.midX,y:sv.bounds.midY),to:nil)
                try await click(p,w)
                if !(w.firstResponder is NSTextView) { w.makeFirstResponder(sv) }
            } else {
                throw Issue.failed("secure field not rendered")
            }
            guard let editor=w.firstResponder as? NSTextView else {throw Issue.failed("secure field focus")}
            editor.insertText(text,replacementRange:editor.selectedRange())
            try await Task.sleep(for:.milliseconds(100))
        }
        func settle() async throws {
            for _ in 0..<250 { if !state.busy { return }; try await Task.sleep(for:.milliseconds(12)) }
            throw Issue.failed("session timed out")
        }
        guard await engine.keyPresence(settings:state.config) == .missing else { throw Issue.failed("not fresh") }
        try await typeIntoSecure("fixture-first")
        try await click(try point(.save,w),w)
        guard await engine.keyPresence(settings:state.config) == .saved else { throw Issue.failed("save button") }
        try await typeIntoSecure("fixture-second")
        try await click(try point(.save,w),w)
        _ = try point(.delete, w)
        try await click(try point(.sample,w),w)
        guard state.page == .chats, state.request == "Ответь одним словом: привет.", state.approval == nil else {throw Issue.failed("draft button")}
        state.submit(); try await settle()
        guard state.approval?.details.contains("api.openai.com") == true else { throw Issue.failed("consent") }
        state.confirm(); try await settle()
        guard state.answer == "Fixture OK", state.issue.isEmpty else {throw Issue.failed("first reply")}
        // Exercise explicit delete through the setting's confirmation. A cancel preserves the key.
        w.contentView=NSHostingView(rootView:Models(state:state))
        try await Task.sleep(for:.milliseconds(450))
        try await click(try point(.delete,w),w)
        guard await engine.keyPresence(settings:state.config) == .saved else { throw Issue.failed("unconfirmed delete") }
        // macOS presents confirmationDialog as a separate sheet or popover rather than a chat reply.
        func confirmationWindow() -> NSWindow? {
            w.attachedSheet ?? NSApp.windows.first { $0 !== w && $0.isVisible && $0.isSheet }
        }
        func pressAlertButton(_ title:String,_ sheet:NSWindow) async throws {
            guard let root=sheet.contentView,let button=descendants(root).compactMap({$0 as? NSButton})
                .first(where:{$0.title==title && $0.isEnabled && !$0.isHiddenOrHasHiddenAncestor}) else {throw Issue.failed("alert action missing")}
            button.performClick(nil)
            try await Task.sleep(for:.milliseconds(420))
        }
        try await Task.sleep(for:.milliseconds(350))
        if let sheet=confirmationWindow() {
            try await pressAlertButton("Отмена",sheet)
            guard await engine.keyPresence(settings:state.config) == .saved else { throw Issue.failed("cancel deleted key") }
            try await click(try point(.delete,w),w)
            try await Task.sleep(for:.milliseconds(350))
            guard let second=confirmationWindow() else {throw Issue.failed("delete sheet missing")}
            try await pressAlertButton("Удалить ключ",second)
            guard await engine.keyPresence(settings:state.config) == .missing else {throw Issue.failed("delete confirm")}
            print("BYOK rendered delete/cancel/confirm: PASS")
        } else {
            // Never inspect unrelated apps or menus.
            throw Issue.failed("delete confirmation window not found")
        }
    }
}

enum CloudFormControl: Equatable { case save, delete, sample }
private struct CloudFormProbe: NSViewRepresentable {
    let control: CloudFormControl
    final class Marker: NSView {
        var control:CloudFormControl = .save
        override func hitTest(_ point:NSPoint) -> NSView? { nil }
    }
    func makeNSView(context:Context) -> Marker { let v=Marker();v.control=control;return v }
    func updateNSView(_ v:Marker,context:Context) { v.control=control }
}
extension View {
    @ViewBuilder func cloudTestAnchor(_ id:CloudFormControl) -> some View {
        if CloudKeyFormSmoke.enabled {
            self.background { CloudFormProbe(control:id).allowsHitTesting(false).accessibilityHidden(true) }
        } else { self }
    }
}
