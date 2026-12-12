import BiliKit
import SwiftUI

/// Each grid owns its cursor. A late page from a previous refresh cannot advance it.
@MainActor
private final class MobileFeedCursor {
    private var generation = 0
    private var index = 0

    func fetch(_ feed: API.MobileFeed, page: Int) async throws -> (items: [VideoItem], hasMore: Bool) {
        if page == 1 { generation += 1 }
        let current = generation
        let result = try await feed.load(after: page == 1 ? 0 : index)
        try Task.checkCancellation()
        guard current == generation else { throw CancellationError() }
        index = result.next ?? 0
        return (result.items, result.next != nil)
    }
}

/// 推荐: the lead recommendations on the stage, 继续观看 and 热门 shelves, then the feed.
struct RecommendView: View {
    @State private var cursor = MobileFeedCursor()
    @Environment(AccountStore.self) private var accounts

    var body: some View {
        let cursor = cursor
        let loggedIn = accounts.isLoggedIn && !accounts.currentNeedsReLogin
        VideoGrid(stage: ("为你推荐", "更多推荐"), shelves: { AnyView(HomeShelves(showsContinueWatching: loggedIn)) }, dislikes: true) { page in
            try await cursor.fetch(.recommend, page: page)
        }
        .id(accounts.currentID)
    }
}

/// 继续观看 (unfinished history) and today's 热门, refreshed with the tab.
private struct HomeShelves: View {
    let showsContinueWatching: Bool
    @Environment(\.tabReselectCount) private var tabReselectCount
    @Environment(AppSettings.self) private var settings
    @State private var unfinished: [HistoryEntry] = []
    @State private var popular: [VideoItem] = []

    var body: some View {
        // A VStack (not a Group): modifiers on an empty Group have nothing to attach to, so its task never runs.
        VStack(alignment: .leading, spacing: 0) {
            if !unfinished.isEmpty {
                Shelf(title: "继续观看", subtitle: "接着上次看到的地方") {
                    ForEach(unfinished.prefix(12)) { HistoryCard(entry: $0).frame(width: Theme.videoCardWidth) }
                    SeeAllCard(value: LibraryRoute.history, title: "全部历史")
                }
                .padding(.top, Theme.Spacing.section)
            }
            if !popular.isEmpty {
                Shelf(title: "热门", subtitle: "大家都在看") {
                    ForEach(popular.prefix(12)) { VideoCard(item: $0).frame(width: Theme.videoCardWidth) }
                    SeeAllCard(value: FeedRoute.popular)
                }
                .padding(.top, Theme.Spacing.section)
            }
        }
        .task(id: "\(showsContinueWatching)-\(settings.popularAnonymous)") { await load() }
        .onChange(of: tabReselectCount) { Task { await load() } }
        .onReceive(NotificationCenter.default.publisher(for: .autoRefresh)) { _ in Task { await load() } }
        .onReceive(NotificationCenter.default.publisher(for: .playerDismissed)) { _ in
            if showsContinueWatching { Task { await loadHistory() } }
        }
        // Profile switch: logged in before and after, so the task id above doesn't change.
        .onReceive(NotificationCenter.default.publisher(for: .accountChanged)) { _ in Task { await load() } }
    }

    private func load() async {
        async let p = try? await API.popular(page: 1, anonymous: settings.popularAnonymous).items
        if showsContinueWatching {
            await loadHistory()
        } else {
            unfinished = []
            TopShelf.update([])
        }
        popular = await p ?? []
    }

    private func loadHistory() async {
        let history = (try? await API.history(after: API.HistoryCursor()).items) ?? []
        unfinished = history.filter { $0.progress >= 0 && ($0.item.duration == 0 || $0.progress < $0.item.duration - 10) }
        TopShelf.update(ContinueWatchingShelf.entries(from: history))
    }
}

struct PopularView: View {
    @State private var cursor = MobileFeedCursor()
    @Environment(AppSettings.self) private var settings
    /// Pushed from the home shelf: no stage, a title instead.
    var asPage = false

    var body: some View {
        let cursor = cursor
        let anonymous = settings.popularAnonymous
        VideoGrid(autoRefresh: true, stage: asPage ? nil : ("热门", "更多热门"), fetch: { page in
            try await cursor.fetch(.popular(anonymous: anonymous), page: page)
        }, header: {
            if asPage { PageTitle(title: "热门", subtitle: "综合热门，实时更新") }
        })
        .id(anonymous)
    }
}

struct RankingView: View {
    @State private var category = API.rankingCategories[0]
    /// Read by the grid's fetcher: the grid keeps its first model, so a captured value would never change.
    @State private var box = RankingBox()

    var body: some View {
        let box = box
        // Ranking is a single 100-item page: the top three on a podium, the rest numbered.
        PagedGrid(autoRefresh: true, refreshKey: category, leadCount: 3, lead: { items in
            AnyView(
                HStack(alignment: .top, spacing: Theme.gridSpacing) {
                    ForEach(Array(items.enumerated()), id: \.element.id) { i, item in
                        VideoCard(item: item, rank: i + 1, numeralSize: 150)
                    }
                }
                .padding(.horizontal, Theme.pagePadding)
                .focusSection()
            )
        }, fetch: { page in
            guard page == 1 else { return ([], false) }
            return (try await API.ranking(categoryID: box.categoryID), false)
        }, header: {
            // Kept in the header so switching category refreshes in place and these chips keep focus.
            HStack(alignment: .center, spacing: 0) {
                Text("排行榜").font(Theme.Font.page).padding(.leading, Theme.pagePadding)
                ChipRow(items: API.rankingCategories, selection: $category, leadingInset: Theme.Spacing.l) { Text($0.name) }
            }
            .padding(.top, Theme.Spacing.s)
            .focusSection()
        }, rankedCard: { item, index in
            VideoCard(item: item, rank: index + 1)
        })
        .onChange(of: category) { box.categoryID = category.id }
    }
}

@MainActor
final class RankingBox {
    var categoryID = API.rankingCategories[0].id
}

/// 动态: new videos from followed uploaders.
struct DynamicView: View {
    @Environment(AccountStore.self) private var accounts
    var body: some View {
        if let account = accounts.current {
            DynamicBrowser(mid: account.mid).id(account.mid)
        } else {
            LoginPrompt(message: "登录后查看关注的 UP 主动态")
        }
    }
}

/// Keep the server's avatar order, then append any follows missing from the quick list.
@MainActor
@Observable
private final class DynamicUsers {
    let mid: Int
    private(set) var items: [UserItem] = []
    private(set) var loading = false
    private(set) var failed = false
    private var seen = Set<Int>()
    private enum Source {
        case avatars(String), all, web(Int)
    }

    private var next: Source?
    private var generation = 0

    init(mid: Int) { self.mid = mid }

    func reset(_ page: API.DynamicPage?) async {
        generation += 1
        loading = false
        failed = false
        seen = []
        items = (page?.users ?? []).filter { seen.insert($0.mid).inserted }
        if let page {
            next = page.moreUsers ? .avatars(page.userOffset) : .all
        } else {
            next = .web(1)
        }
        if items.isEmpty { await loadMore() }
    }

    private func fetch(_ source: Source) async throws -> ([UserItem], Source?) {
        switch source {
        case let .avatars(offset):
            let result = try await API.moreDynamicUsers(mid: mid, offset: offset)
            return (result.users, result.hasMore ? .avatars(result.offset) : .all)
        case .all:
            let users = try await API.allDynamicUsers(mid: mid)
            return (users, users.isEmpty ? .web(1) : nil)
        case let .web(page):
            let result = try await API.followings(mid: mid, page: page)
            return (result.items, result.hasMore ? .web(page + 1) : nil)
        }
    }

    func loadMore() async {
        guard !loading, next != nil else { return }
        let current = generation
        loading = true
        failed = false
        defer { if current == generation { loading = false } }
        while let source = next {
            do {
                try Task.checkCancellation()
                let (batch, following) = try await fetch(source)
                guard generation == current else { return }
                next = following
                let added = batch.filter { seen.insert($0.mid).inserted }
                if !added.isEmpty {
                    items.append(contentsOf: added)
                    return
                }
            } catch {
                guard generation == current, !BiliClient.isCancellation(error) else { return }
                switch source {
                case .avatars: next = .all
                case .all: next = .web(1)
                case .web:
                    failed = true
                    return
                }
            }
        }
    }
}

private struct DynamicBrowser: View {
    @State private var users: DynamicUsers
    @State private var selected: UserItem?

    init(mid: Int) {
        _users = State(initialValue: DynamicUsers(mid: mid))
    }

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            ScrollView {
                LazyVStack(spacing: 16) {
                    row(nil)
                    ForEach(users.items) { user in
                        row(user).onAppear {
                            if users.items.last?.mid == user.mid, !users.failed {
                                Task { await users.loadMore() }
                            }
                        }
                    }
                    if users.failed {
                        Button("重试加载关注列表") { Task { await users.loadMore() } }
                    } else if users.loading {
                        ProgressView()
                    }
                }
                .padding(24)
            }
            .frame(width: 360)
            .focusSection()

            DynamicFeed(user: selected, users: users)
                .id(selected?.mid)
                .focusSection()
        }
    }

    private func row(_ user: UserItem?) -> some View {
        Button { selected = user } label: {
            HStack(spacing: 14) {
                if let user {
                    Avatar(url: user.face, size: 50)
                } else {
                    Image(systemName: "square.grid.2x2.fill").frame(width: 50)
                }
                Text(user?.name ?? "全部动态").font(.system(size: 28)).lineLimit(1)
                Spacer(minLength: 0)
                if selected?.mid == user?.mid {
                    Image(systemName: "checkmark").foregroundStyle(Theme.accent)
                }
            }
            .frame(maxWidth: .infinity)
        }
    }
}

/// Each grid keeps one pagination protocol until its next refresh.
@MainActor
private final class DynamicCursor {
    private var offset = ""
    private var web = false
    private var generation = 0

    func fetch(page: Int, host: Int?, users: DynamicUsers) async throws -> (items: [VideoItem], hasMore: Bool) {
        if page == 1 { generation += 1 }
        let current = generation
        if page == 1 || !web {
            do {
                let result = try await API.dynamicVideoPage(mid: users.mid, hostMid: host, page: page, offset: page == 1 ? "" : offset)
                try Task.checkCancellation()
                guard current == generation else { throw CancellationError() }
                web = false
                offset = result.offset
                if host == nil, page == 1 { await users.reset(result) }
                return (result.items, result.hasMore)
            } catch {
                guard page == 1, current == generation, !BiliClient.isCancellation(error) else { throw error }
                if host == nil { await users.reset(nil) }
            }
        }
        try Task.checkCancellation()
        let result = try await API.dynamicVideos(offset: page == 1 ? "" : offset, hostMid: host, page: page)
        guard current == generation else { throw CancellationError() }
        web = true
        offset = result.offset
        return (result.items, result.hasMore)
    }
}

private struct DynamicFeed: View {
    let user: UserItem?
    let users: DynamicUsers
    @State private var cursor = DynamicCursor()

    var body: some View {
        let cursor = cursor
        PagedGrid(columns: 3, autoRefresh: true, emptyMessage: "暂无视频动态", fetch: { page in
            try await cursor.fetch(page: page, host: user?.mid, users: users)
        }, header: {
            VStack(alignment: .leading, spacing: 0) {
                PageTitle(title: user?.name ?? "全部动态", subtitle: user == nil ? "关注的 UP 主的视频" : "视频动态")
                if user == nil { FollowingLiveShelf() }
            }
        }) { VideoCard(item: $0) }
    }
}

/// Carries API cursors (feed offset / history cursor) between page requests. Each refresh starts a
/// new generation; a slow load-more from an older generation can't overwrite the new cursors.
@MainActor
final class OffsetCursor {
    private var generation = 0
    /// Cursor returned by page N, i.e. the input for page N + 1.
    private var offsets: [Int: String] = [:]
    private var histories: [Int: API.HistoryCursor] = [:]

    func begin(page: Int) -> Int {
        if page == 1 {
            generation += 1
            offsets = [:]
            histories = [:]
        }
        return generation
    }

    func offset(for page: Int) -> String { page == 1 ? "" : offsets[page - 1] ?? "" }
    func historyCursor(for page: Int) -> API.HistoryCursor { page == 1 ? API.HistoryCursor() : histories[page - 1] ?? API.HistoryCursor() }

    func commit(page: Int, generation: Int, offset: String? = nil, history: API.HistoryCursor? = nil) {
        guard generation == self.generation else { return }
        if let offset { offsets[page] = offset }
        if let history { histories[page] = history }
    }
}

/// 正在直播: followed streamers currently live.
struct FollowingLiveShelf: View {
    @State private var rooms: [LiveRoom] = []
    @Environment(\.tabReselectCount) private var tabReselectCount

    var body: some View {
        VStack(spacing: 0) {
            if !rooms.isEmpty {
                Shelf(title: "正在直播", subtitle: "\(rooms.count) 位关注的主播") {
                    ForEach(rooms) { LiveRoomCard(room: $0).frame(width: Theme.videoCardWidth) }
                }
                .padding(.bottom, Theme.Spacing.s)
            }
        }
        .task { await load() }
        .onChange(of: tabReselectCount) { Task { await load() } }
        .onReceive(NotificationCenter.default.publisher(for: .autoRefresh)) { _ in Task { await load() } }
    }

    private func load() async {
        // Live ones are listed first; two pages cover large follow lists.
        var live: [LiveRoom] = []
        for page in 1 ... 2 {
            guard let result = try? await API.liveFollowing(page: page) else { break }
            live += result.items.filter(\.isLive)
            if !result.hasMore || result.items.last?.isLive == false { break }
        }
        rooms = live
    }
}

/// 直播: followed streamers who are live, then recommended rooms.
struct LiveView: View {
    @Environment(AccountStore.self) private var accounts

    var body: some View {
        PagedGrid(autoRefresh: true, emptyMessage: "暂时没有推荐的直播", fetch: { page in
            page == 1 ? (try await API.liveRecommend(), false) : ([], false)
        }, header: {
            VStack(alignment: .leading, spacing: 0) {
                PageTitle(title: "直播", subtitle: "正在直播的主播")
                if accounts.isLoggedIn { FollowingLiveShelf().id(accounts.currentID) }
            }
        }, card: { LiveRoomCard(room: $0) })
    }
}
