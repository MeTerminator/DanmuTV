@testable import BiliKit
import XCTest

final class MobileFeedTests: XCTestCase {
    func testRecommendationKeepsVideoOrderAndAdvancesPastAds() {
        let batch = API.MobileFeed.recommendationBatch([
            JSON(["goto": "vertical_av", "idx": 100, "player_args": ["aid": 170001, "cid": 42, "duration": 19],
                  "args": ["up_id": 88, "up_name": "作者"], "cover_left_text_1": "1.2万"]),
            JSON(["goto": "av", "idx": 99, "param": "123"]),
            JSON(["goto": "av", "idx": 98, "param": "987", "ad_info": ["id": 1]]),
        ])
        XCTAssertEqual(batch.next, 98)
        XCTAssertEqual(batch.items.map(\.aid), [170001, 123])
        XCTAssertEqual(batch.items.first?.bvid, "BV17x411w7KC")
        XCTAssertEqual(batch.items.first?.views, 12000)
        XCTAssertEqual(batch.items.first?.ownerMid, 88)
    }

    func testPopularUsesShareMetadataAndRawCursor() throws {
        typealias Wire = AppMessage
        let share = Wire.text(8, "作者") + Wire.number(9, 88) + Wire.number(12, 42)
        let base = Wire.text(3, "av") + Wire.text(4, "170001") + Wire.number(11, 3)
            + Wire.bytes(18, Wire.bytes(1, share))
        let cover = Wire.bytes(1, base) + Wire.text(4, "1:03") + Wire.text(6, "2.5万播放 · 昨天")
        let other = Wire.text(3, "banner") + Wire.number(11, 8)
        let reply = try Wire(Wire.bytes(1, Wire.bytes(1, cover)) + Wire.bytes(1, Wire.bytes(1, Wire.bytes(1, other))))
        let batch = try API.MobileFeed.popularBatch(reply)
        XCTAssertEqual(batch.next, 8)
        XCTAssertEqual(batch.items.count, 1)
        XCTAssertEqual(batch.items.first?.duration, 63)
        XCTAssertEqual(batch.items.first?.views, 25000)
        XCTAssertEqual(batch.items.first?.ownerName, "作者")
        XCTAssertEqual(batch.items.first?.ownerMid, 88)
        XCTAssertEqual(batch.items.first?.cid, 42)
    }
}
