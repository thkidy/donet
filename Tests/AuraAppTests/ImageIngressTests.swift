import AppKit
import Foundation
import UniformTypeIdentifiers
import Testing
import AuraMemory
@testable import AuraApp

@MainActor
struct ImageIngressTests {
    @Test func standaloneUnicodeFilePathBecomesRealLocalImageAndNoPathInChat() async throws {
        let f = SentAttachmentTests.Fixture(); defer { f.remove() }
        var settings = try f.make()
        settings.mode = .cloud // a path / no text must remain local, not prompt for cloud.
        let path = f.directory.appending(path: "Снимок экрана — 2026-12-24 в 17.51.51.png")
        try FileManager.default.moveItem(at: f.photo, to: path)
        let session = Session(directory: f.app, defaults: f.defaults)
        session.config = settings
        let original = try ImageIngress.readFile(path)
        #expect(ImageIngress.explicitPath(path.path) == path)
        #expect(ImageIngress.explicitPath("\"\(path.path)\"") == path)
        #expect(ImageIngress.explicitPath(path.absoluteString) == path)
        #expect(ImageIngress.explicitPath(path.path.replacingOccurrences(of: " ", with: "\\ ")) == path)
        #expect(ImageIngress.explicitPath("Объясни \(path.path)") == nil)
        #expect(ImageIngress.explicitPath("\(path.path)\nOther request") == nil)
        session.request = path.path
        session.submit()
        #expect(session.question == "Опиши это изображение")
        #expect(session.request.isEmpty && session.sentImagePreview != nil)
        #expect(session.image != nil && session.image != original)
        try await SentAttachmentTests().finish(session)
        #expect(session.approval == nil && session.answer == "Red." && session.image == nil)
        #expect(session.turns.first?.question == "Опиши это изображение")
        #expect(session.turns.first?.imagePreview != nil)
        let saved = try #require(session.turns.first)
        #expect(try await session.archive?.history(thread: saved.thread).first?.imagePreview == saved.imagePreview)
        session.newThread()
        let missing = f.directory.appending(path: "missing.png")
        session.request = missing.path
        session.submit()
        #expect(!session.busy && session.image == nil && !session.attachmentIssue.isEmpty)
        #expect(session.request == missing.path && session.answer.isEmpty)
    }

    @Test func explicitFileAndPixelPastePreserveOrdinaryTextAndOneAttachment() async throws {
        let f = SentAttachmentTests.Fixture(); defer { f.remove() }
        let settings = try f.make()
        let session = Session(directory: f.app, defaults: f.defaults)
        session.config = settings
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let path = f.photo
        board.clearContents()
        board.setString("Обычный текст с упоминанием \(path.path)", forType: .string)
        #expect(!session.pasteImage(board))
        #expect(session.image == nil)
        board.clearContents()
        board.writeObjects([path as NSURL])
        session.request = "Что изображено?"
        #expect(session.pasteImage(board))
        #expect(session.image != nil && session.request == "Что изображено?")
        let current = session.image
        #expect(session.pasteImage(board))
        #expect(session.image == current && !session.attachmentIssue.isEmpty)
        session.removeAttachment()
        board.clearContents()
        board.setString(path.path, forType: .string)
        #expect(session.pasteImage(board) && session.image != nil)
        session.removeAttachment()
        let raw = try Data(contentsOf: path)
        board.clearContents()
        board.setData(raw, forType: NSPasteboard.PasteboardType(UTType.png.identifier))
        #expect(session.pasteImage(board) && session.image != nil)
        session.request = ""
        session.privateMode = true
        #expect(session.image == nil)
        #expect(session.pasteImage(board) && session.image != nil)
        session.submit()
        #expect(session.question == "Опиши это изображение" && session.sentImagePreview != nil)
        try await SentAttachmentTests().finish(session)
        #expect(session.turns.first?.imagePreview != nil)
        #expect(try await session.archive?.history().isEmpty == true)
        session.privateMode = false
        #expect(session.image == nil && session.sentImagePreview == nil)
        board.clearContents()
        let second = f.directory.appending(path: "second.png")
        try raw.write(to: second)
        board.writeObjects([path as NSURL, second as NSURL])
        #expect(session.pasteImage(board))
        #expect(session.image == nil && !session.attachmentIssue.isEmpty)
    }

    @Test func dropProvidersAcceptFilePixelsAndDiscardLateCallbacks() async throws {
        let f = SentAttachmentTests.Fixture(); defer { f.remove() }
        let settings = try f.make()
        let session = Session(directory: f.app, defaults: f.defaults)
        session.config = settings
        func waitDrop() async throws {
            let until = ContinuousClock.now.advanced(by: .seconds(4))
            while session.loadingAttachment && ContinuousClock.now < until { try await Task.sleep(for: .milliseconds(20)) }
            try #require(!session.loadingAttachment, "Drop timed out")
        }
        let fileProvider = NSItemProvider(item: f.photo as NSURL, typeIdentifier: UTType.fileURL.identifier)
        #expect(session.receiveImageProviders([fileProvider]))
        try await waitDrop()
        #expect(session.image != nil, "\(session.attachmentIssue)")
        session.removeAttachment()
        let png = try Data(contentsOf: f.photo)
        let bitmap = NSItemProvider(item: png as NSData, typeIdentifier: UTType.png.identifier)
        #expect(session.receiveImageProviders([bitmap]))
        try await waitDrop()
        #expect(session.image != nil, "\(session.attachmentIssue)")
        session.removeAttachment()
        #expect(session.receiveImageProviders([fileProvider,bitmap]))
        #expect(!session.attachmentIssue.isEmpty && session.image == nil)
        #expect(session.receiveImageProviders([fileProvider]))
        session.newThread()
        try await Task.sleep(for: .milliseconds(250))
        #expect(session.image == nil && !session.loadingAttachment && session.sentImagePreview == nil)
    }

    @Test func rejectsSymlinksDirectoriesOversizeAndDisguisedData() throws {
        let f = SentAttachmentTests.Fixture(); defer { f.remove() }
        _ = try f.make()
        let fm = FileManager.default
        let symlink = f.directory.appending(path:"link.png")
        try fm.createSymbolicLink(at:symlink, withDestinationURL:f.photo)
        #expect(throws: ImageIngressError.self) { try ImageIngress.readFile(symlink) }
        let sublink = f.directory.appending(path:"linked")
        try fm.createSymbolicLink(at:sublink, withDestinationURL:f.directory)
        #expect(throws: ImageIngressError.self) { try ImageIngress.readFile(sublink.appending(path:"red.png")) }
        let folder = f.directory.appending(path:"folder.jpg")
        try fm.createDirectory(at:folder, withIntermediateDirectories:false)
        #expect(throws: ImageIngressError.self) { try ImageIngress.readFile(folder) }
        let huge = f.directory.appending(path:"huge.png")
        try Data().write(to: huge)
        let handle = try FileHandle(forWritingTo: huge)
        try handle.truncate(atOffset: UInt64(ImageIngress.maxSourceBytes + 1))
        try handle.close()
        #expect(throws: ImageIngressError.self) { try ImageIngress.readFile(huge) }
        #expect(throws: ImageIngressError.self) { try ImageIngress.normalize(Data("not image".utf8)) }
        #expect(ImageIngress.explicitPath("https://example.invalid/photo.png") == nil)
        #expect(ImageIngress.explicitPath("file://remote.example/photo.png") == nil)
        #expect(ImageIngress.explicitPath("/some/notes.txt") == nil)
    }
}
