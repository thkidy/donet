import AppKit
import AuraAI
import Foundation
import SwiftUI

/// Tiny deterministic local worker used only by --ui-test and Swift tests.
/// Real MLX's file validation and stdin JSON are exercised; no model weights,
/// microphone, network or user data are accessed.
struct ReasoningSmokeFixture {
    static let on = "REASONING_ON"
    static let off = "REASONING_OFF"

    static func settings(directory: URL, from previous: AISettings) throws -> AISettings {
        let root = directory.appending(path: "Reasoning-\(UUID())", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let binary = root.appending(path: "python")
        let program = #"""
        #!/bin/sh
        [ "$HF_HUB_OFFLINE" = 1 ] && [ "$TRANSFORMERS_OFFLINE" = 1 ] || exit 70
        IFS= read -r INPUT
        case "$INPUT" in
           *'"reasoning":true'*) printf '%s' '<think>test internal reasoning</think>REASONING_ON';;
           *'"reasoning":false'*) printf '%s' 'REASONING_OFF';;
           *) exit 71;;
        esac
        """#
        try Data(program.utf8).write(to: binary)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
        let model = root.appending(path: "model", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: model, withIntermediateDirectories: true)
        let configuration = #"{"model_type":"qwen3_5","quantization":{"bits":6,"group_size":64},"text_config":{"hidden_size":4096,"num_hidden_layers":32,"max_position_embeddings":8192},"vision_config":{"hidden_size":1152,"depth":27}}"#
        let index = #"{"weight_map":{"test.weight":"test.safetensors"}}"#
        try Data(configuration.utf8).write(to: model.appending(path: "config.json"))
        try Data(index.utf8).write(to: model.appending(path: "model.safetensors.index.json"))
        for name in ["tokenizer.json", "tokenizer_config.json", "chat_template.jinja", "processor_config.json", "preprocessor_config.json"] {
            try Data("{}".utf8).write(to: model.appending(path: name))
        }
        try Data([2,0,0,0,0,0,0,0,123,125]).write(to: model.appending(path: "test.safetensors"))
        var settings = previous
        settings.mode = .local
        settings.localModel = .automatic
        settings.reasoning = false
        settings.mlxPythonPath = binary.path
        settings.mlxModelPath = model.path
        return settings
    }

    @MainActor static func ask(_ state: Session, expecting expected: String) async -> Bool {
        state.request = "Синтетическая проверка ответа"
        state.submit()
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while state.busy && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
        return state.issue.isEmpty && !state.busy && state.approval == nil &&
            state.answer == expected && state.model.contains("MLX")
    }

    /// Optional bounded live test of the installed MLX Q6, only on synthetic text.
    @MainActor static func askLive(_ state: Session, label: String) async -> Bool {
        let start = ContinuousClock.now
        state.request = "Сколько будет 2+3? Ответь только числом."
        state.submit()
        var first: Duration?
        while state.busy && ContinuousClock.now < start.advanced(by: .seconds(80)) {
            if first == nil && !state.answer.isEmpty { first = ContinuousClock.now - start }
            try? await Task.sleep(for: .milliseconds(50))
        }
        if first == nil && !state.answer.isEmpty { first = ContinuousClock.now - start }
        let finished = !state.busy
        if !finished { state.cancel() }
        print("Live reasoning", label, "first:", first?.description ?? "-", "total:", ContinuousClock.now - start,
              "answer:", state.answer.debugDescription, "error:", state.issue)
        return finished && state.issue.isEmpty && state.approval == nil && state.model.contains("MLX") &&
            state.answer.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: .punctuationCharacters) == "5" &&
            !state.answer.contains("<think>")
    }

    /// SwiftUI accessibility proxies are not exposed to this test process
    /// without system AX access. Instead send AppKit events only to our own
    /// fixture window at the actual rendered button's bounds. Never post a
    /// system-level HID event or touch a different process.
    @MainActor static func press(window: NSWindow?) -> CGFloat? {
        guard CommandLine.arguments.contains("--ui-test"),
              CommandLine.arguments.contains("--ui-reasoning"),
              let window, let root = window.contentView, window.isVisible else { return nil }
        func find(_ view: NSView) -> ReasoningClickAnchor.Marker? {
            if let marker = view as? ReasoningClickAnchor.Marker { return marker }
            for child in view.subviews { if let found = find(child) { return found } }
            return nil
        }
        guard let marker = find(root), marker.window === window,
              marker.bounds.width >= 25, marker.bounds.height >= 20 else { return nil }
        let frame = marker.convert(marker.bounds, to: root)
        guard root.bounds.contains(frame) else { return nil }
        let location = marker.convert(NSPoint(x: marker.bounds.midX, y: marker.bounds.midY), to: nil)
        let now = ProcessInfo.processInfo.systemUptime
        guard let down = NSEvent.mouseEvent(with: .leftMouseDown, location: location, modifierFlags: [],
                                            timestamp: now, windowNumber: window.windowNumber, context: nil,
                                            eventNumber: 0, clickCount: 1, pressure: 1),
              let up = NSEvent.mouseEvent(with: .leftMouseUp, location: location, modifierFlags: [],
                                          timestamp: now + 0.01, windowNumber: window.windowNumber, context: nil,
                                          eventNumber: 1, clickCount: 1, pressure: 0) else { return nil }
        NSApp.postEvent(down, atStart: false)
        NSApp.postEvent(up, atStart: false)
        return marker.bounds.width
    }
}

/// A transparent, non-interactive geometry marker inserted only in the
/// isolated UI smoke process. Its size follows the genuine Compose button.
struct ReasoningClickAnchor: NSViewRepresentable {
    final class Marker: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
    func makeNSView(context: Context) -> Marker { Marker(frame: .zero) }
    func updateNSView(_ nsView: Marker, context: Context) {}
}
