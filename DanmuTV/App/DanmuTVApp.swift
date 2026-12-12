import BiliKit
import SwiftUI

@main
struct DanmuTVApp: App {
    @State private var settings = AppSettings.shared
    @State private var accounts = AccountStore.shared

    init() {
        URLCache.shared = URLCache(memoryCapacity: 64 << 20, diskCapacity: 512 << 20)
        PictureInPicture.configureAudioSession()
        // Another profile's 继续观看 must not stay on the Home screen.
        NotificationCenter.default.addObserver(forName: .accountChanged, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { TopShelf.update([]) }
        }
        BiliClient.shared.onAuthFailure = {
            Task { @MainActor in await AccountStore.shared.handleAuthFailure() }
        }
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(settings)
                .environment(accounts)
        }
    }
}

struct RootView: View {
    enum Tab: Hashable, CaseIterable { case recommend, popular, ranking, dynamic, live, bangumi, search, me }

    #if DEBUG
    @MainActor private static var launchLinkHandled = false
    #endif

    @Environment(AppSettings.self) private var settings
    @Environment(AccountStore.self) private var accounts
    @Environment(\.scenePhase) private var scenePhase
    @State private var tab: Tab = .recommend
    @State private var backgroundedAt: Date?
    @State private var paths: [Tab: NavigationPath] = [:]
    /// Bumped when the already-selected tab is chosen again; that tab's grid refreshes.
    @State private var reselectCounts: [Tab: Int] = [:]

    var body: some View {
        @Bindable var accounts = accounts
        // One ground for every tab: ink tinted by whatever is focused. Pages draw nothing opaque over it.
        // A background (not a ZStack sibling): its image swaps must never re-lay out the tabs' scroll views.
        Group {
            TabView(selection: $tab) {
                BrowseStack(path: path(for: .recommend)) { RecommendView() }
                    .environment(\.tabReselectCount, reselectCounts[.recommend, default: 0])
                    .tabItem { Text("推荐") }
                    .tag(Tab.recommend)
                BrowseStack(path: path(for: .popular)) { PopularView() }
                    .environment(\.tabReselectCount, reselectCounts[.popular, default: 0])
                    .tabItem { Text("热门") }
                    .tag(Tab.popular)
                BrowseStack(path: path(for: .ranking)) { RankingView() }
                    .environment(\.tabReselectCount, reselectCounts[.ranking, default: 0])
                    .tabItem { Text("排行榜") }
                    .tag(Tab.ranking)
                if !settings.hideDynamicTab {
                    BrowseStack(path: path(for: .dynamic)) { DynamicView() }
                        .environment(\.tabReselectCount, reselectCounts[.dynamic, default: 0])
                        .tabItem { Text("动态") }
                        .tag(Tab.dynamic)
                }
                BrowseStack(path: path(for: .live)) { LiveView() }
                    .environment(\.tabReselectCount, reselectCounts[.live, default: 0])
                    .tabItem { Text("直播") }
                    .tag(Tab.live)
                BrowseStack(path: path(for: .bangumi)) { BangumiView() }
                    .tabItem { Text("番剧") }
                    .tag(Tab.bangumi)
                BrowseStack(path: path(for: .search)) { SearchView() }
                    .tabItem { Label("搜索", systemImage: "magnifyingglass") }
                    .tag(Tab.search)
                BrowseStack(path: path(for: .me)) { MeView() }
                    .tabItem { Text("我的") }
                    .tag(Tab.me)
            }
        }
        .background { AmbientBackdrop() }
        .background {
            TabBarSelectObserver {
                if paths[tab]?.isEmpty == false {
                    paths[tab] = NavigationPath()
                } else {
                    reselectCounts[tab, default: 0] += 1
                }
            }
        }
        .overlay(alignment: .bottom) {
            if let text = AppNotice.shared.text {
                NoticePill(text: text).padding(.bottom, 70)
            }
        }
        .task {
            // Outside mainland China, Akamai mirrors are usually faster (CDN 策略「海外优先 Akamai」).
            if let overseas = try? await API.isOverseas() { AppSettings.isOverseas = overseas }
        }
        .task {
            #if DEBUG
            // Lets `simctl launch … -deeplink danmutv://…` drive the UI without the "Open in" prompt.
            // Once per launch: the task runs again when the root reappears (e.g. AVKit dismissing a player for 画中画).
            if !Self.launchLinkHandled, let link = UserDefaults.standard.string(forKey: "deeplink"), let url = URL(string: link) {
                Self.launchLinkHandled = true
                handleDeepLink(url)
            }
            #endif
            CastReceiver.shared.start()
            await accounts.refreshTokenIfNeeded()
        }
        .task(id: accounts.currentNeedsReLogin ? nil : accounts.currentID) { await TopShelf.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: .showPlayerDetail)) { notification in
            guard let item = notification.object as? VideoItem else { return }
            paths[tab, default: NavigationPath()].append(item)
        }
        .onReceive(NotificationCenter.default.publisher(for: .playerDismissed)) { _ in
            Task { await TopShelf.refresh() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .autoRefresh)) { _ in
            Task { await TopShelf.refresh() }
        }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .background:
                backgroundedAt = Date()
                CastReceiver.shared.stop()
            case .active:
                CastReceiver.shared.start()
                // Pick up profiles / rotated tokens synced from other Apple TVs.
                accounts.reload()
                Task { await accounts.refreshTokenIfNeeded() }
                if let since = backgroundedAt,
                   Date().timeIntervalSince(since) > Double(settings.autoRefreshMinutes) * 60
                {
                    NotificationCenter.default.post(name: .autoRefresh, object: nil)
                }
                backgroundedAt = nil
            default:
                break
            }
        }
        // The app's only login sheet; every entry point sets `accounts.isLoginPresented`.
        .sheet(isPresented: $accounts.isLoginPresented) { LoginView() }
        // tvOS 多用户: an Apple TV user's first launch picks their Bilibili profile.
        .fullScreenCover(isPresented: $accounts.needsProfileChoice, onDismiss: {
            if accounts.loginAfterProfileChoice {
                accounts.loginAfterProfileChoice = false
                accounts.isLoginPresented = true
            }
        }) { ProfileChoiceView().environment(accounts) }
        .onOpenURL(perform: handleDeepLink)
    }

    private func path(for tab: Tab) -> Binding<NavigationPath> {
        Binding(
            get: { paths[tab, default: NavigationPath()] },
            set: { paths[tab] = $0 }
        )
    }

    /// `danmutv://video/<bvid>` opens the detail page; `danmutv://play/<bvid>[?p=<page>]` starts playback;
    /// `danmutv://login`, `danmutv://tab/<name>`, `danmutv://season/<id>`, `danmutv://ep/<id>`, `danmutv://user/<mid>`.
    private func handleDeepLink(_ url: URL) {
        guard url.scheme == "danmutv" else { return }
        let arg = url.pathComponents.dropFirst().first ?? ""
        switch url.host {
        case "login":
            tab = .me
            accounts.isLoginPresented = true
            return
        case "tab":
            let tabs: [String: Tab] = ["recommend": .recommend, "popular": .popular, "ranking": .ranking, "dynamic": .dynamic, "live": .live,
                                       "bangumi": .bangumi, "search": .search, "me": .me]
            if let t = tabs[arg] { tab = t }
            return
        case "season":
            tab = .bangumi
            guard let id = Int(arg) else { return }
            paths[.bangumi, default: NavigationPath()].append(SeasonRoute(seasonID: id))
            // `?play=N` also starts episode N (1-based).
            if let n = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "play" })?.value.flatMap(Int.init) {
                Task {
                    guard let season = try? await API.season(seasonID: id), season.episodes.indices.contains(n - 1) else { return }
                    PlayerLauncher.play(PlayRequest(season: season, episodes: season.episodes, index: n - 1))
                }
            }
            return
        case "ep":
            // danmutv://ep/<epID>: plays a 番剧 episode, resuming (Top Shelf 继续观看).
            if let id = Int(arg) { PlayerLauncher.dismissPlayers { PlayerLauncher.playSeason(epID: id) } }
            return
        case "live":
            // danmutv://live/<roomid>
            if let id = Int(arg) {
                LiveLauncher.open(LiveRoom(roomID: id, title: "", cover: "", uname: "", face: ""))
            }
            return
        case "user":
            tab = .recommend
            if let mid = Int(arg) { paths[.recommend, default: NavigationPath()].append(UserRoute(mid: mid, name: "")) }
            return
        #if DEBUG
        case "comments":
            // danmutv://comments/<aid>: the full comment list (device checks without a remote).
            tab = .recommend
            if let aid = Int(arg) { paths[.recommend, default: NavigationPath()].append(CommentsRoute(aid: aid, title: "")) }
            return
        #endif
        default:
            break
        }
        guard let bvid = url.pathComponents.dropFirst().first, bvid.hasPrefix("BV") else { return }
        switch url.host {
        case "video":
            // e.g. Top Shelf while a player is open: close it first so the page isn't hidden behind it.
            PlayerLauncher.dismissPlayers {
                tab = .recommend
                paths[.recommend, default: NavigationPath()].append(VideoItem(bvid: bvid))
            }
        case "play":
            let explicitPage = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .queryItems?.first(where: { $0.name == "p" })?.value.flatMap(Int.init)
            let page = explicitPage ?? 1
            Task {
                do {
                    let detail = try await API.videoDetail(bvid: bvid)
                    PlayerLauncher.play(PlayRequest(detail: detail, pageIndex: min(max(0, page - 1), max(0, detail.pages.count - 1)),
                                                    resumeLastPage: explicitPage == nil))
                } catch {
                    PlayerLauncher.showError(error.localizedDescription)
                }
            }
        default:
            break
        }
    }
}

/// tvOS selects tabs on focus. Pressing Select on the active tab need not write the selection binding again.
private struct TabBarSelectObserver: UIViewRepresentable {
    let onSelect: () -> Void

    func makeUIView(context: Context) -> ObserverView { ObserverView() }

    func updateUIView(_ view: ObserverView, context: Context) {
        view.onSelect = onSelect
    }

    final class ObserverView: UIView, UIGestureRecognizerDelegate {
        var onSelect: (() -> Void)?
        private lazy var tap: UITapGestureRecognizer = {
            let gesture = UITapGestureRecognizer(target: self, action: #selector(selected))
            gesture.allowedPressTypes = [NSNumber(value: UIPress.PressType.select.rawValue)]
            gesture.allowedTouchTypes = []
            gesture.cancelsTouchesInView = false
            gesture.delegate = self
            return gesture
        }()

        override func didMoveToWindow() {
            super.didMoveToWindow()
            tap.view?.removeGestureRecognizer(tap)
            window?.addGestureRecognizer(tap)
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive press: UIPress) -> Bool {
            guard press.type == .select, let window else { return false }
            var view = UIFocusSystem.focusSystem(for: window)?.focusedItem as? UIView
            while let current = view {
                if current is UITabBar { return true }
                view = current.superview
            }
            return false
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            true
        }

        @objc private func selected() { onSelect?() }
    }
}

/// Per-tab navigation stack with the shared destinations.
struct BrowseStack<Content: View>: View {
    @Binding var path: NavigationPath
    @ViewBuilder let content: () -> Content

    var body: some View {
        NavigationStack(path: $path) {
            content()
                .navigationDestination(for: VideoItem.self) { VideoDetailView(item: $0) }
                .navigationDestination(for: SeasonRoute.self) { SeasonDetailView(route: $0) }
                .navigationDestination(for: UserRoute.self) { UserSpaceView(route: $0) }
                .navigationDestination(for: FavFolder.self) { FolderPage(folder: $0) }
                .navigationDestination(for: LibraryRoute.self) { LibraryPage(route: $0) }
                .navigationDestination(for: SMBLocation.self) { SMBFolderView(location: $0) }
                .navigationDestination(for: CommentsRoute.self) { CommentsPage(route: $0) }
                .navigationDestination(for: CommentThreadRoute.self) { CommentThreadPage(route: $0) }
        }
        // On the stack, so pushed pages (detail, UP 主…) can push too.
        .environment(\.pushRoute, PushRouteAction { route in path.append(route) })
    }
}

private struct TabReselectCountKey: EnvironmentKey {
    static let defaultValue = 0
}

extension EnvironmentValues {
    /// Increments when the user re-selects the current tab in the tab bar.
    var tabReselectCount: Int {
        get { self[TabReselectCountKey.self] }
        set { self[TabReselectCountKey.self] = newValue }
    }
}
