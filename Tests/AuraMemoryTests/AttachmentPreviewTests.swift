import Testing
import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import SQLite3
@testable import AuraMemory

private func fixturePNG(_ width: Int = 1200, _ height: Int = 780) throws -> Data {
    let context = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
        bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
    context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    let image = try #require(context.makeImage())
    let data = NSMutableData()
    let writer = try #require(CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil))
    CGImageDestinationAddImage(writer, image, nil)
    try #require(CGImageDestinationFinalize(writer))
    return data as Data
}

@Test func attachmentPreviewIsBoundedAndStripsOriginal() throws {
    let original = try fixturePNG()
    let thumbnail = try AttachmentPreview.make(from: original)
    #expect(thumbnail != original)
    #expect(AttachmentPreview.valid(thumbnail))
    #expect(!AttachmentPreview.valid(original))
    #expect(thumbnail.count <= AttachmentPreview.maxBytes)
    let source = try #require(CGImageSourceCreateWithData(thumbnail as CFData, nil))
    let props = try #require(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
    #expect(props[kCGImagePropertyPixelWidth] as? Int == 640)
    #expect(props[kCGImagePropertyPixelHeight] as? Int == 416)
    #expect(props[kCGImagePropertyGPSDictionary] == nil)
    // ImageIO can add generic output EXIF (dimensions/color space). Verify
    // that actual source-only GPS and user metadata do not survive encoding.
    let sourcePNG = try #require(CGImageSourceCreateWithData(original as CFData, nil))
    let sourceImage = try #require(CGImageSourceCreateImageAtIndex(sourcePNG, 0, nil))
    let withMetadata = NSMutableData()
    let jpeg = try #require(CGImageDestinationCreateWithData(withMetadata, UTType.jpeg.identifier as CFString, 1, nil))
    let metadata: [CFString: Any] = [
        kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 12.5, kCGImagePropertyGPSLatitudeRef: "N",
                                       kCGImagePropertyGPSLongitude: 25.5, kCGImagePropertyGPSLongitudeRef: "E"],
        kCGImagePropertyExifDictionary: [kCGImagePropertyExifUserComment: "Synthetic private metadata"]
    ]
    CGImageDestinationAddImage(jpeg, sourceImage, metadata as CFDictionary)
    try #require(CGImageDestinationFinalize(jpeg))
    let before = try #require(CGImageSourceCreateWithData(withMetadata as CFData, nil))
    let beforeProps = try #require(CGImageSourceCopyPropertiesAtIndex(before, 0, nil) as? [CFString: Any])
    #expect(beforeProps[kCGImagePropertyGPSDictionary] != nil)
    let cleaned = try AttachmentPreview.make(from: withMetadata as Data)
    let after = try #require(CGImageSourceCreateWithData(cleaned as CFData, nil))
    let afterProps = try #require(CGImageSourceCopyPropertiesAtIndex(after, 0, nil) as? [CFString: Any])
    #expect(afterProps[kCGImagePropertyGPSDictionary] == nil)
    let afterExif = afterProps[kCGImagePropertyExifDictionary] as? [CFString: Any]
    #expect(afterExif?[kCGImagePropertyExifUserComment] == nil)
    #expect(throws: ArchiveError.self) { try AttachmentPreview.make(from: Data("invalid".utf8)) }
}

@Test func attachmentHistoryMigrationReloadExportCascadeAndSecureErase() async throws {
    let dir = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let file = dir.appending(path: "v4.sqlite")
    let oldID = UUID(), thread = UUID()
    // A real v4 archive, containing text history and no image table.
    do {
        var raw: OpaquePointer?
        try #require(sqlite3_open(file.path, &raw) == SQLITE_OK)
        defer { sqlite3_close(raw) }
        let sql = """
        CREATE TABLE turns(id TEXT PRIMARY KEY, thread TEXT NOT NULL, question TEXT, answer TEXT, model TEXT, time REAL);
        CREATE INDEX conversations ON turns(thread,time);
        CREATE VIRTUAL TABLE facts USING fts5(id UNINDEXED, text, time UNINDEXED, tokenize='unicode61');
        CREATE TABLE thread_digests(thread TEXT PRIMARY KEY, latest TEXT NOT NULL, total INTEGER NOT NULL, included INTEGER NOT NULL, truncated INTEGER NOT NULL, time REAL NOT NULL, text TEXT NOT NULL);
        INSERT INTO turns VALUES('\(oldID.uuidString)','\(thread.uuidString)','Old question','Old answer','Local',1700000000);
        PRAGMA user_version=4;
        """
        try #require(sqlite3_exec(raw, sql, nil, nil, nil) == SQLITE_OK)
    }
    let thumbnail = try AttachmentPreview.make(from: fixturePNG(64,64))
    let withImage = Turn(thread: thread, question: "Describe this", answer: "Red.", model: "Local", imagePreview: thumbnail)
    let other = Turn(thread: UUID(), question: "Other image", answer: "Red.", model: "Local", imagePreview: thumbnail)
    do {
        let archive = try Archive(file: file)
        let old = try #require(try await archive.history(thread: thread).first)
        #expect(old.id == oldID && old.imagePreview == nil)
        try await archive.insert(withImage)
        try await archive.insert(other)
        let invalid = Turn(thread: thread, question: "Invalid preview", answer: "Text", model: "Local", imagePreview: Data([1,2,3]))
        await #expect(throws: ArchiveError.self) { try await archive.insert(invalid) }
        #expect(try await archive.history(thread: thread).count == 2)
        #expect(try await archive.history().allSatisfy { $0.imagePreview == nil })
    }
    do {
        let reopened = try Archive(file: file)
        let rows = try await reopened.history(thread: thread)
        #expect(rows.first?.id == withImage.id && rows.first?.imagePreview == thumbnail)
        #expect(rows.last?.id == oldID && rows.last?.imagePreview == nil)
        struct Backup: Decodable { let turns: [Turn] }
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        let backup = try decoder.decode(Backup.self, from: try await reopened.export())
        #expect(backup.turns.first(where: { $0.id == withImage.id })?.imagePreview == thumbnail)
        try await reopened.removeThread(thread)
        #expect(try await reopened.history(thread: thread).isEmpty)
        await #expect(throws: ArchiveError.self) { try await reopened.insert(withImage) }
        #expect(try await reopened.history(thread: other.thread).first?.imagePreview == thumbnail)
        try await reopened.clear()
    }
    var raw: OpaquePointer?
    try #require(sqlite3_open_v2(file.path, &raw, SQLITE_OPEN_READONLY, nil) == SQLITE_OK)
    defer { sqlite3_close(raw) }
    var stmt: OpaquePointer?
    try #require(sqlite3_prepare_v2(raw, "SELECT count(*) FROM turn_previews", -1, &stmt, nil) == SQLITE_OK)
    defer { sqlite3_finalize(stmt) }
    try #require(sqlite3_step(stmt) == SQLITE_ROW)
    #expect(sqlite3_column_int(stmt, 0) == 0)
}
