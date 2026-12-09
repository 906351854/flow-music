import SwiftUI

/// 滚动歌词面板。
///
/// 视觉上和首页的封面流一个路子：当前行最大最亮，往外每一行
/// 按距离逐级缩小、变淡，像一张摊开的牌堆 —— 只是没有翻转。
/// 上下渐隐不在这里做：面板的材质和歌词共用同一层羽化 mask
/// （在 HomeView 里），文字是溶进那团无边界的模糊里去的。
struct LyricsPanel: View {
    let lines: [LyricLine]
    let isLoading: Bool
    let currentTime: Double
    let onSeek: (Double) -> Void

    /// 上下渐隐（羽化 mask）。正在播放页需要它把文字溶进雾里；
    /// 首页歌词态不要 —— zed 明确要求「歌词不要遮罩」，文字直接浮在流光上，
    /// 靠投影保证可读性。
    var fadeEdges: Bool = true

    /// 非当前行是否统一亮度。默认按距离衰减（正在播放页的「越远越淡」）；
    /// 首页没有底板托着，衰减下去的下半屏几乎看不见，所以压平成同一个亮度。
    var flatDimming: Bool = false

    /// 当前该高亮的行：最后一条 `time <= 当前播放时间` 的歌词。
    private var activeIndex: Int? {
        var result: Int?
        for line in lines where line.time <= currentTime + 0.25 {
            result = line.id
        }
        return result
    }

    var body: some View {
        Group {
            if isLoading {
                Spacer()
                ProgressView()
                    .controlSize(.regular)
                    .tint(Theme.accent)
                Spacer()
            } else if lines.isEmpty {
                Spacer()
                Text("暂无歌词")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(.white.opacity(0.45))
                Spacer()
            } else {
                scrollView
            }
        }
        // 歌词文字自己的上下渐隐 —— 只 mask 文字（mask 不会伤到文字），
        // 和背景玻璃那团椭圆羽化接在一起：文字是溶进雾里去的。
        // 注意千万别把这层 mask 套到玻璃上，Material/玻璃被 mask 一拍平就废。
        // `fadeEdges == false` 时不套任何遮罩，文字原样显示（首页歌词态）。
        .mask {
            if fadeEdges {
                LinearGradient(
                    stops: [
                        .init(color: .clear, location: 0),
                        .init(color: .black, location: 0.18),
                        .init(color: .black, location: 0.82),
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

    private var scrollView: some View {
        ScrollViewReader { proxy in
            ScrollView(showsIndicators: false) {
                // 上下留白约 1/4 面板高，首尾行才有可能滚到正中间。
                LazyVStack(alignment: .center, spacing: 22) {
                    ForEach(lines) { line in
                        row(line)
                    }
                }
                .padding(.vertical, 160)
                .padding(.horizontal, 6)
            }
            .onChange(of: activeIndex) { _, newValue in
                guard let id = newValue else { return }
                withAnimation(.spring(response: 0.42, dampingFraction: 0.9)) {
                    proxy.scrollTo(id, anchor: .center)
                }
            }
            .onAppear {
                // 打开面板时先跳到正在唱的那句，别从第一行开始干瞪眼。
                if let id = activeIndex {
                    proxy.scrollTo(id, anchor: .center)
                }
            }
        }
    }

    /// 一行歌词。离当前行越远，越小越淡 —— 封面流的衰减曲线搬到文字上：
    /// 相邻行缩 10%、再往外每级递减，五级以外封底，只留一点余光。
    private func row(_ line: LyricLine) -> some View {
        let isActive = line.id == activeIndex
        let distance = activeIndex.map { abs(line.id - $0) } ?? 3
        let falloff = pow(0.90, CGFloat(min(distance, 5)))
        let dimness: Double = isActive
            ? 1.0
            : (flatDimming ? 0.52 : max(0.16, 0.46 - Double(distance) * 0.09))
        let text = line.text.isEmpty ? "♪" : line.text

        return Text(text)
            .font(.system(size: isActive ? 22 : 17,
                          weight: isActive ? .semibold : .regular))
            .foregroundStyle(isActive ? Color.white : Color.white.opacity(dimness))
            .lineLimit(3)
            .multilineTextAlignment(.center)
            // 锚在中心缩放，行在列里居中对齐 —— 缩小只是视觉上的退后，
            // 行本身的占位不变，不会把下面的行顶来顶去。
            .scaleEffect(falloff, anchor: .center)
            .animation(.easeInOut(duration: 0.3), value: activeIndex)
            .onTapGesture {
                // 点击任意一行跳到那句 —— 歌词本来就是最好的进度条。
                onSeek(line.time)
            }
            .frame(maxWidth: .infinity)
    }
}
