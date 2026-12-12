import BiliKit
import TVServices

/// Keeps the Top Shelf extension's 继续观看 row in step with the account's history.
@MainActor
enum TopShelf {
    private static var last: [ContinueWatchingShelf.Entry]?

    static func refresh() async {
        let accounts = AccountStore.shared
        guard let mid = accounts.currentID, !accounts.currentNeedsReLogin else {
            update([])
            return
        }
        guard let history = try? await API.history(after: API.HistoryCursor()).items,
              !Task.isCancelled, accounts.currentID == mid, !accounts.currentNeedsReLogin else { return }
        update(ContinueWatchingShelf.entries(from: history))
    }

    static func update(_ entries: [ContinueWatchingShelf.Entry]) {
        guard entries != last else { return }
        last = entries
        ContinueWatchingShelf.save(entries)
        TVTopShelfContentProvider.topShelfContentDidChange()
    }
}
