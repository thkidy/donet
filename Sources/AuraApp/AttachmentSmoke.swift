import AppKit
import Foundation
import SwiftUI
import AuraMemory
import UniformTypeIdentifiers

extension Session {
    /// Opt-in Release UI regression, backed by a real local model and synthetic pixels.
    func sentAttachmentSmoke(directory: URL) async -> String? {
        let photo = directory.appending(path: "Снимок экрана — 2026-12-24 в 17.51.51.png")
        do {
            guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 256, pixelsHigh: 256,
                    bitsPerSample: 8, samplesPerPixel: 3, hasAlpha: false, isPlanar: false,
                    colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0), let bytes = bitmap.bitmapData else {
                return "Synthetic image failed"
            }
            for y in 0..<bitmap.pixelsHigh {
                for x in 0..<bitmap.pixelsWide {
                    let offset = y * bitmap.bytesPerRow + x * 3
                    bytes[offset] = 255; bytes[offset+1] = 0; bytes[offset+2] = 0
                }
            }
            guard let png = bitmap.representation(using: .png, properties: [:]) else { return "PNG encoding failed" }
            try png.write(to: photo)
            // Run the real provider/drop and clipboard adapters with an isolated
            // pasteboard. Never access the user's general clipboard.
            let provider = NSItemProvider(item: photo as NSURL, typeIdentifier: UTType.fileURL.identifier)
            guard receiveImageProviders([provider]) else { return "File drop was not accepted" }
            let dropEnd = ContinuousClock.now.advanced(by: .seconds(5))
            while loadingAttachment && ContinuousClock.now < dropEnd { try await Task.sleep(for: .milliseconds(25)) }
            guard image != nil, !loadingAttachment else { return "File drop failed: \(attachmentIssue)" }
            removeAttachment()
            let board = NSPasteboard.withUniqueName()
            defer { board.releaseGlobally() }
            board.clearContents()
            board.setData(png, forType: NSPasteboard.PasteboardType(UTType.png.identifier))
            guard pasteImage(board), image != nil else { return "Image paste failed" }
            removeAttachment()
            // The regression from Finder's text insertion: the exact full path
            // is all that was entered. It must become real visual input.
            request = photo.path
            submit()
            guard question == "Опиши это изображение", request.isEmpty else { return "Path did not become image question" }
            guard let preview = sentImagePreview, AttachmentPreview.valid(preview), !draftImageVisible else {
                cancel(); return "No sent bubble preview while generating"
            }
            let deadline = ContinuousClock.now.advanced(by: .seconds(245))
            while busy && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(60)) }
            if busy { cancel(); return "Image inference timed out" }
            let answerText = answer.lowercased()
            let seesRed = ["красн", "алый", "алого", "red", "ff0000"].contains { answerText.contains($0) }
            guard issue.isEmpty, seesRed, image == nil,
                  sentImagePreview == preview, let sent = turns.last, sent.imagePreview == preview else {
                return "Image result mismatch: answer=\(answer.prefix(250).debugDescription), issue=\(issue), draft cleared=\(image == nil), preview=\(sentImagePreview == preview), turn preview=\(turns.last?.imagePreview == preview)"
            }
            let renderer = ImageRenderer(content: SentQuestion(text: sent.question, preview: sent.imagePreview).frame(width: 300))
            guard let tiff = renderer.nsImage?.tiffRepresentation, let pixels = NSBitmapImageRep(data: tiff) else {
                return "Sent bubble render failed"
            }
            var redSamples = 0
            for y in stride(from: 0, to: pixels.pixelsHigh, by: 6) {
                for x in stride(from: 0, to: pixels.pixelsWide, by: 6) {
                    if let c = pixels.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB),
                       c.redComponent > 0.8 && c.greenComponent < 0.2 && c.blueComponent < 0.2 { redSamples += 1 }
                }
            }
            guard redSamples > 100 else { return "Sent bubble did not render the real image" }
            newThread()
            guard sentImagePreview == nil, turns.isEmpty else { return "Previous thread stayed visible" }
            let reopened = try Archive(file: directory.appending(path: "archive.sqlite"))
            guard let restored = try await reopened.history(thread: sent.thread).first, restored.imagePreview == preview else {
                return "Persisted attachment failed to reopen"
            }
            await select(restored)
            guard turns.last?.imagePreview == preview, image == nil else { return "Thread switch lost its attachment" }
            // Keep this restored thread onscreen for the UI check; remove the fixture's original file.
            try FileManager.default.removeItem(at: photo)
            return nil
        } catch { return error.localizedDescription }
    }
}
