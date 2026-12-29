import AppKit
import SwiftUI
import Testing
import Foundation
import AuraAI
import AuraMemory
@testable import AuraApp

@MainActor
struct SentAttachmentTests {
    struct Fixture {
        let directory = URL.temporaryDirectory.appending(path: "AuraImage-\(UUID())", directoryHint: .isDirectory)
        let domain = "AuraImage-\(UUID())"
        var defaults: UserDefaults { UserDefaults(suiteName: domain)! }
        var app: URL { directory.appending(path: "app", directoryHint: .isDirectory) }
        var photo: URL { directory.appending(path: "red.png") }
        func make() throws -> AISettings {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 800, pixelsHigh: 600,
                bitsPerSample: 8, samplesPerPixel: 3, hasAlpha: false, isPlanar: false, colorSpaceName: .deviceRGB,
                bytesPerRow: 0, bitsPerPixel: 0))
            let bytes = try #require(bitmap.bitmapData)
            for y in 0..<bitmap.pixelsHigh {
                for x in 0..<bitmap.pixelsWide {
                    let k = y * bitmap.bytesPerRow + x * 3
                    bytes[k] = 255; bytes[k+1] = 0; bytes[k+2] = 0
                }
            }
            try #require(bitmap.representation(using: .png, properties: [:])).write(to: photo)
            let executable = directory.appending(path: "python")
            let script = #"""
            #!/bin/sh
            IFS= read -r INPUT
            case "$INPUT" in *'17.51.51.png'*) exit 75;; esac
            case "$INPUT" in
              *'text follow-up only'*)
               case "$INPUT" in *'"image":'*) exit 74;; esac
               printf 'Text only.'
               ;;
              *)
               case "$INPUT" in *'"image":'*) printf 'Red.';; *) exit 73;; esac
               ;;
            esac
            """#
            try Data(script.utf8).write(to: executable)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
            let folder = directory.appending(path: "model", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data(#"{"model_type":"qwen3_5","quantization":{"bits":6,"group_size":64},"text_config":{"hidden_size":4096,"num_hidden_layers":32,"max_position_embeddings":8192},"vision_config":{"hidden_size":1152,"depth":27}}"#.utf8).write(to: folder.appending(path: "config.json"))
            try Data(#"{"weight_map":{"test.weight":"test.safetensors"}}"#.utf8).write(to: folder.appending(path: "model.safetensors.index.json"))
            for name in ["tokenizer.json", "tokenizer_config.json", "chat_template.jinja", "processor_config.json", "preprocessor_config.json"] {
                try Data("{}".utf8).write(to: folder.appending(path: name))
            }
            try Data([2,0,0,0,0,0,0,0,123,125]).write(to: folder.appending(path:"test.safetensors"))
            var settings = AISettings()
            settings.mode = .local
            settings.localModel = .mlx
            settings.mlxPythonPath = executable.path
            settings.mlxModelPath = folder.path
            return settings
        }
        func remove() {
            defaults.removePersistentDomain(forName: domain)
            try? FileManager.default.removeItem(at: directory)
        }
    }

    func finish(_ session: Session) async throws {
        let end = ContinuousClock.now.advanced(by: .seconds(10))
        while session.busy && ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(20)) }
        try #require(!session.busy && session.issue.isEmpty, "Inference error: \(session.issue)")
    }

    @Test func sentImageSurvivesComposerClearThreadSwitchAndArchiveReopen() async throws {
        let f = Fixture(); defer { f.remove() }
        let settings = try f.make()
        let session = Session(directory: f.app, defaults: f.defaults)
        session.config = settings
        session.attachImage(from: f.photo)
        let input = try #require(session.image)
        session.request = "What color?"
        session.submit()
        let sent = try #require(session.sentImagePreview)
        #expect(AttachmentPreview.valid(sent) && sent != input)
        #expect(!session.draftImageVisible)
        try await finish(session)
        #expect(session.image == nil && session.sentImagePreview == sent && session.answer == "Red.")
        let turn = try #require(session.turns.first)
        #expect(turn.imagePreview == sent)
        // Actual sent-bubble view renders the red thumbnail, not simply a placeholder.
        let renderer = ImageRenderer(content: SentQuestion(text: turn.question, preview: turn.imagePreview).frame(width: 300))
        let rendered = try #require(renderer.nsImage)
        let tiff = try #require(rendered.tiffRepresentation)
        let pixels = try #require(NSBitmapImageRep(data: tiff))
        var red = false
        for y in stride(from: 0, to: pixels.pixelsHigh, by: 6) {
            for x in stride(from: 0, to: pixels.pixelsWide, by: 6) {
                if let c = pixels.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB), c.redComponent > 0.8,
                   c.greenComponent < 0.2, c.blueComponent < 0.2 { red = true; break }
            }
            if red { break }
        }
        #expect(red)
        session.newThread()
        #expect(session.sentImagePreview == nil && session.turns.isEmpty)
        let reopened = Session(directory: f.app, defaults: f.defaults)
        await reopened.refresh()
        let row = try #require(reopened.history.first)
        #expect(row.imagePreview == nil)
        await reopened.select(row)
        #expect(reopened.turns.first?.id == turn.id && reopened.turns.first?.imagePreview == sent)
        reopened.request = "text follow-up only"
        reopened.submit()
        try await finish(reopened)
        #expect(reopened.answer == "Text only." && reopened.turns.last?.imagePreview == nil)
        #expect(reopened.turns.first?.imagePreview == sent)
        try await reopened.archive?.removeThread(row.thread)
        reopened.newThread()
        await reopened.refresh()
        #expect(reopened.history.isEmpty && reopened.turns.isEmpty)
    }

    @Test func privateAndScreenRegionPreviewsNeverPersistAndCancellationDoesNotSave() async throws {
        let f = Fixture(); defer { f.remove() }
        let settings = try f.make()
        let session = Session(directory: f.app, defaults: f.defaults)
        session.config = settings
        session.privateMode = true
        session.attachImage(from: f.photo)
        session.request = "What color?"
        session.submit()
        try await finish(session)
        #expect(session.turns.first?.imagePreview != nil && session.sentImagePreview != nil && session.image == nil)
        #expect(try await session.archive?.history().isEmpty == true)
        session.privateMode = false
        #expect(session.sentImagePreview == nil && session.turns.isEmpty && session.image == nil)
        session.attachImage(from: f.photo)
        session.imageMustStayLocal = true
        session.request = "What color?"
        session.submit()
        try await finish(session)
        #expect(session.turns.isEmpty && session.sentImagePreview != nil && session.image == nil && !session.imageMustStayLocal)
        #expect(try await session.archive?.history().isEmpty == true)
        session.newThread()
        session.attachImage(from: f.photo)
        session.request = "What color?"
        session.submit()
        session.cancel()
        session.newThread()
        try await Task.sleep(for: .milliseconds(150))
        #expect(session.sentImagePreview == nil && session.image == nil && session.turns.isEmpty)
        #expect(try await session.archive?.history().isEmpty == true)
    }
}
