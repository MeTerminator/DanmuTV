@testable import BiliKit
import XCTest

final class PlaybackPrefetchTests: XCTestCase {
    @MainActor
    func testTakeTransfersInFlightWorkOnce() async throws {
        let slot = PlaybackPrefetch<String, Int>()
        let original = slot.warm("A") { try Task.checkCancellation(); return 42 }
        XCTAssertNil(slot.take("B") { 0 })
        let taken = try XCTUnwrap(slot.take("A") { 0 })
        slot.cancel()
        XCTAssertFalse(original.isCancelled)
        XCTAssertNil(slot.take("A") { 0 })
        let value = try await taken.value
        XCTAssertEqual(value, 42)
    }

    @MainActor
    func testFocusChangeAndExpiryCancelUnusedWork() {
        let slot = PlaybackPrefetch<String, Int>()
        let first = slot.warm("A") { 1 }
        let second = slot.warm("B") { 2 }
        XCTAssertTrue(first.isCancelled)
        slot.cancel()
        XCTAssertTrue(second.isCancelled)
        XCTAssertNil(slot.take("B") { 0 })
    }

    @MainActor
    func testFailedPrefetchRetriesOnDemand() async throws {
        let slot = PlaybackPrefetch<String, Int>()
        _ = slot.warm("A") { throw URLError(.timedOut) }
        let taken = try XCTUnwrap(slot.take("A") { 7 })
        let value = try await taken.value
        XCTAssertEqual(value, 7)
    }
}

final class PlaybackSeedTests: XCTestCase {
    func testCardCanStartWithoutArchiveRequest() throws {
        let card = VideoItem(aid: 170001, cid: 42, title: "卡片标题", cover: "cover", ownerName: "UP")
        let seed = try XCTUnwrap(card.playbackSeed)
        XCTAssertTrue(seed.isPartial)
        XCTAssertEqual(seed.item.bvid, BVID.bvid(from: card.aid))
        XCTAssertEqual(seed.item.title, card.title)
        XCTAssertEqual(seed.item.cover, card.cover)
        XCTAssertEqual(seed.item.ownerName, card.ownerName)
        XCTAssertEqual(seed.pages.map(\.cid), [42])
    }

    func testMissingIdentifiersAndNonArchiveCardsCannotStartAsUGC() {
        XCTAssertNil(VideoItem(bvid: "BV1").playbackSeed)
        XCTAssertNil(VideoItem(cid: 42).playbackSeed)
        XCTAssertNil(VideoItem(bvid: "BV1", cid: 42, epID: 2).playbackSeed)
        var live = VideoItem(bvid: "BV1", cid: 42)
        live.liveRoomID = 2
        XCTAssertNil(live.playbackSeed)
    }

    func testLateMetadataPreservesPlayingPageAndRejectsStaleResponses() {
        var detail = VideoDetail(JSON(["bvid": "BV1", "pages": [["cid": 15], ["cid": 42]]] as [String: Any]))
        XCTAssertEqual(detail.playbackPageIndex(bvid: "BV1", cid: 42), 1)
        XCTAssertNil(detail.playbackPageIndex(bvid: "BV2", cid: 42))
        XCTAssertNil(detail.playbackPageIndex(bvid: "BV1", cid: 99))
        detail.redirectEpID = 12
        XCTAssertNil(detail.playbackPageIndex(bvid: "BV1", cid: 42))
    }
}
