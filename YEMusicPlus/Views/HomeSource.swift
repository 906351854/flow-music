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

// MARK: - 顶部的歌单切换条

/// 相机模式那种横向分段条：左右滑，松手后居中那项成为当前歌单。
///
/// 为什么不用 `Picker(.segmented)`：系统分段控件不能横向滚动，
/// 而歌单可能有几十个；相机那种「滑到哪算哪」也更贴合「换一摞牌」这个动作。
struct SourceSegmentedBar: View {
    let sources: [HomeSource]
    let current: HomeSource
    let onSelect: (HomeSource) -> Void
    let onPullDown: () -> Void

    /// 滚动后居中的那一项。
    @State private var centeredID: String?
    /// 已经通知出去的那一项，避免同一次滚动重复触发。
    @State private var notifiedID: String?

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 2) {
                ForEach(sources) { source in
                    item(source)
                }
            }
            .scrollTargetLayout()
            .padding(.horizontal, 5)
        }
        .scrollTargetBehavior(.viewAligned)
        .scrollPosition(id: $centeredID, anchor: .center)
        .scrollClipDisabled()
        .frame(maxWidth: 336)
        .background {
            Capsule(style: .continuous)
                .fill(.black.opacity(0.30))
                .overlay {
                    Capsule(style: .continuous)
                        .strokeBorder(.white.opacity(0.08), lineWidth: 0.6)
                }
        }
        // 下滑展开完整歌单。ScrollView 只吃横向，纵向这一笔能并行收到。
        .simultaneousGesture(
            DragGesture(minimumDistance: 14)
                .onEnded { value in
                    guard value.translation.height > 24,
                          abs(value.translation.height) > abs(value.translation.width) else { return }
                    onPullDown()
                }
        )
        .onAppear {
            if centeredID == nil { centeredID = current.id }
            notifiedID = current.id
        }
        .onChange(of: current.id) { _, id in
            // 从菜单或播放器换过来时，把条也滚过去。
            if centeredID != id {
                withAnimation(.snappy(duration: 0.32)) { centeredID = id }
            }
            notifiedID = id
        }
        // 滚动停下才切换 —— `scrollPosition` 在滑动过程中是连续更新的，
        // 每帧都切一次歌单会把接口打爆。
        .onScrollPhaseChange { _, phase in
            guard phase == .idle,
                  let id = centeredID,
                  id != notifiedID,
                  let picked = sources.first(where: { $0.id == id }) else { return }
            notifiedID = id
            onSelect(picked)
        }
    }

    private func item(_ source: HomeSource) -> some View {
        let selected = source == current
        return Text(source.name)
            .font(.system(size: 14, weight: .semibold))
            .foregroundStyle(selected ? Theme.accent : Color.white.opacity(0.70))
            .lineLimit(1)
            .padding(.horizontal, 13)
            .padding(.vertical, 7)
            .background {
                if selected {
                    Capsule(style: .continuous)
                        .fill(.white.opacity(0.15))
                        .overlay {
                            Capsule(style: .continuous)
                                .strokeBorder(.white.opacity(0.16), lineWidth: 0.6)
                        }
                }
            }
            .contentShape(Capsule())
            .onTapGesture { onSelect(source) }
            .id(source.id)
    }
}

// MARK: - 下拉的玻璃菜单

/// 从顶部下拉展开的完整歌单列表：液态玻璃面板 + 三列图标网格。
/// 顶部的分段条只排得下几个，这里是全量。
struct SourceGlassMenu: View {
    let sources: [HomeSource]
    let current: HomeSource
    let isLoading: Bool
    let onSelect: (HomeSource) -> Void
    let onClose: () -> Void

    /// 上滑收起时的跟手位移（只允许向上）。
    @State private var dragUp: CGFloat = 0

    private let columns = Array(
        repeating: GridItem(.flexible(), spacing: 12, alignment: .top),
        count: 3
    )

    var body: some View {
        VStack(spacing: 0) {
            if sources.isEmpty || isLoading {
                ProgressView()
                    .tint(.white)
                    .padding(.vertical, 44)
            } else {
                LazyVGrid(columns: columns, spacing: 18) {
                    ForEach(sources) { source in
                        button(source)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.top, 22)
                .padding(.bottom, 14)
            }

            // 抓条在**底部**：这块面板是从屏幕顶部落下来的，收起是往上推，
            // 把手该放在手指自然落点的这一侧。参考图那种在顶部的，是往上弹的 sheet。
            Capsule()
                .fill(.white.opacity(0.32))
                .frame(width: 38, height: 5)
                .padding(.bottom, 10)
        }
        .frame(maxWidth: .infinity)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 40, style: .continuous))
        .offset(y: dragUp)
        .simultaneousGesture(
            DragGesture(minimumDistance: 12)
                .onChanged { value in
                    dragUp = min(value.translation.height, 0)
                }
                .onEnded { value in
                    if value.translation.height < -40 { onClose() }
                    withAnimation(.snappy(duration: 0.3)) { dragUp = 0 }
                }
        )
    }

    private func button(_ source: HomeSource) -> some View {
        let selected = source == current
        return Button {
            onSelect(source)
        } label: {
            VStack(spacing: 8) {
                Circle()
                    .fill(.black.opacity(selected ? 0.50 : 0.30))
                    .overlay {
                        Circle().strokeBorder(
                            selected ? Theme.accent.opacity(0.78) : Color.white.opacity(0.10),
                            lineWidth: selected ? 1.4 : 0.6
                        )
                    }
                    .overlay {
                        Image(systemName: symbol(for: source))
                            .font(.system(size: 21, weight: .medium))
                            .foregroundStyle(selected ? Theme.accent : Color.white.opacity(0.92))
                    }
                    .frame(width: 58, height: 58)

                Text(source.name)
                    .font(.system(size: 11.5, weight: selected ? .semibold : .regular))
                    .foregroundStyle(selected ? Theme.accent : Color.white.opacity(0.78))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: .infinity)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func symbol(for source: HomeSource) -> String {
        switch source.kind {
        case .daily: return "sparkles"
        case .roam: return "shuffle"
        case .playlist:
            return source.name.contains("喜欢") ? "heart.fill" : "music.note"
        }
    }
}
