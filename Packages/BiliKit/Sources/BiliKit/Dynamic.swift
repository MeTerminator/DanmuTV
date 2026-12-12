import Foundation

extension AppMessage {
    // UpListItem (avatar strip) and MixUpListItem (查看更多) use different field numbers.
    func user(mixed: Bool = false) -> UserItem? {
        let mid = int(mixed ? 1 : 4)
        let name = string(mixed ? 5 : 3)
        guard mid > 0, !name.isEmpty else { return nil }
        return UserItem(mid: mid, name: name, face: BiliText.imageURL(string(mixed ? 6 : 2)), isFollowing: true)
    }

    func video() throws -> VideoItem? {
        let modules = try children(3)
        let author = try modules.lazy.compactMap { try $0.child(2)?.child(3) }.first
        let ext = try child(4)
        for module in modules {
            guard let dynamic = try module.child(5) else { continue }
            let charging = try dynamic.child(20)
            guard let archive = try dynamic.child(2) ?? charging?.child(1),
                  archive.int(7) > 0 || !archive.string(26).isEmpty else { continue }
            let playText = archive.string(5).replacingOccurrences(of: "播放", with: "")
            let danmakuText = archive.string(6).replacingOccurrences(of: "弹幕", with: "")
            let views = archive.int(27)
            return VideoItem(aid: archive.int(7), bvid: archive.string(26), cid: archive.int(8),
                             title: archive.string(1), cover: BiliText.imageURL(archive.string(2)),
                             duration: archive.int(20), ownerMid: author?.int(1) ?? ext?.int(14) ?? 0,
                             ownerName: author?.string(2) ?? ext?.string(30) ?? "",
                             ownerFace: BiliText.imageURL(author?.string(3) ?? ext?.string(31) ?? ""),
                             views: views > 0 ? views : BiliText.count(playText), danmaku: BiliText.count(danmakuText),
                             epID: archive.int(16), badge: charging == nil ? "" : "充电专属")
        }
        return nil
    }
}

extension API {
    public struct DynamicPage: Sendable {
        public let items: [VideoItem]
        public let offset: String
        public let hasMore: Bool
        public let users: [UserItem]
        public let userOffset: String
        public let moreUsers: Bool
    }

    public static func dynamicVideoPage(mid: Int, hostMid: Int?, page: Int, offset: String) async throws -> DynamicPage {
        typealias Wire = AppMessage
        guard page > 0, hostMid.map({ $0 > 0 }) ?? true else { throw BiliError.invalidResponse }
        var body = Wire.number(3, page)
        if !offset.isEmpty { body += Wire.text(2, offset) }
        let now = Int(Date().timeIntervalSince1970)
        let list: AppMessage
        var upList: AppMessage?
        if let hostMid {
            body += Wire.number(1, hostMid) + Wire.number(6, now)
            list = try await appRPC("bilibili.app.dynamic.v2.Dynamic/DynVideoPersonal", mid: mid, body: body)
        } else {
            body += Wire.number(4, page == 1 ? 0 : 1) + Wire.number(7, now)
            let reply = try await appRPC("bilibili.app.dynamic.v2.Dynamic/DynVideo", mid: mid, body: body)
            guard let feed = try reply.child(1) else { throw BiliError.invalidResponse }
            list = feed
            upList = try reply.child(2)
        }
        let items = try list.children(1).compactMap { try $0.video() }
        let next = list.string(hostMid == nil ? 3 : 2)
        let more = list.int(hostMid == nil ? 5 : 3) != 0 && !next.isEmpty && next != offset
        let users = try upList?.children(2).compactMap { $0.user() } ?? []
        let userOffset = upList?.string(12) ?? ""
        return DynamicPage(items: items, offset: next, hasMore: more, users: users, userOffset: userOffset,
                           moreUsers: upList?.int(11) == 1 && !userOffset.isEmpty)
    }

    /// The "more" sheet is a single server-sorted list. Omit sortType to honor the account default.
    public static func allDynamicUsers(mid: Int) async throws -> [UserItem] {
        let reply = try await appRPC("bilibili.app.dynamic.v2.Dynamic/DynMixUpListViewMore", mid: mid, body: Data())
        return try reply.children(1).compactMap { $0.user(mixed: true) }
    }

    public static func moreDynamicUsers(mid: Int, offset: String) async throws -> (users: [UserItem], offset: String, hasMore: Bool) {
        let reply = try await appRPC("bilibili.app.dynamic.v2.Dynamic/QuickConsumeMoreAvatarList", mid: mid, body: AppMessage.text(1, offset))
        let next = reply.string(1)
        return (try reply.children(3).compactMap { $0.user() }, next, reply.int(2) == 1 && !next.isEmpty && next != offset)
    }
}
