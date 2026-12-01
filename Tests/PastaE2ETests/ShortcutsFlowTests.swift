import PastaCore
import PastaDetectors
import XCTest

/// The history operations the iOS Shortcuts actions run.
final class ShortcutsFlowTests: XCTestCase {
    func testSaveLatestAndSearchShareTheCapturePolicy() throws {
        let db = try DatabaseManager.inMemory()
        let shortcuts = ClipboardHistoryShortcuts(database: db)
        let start = Date(timeIntervalSince1970: 1_000_000)

        XCTAssertNil(try shortcuts.save("  \n", syncSensitiveContent: false), "blank input stores nothing")
        XCTAssertNil(try shortcuts.latest())

        let url = try XCTUnwrap(shortcuts.save("https://example.com/release", syncSensitiveContent: false, timestamp: start))
        XCTAssertEqual(url.contentType, .url)
        XCTAssertEqual(url.sourceApp, ClipboardHistoryShortcuts.sourceApp)
        XCTAssertTrue(url.allowsCloudUpload)

        let secret = try XCTUnwrap(shortcuts.save("API_KEY=shortcut-value-123", syncSensitiveContent: false,
                                                  timestamp: start.addingTimeInterval(1)))
        XCTAssertFalse(secret.allowsCloudUpload, "Shortcuts must not bypass the secret policy")
        XCTAssertTrue(try XCTUnwrap(shortcuts.save("API_KEY=opted-in-value-456", syncSensitiveContent: true,
                                                   timestamp: start.addingTimeInterval(2))).allowsCloudUpload)

        let parent = ClipboardEntry(content: "see https://example.com/child", contentType: .text,
                                    timestamp: start.addingTimeInterval(3), isSynced: true)
        try db.insert(parent, deduplicate: false)
        try db.insert(ClipboardEntry(content: "https://example.com/child", contentType: .url,
                                     timestamp: start.addingTimeInterval(4), parentEntryId: parent.id, isSynced: true),
                      deduplicate: false)
        try db.insert(ClipboardEntry(content: "", contentType: .image, rawData: Data([1, 2, 3]),
                                     timestamp: start.addingTimeInterval(5)), deduplicate: false)

        XCTAssertEqual(try shortcuts.latest()?.id, parent.id, "skips images and extracted values")
        XCTAssertEqual(try shortcuts.latest(contentType: .url)?.content, "https://example.com/child")
        XCTAssertEqual(try shortcuts.latest(contentType: .envVar)?.content, "API_KEY=opted-in-value-456")

        let again = try XCTUnwrap(shortcuts.save("https://example.com/release", syncSensitiveContent: false,
                                                 timestamp: start.addingTimeInterval(6)))
        XCTAssertEqual(again.id, url.id, "saving existing text folds into its row")
        XCTAssertEqual(again.copyCount, 2)

        XCTAssertEqual(try shortcuts.search("release").map(\.id), [url.id])
        XCTAssertEqual(try shortcuts.search("example", contentType: .url).count, 2)
        XCTAssertTrue(try shortcuts.search("nosuchthing").isEmpty)
    }

    func testRepeatedSensitiveSaveUsesTheCurrentSharingChoice() throws {
        for firstChoice in [true, false] {
            let db = try DatabaseManager.inMemory()
            let shortcuts = ClipboardHistoryShortcuts(database: db)
            let card = "4242 4242 4242 4242"
            let start = Date(timeIntervalSince1970: 1_000_000)

            func save(_ choice: Bool, seconds: Int) throws -> ClipboardEntry {
                try XCTUnwrap(shortcuts.save(card, syncSensitiveContent: choice,
                                             timestamp: start.addingTimeInterval(Double(seconds))))
            }

            let first = try save(firstChoice, seconds: 0)
            if firstChoice { try db.markSynced(ids: [first.id]) }

            let second = try save(!firstChoice, seconds: 1)
            let repeatSave = try save(!firstChoice, seconds: 2)
            XCTAssertNotEqual(first.id, second.id)
            XCTAssertEqual(repeatSave.id, second.id)
            XCTAssertEqual(repeatSave.copyCount, 2)
            XCTAssertEqual(repeatSave.allowsCloudUpload, !firstChoice)

            let original = try XCTUnwrap(db.fetch(id: first.id))
            XCTAssertEqual(original.copyCount, 1)
            XCTAssertEqual(original.timestamp, start)
            XCTAssertEqual(original.allowsCloudUpload, firstChoice)
            XCTAssertEqual(try db.fetchUnsynced().map(\.id), firstChoice ? [] : [second.id])
        }
    }
}
