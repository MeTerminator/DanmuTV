import BiliKit
import SwiftUI

/// Search by content type with recent queries and video result sorting.
struct SearchView: View {
    @State private var query = ""
    @State private var submitted = ""
    @State private var kind: API.SearchKind = .video
    @State private var hot: [String] = []
    @State private var order: API.VideoSearchOrder = .relevance
    @State private var showClearHistory = false
    @AppStorage("recentSearches") private var storedSearches = Data()

    private var history: [String] {
        (try? JSONDecoder().decode([String].self, from: storedSearches)) ?? []
    }

    private let kinds: [API.SearchKind] = API.SearchKind.allCases

    var body: some View {
        VStack(spacing: 0) {
            if submitted.isEmpty {
                trending
            } else {
                ChipRow(items: kinds, selection: $kind) { Text($0.title) }
                if kind == .video {
                    ChipRow(items: API.VideoSearchOrder.allCases, selection: $order) { Text($0.title) }
                }
                results.id("\(submitted)|\(kind.rawValue)|\(kind == .video ? order.rawValue : "")")
            }
        }
        .ambient("")
        .searchable(text: $query, prompt: "搜索视频、番剧、UP 主")
        .onSubmit(of: .search) { submit(query) }
        .confirmationDialog("清除搜索历史？", isPresented: $showClearHistory) {
            Button("清除搜索历史", role: .destructive) { storedSearches = Data() }
        }
        .task(id: query) {
            // Search as you type once there are 2+ characters and typing pauses (the tvOS keyboard is slow,
            // and every search is a risk-controlled request). Submitting searches immediately.
            try? await Task.sleep(nanoseconds: 1_400_000_000)
            guard !Task.isCancelled else { return }
            let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
            if (q.isEmpty || q.count >= 2), q != submitted { submit(q) }
        }
        .task { hot = (try? await API.hotSearch()) ?? [] }
    }

    private func submit(_ text: String) {
        let keyword = text.trimmingCharacters(in: .whitespacesAndNewlines)
        submitted = keyword
        guard !keyword.isEmpty else { return }
        let recent = [keyword] + history.filter { $0.caseInsensitiveCompare(keyword) != .orderedSame }
        if let data = try? JSONEncoder().encode(Array(recent.prefix(20))) { storedSearches = data }
    }

    private func select(_ keyword: String) {
        query = keyword
        submit(keyword)
    }

    private var trending: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Spacing.m) {
                if !history.isEmpty {
                    HStack {
                        SectionHeader(title: "搜索历史")
                        Spacer()
                        Button("清除") { showClearHistory = true }
                            .accessibilityLabel("清除搜索历史")
                            .padding(.trailing, Theme.pagePadding)
                    }
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 320), spacing: Theme.Spacing.s)]) {
                        ForEach(history, id: \.self) { word in
                            Button { select(word) } label: {
                                Label(word, systemImage: "clock")
                                    .lineLimit(1)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                    }
                    .padding(.horizontal, Theme.pagePadding)
                }
                if !hot.isEmpty {
                    SectionHeader(title: "大家都在搜", subtitle: "选一个直接搜索")
                    LazyVGrid(columns: [GridItem(.flexible(), spacing: Theme.Spacing.m), GridItem(.flexible(), spacing: Theme.Spacing.m)],
                              spacing: Theme.Spacing.s)
                    {
                        ForEach(Array(hot.enumerated()), id: \.offset) { i, word in
                            Button {
                                select(word)
                            } label: {
                                HStack(spacing: Theme.Spacing.m) {
                                    Text(verbatim: "\(i + 1)")
                                        .font(Theme.Font.numeral(40))
                                        .foregroundStyle(i < 3 ? Theme.accent : Theme.textTertiary)
                                        .fixedSize()
                                        .frame(width: 64, alignment: .trailing)
                                    Text(word).font(Theme.Font.body).lineLimit(1)
                                    Spacer()
                                }
                                .padding(.vertical, 4)
                            }
                            .buttonBorderShape(.roundedRectangle(radius: Theme.Radius.card))
                        }
                    }
                    .padding(.horizontal, Theme.pagePadding)
                }
            }
            .padding(.vertical, Theme.Spacing.l)
            .focusSection()
        }
    }

    @ViewBuilder
    private var results: some View {
        let q = submitted
        switch kind {
        case .video:
            let sort = order
            VideoGrid(emptyMessage: "没有找到相关视频") { page in
                try await API.searchVideos(q, page: page, order: sort)
            }
        case .bangumi, .movie:
            let k = kind
            PagedGrid(columns: 6, aspect: 3 / 4, emptyMessage: "没有找到相关\(k.title)") { page in
                let r = try await API.search(q, kind: k, page: page)
                return (r.results.map(API.seasonItem(fromSearch:)), r.hasMore)
            } card: { PosterCard(item: $0) }
        case .user:
            PagedGrid(columns: 5, aspect: 1, emptyMessage: "没有找到相关 UP 主") { page in
                let r = try await API.search(q, kind: .user, page: page)
                return (r.results.map(API.userItem(fromSearch:)), r.hasMore)
            } card: { UserCard(user: $0) }
        case .live:
            PagedGrid(emptyMessage: "没有找到相关直播") { page in
                let r = try await API.search(q, kind: .live, page: page)
                return (r.results.map(API.liveRoom(fromSearch:)), r.hasMore)
            } card: { LiveRoomCard(room: $0) }
        }
    }
}
