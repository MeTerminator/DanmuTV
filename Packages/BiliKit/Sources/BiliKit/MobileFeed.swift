import Foundation

extension API {
    public enum MobileFeed: Sendable {
        case recommend
        case popular(anonymous: Bool)

        public typealias Batch = (items: [VideoItem], next: Int?)

        /// Phone responses can be smaller than the TV's five featured cards. Combine short
        /// batches in server order, keeping the cursor of the last successfully loaded batch.
        public func load(after index: Int = 0, minimumCount: Int = 10) async throws -> Batch {
            guard index >= 0 else { throw BiliError.invalidResponse }
            let mid = client.currentAccount?.mid
            var seen = Set<String>()
            var items: [VideoItem] = []
            var cursor = index
            for _ in 0 ..< 4 {
                try Task.checkCancellation()
                let batch: Batch
                do {
                    switch self {
                    case .recommend:
                        batch = try await recommendations(after: cursor)
                    case let .popular(anonymous):
                        batch = try await popularVideos(after: cursor, mid: anonymous ? nil : mid)
                    }
                } catch {
                    guard !BiliClient.isCancellation(error), items.count > 5 else { throw error }
                    return (items, cursor)
                }
                guard client.currentAccount?.mid == mid else { throw CancellationError() }
                items.append(contentsOf: batch.items.filter { seen.insert($0.id).inserted })
                guard let next = batch.next, next > 0, next != cursor else { return (items, nil) }
                cursor = next
                if items.count >= minimumCount { break }
            }
            return (items, cursor)
        }

        private func recommendations(after index: Int) async throws -> Batch {
            let first = index == 0
            let response = try await client.get("https://app.bilibili.com/x/v2/feed/index", [
                "build": String(API.mobileBuild), "column": "2", "device": "phone", "platform": "ios",
                "flush": first ? "5" : "0", "idx": String(index), "ps": "20", "pull": first ? "true" : "false",
            ], sign: .app)
            let cards = response["data"]["items"]
            guard cards.raw is [Any] else { throw BiliError.invalidResponse }
            return Self.recommendationBatch(cards.array)
        }

        static func recommendationBatch(_ cards: [JSON]) -> Batch {
            let items = cards.compactMap { card -> VideoItem? in
                guard !card["ad_info"].exists else { return nil }
                let player = card["player_args"]
                let args = card["args"]
                var video = VideoItem(archive: card)
                switch card["goto"].stringValue {
                case "av", "vertical_av":
                    let aid = [player["aid"], args["aid"], card["param"]].map(\.intValue).first { $0 > 0 }
                    guard let aid else { return nil }
                    video.aid = aid
                    video.bvid = BVID.bvid(from: aid)
                    video.cid = player["cid"].intValue
                    video.duration = player["duration"].int ?? BiliText.duration(card["cover_right_text"])
                case "live":
                    video.liveRoomID = player["room_id"].int ?? card["param"].intValue
                    guard video.liveRoomID > 0 else { return nil }
                    video.duration = 0
                default:
                    return nil
                }
                video.ownerMid = args["up_id"].intValue
                video.ownerName = args["up_name"].string ?? card["desc"].stringValue
                video.ownerFace = BiliText.imageURL(args["up_face"].stringValue)
                video.views = BiliText.count(card["cover_left_text_1"].stringValue)
                video.danmaku = BiliText.count(card["cover_left_text_2"].stringValue)
                video.badge = card["rcmd_reason_style"]["text"].string ?? card["rcmd_reason"].stringValue
                return video
            }
            // Ad and non-video cards also consume an index.
            return (items, cards.reversed().lazy.compactMap { $0["idx"].int }.first)
        }

        private func popularVideos(after index: Int, mid: Int?) async throws -> Batch {
            let body = AppMessage.number(1, index) + AppMessage.number(2, 2) + AppMessage.text(8, "main.hot-feed.0.0")
            let reply = try await appRPC("bilibili.app.show.v1.Popular/Index", mid: mid, body: body)
            return try Self.popularBatch(reply)
        }

        static func popularBatch(_ reply: AppMessage) throws -> Batch {
            var next: Int?
            var items: [VideoItem] = []
            for card in try reply.children(1) {
                // Card.small_cover_v5 → SmallCoverV5.base. Banners and ads use other variants.
                guard let cover = try card.child(1), let base = try cover.child(1) else { continue }
                if base.int(11) > 0 { next = base.int(11) }
                guard base.string(3) == "av", !base.hasField(12) else { continue }
                let player = try base.child(10)
                // iPhone cards often carry the owner and cid only in ThreePointV4.sharePlane.
                let share = try base.child(18)?.child(1)
                let aid = Int(base.string(4)) ?? player?.int(2) ?? share?.int(5) ?? 0
                guard aid > 0 else { continue }
                let args = try base.child(9)
                let up = try cover.child(3)
                let count = cover.string(6).prefix { $0.isNumber || ".万亿".contains($0) }
                let names = [cover.string(5), args?.string(3), up?.string(2), share?.string(8)]
                let owner = names.compactMap { $0 }.first { !$0.isEmpty } ?? ""
                let mids = [args?.int(2), up?.int(1), share?.int(9)]
                let mid = mids.compactMap { $0 }.first { $0 > 0 } ?? 0
                let cid = player?.int(3) ?? 0
                items.append(VideoItem(
                    aid: aid, bvid: BVID.bvid(from: aid), cid: cid > 0 ? cid : share?.int(12) ?? 0,
                    title: base.string(6), cover: BiliText.imageURL(base.string(5)),
                    duration: BiliText.duration(JSON(cover.string(4))),
                    ownerMid: mid, ownerName: owner,
                    ownerFace: BiliText.imageURL(try up?.child(4)?.string(1) ?? ""),
                    views: BiliText.count(String(count)), badge: try cover.child(7)?.string(1) ?? ""
                ))
            }
            return (items, next)
        }

        /// Compatibility for callers requesting a numbered page without retaining an idx.
        fileprivate func numberedPage(_ page: Int) async throws -> Batch {
            var batch = try await load()
            if page > 1 {
                for _ in 1 ..< page {
                    guard let next = batch.next else { return ([], nil) }
                    batch = try await load(after: next)
                }
            }
            return batch
        }
    }

    public static func recommend(freshIndex: Int) async throws -> [VideoItem] {
        try await MobileFeed.recommend.numberedPage(freshIndex).items
    }

    public static func popular(page: Int, anonymous: Bool = false) async throws -> (items: [VideoItem], noMore: Bool) {
        let result = try await MobileFeed.popular(anonymous: anonymous).numberedPage(page)
        return (result.items, result.next == nil)
    }
}
