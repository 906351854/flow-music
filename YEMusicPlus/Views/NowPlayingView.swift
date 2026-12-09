import SwiftUI

/// 正在播放。
///
/// 两种形态，**点击封面切换**：
///
/// - **常态**：大封面 + 曲名 + 进度 + 三个运输键 + 模式/音质两枚小按钮。
/// - **歌词**：封面缩到左上角，原地让给居中的滚动歌词；标题栏和曲名淡出，
///   进度条与运输键留在底部 —— 看歌词时照样能拖进度、能暂停。
///   再点一下小封面就收回去。
///
/// 早期版本试过横滑开合，但这一页同时挂着 sheet 的下滑关闭和进度条的横向拖动，
/// 再叠一层全页横滑只会互相抢手势，实际表现是滑完之后整页失灵。点击没有这个代价。
///
/// 播放模式从原来的三枚胶囊收成一枚：轻点轮换，长按弹菜单直接选。
/// 三种模式本来互斥，摆三个按钮反而像能同时开。
struct NowPlayingView: View {
    @EnvironmentObject private var player: PlayerService

    /// 拖动进度条期间的本地值：手指位置优先于播放时钟，
    /// 否则 time observer 每秒更新会和拖动抢滑块，来回跳。
    @State private var isScrubbing = false
    @State private var scrubProgress: Double = 0

    // MARK: 布局常量
    //
    // 封面的位置全部由这组常量算出来，不再用 onGeometryChange 回量。
    // 之前那套「量出实际 frame 再算位移」在拖动时会因为布局回流把值写回去，
    // 一帧抖一帧，滚起来像卡死。常量是死的，永远不会抖。

    /// 页面左右边距。歌词层、主内容、缩小的封面共用这一个值，保证左边对齐。
    private static let pageInset: CGFloat = 26
    /// 顶部留白。
    private static let topInset: CGFloat = 40
    /// 头部固定高度。两行文字（22 + 4 + 12）约 42，取 46 留点余量。
    private static let headerHeight: CGFloat = 46
    /// 头部到封面的间距。
    private static let coverGap: CGFloat = 16
    /// 缩小后封面的边长。
    private static let smallCoverSide: CGFloat = 74
    /// 缩小后封面的顶部：和歌词层里那行曲名对齐。
    private static let smallTop: CGFloat = 34

    @State private var lyricsOpen = false
    @State private var lyricsProgress: CGFloat = 0

    @State private var lyricLines: [LyricLine] = []
    @State private var lyricLoading = false
    @State private var lyricTrackID: Int?

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .topLeading) {
                AppBackground()
                lyricsLayer(geo)
                contentLayer(geo)
                // 封面单独浮在最上层：它要在两种状态间飞行，
                // 放进 VStack 会被布局推着走，飞不准。
                coverLayer(geo)
            }
        }
        // 和「选择歌单」同款的弹出样式：大档 sheet + 拖拽指示条，
        // 往下一滑就能关 —— 不再是钉死在全屏上的整页。
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
        .sensoryFeedback(.selection, trigger: player.playMode)
        .task {
            await loadLyrics()
            #if DEBUG
            // 调试：模拟器没法点按截图，用 `NOW_LYRICS=1` 直接进歌词态。
            if ProcessInfo.processInfo.environment["NOW_LYRICS"] == "1" {
                lyricsOpen = true
                withAnimation(.easeOut(duration: 0.35)) { lyricsProgress = 1 }
            }
            #endif
        }
        .onChange(of: player.current?.id) { _, _ in
            // 换歌了：面板展开时歌词跟着换；没展开就等打开时再取，省一次请求。
            guard lyricsOpen else { return }
            Task { await loadLyrics(force: true) }
        }
    }

    /// 0…1 的开合进度，夹紧一次到处用。
    private var progress: CGFloat { min(max(lyricsProgress, 0), 1) }

    // MARK: - 主内容（不含封面）

    private func contentLayer(_ geo: GeometryProxy) -> some View {
        let p = progress
        let side = coverSide(geo)

        return VStack(spacing: 0) {
            header
                .frame(height: Self.headerHeight)
                .opacity(1 - p)
                .allowsHitTesting(p < 0.04)

            // 封面占位：封面由 coverLayer 绝对定位，这里只负责把下面的内容推到正确位置，
            // 尺寸与大封面严格一致，所以歌词态下曲名块淡出后不会留空洞。
            Color.clear
                .frame(height: side)
                .padding(.top, Self.coverGap)

            titleBlock
                .padding(.top, 18)
                .opacity(1 - p)
                .allowsHitTesting(p < 0.04)

            Spacer(minLength: 14)

            progressBlock

            transportControls
                .padding(.top, 16)

            secondaryControls
                .padding(.top, 14)

            if let notice = player.notice {
                Text(notice)
                    .font(.system(size: 11.5))
                    .foregroundStyle(Theme.accent.opacity(0.9))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(Theme.accent.opacity(0.12), in: Capsule())
                    .padding(.top, 12)
                    .opacity(1 - p)
            }
        }
        .padding(.horizontal, Self.pageInset)
        .padding(.top, Self.topInset)
        .padding(.bottom, 24)
        .frame(width: geo.size.width, height: geo.size.height, alignment: .top)
    }

    /// 封面边长。和原版一致：按宽度收，上限 330 —— **不按高度收**。
    /// 上一版多加了 `max(190, h - 560)` 的高度约束，在 iPhone Air 上把 330 压成 292，
    /// 看起来就是「封面比原来小了一圈」。
    private func coverSide(_ geo: GeometryProxy) -> CGFloat {
        min(geo.size.width - Self.pageInset * 2, 330)
    }

    // MARK: - 封面

    private func coverLayer(_ geo: GeometryProxy) -> some View {
        let p = progress
        let side = coverSide(geo)
        let small = Self.smallCoverSide

        // 大封面的中心：顶部留白 + 头部 + 间距 + 半径，和 contentLayer 的占位严格对齐。
        let big = CGPoint(x: geo.size.width / 2,
                          y: Self.topInset + Self.headerHeight + Self.coverGap + side / 2)
        // 小封面的中心：贴着 pageInset，纵向与歌词层那行曲名同高。
        let smallCenter = CGPoint(x: Self.pageInset + small / 2,
                                  y: Self.smallTop + small / 2)

        let center = CGPoint(x: big.x + (smallCenter.x - big.x) * p,
                             y: big.y + (smallCenter.y - big.y) * p)
        let scale = 1 + (small / side - 1) * p

        return ArtworkView(url: player.current?.coverURL,
                           cornerRadius: 26 + (12 - 26) * p)
            .frame(width: side, height: side)
            .contentShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
            .scaleEffect(scale)
            .shadow(color: .black.opacity(0.45), radius: 28 - 16 * p, y: 16 - 9 * p)
            .position(x: center.x, y: center.y)
            .onTapGesture { toggleLyrics() }
            .accessibilityElement()
            .accessibilityAddTraits(.isButton)
            .accessibilityLabel(lyricsOpen ? "收起歌词" : "显示歌词")
            .accessibilityHint("点按切换")
    }

    private func toggleLyrics() {
        let willOpen = !lyricsOpen
        lyricsOpen = willOpen
        withAnimation(.spring(response: 0.38, dampingFraction: 0.88)) {
            lyricsProgress = willOpen ? 1 : 0
        }
        DeckHaptics.tick(intensity: 0.8)
        if willOpen, lyricLines.isEmpty {
            Task { await loadLyrics(force: true) }
        }
    }

    // MARK: - 组件

    private var header: some View {
        VStack(spacing: 4) {
            Text("正在播放")
                .font(.system(size: 22, weight: .bold))
                .foregroundStyle(.white)
            // 副标题不重复歌手名（下面 titleBlock 已经有了），显示队列来源。
            Text(player.queueSource.name.isEmpty ? "来自播放队列" : "来自「\(player.queueSource.name)」")
                .font(.system(size: 12))
                .foregroundStyle(Theme.secondaryText)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity)
    }

    private var titleBlock: some View {
        VStack(spacing: 5) {
            Text(player.current?.name ?? "未在播放")
                .font(.system(size: 21, weight: .semibold))
                .foregroundStyle(.white)
                .multilineTextAlignment(.center)
                .lineLimit(2)

            Text(player.current?.artistLine ?? "")
                .font(.system(size: 13.5))
                .foregroundStyle(Theme.secondaryText)
                .lineLimit(1)

            if let level = player.streamLevel {
                Text(level.uppercased())
                    .font(.system(size: 9.5, weight: .bold, design: .rounded))
                    .foregroundStyle(Theme.accent)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Theme.accent.opacity(0.14), in: Capsule())
                    .padding(.top, 2)
            }
        }
    }

    private var progressBlock: some View {
        VStack(spacing: 7) {
            // 原生 Slider：iOS 26+ 自动获得液态玻璃滑块（弹性拇指、按压高亮、
            // 跟手插值），不用自绘。拖动时走本地 scrubProgress，松手才真正 seek。
            Slider(
                value: Binding(
                    get: { isScrubbing ? scrubProgress : player.progress },
                    set: { newValue in
                        scrubProgress = newValue
                        isScrubbing = true
                    }
                ),
                in: 0...1
            ) { editing in
                if !editing {
                    player.seek(fraction: scrubProgress)
                    isScrubbing = false
                }
            }
            .tint(Theme.accent)

            HStack {
                Text(Self.timeText(isScrubbing ? scrubProgress * player.duration : player.currentTime))
                Spacer()
                Text(Self.timeText(player.duration))
            }
            .font(.system(size: 11, design: .rounded))
            .foregroundStyle(Theme.tertiaryText)
            .monospacedDigit()
        }
    }

    private var transportControls: some View {
        HStack(spacing: 24) {
            Button {
                player.previous()
            } label: {
                Image(systemName: "backward.fill")
                    .font(.system(size: 20))
                    .foregroundStyle(.white)
                    .frame(width: 52, height: 52)
                    // 液态玻璃：interactive 才有按压回弹的玻璃手感。
                    .glassEffect(.regular.interactive(), in: Circle())
            }
            .buttonStyle(.plain)

            Button {
                player.togglePlayPause()
            } label: {
                ZStack {
                    if player.isLoading {
                        ProgressView().tint(.white)
                    } else {
                        Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: 25, weight: .semibold))
                            // 主题色图标压在玻璃上 —— 主按钮的层级感。
                            .foregroundStyle(Theme.accent)
                            // 符号替换过渡：播放↔暂停不是生硬换图。
                            .contentTransition(.symbolEffect(.replace))
                            .animation(.spring(duration: 0.32), value: player.isPlaying)
                    }
                }
                .frame(width: 68, height: 68)
                .glassEffect(.regular.interactive(), in: Circle())
            }
            .buttonStyle(.plain)

            Button {
                player.next()
            } label: {
                Image(systemName: "forward.fill")
                    .font(.system(size: 20))
                    .foregroundStyle(.white)
                    .frame(width: 52, height: 52)
                    .glassEffect(.regular.interactive(), in: Circle())
            }
            .buttonStyle(.plain)
        }
    }

    private var secondaryControls: some View {
        HStack(spacing: 12) {
            playModeMenu
            qualityMenu
        }
    }

    /// 播放模式：一枚小圆钮。
    ///
    /// 轻点轮换（列表 → 单曲 → 随机），长按弹菜单直接选 —— `Menu` 的
    /// `primaryAction` 正好是这个语义，不用自己接长按手势。
    private var playModeMenu: some View {
        Menu {
            ForEach(PlayerService.PlayMode.allCases) { mode in
                Button {
                    player.setPlayMode(mode)
                } label: {
                    Label {
                        Text(mode.label)
                    } icon: {
                        Image(systemName: player.playMode == mode ? "checkmark" : mode.symbol)
                    }
                }
            }
        } label: {
            Image(systemName: player.playMode.symbol)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(player.playMode == .listLoop
                                 ? Color.white.opacity(0.72)
                                 : Theme.accent)
                .frame(width: 38, height: 38)
                .glassEffect(.regular, in: Circle())
                .contentShape(Circle())
                // 换模式时图标原地换掉，给一个符号替换过渡，别硬切。
                .contentTransition(.symbolEffect(.replace))
        } primaryAction: {
            player.cyclePlayMode()
        }
        .accessibilityLabel("播放模式，当前\(player.playMode.label)")
        .accessibilityHint("轻点切换，长按选择")
    }

    private var qualityMenu: some View {
        Menu {
            ForEach(AppConfig.shared.quality.levels) { level in
                Button {
                    player.qualityLevel = level.id
                } label: {
                    Label(level.name, systemImage: player.qualityLevel == level.id ? "checkmark" : "")
                }
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "waveform")
                    .font(.system(size: 12, weight: .semibold))
                Text(player.qualityLabel)
                    .font(.system(size: 12, weight: .medium))
            }
            .foregroundStyle(Theme.accent)
            .padding(.horizontal, 13)
            .padding(.vertical, 9)
            .glassEffect(.regular, in: Capsule())
        }
    }

    // MARK: - 歌词层

    /// 铺满整页的柔和雾 + 左上角留白（给缩小的封面）+ 居中的滚动歌词。
    ///
    /// 层级在主内容**下面**：缩小的封面属于封面层，所以它永远浮在雾上；
    /// 雾和歌词只负责背景与文字，不需要知道封面在哪。
    private func lyricsLayer(_ geo: GeometryProxy) -> some View {
        let w = geo.size.width
        let h = geo.size.height
        // 歌词起点在封面下沿再留一点；下沿给进度条和运输键让位。
        let panelTop: CGFloat = Self.smallTop + Self.smallCoverSide + 22
        let bottomCluster: CGFloat = 210
        let panelHeight = max(170, h - panelTop - bottomCluster)

        return ZStack(alignment: .top) {
            if let track = player.current {
                AmbientFog(track: track, blur: 18)
                    .frame(width: w, height: h)
                    .mask {
                        LinearGradient(
                            stops: [
                                .init(color: .clear, location: 0),
                                .init(color: .black.opacity(0.92), location: 0.26),
                                .init(color: .black.opacity(0.92), location: 0.74),
                                .init(color: .clear, location: 1),
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                        .mask {
                            LinearGradient(
                                stops: [
                                    .init(color: .clear, location: 0),
                                    .init(color: .black.opacity(0.92), location: 0.24),
                                    .init(color: .black.opacity(0.92), location: 0.76),
                                    .init(color: .clear, location: 1),
                                ],
                                startPoint: .leading,
                                endPoint: .trailing
                            )
                        }
                    }
                    .allowsHitTesting(false)
            }

            // 小封面右侧的曲名 / 歌手：标题块已经淡出，信息挪到这儿跟着小封面站住。
            // 左边那个 clear 方块就是给缩小的封面留的槽，宽度与 smallCoverSide 一致。
            HStack(spacing: 12) {
                Color.clear
                    .frame(width: Self.smallCoverSide, height: Self.smallCoverSide)
                VStack(alignment: .leading, spacing: 3) {
                    Text(player.current?.name ?? "未在播放")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(2)
                    Text(player.current?.artistLine ?? "")
                        .font(.system(size: 12))
                        .foregroundStyle(Theme.secondaryText)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, Self.pageInset)
            .padding(.top, Self.smallTop)

            // 正在播放页用同一个歌词组件：这页背景是雾面，
            // 所以要 fadeEdges 把文字上下溶掉（首页歌词态不套遮罩）。
            AppleMusicLyricsView(
                lines: lyricLines,
                isLoading: lyricLoading,
                currentTime: player.currentTime,
                onSeek: { player.seek(to: $0) },
                accent: Theme.accent,
                fadeEdges: true
            )
            .frame(width: min(w - 48, 460), height: panelHeight)
            .padding(.top, panelTop)
        }
        .frame(width: w, height: h)
        .opacity(Double(progress))
        // 只在展开时接收点击：没展开时这一层完全透明且不该拦截任何触摸。
        .allowsHitTesting(lyricsOpen)
    }

    // MARK: - 数据

    private func loadLyrics(force: Bool = false) async {
        guard let track = player.current else {
            lyricLines = []
            lyricTrackID = nil
            lyricLoading = false
            return
        }
        if !force, lyricTrackID == track.id { return }

        let changed = lyricTrackID != track.id
        lyricTrackID = track.id
        if changed { lyricLines = [] }
        lyricLoading = lyricLines.isEmpty

        let lines = await LyricsStore.shared.lines(for: track.id)
        // 取的过程中又切歌了：这份结果已经过期，丢掉。
        guard lyricTrackID == track.id else { return }
        lyricLines = lines
        lyricLoading = false
    }

    private static func timeText(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "0:00" }
        let total = Int(seconds)
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}
