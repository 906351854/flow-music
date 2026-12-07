import SwiftUI

/// 首页封面流正在摆的那一摞牌来自哪个歌单。
///
/// 首页只有一种形态：封面流。能换的只有「牌堆的来源」——
/// 每日推荐是一个歌单，漫游是一个歌单，资料库里的每个歌单也是。
/// 选中谁，封面流就摆谁的曲目；正在播放的歌单变了，牌堆也跟着换。
struct HomeSource: Equatable, Hashable, Identifiable {
    enum Kind: Hashable {
        case daily
        case roam
        case playlist
    }

    var kind: Kind = .daily
    var name: String = "每日推荐"
    var playlistID: Int?
    /// 是不是资料库里自己的歌单（决定播放时上报的来源类型）。
    var owned: Bool = false

    var id: String { "\(kind)-\(playlistID ?? 0)" }

    static let daily = HomeSource(kind: .daily, name: "每日推荐")
    static let roam = HomeSource(kind: .roam, name: "漫游歌单")

    init(kind: Kind, name: String, playlistID: Int? = nil, owned: Bool = false) {
        self.kind = kind
        self.name = name
        self.playlistID = playlistID
        self.owned = owned
    }

    /// 播放器的队列来源 → 首页的牌堆来源。
    /// 单曲 / 搜索结果不是歌单，返回 nil，首页保持原样。
    init?(queueSource: PlayerService.QueueSource) {
        switch queueSource.kind {
        case .recommendation:
            self = .daily
        case .roam:
            self = HomeSource(kind: .roam,
                              name: queueSource.name.isEmpty ? "漫游歌单" : queueSource.name)
        case .playlist, .ownedPlaylist:
            self = HomeSource(kind: .playlist,
                              name: queueSource.name,
                              playlistID: queueSource.playlistID,
                              owned: queueSource.kind == .ownedPlaylist)
        case .single, .search:
            return nil
        }
    }

    /// 首页的牌堆来源 → 播放器上报的来源类型。
    var queueSource: PlayerService.QueueSource {
        switch kind {
        case .daily:
            return .recommendation
        case .roam:
            return .roam(name: name)
        case .playlist:
            return PlayerService.QueueSource(kind: owned ? .ownedPlaylist : .playlist,
                                             name: name,
                                             playlistID: playlistID)
        }
    }
}

// MARK: - 歌单清单

/// 首页顶部的歌单来源清单：内置两个 + 「我喜欢的音乐」+ 自建歌单。
///
/// 这段逻辑原本长在 `HomeSourcePicker`（一个 sheet）里。现在顶部换成
/// 相机模式那种横向分段条、下拉展开玻璃网格，两者要共用同一份数据，
/// 所以抽成 store —— 否则每开一次菜单就要重新拉一遍账号和歌单。
@MainActor
final class HomeSourceStore: ObservableObject {
    @Published private(set) var playlists: [PlaylistSummary] = []
    @Published private(set) var isLoading = false
    @Published private(set) var failed: String?

    private var loaded = false
    private var isLoggedIn: Bool { MusicClient.shared.isLoggedIn }

    var liked: PlaylistSummary? {
        if let special = playlists.first(where: \.isLikedMusic) { return special }
        return playlists.first { $0.name.contains("喜欢的音乐") }
    }

    var created: [PlaylistSummary] {
        let likedID = liked?.id
        return playlists.filter { $0.id != likedID && !$0.isLikedMusic && $0.subscribed != true }
    }

    /// 分段条和菜单里排的全部来源。
    /// 顺序固定：每日推荐 → 漫游 → 我喜欢的音乐 → 自建歌单。
    var allSources: [HomeSource] {
        var list: [HomeSource] = [.daily, .roam]
        if let liked {
            list.append(HomeSource(kind: .playlist,
                                   name: liked.name,
                                   playlistID: liked.id,
                                   owned: true))
        }
        for item in created {
            list.append(HomeSource(kind: .playlist,
                                   name: item.name,
                                   playlistID: item.id,
                                   owned: true))
        }
        return list
    }

    func loadIfNeeded() async {
        guard !loaded else { return }
        await load()
    }

    func load(force: Bool = false) async {
        guard isLoggedIn else {
            loaded = true
            return
        }
        guard !isLoading else { return }

        isLoading = true
        failed = nil
        defer { isLoading = false }

        do {
            let profile = try await MusicAPI.account()
            let cached = UserDefaults.standard.integer(forKey: "library.lastUID")
            guard let uid = profile?.userId ?? (cached > 0 ? cached : nil) else {
                failed = "取不到账号 UID，请稍后重试"
                return
            }
            UserDefaults.standard.set(uid, forKey: "library.lastUID")
            playlists = try await MusicAPI.userPlaylists(uid: uid, forceRefresh: force)
            loaded = true
        } catch {
            failed = error.localizedDescription
        }
    }
}
