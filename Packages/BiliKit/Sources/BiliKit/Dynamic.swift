import Foundation

/// Fields used by bilibili.app.dynamic.v2.Dynamic. Keep unknown fields skippable.
struct DynamicMessage {
    private var fields: [Int: [ProtoReader.Value]] = [:]

    init(_ bytes: Data) throws {
        var reader = ProtoReader(bytes)
        while let (number, value) = try reader.next() {
            guard number > 0 else { throw BiliError.invalidResponse }
            fields[number, default: []].append(value)
        }
    }

    func int(_ key: Int) -> Int {
        guard case let .varint(value) = fields[key]?.last else { return 0 }
        return Int(exactly: value) ?? 0
    }

    func string(_ key: Int) -> String {
        guard case let .bytes(data) = fields[key]?.last else { return "" }
        return String(decoding: data, as: UTF8.self)
    }

    func child(_ key: Int) throws -> Self? {
        guard case let .bytes(data) = fields[key]?.last else { return nil }
        return try Self(data)
    }

    func children(_ key: Int) throws -> [Self] {
        try (fields[key] ?? []).compactMap {
            guard case let .bytes(data) = $0 else { return nil }
            return try Self(data)
        }
    }

    private static func varint(_ value: Int) -> Data {
        var bytes = Data()
        var remaining = UInt64(value)
        while remaining >= 128 {
            bytes.append(UInt8(remaining & 127) | 128)
            remaining >>= 7
        }
        bytes.append(UInt8(remaining))
        return bytes
    }

    static func number(_ field: Int, _ value: Int) -> Data {
        varint(field << 3) + varint(value)
    }

    static func text(_ field: Int, _ value: String) -> Data {
        let data = Data(value.utf8)
        return varint(field << 3 | 2) + varint(data.count) + data
    }

    static func frame(_ message: Data) -> Data {
        Data([0]) + withUnsafeBytes(of: UInt32(message.count).bigEndian) { Data($0) } + message
    }

    static func decodeFrame(_ data: Data) throws -> Self {
        guard data.count >= 5, data[data.startIndex] <= 1,
              data.dropFirst().prefix(4).reduce(0, { $0 << 8 | Int($1) }) == data.count - 5
        else { throw BiliError.invalidResponse }
        let body = Data(data.dropFirst(5))
        if data.first == 0 { return try Self(body) }
        guard let decoded = WebMask.gunzip(body) else { throw BiliError.invalidResponse }
        return try Self(decoded)
    }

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

    private static func dynamicRPC(_ method: String, mid: Int, body: Data) async throws -> DynamicMessage {
        guard let account = client.currentAccount, account.mid == mid, !account.accessToken.isEmpty else {
            throw BiliError.notLoggedIn
        }
        typealias Wire = DynamicMessage
        let token = account.accessToken
        // TV QR login signs for the iPhone client. Android metadata with this token returns -663.
        let build = 9_230_010
        let metadata = Wire.text(1, token) + Wire.text(2, "iphone") + Wire.text(3, "phone")
            + Wire.number(4, build) + Wire.text(5, "master") + Wire.text(7, "iphone")
        let device = Wire.number(1, 2) + Wire.number(2, build) + Wire.text(4, "iphone")
            + Wire.text(5, "iphone") + Wire.text(6, "phone") + Wire.text(7, "master")
        let url = URL(string: "https://grpc.biliapi.net/bilibili.app.dynamic.v2.Dynamic/\(method)")!
        var request = URLRequest(url: url, timeoutInterval: 10)
        request.httpMethod = "POST"
        request.httpBody = Wire.frame(body)
        request.allHTTPHeaderFields = [
            "Content-Type": "application/grpc", "TE": "trailers", "grpc-accept-encoding": "gzip",
            "Authorization": "identify_v1 \(token)",
            "x-bili-metadata-bin": metadata.base64EncodedString(),
            "x-bili-device-bin": device.base64EncodedString(),
            "x-bili-local-bin": Wire.text(4, TimeZone.current.identifier).base64EncodedString(),
            "x-bili-network-bin": Wire.number(1, 1).base64EncodedString(),
        ]
        let (data, response) = try await client.session.data(for: request)
        guard client.currentAccount?.mid == mid else { throw CancellationError() }
        guard let http = response as? HTTPURLResponse else { throw BiliError.invalidResponse }
        guard http.statusCode == 200 else { throw BiliError.http(http.statusCode) }
        guard http.mimeType == "application/grpc" else { throw BiliError.invalidResponse }
        if let status = http.value(forHTTPHeaderField: "grpc-status"), status != "0" {
            let code = http.value(forHTTPHeaderField: "bili-status-code").flatMap(Int.init)
            throw BiliError.api(code: code ?? Int(status) ?? -1, message: "动态服务请求失败")
        }
        return try Wire.decodeFrame(data)
    }

    public static func dynamicVideoPage(mid: Int, hostMid: Int?, page: Int, offset: String) async throws -> DynamicPage {
        typealias Wire = DynamicMessage
        guard page > 0, hostMid.map({ $0 > 0 }) ?? true else { throw BiliError.invalidResponse }
        var body = Wire.number(3, page)
        if !offset.isEmpty { body += Wire.text(2, offset) }
        let now = Int(Date().timeIntervalSince1970)
        let list: DynamicMessage
        var upList: DynamicMessage?
        if let hostMid {
            body += Wire.number(1, hostMid) + Wire.number(6, now)
            list = try await dynamicRPC("DynVideoPersonal", mid: mid, body: body)
        } else {
            body += Wire.number(4, page == 1 ? 0 : 1) + Wire.number(7, now)
            let reply = try await dynamicRPC("DynVideo", mid: mid, body: body)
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
        let reply = try await dynamicRPC("DynMixUpListViewMore", mid: mid, body: Data())
        return try reply.children(1).compactMap { $0.user(mixed: true) }
    }

    public static func moreDynamicUsers(mid: Int, offset: String) async throws -> (users: [UserItem], offset: String, hasMore: Bool) {
        let reply = try await dynamicRPC("QuickConsumeMoreAvatarList", mid: mid, body: DynamicMessage.text(1, offset))
        let next = reply.string(1)
        return (try reply.children(3).compactMap { $0.user() }, next, reply.int(2) == 1 && !next.isEmpty && next != offset)
    }
}
