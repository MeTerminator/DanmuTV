import BiliKit
import SwiftUI
import UIKit

/// What to play: the parts of a UGC video, or the episodes of a season (PGC).
struct PlayRequest {
    struct Entry {
        var aid: Int
        var bvid: String
        var cid: Int
        /// PGC episode id; 0 for UGC parts.
        var epID: Int
        /// "P2 标题" / "第3话 标题".
        var title: String
        var isVIP: Bool
        var skips: [SkipRange]
    }

    var entries: [Entry]
    var pageIndex: Int
    /// Video or season title.
    var title: String
    private let synopsis: String
    var ownerName: String
    var ownerMid = 0
    var cover: String
    var isChargeOnly: Bool
    var loadingDetail = false
    var unknownPageCount = false
    /// PGC season id (0 for UGC).
    var seasonID: Int
    /// PGC season type (sub_type for progress reports).
    var seasonType = 1
    /// From the main 播放 button: jump to the part the account last watched, if any (UGC).
    var resumeLastPage = false
    /// Returning to 详情 only needs to dismiss this player if its page is already underneath.
    var launchedFromDetail = false
    /// PGC history: (episode, seconds) to resume.
    var pgcResume: (epID: Int, time: Double)?
    /// 投屏: where the phone was; overrides history for the first page played.
    var startAt: Double?
    var castQuality: Int?

    init(detail: VideoDetail, pageIndex: Int, resumeLastPage: Bool = false) {
        // The pagelist fallback has no aid; history reporting needs it.
        let aid = detail.item.aid > 0 ? detail.item.aid : (BVID.aid(from: detail.item.bvid) ?? 0)
        let multi = detail.pages.count > 1
        entries = detail.pages.map {
            Entry(aid: aid, bvid: detail.item.bvid, cid: $0.cid, epID: 0,
                  title: multi ? "P\($0.page) \($0.part)" : detail.item.title, isVIP: false, skips: [])
        }
        self.pageIndex = pageIndex
        title = detail.item.title
        synopsis = detail.desc.trimmingCharacters(in: .whitespacesAndNewlines)
        ownerName = detail.item.ownerName
        ownerMid = detail.item.ownerMid
        cover = detail.item.cover
        isChargeOnly = detail.isChargeOnly
        seasonID = 0
        self.resumeLastPage = resumeLastPage
    }

    init(season: Season, episodes: [Episode], index: Int) {
        entries = episodes.map {
            Entry(aid: $0.aid, bvid: $0.bvid, cid: $0.cid, epID: $0.epID, title: $0.displayTitle, isVIP: $0.isVIP, skips: $0.skips)
        }
        pageIndex = index
        title = season.title
        synopsis = season.evaluate.trimmingCharacters(in: .whitespacesAndNewlines)
        ownerName = season.title
        cover = season.cover
        isChargeOnly = false
        seasonID = season.seasonID
        seasonType = season.type
        if season.lastEpisodeID > 0 { pgcResume = (season.lastEpisodeID, season.lastTime) }
    }

    /// Replace archive fields without changing the playing item or its launch context.
    func withPages(_ detail: VideoDetail, index: Int) -> PlayRequest {
        var updated = PlayRequest(detail: detail, pageIndex: index)
        updated.launchedFromDetail = launchedFromDetail
        updated.castQuality = castQuality
        updated.startAt = startAt
        updated.loadingDetail = detail.isPartial
        if detail.isPartial || updated.title.isEmpty { updated.title = title }
        if updated.ownerName.isEmpty { updated.ownerName = ownerName }
        if updated.ownerMid == 0 { updated.ownerMid = ownerMid }
        if updated.cover.isEmpty { updated.cover = cover }
        return updated
    }

    var current: Entry { entries[min(max(0, pageIndex), max(0, entries.count - 1))] }
    var isPGC: Bool { seasonID > 0 }
    var aid: Int { current.aid }
    var bvid: String { current.bvid }
    var cid: Int { entries.isEmpty ? 0 : current.cid }
    var epID: Int { current.epID }
    var hasNextPage: Bool { pageIndex + 1 < entries.count }
    var displayTitle: String {
        let value = entries.count > 1 || isPGC ? current.title : title
        return value.isEmpty ? (loadingDetail ? "正在加载…" : bvid) : value
    }
    var infoDescription: String {
        if loadingDetail { return "正在加载视频详情…" }
        guard synopsis.isEmpty || synopsis == "-" else { return synopsis }
        return displayTitle.isEmpty ? "暂无简介" : displayTitle
    }

    /// UGC parts as VideoPage, for PlaybackPolicy.
    var pages: [VideoPage] { entries.enumerated().map { VideoPage(cid: $1.cid, page: $0 + 1, part: $1.title, duration: 0) } }
}

/// Players release audio, sockets and timers here; called on dismissal and when replaced.
@MainActor
protocol PlayerTeardown: AnyObject {
    func teardown()
}

@MainActor
enum PlayerLauncher {
    /// Presents the native player modally from UIKit so the remote's Menu button
    /// dismisses it exactly like the system TV app.
    static func play(_ request: PlayRequest, fromDetail: Bool = false) {
        var request = request
        request.launchedFromDetail = fromDetail
        let lookup = fromDetail ? takeLookup(bvid: request.bvid, cid: request.cid, epID: request.epID) : nil
        present(PlayerViewController(request: request, initialLookup: lookup))
    }

    private struct Target: Equatable {
        let account: Account?
        let id: String
        let cid: Int
        var epID = 0

        func playInfo() async throws -> PlayInfo {
            epID > 0 ? try await API.pgcPlayInfo(epID: epID, cid: cid) : try await API.playInfo(bvid: id, cid: cid)
        }
    }

    private static let pageLists = PlaybackPrefetch<Target, VideoDetail>()
    private static let streams = PlaybackPrefetch<Target, PlayInfo>()
    private static var history: (key: Target, task: Task<JSON?, Never>)?
    private static var focusID: UUID?

    private static func cancelPrefetch() {
        pageLists.cancel()
        streams.cancel()
        history?.task.cancel()
        history = nil
    }

    enum Candidate {
        case card(VideoItem)
        case detail(PlayRequest)
    }

    /// Called by a focus-bound SwiftUI task. Only fetch metadata, never media or progress.
    static func prefetch(_ candidate: Candidate) async {
        if case let .card(item) = candidate, item.epID > 0 || item.liveRoomID > 0 { return }
        do { try await Task.sleep(for: .milliseconds(450)) } catch { return }
        guard !Task.isCancelled, !starting, CastReceiver.shared.player == nil else { return }
        let token = UUID()
        focusID = token
        cancelPrefetch()
        defer {
            if focusID == token {
                cancelPrefetch()
                focusID = nil
            }
        }
        let account = BiliClient.shared.currentAccount
        switch candidate {
        case let .detail(request):
            warmLookup(bvid: request.bvid, cid: request.cid, epID: request.epID, account: account)
        case let .card(item):
            let bvid = item.playbackBVID
            guard !bvid.isEmpty else { return }
            if item.cid > 0 {
                warmLookup(bvid: bvid, cid: item.cid, epID: 0, account: account)
                if account != nil, AppSettings.shared.resumePlayback {
                    let key = Target(account: account, id: bvid, cid: item.cid)
                    history = (key, Task { try? await API.playerInfo(bvid: bvid, cid: item.cid) })
                }
            } else {
                let task = pageLists.warm(Target(account: account, id: bvid, cid: 0)) { try await API.playbackPages(bvid: bvid) }
                Task {
                    guard let pages = try? await task.value, focusID == token, !starting,
                          pages.redirectEpID == 0, let first = pages.pages.first,
                          account == BiliClient.shared.currentAccount else { return }
                    warmLookup(bvid: bvid, cid: first.cid, epID: 0, account: account)
                }
            }
        }
        // Expire signed URLs and resume data even if the remote stays idle.
        try? await Task.sleep(for: .seconds(20))
    }

    private static func warmLookup(bvid: String, cid: Int, epID: Int, account: Account?) {
        guard cid > 0, epID > 0 || !bvid.isEmpty else { return }
        let key = Target(account: account, id: bvid, cid: cid, epID: epID)
        _ = streams.warm(key) { try await key.playInfo() }
    }

    private static func takeLookup(bvid: String, cid: Int, epID: Int = 0) -> Task<PlayInfo, Error>? {
        let key = Target(account: BiliClient.shared.currentAccount, id: bvid, cid: cid, epID: epID)
        return streams.take(key) { try await key.playInfo() }
    }

    /// A start already in progress (page list / season fetch); ignore repeated presses.
    private static var starting = false

    /// Start playurl immediately for a known CID. Only a missing CID or explicit page
    /// number needs a lightweight page list before we can ask for audio and video.
    static func playVideo(_ item: VideoItem, page: Int? = nil, fromDetail: Bool = false) {
        if item.epID > 0 { return playSeason(epID: item.epID) }
        start {
            let bvid = item.playbackBVID
            guard !bvid.isEmpty else { throw BiliError.invalidResponse }
            let seed = page == nil ? item.playbackSeed : nil
            var detail: VideoDetail
            if let seed {
                detail = seed
            } else {
                let key = Target(account: BiliClient.shared.currentAccount, id: bvid, cid: 0)
                if let pending = pageLists.take(key, retry: { try await API.playbackPages(bvid: bvid) }) {
                    detail = try await pending.value
                } else {
                    detail = try await API.playbackPages(bvid: bvid)
                }
                if detail.redirectEpID > 0 {
                    return try await startSeason(seasonID: nil, epID: detail.redirectEpID)
                }
                detail.mergeCardIfPartial(item)
            }
            guard !detail.pages.isEmpty else { throw BiliError.invalidResponse }
            let index = min(max(1, page ?? 1), detail.pages.count) - 1
            var request = PlayRequest(detail: detail, pageIndex: index, resumeLastPage: page == nil)
            request.launchedFromDetail = fromDetail
            request.loadingDetail = detail.isPartial
            request.unknownPageCount = seed != nil
            let cid = request.cid
            let lookup = takeLookup(bvid: bvid, cid: cid) ?? Task(priority: .userInitiated) {
                try await API.playInfo(bvid: bvid, cid: cid)
            }
            let key = Target(account: BiliClient.shared.currentAccount, id: bvid, cid: cid)
            let resume = seed != nil && history?.key == key ? history?.task : nil
            if resume != nil { history = nil }
            present(PlayerViewController(request: request, initialLookup: lookup, initialHistory: resume))
        }
    }

    /// Plays a season from the stage: the episode asked for, else the last watched, else the first.
    static func playSeason(seasonID: Int? = nil, epID: Int? = nil, startAt: Double = 0) {
        start { try await startSeason(seasonID: seasonID, epID: epID, startAt: startAt) }
    }

    /// 投屏: the part (cid) the phone was on, from where it was.
    static func playCast(aid: Int, cid: Int, startAt: Double, quality: Int? = nil) {
        start(latestWins: true) {
            let detail = try await API.videoDetail(aid: aid)
            if detail.redirectEpID > 0 {
                try await startSeason(seasonID: nil, epID: detail.redirectEpID, startAt: startAt, quality: quality)
                return
            }
            let page = detail.pages.firstIndex { $0.cid == cid }
            var request = PlayRequest(detail: detail, pageIndex: page ?? 0, resumeLastPage: page == nil)
            if startAt > 0 { request.startAt = startAt }
            request.castQuality = quality
            play(request)
        }
    }

    /// 投屏: a 番剧 episode, from where the phone was.
    static func playCast(seasonID: Int?, epID: Int, startAt: Double, quality: Int? = nil) {
        start(latestWins: true) { try await startSeason(seasonID: seasonID, epID: epID, startAt: startAt, quality: quality) }
    }

    private static func startSeason(seasonID: Int?, epID: Int?, startAt: Double = 0, quality: Int? = nil) async throws {
        let season = try await API.season(seasonID: seasonID, epID: epID)
        guard !season.episodes.isEmpty else { return showError("这部剧集还没有可以播放的内容") }
        var request = PlayRequest(season: season, episodes: season.episodes, index: season.targetIndex(opened: epID))
        if startAt > 0 { request.startAt = startAt }
        request.castQuality = quality
        play(request)
    }

    /// A cast that arrived while another start was running; it runs next (only the newest is kept).
    private static var queued: (@MainActor () async throws -> Void)?

    /// Runs one start at a time; errors become an alert. A second press while one runs is ignored, but a cast
    /// (`latestWins`) is queued so the phone's latest choice still plays.
    private static func start(latestWins: Bool = false, _ work: @escaping @MainActor () async throws -> Void) {
        guard !starting else {
            if latestWins { queued = work }
            return
        }
        starting = true
        Task {
            do {
                try await work()
            } catch {
                Log.player.error("start failed: \(error.localizedDescription, privacy: .public)")
                showError(error.localizedDescription)
            }
            starting = false
            if let next = queued {
                queued = nil
                start(next)
            }
        }
    }

    /// True while `present` tears down the player it replaces (it's not the viewer closing it).
    static private(set) var isReplacingPlayer = false

    /// Presents a player (VOD or live). Any player already open is torn down first, so audio,
    /// chat sockets and progress reports never keep running underneath (players never stack).
    static func present(_ controller: UIViewController, animated: Bool = true, completion: (() -> Void)? = nil) {
        PictureInPicture.end(except: controller)
        guard let root = rootViewController() else {
            // Cold launch from Top Shelf: the window may not exist yet.
            Task {
                try? await Task.sleep(nanoseconds: 500_000_000)
                if rootViewController() != nil { present(controller, animated: animated, completion: completion) } else { completion?() }
            }
            return
        }
        var chain: [UIViewController] = []
        var node = root.presentedViewController
        while let n = node {
            chain.append(n)
            node = n.presentedViewController
        }
        if chain.isEmpty {
            root.present(controller, animated: animated, completion: completion)
            return
        }
        isReplacingPlayer = true
        chain.compactMap { $0 as? PlayerTeardown }.forEach { $0.teardown() }
        isReplacingPlayer = false
        root.dismiss(animated: false) { root.present(controller, animated: animated, completion: completion) }
    }

    /// Whether a player (VOD or live) is on screen.
    static var isPlayerShowing: Bool {
        var node = rootViewController()?.presentedViewController
        while let n = node {
            if n is PlayerTeardown { return true }
            node = n.presentedViewController
        }
        return false
    }

    static func rootViewController() -> UIViewController? {
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        return scene?.windows.first(where: \.isKeyWindow)?.rootViewController
    }

    /// Closes any open player (e.g. before navigating from a deep link).
    static func dismissPlayers(then action: @escaping () -> Void) {
        guard let root = rootViewController(), root.presentedViewController != nil else { return action() }
        var node = root.presentedViewController
        while let n = node {
            (n as? PlayerTeardown)?.teardown()
            node = n.presentedViewController
        }
        root.dismiss(animated: true, completion: action)
    }

    static func showError(_ message: String) {
        let alert = UIAlertController(title: "无法打开", message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "好", style: .cancel))
        topViewController()?.present(alert, animated: true)
    }

    static func topViewController() -> UIViewController? {
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        var top = scene?.windows.first(where: \.isKeyWindow)?.rootViewController
        while let presented = top?.presentedViewController { top = presented }
        return top
    }
}

extension VideoDetail {
    /// The pagelist fallback only supplies pages and duration.
    mutating func mergeCardIfPartial(_ card: VideoItem) {
        guard isPartial, !card.title.isEmpty else { return }
        var merged = card
        merged.bvid = item.bvid
        merged.cid = item.cid
        merged.duration = item.duration
        item = merged
    }
}

extension Season {
    /// The episode a page or the stage is about: the one it was opened for, else the last watched, else the first.
    func targetIndex(opened epID: Int?) -> Int {
        epID.flatMap { id in episodes.firstIndex { $0.epID == id } }
            ?? episodes.firstIndex { $0.epID == lastEpisodeID }
            ?? 0
    }
}

/// Content of the player's swipe-down info tab.
struct PlayerInfoPanel: View {
    let title: String
    let subtitle: String
    var cover = ""
    var loading = false
    let actions: VideoActions?
    let openDetail: () -> Void

    var body: some View {
        HStack(alignment: .center, spacing: Theme.Spacing.l) {
            if !cover.isEmpty {
                CoverImage(url: cover, width: 480, height: 270)
                    .frame(width: 280)
                    .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
            }
            VStack(alignment: .leading, spacing: 10) {
                Text(title).font(Theme.Font.headline).lineLimit(2)
                Text(subtitle).font(Theme.Font.meta).foregroundStyle(.secondary).lineLimit(1)
                Button("查看完整详情", action: openDetail).buttonBorderShape(.capsule)
            }
            .frame(maxWidth: 700, alignment: .leading)
            Spacer()
            if loading {
                HStack(spacing: 16) {
                    ProgressView()
                    Text("正在加载详情…").font(Theme.Font.meta).foregroundStyle(.secondary)
                }
            } else if let actions {
                VideoActionRow(actions: actions, compact: true)
            }
        }
        .padding(.horizontal, Theme.pagePadding)
        .padding(.vertical, Theme.Spacing.m)
    }
}

struct NextVideoPanel: View {
    let title: String
    let label: String
    let play: () -> Void

    var body: some View {
        HStack(spacing: Theme.Spacing.l) {
            Text(title).font(Theme.Font.headline).lineLimit(2)
            Spacer()
            Button("播放" + label, systemImage: "forward.end.fill", action: play)
                .buttonBorderShape(.capsule)
        }
        .padding(.horizontal, Theme.pagePadding)
    }
}

extension Notification.Name {
    static let showPlayerDetail = Notification.Name("DanmuTV.showPlayerDetail")
    /// Posted when the player closes, so pages can refresh resume state.
    static let playerDismissed = Notification.Name("DanmuTV.playerDismissed")
}
