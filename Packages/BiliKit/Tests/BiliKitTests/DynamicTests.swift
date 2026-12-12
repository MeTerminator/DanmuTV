@testable import BiliKit
import XCTest

final class DynamicTests: XCTestCase {
    func testAvatarOrderAndMoreListLayout() throws {
        // CardVideoUpList.list contains two UpListItems in non-numeric order.
        let message = try DynamicMessage(Data([0x12, 5, 0x1a, 1, 65, 0x20, 9,
                                               0x12, 5, 0x1a, 1, 66, 0x20, 3]))
        let users = try message.children(2).compactMap { $0.user() }
        XCTAssertEqual(users.map(\.mid), [9, 3])
        XCTAssertEqual(users.map(\.name), ["A", "B"])
        let mixed = try DynamicMessage(Data([8, 9, 0x2a, 1, 65]))
        XCTAssertEqual(mixed.user(mixed: true), users.first)
    }

    func testVideoModuleAndFormattedCounts() throws {
        // DynamicItem.modules → Module.module_dynamic → ModuleDynamic.dyn_archive
        let archive = DynamicMessage.text(1, "视频") + DynamicMessage.number(7, 987654321)
            + DynamicMessage.text(5, "1.2万播放") + DynamicMessage.text(6, "98弹幕")
        let size = UInt8(archive.count)
        let item = try DynamicMessage(Data([26, size + 4, 42, size + 2, 18, size]) + archive)
        let video = try XCTUnwrap(item.video())
        XCTAssertEqual(video.aid, 987654321)
        XCTAssertEqual(video.title, "视频")
        XCTAssertEqual(video.views, 12000)
        XCTAssertEqual(video.danmaku, 98)
    }

    func testUnaryFrameBoundaries() throws {
        let frame = DynamicMessage.frame(Data([8, 42]))
        XCTAssertEqual(frame, Data([0, 0, 0, 0, 2, 8, 42]))
        XCTAssertEqual(try DynamicMessage.decodeFrame(frame).int(1), 42)
        XCTAssertThrowsError(try DynamicMessage.decodeFrame(frame.dropLast()))
        XCTAssertThrowsError(try DynamicMessage.decodeFrame(Data([1, 0, 0, 0, 1, 0])))
    }
}
