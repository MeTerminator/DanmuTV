import Foundation

/// Protobuf fields for unary mobile API calls. Unknown fields are skipped by consumers.
struct AppMessage {
    private var fields: [Int: [ProtoReader.Value]] = [:]

    init(_ bytes: Data) throws {
        var reader = ProtoReader(bytes)
        while let (number, value) = try reader.next() {
            guard number > 0 else { throw BiliError.invalidResponse }
            fields[number, default: []].append(value)
        }
    }

    func hasField(_ key: Int) -> Bool { fields[key] != nil }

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
        bytes(field, Data(value.utf8))
    }

    static func bytes(_ field: Int, _ data: Data) -> Data {
        varint(field << 3 | 2) + varint(data.count) + data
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
}

extension API {
    static let mobileBuild = 9_230_010

    static func appRPC(_ path: String, mid: Int?, body: Data) async throws -> AppMessage {
        typealias Wire = AppMessage
        let token: String
        if let mid {
            guard let account = client.currentAccount, account.mid == mid, !account.accessToken.isEmpty else {
                throw BiliError.notLoggedIn
            }
            token = account.accessToken
        } else {
            token = ""
        }
        // TV QR login signs for the iPhone client. Android metadata with this token returns -663.
        let build = mobileBuild
        let metadata = Wire.text(1, token) + Wire.text(2, "iphone") + Wire.text(3, "phone")
            + Wire.number(4, build) + Wire.text(5, "master") + Wire.text(7, "iphone")
        let device = Wire.number(1, 2) + Wire.number(2, build) + Wire.text(4, "iphone")
            + Wire.text(5, "iphone") + Wire.text(6, "phone") + Wire.text(7, "master")
        let url = URL(string: "https://grpc.biliapi.net/\(path)")!
        var request = URLRequest(url: url, timeoutInterval: 10)
        request.httpMethod = "POST"
        request.httpBody = Wire.frame(body)
        request.allHTTPHeaderFields = [
            "Content-Type": "application/grpc", "TE": "trailers", "grpc-accept-encoding": "gzip",
            "x-bili-metadata-bin": metadata.base64EncodedString(),
            "x-bili-device-bin": device.base64EncodedString(),
            "x-bili-local-bin": Wire.text(4, TimeZone.current.identifier).base64EncodedString(),
            "x-bili-network-bin": Wire.number(1, 1).base64EncodedString(),
        ]
        if !token.isEmpty { request.setValue("identify_v1 \(token)", forHTTPHeaderField: "Authorization") }
        let (data, response) = try await client.session.data(for: request)
        guard mid == nil || client.currentAccount?.mid == mid else { throw CancellationError() }
        guard let http = response as? HTTPURLResponse else { throw BiliError.invalidResponse }
        guard http.statusCode == 200 else { throw BiliError.http(http.statusCode) }
        guard http.mimeType == "application/grpc" else { throw BiliError.invalidResponse }
        if let status = http.value(forHTTPHeaderField: "grpc-status"), status != "0" {
            let code = http.value(forHTTPHeaderField: "bili-status-code").flatMap(Int.init)
            throw BiliError.api(code: code ?? Int(status) ?? -1, message: "客户端接口请求失败")
        }
        return try Wire.decodeFrame(data)
    }
}
