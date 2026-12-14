import Foundation
import Testing
@testable import MeetingTapeDesktop

@Test @MainActor
func minutesDraftsSurviveDetailEvictionRestartAndStaleSave() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("meetingtape-draft-test-\(UUID())")
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = DetailSessionStore(draftDirectory: directory)
    let first = UUID().uuidString
    let parent = UUID().uuidString
    let key = try #require(MinutesDraftKey(sessionID: first, parentID: parent))
    let sibling = try #require(MinutesDraftKey(sessionID: first, parentID: UUID().uuidString))
    let other = try #require(MinutesDraftKey(sessionID: UUID().uuidString, parentID: parent))
    let oldEntry = store.entry(for: "/audio/original.m4a")
    for entry in [(key, "First draft"), (sibling, "Another parent"), (other, "Other meeting")] {
        await store.minutesDrafts.restore(entry.0)
        store.minutesDrafts.update(entry.0, body: entry.1)
    }
    let saving = try #require(store.minutesDrafts.drafts[key])
    for index in 0..<30 { _ = store.entry(for: "/audio/\(index).m4a") }
    #expect(store.entry(for: "/audio/original.m4a") !== oldEntry)
    store.minutesDrafts.update(key, body: "Newer edit")
    store.minutesDrafts.discard(key, revision: saving.revision)
    #expect(await store.flushDrafts())

    let reopened = DetailSessionStore(draftDirectory: directory)
    _ = reopened.entry(for: "/audio/relinked.m4a")
    await reopened.minutesDrafts.restore(key)
    await reopened.minutesDrafts.restore(sibling)
    await reopened.minutesDrafts.restore(other)
    #expect(reopened.minutesDrafts.drafts[key]?.body == "Newer edit")
    #expect(reopened.minutesDrafts.drafts[sibling]?.body == "Another parent")
    #expect(reopened.minutesDrafts.drafts[other]?.body == "Other meeting")
}

@Test @MainActor
func failedMinutesDraftFlushRetainsTheLatestTextForRetry() async throws {
    let manager = FileManager.default
    let root = manager.temporaryDirectory.appendingPathComponent("meetingtape-draft-test-\(UUID())")
    try manager.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? manager.removeItem(at: root) }
    let directory = root.appendingPathComponent("drafts")
    let store = DetailSessionStore(draftDirectory: directory)
    let key = try #require(MinutesDraftKey(sessionID: UUID().uuidString, parentID: UUID().uuidString))
    await store.minutesDrafts.restore(key)
    try Data().write(to: directory)
    store.minutesDrafts.update(key, body: "Unsaved minutes")
    #expect(await store.flushDrafts() == false)
    #expect(store.draftError != nil)
    #expect(store.minutesDrafts.drafts[key]?.body == "Unsaved minutes")

    try manager.removeItem(at: directory)
    store.minutesDrafts.update(key, body: "Revised minutes")
    #expect(await store.flushDrafts())
    #expect(store.draftError == nil)
    let reopened = DetailSessionStore(draftDirectory: directory)
    await reopened.minutesDrafts.restore(key)
    #expect(reopened.minutesDrafts.drafts[key]?.body == "Revised minutes")
}
