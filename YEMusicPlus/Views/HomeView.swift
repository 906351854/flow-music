import SwiftUI

/// 首页：一摞纵向堆叠的封面流 —— 这也是首页唯一的形态。
///
/// 一叠唱片摊在屏幕上 —— 正中的那张最大、最实、正面朝着你；往上和往下，
/// 每一张都比前一张更小、更后仰、并被前一张压住一截，形成「一摞卡片」的纵深。
/// 上下拖动把整摞牌推走，松手吸附到最近的一张。
///
/// 会变的不是形态，是**牌堆的来源**：每日推荐是一个歌单，漫游是一个歌单，
/// 资料库里的每个歌单也是。点顶部标题换成别的歌单，牌堆就摆它的曲目；
/// 在别处播放了某个歌单，首页也会自动跟过去 —— 正在放什么歌单，
/// 封面流就摆什么歌单。
///
/// 大歌单不会一次性把封面画出来：牌堆只创建正中附近 9 张，
/// 外面的既没有视图也没有取图请求，翻到哪儿才加载到哪儿。
struct HomeView: View {
    @EnvironmentObject private var player: PlayerService

    /// 左上角头像被点：由 RootView 打开资料库（设置也收在那里）。
    var onAvatarTap: () -> Void = {}

    /// 右上角搜索被点：由 RootView 弹出搜索页。
    /// 搜索键从底部移到标题栏之后，底部那个位置让给了红心。
    var onSearchTap: () -> Void = {}

    /// 当前牌堆的来源。
    @State private var source: HomeSource = .daily
    @State private var tracks: [Track] = []
    @State private var isLoading = true
    @State private var failed: String?
    /// 歌单下拉是否展开。
    @State private var showSourceMenu = false
    /// 搜索模式：导航栏整条让给输入框，头像和歌单入口都收起来。
    @State private var searchActive = false
    @State private var searchQuery = ""
    @State private var searchResults: [Track] = []
    @State private var isSearchingInline = false
    @FocusState private var searchFocused: Bool
    /// 歌单清单（分段条和菜单共用同一份）。
    @StateObject private var sourceStore = HomeSourceStore()
    /// 每次换来源 +1。先发后到的旧请求据此丢弃，
    /// 否则快速连点两个歌单时，慢的那个回来会把画面盖回去。
    @State private var generation = 0

    /// 正中那张的序号（逻辑位置，整数）。只负责数组下标、触感、计数，
    /// **不负责动画** —— SwiftUI 不对 `Int` 做插值，只改它的话画面是瞬间跳过去的。
    @State private var index = 0
    /// 屏幕上的连续位置。所有「要动起来」的位移都改这个 CGFloat，
    /// 由 SwiftUI 的 spring 逐帧插值，`AlbumDeck3D` 拿到的是平滑过的 progress。
    @State private var visualIndex: CGFloat = 0
    /// 手指位移（向上为负），松手后归零。真正决定画面的是 `visualIndex - drag / step`。
    @State private var drag: CGFloat = 0
    /// 拖动过程中上一次打过触感的卡位，用来判断是否又越过一张。
    @State private var tickSlot: Int?
    /// 信息区当前展示的卡位。手势里直接更新，避免每帧重算几何。
    @State private var liveSlot = 0
    /// 调试用：让牌堆停在两张之间（`HOME_START_INDEX=3.5`），检查交棒那一瞬的姿态。
    /// 正常运行时恒为 0，一次加法，可以忽略。
    @State private var debugShift: CGFloat = 0
    /// 长按进入的「快速翻牌」模式：同样的手指距离翻更多张，
    /// 用来在大歌单里快速巡航。松手即退出。
    @State private var fastScroll = false
    /// 正中那张是否被按住 —— 透传给 3D 牌堆做下沉回弹。
    @State private var centerPressed = false
    /// 这一笔触摸是否已经变成拖动。是的话抬起时不触发播放 ——
    /// 否则从封面上开始滑牌，松手会顺带把歌切了。
    @State private var centerDragged = false

    /// 吸附动画。取 Apple `.snappy` 的手感：0.38 秒到位、末端几乎不过冲。
    /// 用弹簧而不是 easeOut —— 弹簧的加速度在起步和收尾都是连续的，
    /// 分页吸附看起来才「有重量」，而不是被一条曲线拽过去。
    private static let snapAnimation: Animation = .snappy(duration: 0.38, extraBounce: 0.03)

    var body: some View {
        // 菜单和导航栈并列在根 ZStack 里：只有这样才能拿到整块屏幕的宽度。
        // 挂在 `overlay` 上的话，提议尺寸是导航栈的内容区（Duo 上左右各有 54pt
        // 安全区，只剩 358pt），玻璃面板会缩在中间、右边露出导航栏按钮。
        ZStack(alignment: .top) {
            NavigationStack {
                ZStack {
                    // 动态弥散流光：颜色取自正在播放曲目的封面主题色，
                    // 播放时跟着实时音频的能量 / 低频 / 节拍律动。
                    // 只在首页用 —— 其他页面仍是静态的 AppBackground，
                    // 免得每屏都在跑全屏着色器。
                    FlowAurora()

                    content
                }
                // 搜索模式下结果从导航栏下方落下来，盖住牌堆。
                .overlay(alignment: .top) {
                    // 没输入、也没在搜时不占位 —— 否则导航栏下面会挂一个空面板。
                    if searchActive && (!searchResults.isEmpty || isSearchingInline) {
                        searchResultsPanel
                            .transition(.move(edge: .top).combined(with: .opacity))
                    }
                }
                .navigationBarTitleDisplayMode(.inline)
                // 标题就是歌单切换入口：带一个向下的箭头，点开是歌单列表。
                // 铺导航栏底色会在下沿切出一条明暗分界，和模糊封面接不上，
                // 所以背景继续交给页面里的渐变压暗。
                .toolbar {
                    if searchActive {
                        // 搜索时整条导航栏让给输入框，其他项全部收起。
                        ToolbarItem(placement: .topBarLeading) {
                            Button("取消") { closeSearch() }
                                .font(.system(size: 15, weight: .medium))
                                .foregroundStyle(Theme.accent)
                        }
                        // 放在 trailing：搜索框从搜索钮的位置向左展开，
                        // 而不是在中间凭空长出来。
                        ToolbarItem(placement: .topBarTrailing) {
                            searchField
                                .transition(.asymmetric(
                                    insertion: .scale(scale: 0.06, anchor: .trailing)
                                        .combined(with: .opacity),
                                    removal: .scale(scale: 0.06, anchor: .trailing)
                                        .combined(with: .opacity)
                                ))
                        }
                    } else {
                        ToolbarItem(placement: .principal) {
                            SourceMenuButton(current: source, isOpen: showSourceMenu) {
                                toggleSourceMenu()
                            }
                            // 播放时 body 会跟着进度频繁重算，不拦一下的话
                            // 按钮文字会跟着一起抖。
                            .equatable()
                        }
                        // 头像回左上角，搜索挪到右上角 —— 一头一尾两个 33pt 玻璃圆钮。
                        // 状态角标（转圈 / 换一批）跟在头像右边。
                        ToolbarItem(placement: .topBarLeading) {
                            HStack(spacing: 10) {
                                AvatarButton(action: onAvatarTap)
                                leadingStatus
                            }
                        }
                        ToolbarItem(placement: .topBarTrailing) {
                            searchButton
                                .transition(.scale(scale: 0.06, anchor: .trailing)
                                    .combined(with: .opacity))
                        }
                    }
                }
                .toolbarBackground(.hidden, for: .navigationBar)
            }

            // 歌单下拉。画在根 ZStack 里而不是 `.overlay` 或 `Menu` 里：
            // ① `Menu` 会被系统套一层按钮外观，胶囊比两侧圆钮高出一截（实测 53pt vs 45pt）；
            // ② `.overlay` 拿不到整块屏幕的尺寸。
            if showSourceMenu {
                sourceMenuLayer
            }
        }
        .task {
            if tracks.isEmpty { await bootstrap() }
            await sourceStore.loadIfNeeded()
        }
        // 输入停顿 380ms 再打接口，和搜索页同一套节奏。
        .task(id: searchQuery) {
            guard searchActive else { return }
            let keyword = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !keyword.isEmpty else {
                searchResults = []
                isSearchingInline = false
                return
            }
            try? await Task.sleep(for: .milliseconds(380))
            guard !Task.isCancelled else { return }
            isSearchingInline = true
            defer { isSearchingInline = false }
            searchResults = (try? await MusicAPI.search(keyword, limit: 24)) ?? []
        }
        .onChange(of: player.queueSource) { _, newValue in
            syncWithPlayer(newValue)
        }
        .onChange(of: player.current?.id) { _, newValue in
            followPlayer(newValue)
        }
    }

    // MARK: - 顶部

    /// 右上角搜索。尺寸与左上角头像按钮一致（33pt 玻璃圆），
    /// 两者同一行 —— 「头像 / 搜索」一头一尾，中间留给歌单标题。
    private var searchButton: some View {
        Button(action: openSearch) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 33, height: 33)
                // 和头像、歌单胶囊统一用 Capsule：Circle 会多一圈玻璃光环。
                .glassEffect(.regular.interactive(), in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("搜索")
    }

    /// 换来源时转圈；漫游时给一个「换一批」。放在导航栏左侧。
    @ViewBuilder
    private var leadingStatus: some View {
        if isLoading {
            ProgressView()
                .controlSize(.small)
                .tint(.white)
        } else if source.kind == .roam {
            Button {
                Task { await load(.roam, regenerate: true) }
            } label: {
                Image(systemName: "shuffle")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(.white)
                    .shadow(color: .black.opacity(0.5), radius: 6, y: 1)
                    .frame(width: 30, height: 30)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("换一批漫游")
        }
    }

    // MARK: - 顶部控件

    /// 系统搜索框。手拼的那版在字号、清除钮、光标上总差一点，直接包 `UISearchTextField`。
    private var searchField: some View {
        SystemSearchField(text: $searchQuery, autoFocus: searchActive)
            // 不写死宽度：放在 trailing 位时由系统给宽度，撑满可用空间，
            // 否则右边会空出一截、整个框看起来是偏左的。
            .frame(maxWidth: .infinity)
            .frame(height: 33)
    }

    /// 搜索模式下从导航栏下方落下来的结果面板。
    private var searchResultsPanel: some View {
        VStack(spacing: 0) {
            if isSearchingInline && searchResults.isEmpty {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small).tint(.white)
                    Text("搜索中…")
                        .font(.system(size: 13))
                        .foregroundStyle(.white.opacity(0.70))
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(14)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(Array(searchResults.enumerated()), id: \.element.id) { offset, track in
                            TrackRow(
                                track: track,
                                index: offset + 1,
                                isCurrent: player.current?.id == track.id
                            ) {
                                player.play(track: track, in: searchResults, source: .search)
                                closeSearch()
                            }
                            if offset < searchResults.count - 1 {
                                Divider().overlay(Theme.hairline).padding(.leading, 36)
                            }
                        }
                    }
                    .padding(.vertical, 4)
                }
                .frame(maxHeight: 360)
            }
        }
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(.white.opacity(0.10), lineWidth: 0.8)
        }
        .shadow(color: .black.opacity(0.35), radius: 24, y: 10)
        .padding(.horizontal, 12)
        .padding(.top, 6)
    }

    private func openSearch() {
        withAnimation(.snappy(duration: 0.28)) { searchActive = true }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) {
            searchFocused = true
        }
    }

    private func closeSearch() {
        searchFocused = false
        withAnimation(.snappy(duration: 0.24)) { searchActive = false }
        searchQuery = ""
        searchResults = []
        isSearchingInline = false
    }

    // MARK: - 歌单下拉

    /// 从导航栏下方落下来的歌单列表。点空白处收起。
    private var sourceMenuLayer: some View {
        GeometryReader { geo in
            ZStack(alignment: .top) {
                Color.black.opacity(0.22)
                    .ignoresSafeArea()
                    .onTapGesture { toggleSourceMenu() }

                VStack(spacing: 0) {
                    ForEach(sourceStore.allSources) { item in
                        Button {
                            toggleSourceMenu()
                            pick(item)
                        } label: {
                            HStack(spacing: 10) {
                                Text(item.name)
                                    .font(.system(size: 15,
                                                  weight: item == source ? .semibold : .regular))
                                    .lineLimit(1)
                                Spacer(minLength: 12)
                                if item == source {
                                    Image(systemName: "checkmark")
                                        .font(.system(size: 12, weight: .bold))
                                }
                            }
                            .foregroundStyle(item == source ? Theme.accent : Color.white.opacity(0.86))
                            .padding(.horizontal, 16)
                            .frame(height: 44)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)

                        if item.id != sourceStore.allSources.last?.id {
                            Rectangle()
                                .fill(.white.opacity(0.07))
                                .frame(height: 0.6)
                                .padding(.leading, 16)
                        }
                    }
                }
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity)
                .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
                .padding(.horizontal, 14)
                .padding(.top, geo.safeAreaInsets.top + 50)
                .transition(.scale(scale: 0.92, anchor: .top).combined(with: .opacity))
            }
            .frame(width: geo.size.width, height: geo.size.height, alignment: .top)
        }
        .ignoresSafeArea()
    }

    private func toggleSourceMenu() {
        DeckHaptics.tick(intensity: 0.7)
        withAnimation(.snappy(duration: 0.3)) { showSourceMenu.toggle() }
    }

    // MARK: - 状态分支

    @ViewBuilder
    private var content: some View {
        deckContent
    }

    @ViewBuilder
    private var deckContent: some View {
        if isLoading && tracks.isEmpty {
            loadingState
        } else if let failed, tracks.isEmpty {
            failureState(failed)
        } else if tracks.isEmpty {
            emptyState
        } else {
            stage
        }
    }

    private var loadingState: some View {
        VStack(spacing: 14) {
            ProgressView().tint(Theme.accent)
            Text("正在获取\(source.name)…")
                .font(.system(size: 13))
                .foregroundStyle(Theme.secondaryText)
                .lineLimit(1)
                .padding(.horizontal, 40)
        }
    }

    private func failureState(_ detail: String) -> some View {
        VStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 26, weight: .light))
                .foregroundStyle(Theme.accent)
            Text("加载失败").font(.system(size: 16, weight: .semibold))
            Text(detail)
                .font(.system(size: 12))
                .foregroundStyle(Theme.secondaryText)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 40)
            Button {
                Task { await load(source, regenerate: true) }
            } label: {
                Text("重试")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(Theme.base)
                    .padding(.horizontal, 24)
                    .padding(.vertical, 10)
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .background(Theme.accent, in: Capsule())
            .padding(.top, 4)
        }
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: "square.stack.3d.up.slash")
                .font(.system(size: 26, weight: .light))
                .foregroundStyle(Theme.accent)
            Text("这个歌单里还没有曲目")
                .font(.system(size: 14, weight: .medium))
            Text("点顶部的歌单名换一个")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Theme.accent)
                .padding(.top, 2)
        }
        .foregroundStyle(.white)
    }

    // MARK: - 舞台

    private var stage: some View {
        ZStack {
            // 牌堆单独一层、通屏铺满：卡片可以一路滑到状态栏和标签栏底下。
            GeometryReader { geo in
                let metrics = DeckMetrics(size: geo.size)
                let progress = visualIndex - drag / metrics.step(for: drag) + debugShift
                ZStack {
                    // 牌堆是**真 3D**（RealityKit 渲染的有厚度的专辑盒），
                    // 卡片之间的间距、缩放、倾角全部沿用 `DeckPose` 那套数。
                    // 上下都不做渐隐 —— 牌堆是拉通整个页面的，一路顶到导航栏和播放条底下。
                    //
                    // 用 `AnimatedDeck` 而不是直接放 `AlbumDeck3D`：
                    // SwiftUI 的 `withAnimation` 对普通 @State 只在渲染层插值，
                    // 子视图拿到的参数是一次性跳到终点的 —— RealityKit 的 update 闭包
                    // 只被调用一次，翻页就变成瞬间跳过去。实现 `Animatable` 之后，
                    // SwiftUI 会把 `animatableData` 逐帧插值并重建 body，3D 才会真的动。
                    AnimatedDeck(
                        progress: progress,
                        tracks: tracks,
                        metrics: metrics,
                        pressed: centerPressed
                    )
                    .frame(width: metrics.width, height: metrics.height)
                    // 点正中封面以上的空白 = 翻到上一张，以下 = 下一张。
                    //
                    // 只翻页、不播放 —— 相当于按了一下方向键，按了正中那张才是回车。
                    // 用户用它精确定位：点一下挪一张，看到想听的翻到正中再点它。
                    .onTapGesture(count: 1, coordinateSpace: .local) { loc in
                        slide(loc.y < metrics.centerY ? -1 : 1)
                    }

                    // 3D 牌堆不参与命中测试：正中那张的点击区用一块透明按钮罩出来，
                    // 尺寸和位置与改造前一致（side × scale(0)，圆心在 centerY）。
                    centerHitTarget(metrics, center: Int(progress.rounded()))
                }
                // 滑动手势挂在整块舞台上，而不是只挂在牌堆上 ——
                // 以前手指必须落在封面上才拖得动，看着像「按住封面才肯走」，
                // 和封面的点按（播放/暂停）抢同一片区域，轻扫一下常被认成点击。
                .contentShape(Rectangle())
                .simultaneousGesture(deckDrag(metrics))
                // 「长按快速翻牌」也上移到这里：牌堆现在是 RealityKit 视图，
                // 挂在它上面会被 3D 视图截走，挂在整块舞台上才和以前一样灵敏。
                .simultaneousGesture(fastScrollGesture)
            }
            .ignoresSafeArea()

            infoLayer
        }
        // 吸附到新的一张时给一次稍重的撞击。
        .sensoryFeedback(.impact(weight: .light, intensity: 0.85), trigger: index)
        // 长按后没拖就松手时，拖动手势的 onEnded 不会跑，快速模式会残留 ——
        // 这里兜底：进入后 2.5s 内没有走到 onEnded（onEnded 会先把它置回 false）就自动退出。
        .onChange(of: fastScroll) { _, on in
            guard on else { return }
            Task {
                try? await Task.sleep(for: .seconds(2.5))
                if fastScroll { fastScroll = false }
            }
        }
    }

    /// 信息区。放在安全区内，由系统保证它永远在标签栏 / 迷你播放条上方，
    /// 不依赖自己算安全区高度。
    private var infoLayer: some View {
        GeometryReader { geo in
            VStack(spacing: 0) {
                Spacer(minLength: 0)
                if let current = tracks[safe: liveSlot] {
                    infoPanel(current, slot: liveSlot, width: min(geo.size.width - 60, 336))
                }
            }
            // 底部要给常驻的播放条让位：安全区只挡住了胶囊本身，
            // 信息区还会贴着它。多留这一段，翻页计数才不会被播放条盖住。
            //
            .padding(.bottom, 64)
            .frame(width: geo.size.width, height: geo.size.height, alignment: .bottom)
        }
        .allowsHitTesting(false)
    }

    // MARK: - 正中封面的点击区

    /// 正中那张的点击区。3D 牌堆本身不接事件（RealityKit 的命中测试要逐实体算，
    /// 拖动手势也已经挂在整块舞台上），所以用一块透明按钮罩在正中那张的位置上，
    /// 尺寸和位置与改造前一致：`side × DeckPose.scale(0)`，圆心在 `centerY`。
    ///
    /// 只有正中这张可点 —— 上下露出的封面一律不可点。想翻页只能拖，杜绝误触。
    private func centerHitTarget(_ m: DeckMetrics, center: Int) -> some View {
        let size = m.side * DeckPose.scale(0)
        return Color.clear
            .frame(width: size, height: size)
            .contentShape(Rectangle())
            // 这里**不能用 Button**：舞台的拖动手势是 `simultaneousGesture`，
            // 两者并行识别，从封面上开始滑牌时 Button 仍会判成一次 tap，
            // 于是「滑一张 = 顺手切歌」。改成自己判位移的手势：
            // 位移超过 8pt 就标记为拖动，抬起时不再触发播放。
            .simultaneousGesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        let moved = abs(value.translation.height) > 8
                            || abs(value.translation.width) > 8
                        if moved {
                            centerDragged = true
                            // 拖动了就不是「按住」，把下沉态收回来。
                            if centerPressed { centerPressed = false }
                        } else if !centerPressed {
                            centerPressed = true
                        }
                    }
                    .onEnded { _ in
                        centerPressed = false
                        guard !centerDragged else {
                            centerDragged = false
                            return
                        }
                        tapCenter(center)
                    }
            )
            .position(x: m.width / 2, y: m.centerY)
            .accessibilityAddTraits(.isButton)
            .accessibilityLabel(tracks[safe: center].map { "播放 \($0.name)" } ?? "播放")
    }

    /// 正中那张被点：正在放它就播放 / 暂停，否则从这首开始放。
    private func tapCenter(_ center: Int) {
        guard let track = tracks[safe: center] else { return }
        if player.current?.id == track.id {
            player.togglePlayPause()
        } else {
            player.play(track: track, in: tracks, source: source.queueSource)
        }
    }

    // MARK: - 信息区

    /// 按估算字宽截断。中文标题加英文副标题一混排就特别长，
    /// SwiftUI 的 Text 在固定 frame 下偶尔仍会把字画出边界，索性自己量一遍。
    private func ellipsized(_ text: String, fontSize: CGFloat, width: CGFloat) -> String {
        let limit = max(24, width - fontSize)
        var result = ""
        var used: CGFloat = 0
        for ch in text {
            let isWide = ch.unicodeScalars.first.map { $0.value >= 0x2E80 } ?? false
            let advance = isWide ? fontSize : fontSize * 0.56
            if used + advance > limit {
                return result.trimmingCharacters(in: .whitespaces) + "…"
            }
            result.append(ch)
            used += advance
        }
        return text
    }

    private func infoPanel(_ track: Track, slot: Int, width: CGFloat) -> some View {
        VStack(spacing: 5) {
            Text(ellipsized(track.name, fontSize: 19, width: width))
                .font(.system(size: 19, weight: .semibold))
                .foregroundStyle(.white)
                .lineLimit(1)
                .frame(width: width)

            // 牌堆拉通之后这段字直接压在下方封面上，颜色完全不可控 ——
            // 原来的 secondaryText 在浅色封面上几乎读不出来，提亮到 0.8 白。
            Text(ellipsized(track.artistLine, fontSize: 12.5, width: width))
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(.white.opacity(0.80))
                .lineLimit(1)
                .frame(width: width)

            HStack(spacing: 6) {
                if let reason = track.recommendReason, !reason.isEmpty {
                    Text(reason)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(Theme.accent)
                        .lineLimit(1)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background {
                            // 封面颜色不可控：先垫一层暗底，再叠主题色，
                            // 不然浅色封面上这个胶囊整个消失。
                            Capsule().fill(.black.opacity(0.34))
                            Capsule().fill(Theme.accent.opacity(0.16))
                        }
                }
                if track.needsVip {
                    Text("VIP")
                        .font(.system(size: 9.5, weight: .semibold, design: .rounded))
                        .foregroundStyle(Theme.accent)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .background {
                            Capsule().fill(.black.opacity(0.34))
                            Capsule().fill(Theme.accent.opacity(0.16))
                        }
                }
            }
            .frame(width: width)
            // 翻页计数并进这一行、贴右边 —— 单独占一行的话，
            // 它会正好压在下方那张卡的底面歌名上（两者只差 6pt）。
            .overlay(alignment: .trailing) {
                counter(slot)
            }
        }
        .multilineTextAlignment(.center)
        // 牌堆拉通整个页面之后，这段文字直接压在下方露出的封面上，
        // 不再有一层渐隐垫底 —— 靠文字自己的投影保证任何封面颜色上都读得清。
        .shadow(color: .black.opacity(0.85), radius: 14, y: 3)
        .shadow(color: .black.opacity(0.55), radius: 4, y: 1)
    }

    private func counter(_ slot: Int) -> some View {
        HStack(spacing: 5) {
            Text("\(min(max(slot, 0), max(tracks.count - 1, 0)) + 1)")
                .foregroundStyle(.white.opacity(0.85))
            Text("/ \(tracks.count)")
                .foregroundStyle(.white.opacity(0.28))
        }
        .font(.system(size: 11, weight: .semibold, design: .rounded))
        .monospacedDigit()
        .shadow(color: .black.opacity(0.7), radius: 6, y: 1)
    }

    // MARK: - 手势

    /// 把牌堆翻到正中那张的上/下一张（`delta` 为 -1 / +1），只挪位置、不播放。
    /// 点上下空白处走这里 —— 定位用，按了正中封面才开始播。
    ///
    /// 动画改的是 `visualIndex`（CGFloat），不是 `index`（Int）：
    /// SwiftUI 不对 Int 做插值，以前这里写 `withAnimation { index = target }`
    /// 等于什么都没动 —— 画面是瞬间跳过去的。
    private func slide(_ delta: Int) {
        guard !tracks.isEmpty else { return }
        let target = min(max(index + delta, 0), tracks.count - 1)
        guard target != index else { return }
        tickSlot = nil
        liveSlot = target
        index = target
        withAnimation(Self.snapAnimation) {
            visualIndex = CGFloat(target)
        }
    }

    // MARK: 越界阻尼

    /// UIScrollView 那套 rubber band 曲线：
    /// `f(x) = (x·d·c) / (d + c·|x|)`。
    ///
    /// 起手 1:1 跟手，越拖越沉，渐近上限 `d·c`。Apple 的系数就是 c = 0.55。
    /// 之前写的是 `offset *= 0.35` —— 一越过边界就突然变慢，手感像「撞到墙」；
    /// rubber band 是连续变沉的，和系统滚动越界是同一个观感。
    private static func rubberBand(_ offset: CGFloat, dimension: CGFloat) -> CGFloat {
        let c: CGFloat = 0.55
        let x = abs(offset)
        let damped = (x * dimension * c) / (dimension + c * x)
        return offset < 0 ? -damped : damped
    }

    /// 到头了用 rubber band 收住，别让整摞牌滑出屏幕。
    private static func dampedOffset(
        _ offset: CGFloat, index: Int, count: Int, side: CGFloat
    ) -> CGFloat {
        if index <= 0 && offset > 0 {
            return rubberBand(offset, dimension: side * 0.6)
        }
        if index >= count - 1 && offset < 0 {
            return rubberBand(offset, dimension: side * 0.6)
        }
        return offset
    }

    private func deckDrag(_ m: DeckMetrics) -> some Gesture {
        DragGesture(minimumDistance: 6)
            .onChanged { value in
                guard !tracks.isEmpty else { return }
                if tickSlot == nil { DeckHaptics.prepare() }

                // 拖动期间必须逐帧跟手，不能带任何动画：
                // 上一次吸附的 spring 还没跑完时按下手指，新值会被那个 spring 平滑掉 ——
                // 手指走了一截、画面只挪了一点点，手感就是「发黏、滑不动」。
                var tx = Transaction()
                tx.disablesAnimations = true
                withTransaction(tx) {
                    // 长按后的快速模式：同样的手指距离翻接近两倍的牌。
                    drag = Self.dampedOffset(
                        value.translation.height,
                        index: index,
                        count: tracks.count,
                        side: m.side
                    ) * (fastScroll ? 1.9 : 1.0)
                }

                // 每越过一张卡就打一个轻点 —— 手指滑动的过程中就该有反馈，
                // 而不是等松手吸附那一下才震。
                let moved = drag
                let slot = Int((visualIndex - moved / m.step(for: moved)).rounded())
                let clamped = min(max(slot, 0), tracks.count - 1)
                if clamped != tickSlot {
                    tickSlot = clamped
                    liveSlot = clamped
                    DeckHaptics.tick()
                }
            }
            .onEnded { value in
                endVerticalDrag(value, metrics: m)
            }
    }

    /// 松手结算：取当前屏幕位置，再按 UIScrollView 的减速模型加上惯性段。
    ///
    /// 之前是「预测落点 → 取整 → clamp 到 ±2 张」，有两个问题：
    /// ① 一次最多 2 张，快速长滑被硬截断，看起来就是「滑过头又弹回来」；
    /// ② 落点固定、时长固定，没有「越滑越慢」的过程。
    ///
    /// 现在用系统的减速模型：`v(t) = v0 · 0.998^(1000t)`，
    /// 积分得到总滑行距离 `v0 · τ`（τ ≈ 0.4995s）。0.998 是
    /// `UIScrollView.DecelerationRate.normal`，和列表滚动的惯性是同一套数。
    private func endVerticalDrag(_ value: DragGesture.Value, metrics m: DeckMetrics) {
        guard !tracks.isEmpty else { return }

        // 步长按方向取。优先用速度判方向：快速轻扫时位移可能很小甚至为 0，
        // 只看位移会把「往下甩」当成往上，步长取错、翻的张数就跟着错。
        let direction = value.velocity.height != 0
            ? value.velocity.height
            : value.translation.height
        let step = m.step(for: direction)
        // 当前屏幕位置（连续）。`drag` 已经过 rubber band，这就是用户看到的位置。
        let current = visualIndex - drag / step

        let tau: CGFloat = 0.4995
        let gain: CGFloat = fastScroll ? 1.9 : 1.0
        let inertia = value.velocity.height * tau * gain

        // 手指已经走完的位移算在 `current` 里，这里只追加惯性段。
        let projected = current - inertia / step
        var target = Int(projected.rounded())
        target = min(max(target, 0), tracks.count - 1)

        // 从当前屏幕位置继续，避免「先跳一张再弹回」。
        var tx = Transaction()
        tx.disablesAnimations = true
        withTransaction(tx) {
            visualIndex = current
            drag = 0
        }

        tickSlot = nil
        liveSlot = target
        fastScroll = false
        index = target

        // 惯性动画：先快后慢，距离越远走越久。
        // 上限 1.8s —— 一次甩二十几张时再长就成了一条糊线，反而看不出经过了几张。
        let distance = abs(CGFloat(target) - current)
        let duration = min(max(0.28 + distance * 0.085, 0.32), 1.8)
        withAnimation(.timingCurve(0.16, 0.62, 0.28, 1, duration: duration)) {
            visualIndex = CGFloat(target)
        }
    }

    /// 长按进入快速翻牌：按住别动约半秒（打一次重触感），然后直接拖，
    /// 同样的距离能连着翻好几张，松手恢复。对付几百首的大歌单用。
    ///
    /// 用 simultaneous 而不是 sequenced：后者会让普通拖动先被长按阶段
    /// 卡住 0.4s，拖起来就「黏」了。残留状态靠 onEnded + 计时兜底清掉。
    private var fastScrollGesture: some Gesture {
        LongPressGesture(minimumDuration: 0.42, maximumDistance: 14)
            .onEnded { _ in
                guard !fastScroll else { return }
                fastScroll = true
                DeckHaptics.tick(intensity: 1.0)
            }
    }

    // MARK: - 来源切换

    private func pick(_ picked: HomeSource) {
        // 点的还是当前这个：漫游就换一批，其余什么也不做。
        if picked == source {
            if picked.kind == .roam {
                Task { await load(.roam, regenerate: true) }
            }
            return
        }
        Task { await load(picked) }
    }

    /// 播放器换了歌单 → 封面流跟过去。
    ///
    /// 只认「歌单」类来源：单曲和搜索结果不算，首页不会因为随手点了一首歌
    /// 就把整摞牌换掉。
    private func syncWithPlayer(_ queueSource: PlayerService.QueueSource) {
        guard !player.queue.isEmpty,
              let incoming = HomeSource(queueSource: queueSource),
              incoming != source else { return }
        // 之前可能正在加载另一张歌单，那条请求回来时不许把画面盖回去。
        generation += 1
        failed = nil
        isLoading = false
        adopt(player.queue, as: incoming)
    }

    private func followPlayer(_ id: Int?) {
        guard let id, drag == 0,
              let pos = tracks.firstIndex(where: { $0.id == id }),
              pos != index else { return }
        liveSlot = pos
        index = pos
        withAnimation(.spring(response: 0.45, dampingFraction: 0.85)) {
            visualIndex = CGFloat(pos)
        }
    }

    // MARK: - 数据

    private func bootstrap() async {
        #if DEBUG
        let env = ProcessInfo.processInfo.environment
        if env["HOME_SOURCE"] == "roam" {
            await load(.roam)
            applyDebugHooks()
            if env["HOME_SEARCH"] == "1" {
                openSearch()
                searchQuery = "周杰伦"
            }
            return
        }
        #endif

        if let playing = HomeSource(queueSource: player.queueSource), !player.queue.isEmpty {
            // 冷启动时先在放某个歌单：直接摆它，不再多打一次接口。
            adopt(player.queue, as: playing)
            isLoading = false
            failed = nil
        } else {
            await load(source)
        }

        #if DEBUG
        applyDebugHooks()
        if ProcessInfo.processInfo.environment["HOME_SEARCH"] == "1" {
                openSearch()
                searchQuery = "周杰伦"
            }
        #endif
    }

    private func load(_ target: HomeSource, regenerate: Bool = false) async {
        generation += 1
        let gen = generation

        source = target
        failed = nil

        // 正在放的就是这个歌单：直接用播放器的队列。
        // 既省一次请求，也保证「标题、牌堆、正在放的」三者是同一份东西。
        if !regenerate,
           let playing = HomeSource(queueSource: player.queueSource),
           playing == target,
           !player.queue.isEmpty {
            isLoading = false
            adopt(player.queue, as: target)
            return
        }

        isLoading = true
        do {
            let list = try await fetch(target)
            guard gen == generation else { return }
            isLoading = false
            if list.isEmpty {
                tracks = []
                index = 0
                visualIndex = 0
                liveSlot = 0
                failed = "这个歌单里还没有可播放的曲目"
            } else {
                adopt(list, as: target)
            }
        } catch {
            guard gen == generation else { return }
            isLoading = false
            tracks = []
            index = 0
            visualIndex = 0
            liveSlot = 0
            failed = error.localizedDescription
        }
    }

    private func fetch(_ target: HomeSource) async throws -> [Track] {
        switch target.kind {
        case .daily:
            return try await MusicAPI.dailyRecommendations()
        case .roam:
            return try await RoamPlaylist.build()
        case .playlist:
            guard let id = target.playlistID else { return [] }
            return try await MusicAPI.playlistDetail(id: id).tracks
        }
    }

    /// 换一摞牌。序号尽量落在正在放的那首上，这样点开就能接着听。
    private func adopt(_ list: [Track], as target: HomeSource) {
        source = target
        tracks = list
        drag = 0
        tickSlot = nil
        debugShift = 0

        var pos = 0
        if let id = player.current?.id,
           let found = list.firstIndex(where: { $0.id == id }) {
            pos = found
        }
        index = pos
        visualIndex = CGFloat(pos)
        liveSlot = pos
    }

    #if DEBUG
    /// 调试钩子：`HOME_START_INDEX` 停在指定卡位，`HOME_AUTOPLAY` 播首曲。
    private func applyDebugHooks() {
        let env = ProcessInfo.processInfo.environment

        if let raw = env["HOME_START_INDEX"],
           let slot = Double(raw), !tracks.isEmpty {
            let whole = min(max(Int(slot), 0), tracks.count - 1)
            index = whole
            visualIndex = CGFloat(whole)
            liveSlot = whole
            debugShift = CGFloat(slot - Double(whole))
        }

        if env["HOME_AUTOPLAY"] == "1",
           player.current == nil,
           let first = tracks.first {
            player.play(track: first, in: tracks, source: source.queueSource)
        }
    }
    #endif
}

// MARK: - 顶部歌单按钮

/// pull-down 歌单按钮。
///
/// 尺寸和两侧圆钮完全一致（33pt 玻璃胶囊）。
///
/// 为什么不用 `Menu`：系统会给 label 外面再套一层按钮外观，实测这个胶囊
/// 比头像 / 搜索高出一大截（53pt vs 45pt），换 `.borderlessButton` 也压不干净。
/// 改成普通 `Button` + 自己画下拉层，尺寸和动画才完全可控。
private struct SourceMenuButton: View, Equatable {
    let current: HomeSource
    let isOpen: Bool
    let onTap: () -> Void

    static func == (lhs: SourceMenuButton, rhs: SourceMenuButton) -> Bool {
        lhs.current == rhs.current && lhs.isOpen == rhs.isOpen
    }

    var body: some View {
        Button(action: onTap) {
            HStack(spacing: 4) {
                Text(current.name)
                    .font(.system(size: 15, weight: .semibold))
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .bold))
                    .opacity(0.72)
                    .rotationEffect(.degrees(isOpen ? 180 : 0))
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 13)
            // 两侧 33×33 的圆钮在 iOS 26 玻璃下会多渲染一圈外环，
            // 视觉直径 49pt；胶囊只有单层玻璃，33pt 会明显矮一截。
            // 这里按视觉尺寸对齐到 47pt（两侧外环实测 150px，
            // 49pt 时胶囊 156px，47pt 刚好 150px），不是按代码里的 33pt。
            .frame(height: 47)
            .glassEffect(.regular.interactive(), in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("选择歌单，当前是\(current.name)")
    }
}

// MARK: - 可动画的牌堆

/// 把连续的牌堆位置包成一个 `Animatable` 视图。
///
/// 为什么需要这一层：`withAnimation { visualIndex = target }` 里的 `visualIndex` 是
/// 普通 `@State`，SwiftUI 只会对**渲染属性**（opacity / offset / transform）做逐帧插值，
/// 传给子视图的普通参数是一次性跳到终点的。实测 `AlbumDeck3D` 的 update 闭包
/// 在翻页时只被调用一次（progress 12.000000 → 13.000000，中间一个点都没有）。
///
/// 实现 `Animatable` 之后，SwiftUI 会把 `animatableData` 从旧值逐帧插值到新值，
/// 每一帧重建一次 body —— RealityKit 于是拿到了 12.08 / 12.31 / 12.66 … 这样的中间位置。
private struct AnimatedDeck: View, Animatable {
    var progress: CGFloat
    let tracks: [Track]
    let metrics: DeckMetrics
    let pressed: Bool

    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    var body: some View {
        AlbumDeck3D(
            tracks: tracks,
            progress: progress,
            metrics: metrics,
            pressed: pressed
        )
    }
}

// MARK: - 小工具

private extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
