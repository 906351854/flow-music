import SwiftUI

/// 根视图。
///
/// 不再有标签栏：主页（封面流）就是唯一的舞台，底部只留
/// 「播放条 + 搜索」两件东西，其余入口收进右上角的头像。
/// 头像点开是资料库（歌单陈列），设置再收在资料库的齿轮里。
struct RootView: View {
    @EnvironmentObject private var player: PlayerService
    @ObservedObject private var likes = LikeService.shared
    /// 调参面板状态：从设置页打开时要把资料库收掉（Debug 用）。
    @ObservedObject private var tuning = DeckTuning.shared

    @State private var showNowPlaying = false
    @State private var showProfile = false
    @State private var showSearch = false
    @State private var showLoginDebug = false
    /// 轻提示（试听片段 / 音质降级 / 自动跳过）的显示任务。
    @State private var noticeTask: Task<Void, Never>?
    @State private var showNotice = false

    var body: some View {
        HomeView(onAvatarTap: { showProfile = true },
                 onSearchTap: { showSearch = true })

            // 底部配件：播放条 + 搜索。用 safeAreaInset 而不是 overlay ——
            // 它会真的占掉一段安全区，主页的信息区（歌名/计数）自动抬到它上方，
            // 不会像浮层那样盖住内容；封面流本身 ignoresSafeArea，仍然通屏。
            .safeAreaInset(edge: .bottom, spacing: 0) {
                // safeAreaInset 会把负 spacing 钳回 0，所以下移用 offset：
                // 视觉上贴近屏幕底部圆角，安全区占位仍保持不变。
                dock
                    // 对齐 iOS 系统搜索框的高度：zed 用对比图标注，播放条
                    // 要和设置页底部那个「搜索」框处在同一水平线。
                    // 真机实测 24pt 会压到 home indicator，3pt 才是系统搜索框的高度。
                    .offset(y: 3)
            }
            .animation(.smooth(duration: 0.28), value: player.current?.id)
            // 从设置页把调参面板打开时，顺手把资料库 sheet 收掉 ——
            // 否则面板在 sheet 后面，看起来就像「开关没作用」。
            .onChange(of: tuning.isPanelVisible) { _, visible in
                #if DEBUG
                if visible { showProfile = false }
                #endif
            }
            // 正在播放页和「选择歌单」同款弹出样式：sheet + 拖拽指示条。
            .sheet(isPresented: $showNowPlaying) {
                NowPlayingView()
            }
            .sheet(isPresented: $showProfile) {
                LibraryView()
                    .presentationDetents([.large])
                    .presentationDragIndicator(.visible)
            }
            .sheet(isPresented: $showSearch) {
                SearchView()
                    .presentationDetents([.large])
                    .presentationDragIndicator(.visible)
            }
            #if DEBUG
            .sheet(isPresented: $showLoginDebug) {
                LoginSheet {}
            }
            #endif
            .alert("无法播放", isPresented: errorBinding) {
                Button("好", role: .cancel) { player.errorMessage = nil }
            } message: {
                Text(player.errorMessage ?? "")
            }
            // 轻提示：不值得弹窗的反馈（试听片段、降级、自动跳过）从这里飘一条，
            // 顶部居中，2.8s 自己消失。
            .overlay(alignment: .top) {
                if showNotice, let notice = player.notice {
                    HStack(spacing: 8) {
                        Image(systemName: "info.circle")
                            .font(.system(size: 12, weight: .semibold))
                        Text(notice)
                            .font(.system(size: 12.5, weight: .medium))
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(.ultraThinMaterial, in: Capsule())
                    .overlay(Capsule().strokeBorder(.white.opacity(0.1)))
                    .padding(.horizontal, 40)
                    // 下移到标题栏下方：原来贴着安全区顶部，会和右上角头像叠在一起。
                    .padding(.top, 52)
                    .transition(.move(edge: .top).combined(with: .opacity))
                }
            }
            .onChange(of: player.notice) { _, value in
                noticeTask?.cancel()
                guard value != nil else {
                    showNotice = false
                    return
                }
                withAnimation(.spring(response: 0.4, dampingFraction: 0.85)) { showNotice = true }
                noticeTask = Task {
                    try? await Task.sleep(for: .seconds(2.8))
                    guard !Task.isCancelled else { return }
                    withAnimation(.easeOut(duration: 0.3)) { showNotice = false }
                }
            }
            .task {
                // 头像不参与首屏布局，账号信息后台取即可，别拖慢启动。
                Task { await AccountStore.shared.loadIfNeeded() }
                // 红心状态要等账号信息回来才拉得到，排在它后面、同样放到后台。
                Task {
                    await AccountStore.shared.loadIfNeeded()
                    LikeService.shared.loadIfNeeded()
                }
                await runDebugScenario()
            }
    }

    // MARK: - 底部配件

    private var dock: some View {
        HStack(spacing: 10) {
            // 播放条常驻：没在放歌时是空态（点它去搜索），放歌后换成曲目信息。
            // 形态固定、高度一致，开始/结束播放时整页不会上下跳一格。
            PlayerBar(track: player.current) {
                if player.current == nil {
                    showSearch = true
                } else {
                    showNowPlaying = true
                }
            }
            likeButton
        }
        // 缩短一截并贴近屏幕底部圆角：左右各多收 12pt，底部不再留额外空隙。
        .padding(.horizontal, 28)
        .padding(.bottom, 0)
    }

    /// 红心收藏。占的是原来搜索按钮的位置；搜索已上移到标题栏左上角。
    private var likeButton: some View {
        let track = player.current
        let isLiked = likes.isLiked(track?.id)
        let busy = likes.isPending(track?.id)

        return Button {
            guard let track else {
                // 还没在放歌时按它没有意义，把手势导去搜索，别让按钮像坏了。
                showSearch = true
                return
            }
            Task {
                switch await likes.toggle(track) {
                case .ok:
                    break
                case .needLogin:
                    player.notice = "登录后才能收藏到「我喜欢的音乐」"
                case .failed(let message):
                    player.notice = "收藏失败：\(message)"
                }
            }
        } label: {
            ZStack {
                if busy {
                    ProgressView()
                        .controlSize(.small)
                        .tint(isLiked ? Theme.heart : .white)
                } else {
                    Image(systemName: isLiked ? "heart.fill" : "heart")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(isLiked ? Theme.heart : .white)
                        // 心一换成实心就轻轻弹一下，比纯换图更像「被按下了」。
                        .scaleEffect(isLiked ? 1.0 : 0.94)
                }
            }
            .frame(width: 50, height: 50)
            .glassEffect(.regular.interactive(), in: Circle())
            .contentShape(Circle())
            .animation(.spring(response: 0.3, dampingFraction: 0.55), value: isLiked)
        }
        .buttonStyle(.plain)
        .sensoryFeedback(.impact(weight: .light), trigger: isLiked)
        .accessibilityLabel(isLiked ? "取消收藏" : "收藏到喜欢的音乐")
        .opacity(track == nil ? 0.5 : 1)
    }

    #if DEBUG
    /// 仅调试用：通过 `-scenario <名称>` 启动参数直接跳到某个界面，
    /// 方便脚本截图验证（模拟器无法被自动化点按）。
    private func runDebugScenario() async {
        let scenario = UserDefaults.standard.string(forKey: "scenario") ?? ""
        guard !scenario.isEmpty else { return }

        switch scenario {
        case "search":
            try? await Task.sleep(for: .milliseconds(500))
            showSearch = true
        case "library":
            try? await Task.sleep(for: .milliseconds(500))
            showProfile = true
        case "settings":
            // 资料库自身再读 LIBRARY_SETTINGS 环境变量把设置页推开。
            try? await Task.sleep(for: .milliseconds(500))
            showProfile = true
        case "login":
            try? await Task.sleep(for: .milliseconds(600))
            showProfile = true
            try? await Task.sleep(for: .milliseconds(600))
            showLoginDebug = true
        case "play", "nowplaying":
            let demo = Track(
                id: 1330348068,
                name: "起风了",
                artists: [Track.Artist(id: 0, name: "冯沁苑(买辣椒也用券)")],
                album: Track.Album(id: 0,
                                   name: "起风了",
                                   picUrl: "https://p1.music.126.net/diGAyEmpymX8G7JcnElncQ==/109951163699673355.jpg"),
                durationMS: 325868,
                fee: 8
            )
            player.play(track: demo)
            if scenario == "nowplaying" {
                try? await Task.sleep(for: .seconds(3))
                showNowPlaying = true
            }
        case "follow":
            // 在资料库里播一个歌单 —— 验证封面流会不会跟着换成它。
            await playOwnedPlaylistDemo()
        default:
            break
        }
    }

    /// 调试用：拿资料库里「我喜欢的音乐」直接开播，模拟用户从歌单页点了播放。
    private func playOwnedPlaylistDemo() async {
        guard let profile = try? await MusicAPI.account(),
              let uid = profile.userId else { return }
        let playlists = (try? await MusicAPI.userPlaylists(uid: uid)) ?? []
        guard let target = playlists.first(where: \.isLikedMusic) ?? playlists.first,
              let detail = try? await MusicAPI.playlistDetail(id: target.id),
              let first = detail.tracks.first else { return }
        player.play(track: first,
                    in: detail.tracks,
                    source: .playlist(target, owned: true))
        try? await Task.sleep(for: .milliseconds(900))
    }
    #else
    private func runDebugScenario() async {}
    #endif

    private var errorBinding: Binding<Bool> {
        Binding(
            get: { player.errorMessage != nil },
            set: { if !$0 { player.errorMessage = nil } }
        )
    }
}
