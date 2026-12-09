import SwiftUI

/// 歌词排版对齐方式。String RawRepresentable，可直接存进 `@AppStorage`。
enum LyricsAlignment: String {
    case leading
    case center

    var horizontal: HorizontalAlignment {
        switch self {
        case .leading: return .leading
        case .center: return .center
        }
    }

    /// frame / mask 的 alignment 参数要完整 Alignment（含 vertical）。
    var frameAlignment: Alignment {
        switch self {
        case .leading: return .leading
        case .center: return .center
        }
    }

    var text: TextAlignment {
        switch self {
        case .leading: return .leading
        case .center: return .center
        }
    }

    /// 缩放锚点：必须和排版对齐一致，否则当前行放大时会偏离基准线。
    var anchor: UnitPoint {
        switch self {
        case .leading: return .leading
        case .center: return .center
        }
    }
}

/// 逐字扫亮的遮罩。
///
/// 一句歌词可能自动换行成 N 排。如果直接用一整块矩形按 `总宽 × progress`
/// 去遮，N 排会同时亮同一个百分比 —— 这是错的。正确做法是先把进度换算成
/// 「已经扫过几排」：第 i 排的填充宽度 = clamp(progress × N - i, 0, 1)，
/// 于是第一排填满之后第二排才开始亮。
private struct KaraokeFill: Shape {
    var progress: CGFloat
    var lines: Int

    /// 只有 progress 参与逐帧插值；lines 变化（换行数变了）时直接跳，不要动画。
    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    func path(in rect: CGRect) -> Path {
        guard lines > 0, rect.width > 0, rect.height > 0 else { return Path() }
        var path = Path()
        let scanned = min(max(progress, 0), 1) * CGFloat(lines)
        let rowHeight = rect.height / CGFloat(lines)
        for i in 0..<lines {
            let fill = min(max(scanned - CGFloat(i), 0), 1)
            if fill > 0 {
                path.addRect(CGRect(
                    x: rect.minX,
                    y: rect.minY + CGFloat(i) * rowHeight,
                    width: rect.width * fill,
                    height: rowHeight
                ))
            }
        }
        return path
    }
}

/// Apple Music 风格的滚动歌词。
///
/// ## 参考了什么（代码全部自己写）
/// 找了三份开源实现，最终只借了「观感参数」，没有复制代码：
/// - **LyricFever**（MIT，644★）：非当前行按距离做景深模糊
///   `min(distance × 1.5, 6)`；切行时给一个级联延迟 `min(distance × 0.05, 0.3)`，
///   所以换行是一圈一圈荡开的，不是整屏同时变。
/// - **AMLL / MelismaKit**（AGPL-3.0）：逐字扫亮、非焦点行景深模糊、
///   手动滚动时解除跟随、停手后回弹。**只借鉴交互，未复制代码** ——
///   AGPL 与本项目的 MIT 许可不兼容，照搬会把整个包传染成 AGPL。
/// - **Apple Music 本体**：左对齐、当前行加粗放大、已唱部分高亮、其余压暗虚化。
///
/// ## 逐字是怎么来的
/// 我们的歌词是 LRC，只有**行级**时间戳，没有逐字时间。所以当前行的扫亮进度
/// 按「行时长内线性插值」估算 —— AMLL 处理 LRC 时也是这个折中：
/// 用下一行的开始时间当本行结束，唱到 60% 就填 60% 宽度。
/// 有逐字数据（TTML/QRC）时换掉 `fillProgress` 一个函数即可。
struct AppleMusicLyricsView: View {

    let lines: [LyricLine]
    let isLoading: Bool
    let currentTime: Double
    let onSeek: (Double) -> Void

    /// 已唱部分的颜色。默认纯白（Apple Music 的做法）；传主题色就是「跟着封面走」。
    var accent: Color = .white
    /// 上下渐隐。正在播放页需要它把文字溶进雾里；首页歌词态不套（zed 要求不要遮罩）。
    var fadeEdges: Bool = false

    /// 排版对齐。设置页可切；两个页面共享同一个 AppStorage key，改一处两处都变。
    @AppStorage("lyrics.alignment") private var alignmentRaw: String = LyricsAlignment.leading.rawValue

    /// 验证用启动参数 `-lyricsAlign center`，调试构建才认。
    private var alignment: LyricsAlignment {
        #if DEBUG
        if let override = UserDefaults.standard.string(forKey: "lyricsAlign"),
           let value = LyricsAlignment(rawValue: override) {
            return value
        }
        #endif
        return LyricsAlignment(rawValue: alignmentRaw) ?? .leading
    }

    /// 用户一上手滚动就停止跟随，停手 2.5s 后回到当前行 —— Apple Music 的行为。
    @State private var following = true
    @State private var resumeTask: Task<Void, Never>?

    /// 当前该高亮的行：最后一条 `time <= 当前时间` 的歌词。
    /// 留 0.25s 提前量，避免人声已经出来、字还没亮的错位感。
    private var activeIndex: Int? {
        guard !lines.isEmpty else { return nil }
        var result: Int?
        for (index, line) in lines.enumerated() where line.time <= currentTime + 0.25 {
            result = index
        }
        return result
    }

    /// 当前行的扫亮进度 0…1。用下一行的开始时间当本行结束。
    private func fillProgress(at index: Int) -> Double {
        guard lines.indices.contains(index) else { return 0 }
        let start = lines[index].time
        let end = index + 1 < lines.count ? lines[index + 1].time : start + 4
        let span = max(end - start, 0.6)
        return min(max((currentTime - start) / span, 0), 1)
    }

    var body: some View {
        Group {
            if isLoading && lines.isEmpty {
                ProgressView()
                    .controlSize(.regular)
                    .tint(Theme.accent)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if lines.isEmpty {
                Text("暂无歌词")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(.white.opacity(0.45))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                scrollView
            }
        }
    }

    // MARK: - 滚动

    private var scrollView: some View {
        ScrollViewReader { proxy in
            ScrollView(showsIndicators: false) {
                // 左右上下留白：首尾行也能滚到正中，最后一行不会被裁在屏幕边上。
                LazyVStack(alignment: alignment.horizontal, spacing: 24) {
                    ForEach(Array(lines.enumerated()), id: \.element.id) { index, line in
                        row(line: line, index: index)
                            .id(line.id)
                    }
                }
                .padding(.vertical, 150)
                .padding(.horizontal, 2)
            }
            // 手指介入就停跟随 —— 否则用户想看后面几句，会被一秒拉回当前行。
            .onScrollPhaseChange { _, newPhase in
                guard newPhase == .interacting else { return }
                following = false
                resumeTask?.cancel()
                resumeTask = Task {
                    try? await Task.sleep(for: .seconds(2.5))
                    guard !Task.isCancelled else { return }
                    following = true
                    guard let id = activeIndex else { return }
                    withAnimation(.spring(response: 0.55, dampingFraction: 0.86)) {
                        proxy.scrollTo(id, anchor: .center)
                    }
                }
            }
            .onChange(of: activeIndex) { _, newValue in
                guard following, let id = newValue else { return }
                // 弹簧而不是 easeOut：换行像被「带」过去，停下时有一点回弹。
                withAnimation(.spring(response: 0.55, dampingFraction: 0.86)) {
                    proxy.scrollTo(id, anchor: .center)
                }
            }
            .onAppear {
                guard let id = activeIndex else { return }
                proxy.scrollTo(id, anchor: .center)
            }
        }
        // 渐隐只裁在文字层上：Material / 玻璃被 mask 拍平会废（0.2.0 踩过）。
        .mask {
            if fadeEdges {
                LinearGradient(
                    stops: [
                        .init(color: .clear, location: 0),
                        .init(color: .black, location: 0.16),
                        .init(color: .black, location: 0.84),
                        .init(color: .clear, location: 1),
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            } else {
                Color.black
            }
        }
    }

    // MARK: - 一行

    private func row(line: LyricLine, index: Int) -> some View {
        let active = index == activeIndex
        let distance = activeIndex.map { abs(index - $0) } ?? 3
        let text = line.text.isEmpty ? "♪" : line.text
        let progress = active ? fillProgress(at: index) : 0

        // 景深：相邻行只模糊 1.5pt，越远越糊，封顶 6pt（LyricFever 的取值）。
        let blur: CGFloat = active ? 0 : min(CGFloat(distance) * 1.5, 6)
        // 压暗：当前行未唱部分也不能太暗，否则刚切行时整行像「没唱」。
        let unsung: Double = active ? 0.42 : max(0.26, 0.58 - Double(distance) * 0.07)
        // 字号不能直接做动画（Font 不可插值），改成固定 24pt + scaleEffect ——
        // scale 是 CGFloat，能被 spring 逐帧插值，切行时是「长出来」而不是跳一下。
        // 锚点放 leading：往右收，不会把整行推离左对齐基准。
        let scale: CGFloat = active ? 1.0 : 19.0 / 24.0

        return Text(text)
            .font(.system(size: 24, weight: .bold))
            .lineLimit(3)
            .multilineTextAlignment(alignment.text)
            .foregroundStyle(.white.opacity(unsung))
            // 先占满整行宽度，overlay 才能和底层用同一个排版宽度 ——
            // 否则两层各自按理想宽度换行，字会错位。
            .frame(maxWidth: .infinity, alignment: alignment.frameAlignment)
            .overlay {
                if active {
                    Text(text)
                        .font(.system(size: 24, weight: .bold))
                        .lineLimit(3)
                        .multilineTextAlignment(alignment.text)
                        .foregroundStyle(accent)
                        // 关键：这层也要占满整行宽度并与底层同对齐，
                        // 否则它按理想宽度排版，和底层错开半个字，看起来像重影。
                        .frame(maxWidth: .infinity, alignment: alignment.frameAlignment)
                        .mask(alignment: alignment.frameAlignment) {
                            GeometryReader { geo in
                                // 排数 = 实际渲染高度 / 单行行高。用 UIFont 的真实行高
                                // 而不是字号 × 系数，避免行距算错导致排数判少。
                                let lineHeight = UIFont.systemFont(
                                    ofSize: 24, weight: .bold
                                ).lineHeight
                                let rows = max(1, Int((geo.size.height / lineHeight).rounded()))
                                KaraokeFill(progress: progress, lines: rows)
                                    // 扫亮单独走线性：播放器 0.4s 才报一次时间，
                                    // 动画挂在这里而不是整行，切行时不会和 spring 抢属性。
                                    .animation(.linear(duration: 0.42), value: progress)
                            }
                        }
                }
            }
            // scale 放在 overlay 之后，底层和高亮层一起缩放，不会错开。
            .scaleEffect(scale, anchor: alignment.anchor)
            .blur(radius: blur)
            // 可读性靠文字自己的投影（不套在整块歌词外框上 —— 那会在顶部
            // 导航栏玻璃下面切出一块硬边矩形）。
            .shadow(color: .black.opacity(0.62), radius: 10, y: 2)
            .shadow(color: .black.opacity(0.35), radius: 3, y: 1)
            // 当前行一层很淡的辉光：压在任何封面色上都读得出来。
            .shadow(color: active ? accent.opacity(0.30) : .clear, radius: 18)
            .contentShape(Rectangle())
            .onTapGesture { onSeek(line.time) }
            // 切行：spring 的非线性收敛让新行「弹」出来、旧行收回去，
            // 缩放 / 虚化 / 亮度 / 辉光都被它一并插值。
            .animation(.spring(response: 0.52, dampingFraction: 0.78), value: activeIndex)
    }
}
