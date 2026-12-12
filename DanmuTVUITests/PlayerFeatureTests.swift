import XCTest

/// Player features driven by the remote (simulator; muted, closed after each test). State comes from the
/// player's DEBUG marker: "bvid=…;rate=…;status=…;boost=…" (boost = the last hold's rate).
final class PlayerFeatureTests: RemoteTestCase {
    private static let video = "BV1vGp46bEdw"

    private var marker: XCUIElement { app.descendants(matching: .any)["player.state"] }

    private func state() -> [String: String] {
        let value = marker.value as? String ?? ""
        return Dictionary(value.split(separator: ";").compactMap { pair in
            let kv = pair.split(separator: "=", maxSplits: 1).map(String.init)
            return kv.count == 2 ? (kv[0], kv[1]) : nil
        }, uniquingKeysWith: { $1 })
    }

    private func waitForPlaying(timeout: TimeInterval = 25) {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline, state()["status"] != "playing" { Thread.sleep(forTimeInterval: 0.5) }
        XCTAssertEqual(state()["status"], "playing", "playback should start")
    }

    private func play(_ extra: [String] = []) {
        app.launchArguments = ["-muted", "YES", "-deeplink", "danmutv://play/\(Self.video)?p=1"] + extra
        app.launch()
        XCTAssertTrue(marker.waitForExistence(timeout: 15))
        waitForPlaying()
    }

    func testNextEpisodeTabFollowsDetailAndPlaysOnSelect() {
        launch("danmutv://season/46585?play=1", settle: 3)
        XCTAssertTrue(marker.waitForExistence(timeout: 15))
        waitForPlaying()
        let first = state()
        sleep(8)
        press(.down, wait: 1.5)
        press(.right)
        if !app.buttons["查看完整详情"].isHittable { press(.right) }
        XCTAssertTrue(app.buttons["查看完整详情"].isHittable)
        press(.right)
        XCTAssertTrue(app.buttons["播放下一集"].isHittable)
        XCTAssertEqual(state()["cid"], first["cid"])
        press(.select)
        let deadline = Date().addingTimeInterval(20)
        while marker.exists, state()["cid"] == first["cid"], Date() < deadline { Thread.sleep(forTimeInterval: 0.5) }
        XCTAssertTrue(marker.exists)
        XCTAssertEqual(state()["id"], first["id"])
        XCTAssertNotEqual(state()["cid"], first["cid"])
        waitForPlaying()
    }

    func testBackAfterQualityChange() { checkBackAfterTrackChange(audio: false) }

    func testBackAfterAudioChange() { checkBackAfterTrackChange(audio: true) }

    private func checkBackAfterTrackChange(audio: Bool) {
        play(["-startAt", "12", "-temporaryTracks", "YES"])
        let id = state()["id"]
        press(.playPause)
        press(.up)
        if audio { press(.right) }
        press(.select)
        press(.down, audio ? 1 : 2)
        press(.select, wait: 3)
        XCTAssertEqual(state()[audio ? "audioChosen" : "qualityChosen"], "true")
        press(.menu)
        guard marker.exists else { return XCTFail("Back from the toolbar exited playback") }
        XCTAssertEqual(state()["tool"], "true", "Toolbar should still be visible at the scrubber")
        press(.menu, wait: 1.5)
        guard marker.exists else { return XCTFail("Back from the scrubber exited playback") }
        let after = state()
        XCTAssertEqual(after["id"], id)
        XCTAssertEqual(after["status"], "paused")
        XCTAssertEqual(after["controls"], "false")
        press(.menu)
        XCTAssertTrue(marker.waitForNonExistence(timeout: 5))
    }

    func testBackHidesTransportBarBeforeExiting() {
        play()
        if state()["controls"] != "true" { press(.playPause) }
        let before = state()
        XCTAssertEqual(before["controls"], "true")
        press(.menu, wait: 1.5)
        guard marker.exists else { return XCTFail("Back closed the video while controls were visible") }
        XCTAssertEqual(state()["id"], before["id"])
        XCTAssertEqual(state()["status"], before["status"])
        XCTAssertEqual(state()["controls"], "false")
        press(.menu)
        XCTAssertTrue(marker.waitForNonExistence(timeout: 5))
    }

    func testBackDuringRepeatedPauseRevealsKeepsVideoPaused() {
        play()
        let id = state()["id"]
        for cycle in 0..<3 {
            if cycle > 0 {
                press(.playPause)
                waitForPlaying()
            }
            remote.press(.playPause)
            let revealed = NSPredicate(format: "value CONTAINS 'controls=true' AND value CONTAINS 'status=paused'")
            guard XCTWaiter.wait(for: [expectation(for: revealed, evaluatedWith: marker)], timeout: 3) == .completed
            else { return XCTFail("Pause did not reveal the transport bar") }
            press(.menu)
            guard marker.exists else { return XCTFail("Back exited on pause \(cycle + 1)") }
            let after = state()
            XCTAssertEqual(after["id"], id)
            XCTAssertEqual(after["status"], "paused")
            XCTAssertEqual(after["controls"], "false")
        }
        press(.menu)
        XCTAssertTrue(marker.waitForNonExistence(timeout: 5))
    }

    func testVideoCardPlaysThenSelectOpensDetail() {
        launch("danmutv://tab/recommend", settle: 8)
        press(.down, 2)
        let card = focusedLabel
        XCTAssertTrue(card.contains("、"))
        press(.select)
        guard marker.waitForExistence(timeout: 15) else { return XCTFail("Card should open the player") }
        waitForPlaying()
        sleep(8)
        press(.down, wait: 1.5)
        // 章节 is optional. Moving across tabs should only preview the panel.
        let preview = app.buttons["查看完整详情"]
        press(.right)
        if !preview.isHittable { press(.right) }
        XCTAssertTrue(preview.isHittable)
        XCTAssertTrue(marker.exists)
        press(.select, wait: 2)
        XCTAssertTrue(marker.waitForNonExistence(timeout: 5))
        XCTAssertEqual(focusedLabel, "播放")
        press(.menu, wait: 2)
        XCTAssertEqual(focusedLabel, card)
    }

    /// 高能进度条: the curve fills in from the danmaku and shows with the transport bar.
    func testHeatBarShowsWithTransportBar() {
        app.launchArguments = ["-muted", "YES", "-heatBar", "YES", "-deeplink", "danmutv://play/BV1Lrpu61EPg?p=1"]
        app.launch()
        XCTAssertTrue(marker.waitForExistence(timeout: 15))
        waitForPlaying()
        let heat = app.descendants(matching: .any)["player.heat"]
        let deadline = Date().addingTimeInterval(30)
        while Date() < deadline, (Int(heat.value as? String ?? "") ?? 0) == 0 { Thread.sleep(forTimeInterval: 1) }
        log("heat samples: \(heat.value as? String ?? "-")")
        XCTAssertGreaterThan(Int(heat.value as? String ?? "") ?? 0, 10, "heat curve loaded")
        press(.playPause, wait: 2)
        shot("heat-bar")
        // The busiest moments are markers in the 章节 tab once every segment is counted.
        sleep(8)
        press(.down, wait: 1.5)
        // Tabs: 简介 (focused first), 章节, 详情. AVKit's tabs don't report focus, so step blindly.
        press(.right, wait: 2)
        shot("heat-markers")
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH '高能 1'")).firstMatch.exists, "highlight markers listed")
    }

    func testHoldSelectSpeedsUpAndReleaseRestores() {
        play()
        remote.press(.select, forDuration: 3)
        sleep(2)
        let s = state()
        log("after hold: \(s)")
        XCTAssertEqual(s["boost"], "2.0", "holding should play at 2×")
        XCTAssertEqual(s["rate"], "1.0", "release should return to 1×")
        XCTAssertEqual(s["status"], "playing", "the long press must not toggle pause")
        XCTAssertEqual(focusedLabel, "", "no control took focus")
    }

    func testHoldAtTwoTimesGoesToThree() {
        play(["-defaultSpeed", "2"])
        remote.press(.select, forDuration: 3)
        sleep(2)
        let s = state()
        log("after hold at 2×: \(s)")
        XCTAssertEqual(s["boost"], "3.0")
        XCTAssertEqual(s["rate"], "2.0", "back to the chosen 2×")
    }

    func testHoldWhilePausedDoesNothing() {
        play()
        press(.playPause, wait: 2)
        XCTAssertEqual(state()["status"], "paused")
        remote.press(.select, forDuration: 3)
        sleep(2)
        let s = state()
        log("hold while paused: \(s)")
        XCTAssertEqual(s["boost"], "0.0", "no boost while paused")
    }

    /// At the end of a single-part video the player moves on to a related one by itself.
    func testRelatedAutoplayAtEnd() {
        play(["-startAt", "85"])
        XCTAssertEqual(state()["bvid"], Self.video)
        shot("related-upnext")
        // 103 s video started at 85 s: it ends within ~20 s, then the next one loads.
        let moved = NSPredicate(format: "NOT (value CONTAINS %@)", "bvid=\(Self.video);")
        let result = XCTWaiter.wait(for: [expectation(for: moved, evaluatedWith: marker)], timeout: 45)
        log("now playing: \(state()["bvid"] ?? "-")")
        XCTAssertEqual(result, .completed, "the player should continue with a related video")
        shot("related-after")
    }

    /// 弹幕防挡: on a video with a person mask the danmaku mask follows the playhead (frame times advance with it).
    func testDanmakuMaskFollowsPlayback() {
        // Both settings forced on (an earlier run may have switched them off).
        app.launchArguments = ["-muted", "YES", "-danmakuMask", "YES", "-danmakuEnabled", "YES", "-startAt", "30", "-deeplink", "danmutv://play/BV1Lrpu61EPg?p=1"]
        app.launch()
        XCTAssertTrue(marker.waitForExistence(timeout: 15))
        waitForPlaying()
        let deadline = Date().addingTimeInterval(15)
        while Date() < deadline, Int(state()["mask"] ?? "") ?? -1 < 0 { Thread.sleep(forTimeInterval: 0.5) }
        let first = Int(state()["mask"] ?? "") ?? -1
        let firstPos = Int(state()["pos"] ?? "") ?? 0
        log("mask frame \(first) ms at \(firstPos) s")
        XCTAssertGreaterThanOrEqual(first, 29_000, "a mask frame near the playhead is applied to the danmaku layer")
        shot("danmaku-mask")
        sleep(3)
        let later = Int(state()["mask"] ?? "") ?? -1
        XCTAssertGreaterThan(later, first + 1_500, "the mask moves with the video")
        XCTAssertLessThan(abs(later / 1000 - (Int(state()["pos"] ?? "") ?? 0)), 3, "and stays in sync with it")
    }
}
