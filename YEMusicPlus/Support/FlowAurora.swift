import SwiftUI
import QuartzCore

/// 首页背景：柔和、连续的动态弥散流光。
///
/// 三个颜色都来自**正在播放曲目**的封面（`ArtworkPalette`）—— 和专辑盒四周的
/// 主题色是同一份提取结果，所以「流光颜色」和「盒子颜色」永远同源，不会各算各的。
/// 没在播放时用 `ArtworkPalette.fallback`（品牌色），页面不会变成一片死黑。
///
/// 「律动」有两个来源：
/// - 时间：光斑位置和域扭曲一直缓慢漂移，即使暂停也在动（连续、不跳变）。
/// - 音频：`AudioReactor` 每帧给出能量 / 低频 / 节拍，分别驱动亮度、光斑半径和提亮。
///
/// 性能取舍：
/// - 着色器是全屏每帧执行，所以只做三团高斯 + 两次正弦扭曲，不用噪声纹理、不用 fbm。
/// - 暂停时刷新率降到 60Hz：漂移本来就很慢，看不出差别，但省一半片元开销。
/// - 主题色变化不是硬切，而是在读取侧按帧插值（`AuroraMixer`），换歌时是一次柔和的流动。
struct FlowAurora: View {

    @EnvironmentObject private var player: PlayerService

    @State private var palette: ArtworkPalette = .fallback
    @State private var mixer = AuroraMixer()
    @State private var started = Date()

    var body: some View {
        TimelineView(
            .animation(minimumInterval: player.isPlaying ? 1.0 / 120.0 : 1.0 / 60.0)
        ) { timeline in
            GeometryReader { geo in
                let seconds = Float(timeline.date.timeIntervalSince(started))
                let audio = AudioReactor.shared.snapshot()
                let colors = mixer.step(toward: palette, now: CACurrentMediaTime())
                Rectangle()
                    .colorEffect(
                        ShaderLibrary.flowAurora(
                            .float2(CGSize(width: geo.size.width, height: geo.size.height)),
                            .float(seconds),
                            .float(audio.level),
                            .float(audio.bass),
                            .float(audio.beat),
                            .float3(colors.base.x, colors.base.y, colors.base.z),
                            .float3(colors.first.x, colors.first.y, colors.first.z),
                            .float3(colors.second.x, colors.second.y, colors.second.z),
                            .float3(colors.third.x, colors.third.y, colors.third.z)
                        )
                    )
            }
        }
        .ignoresSafeArea()
        .task(id: player.current?.id) {
            // 命中缓存时第一帧就是对的颜色，不会先闪一下品牌色。
            if let hit = ArtworkPalette.cached(player.current?.coverURL) {
                palette = hit
                return
            }
            if let fresh = await ArtworkPalette.palette(for: player.current?.coverURL) {
                palette = fresh
            }
        }
    }
}

/// 主题色 → 着色器参数的逐帧插值器。
///
/// 换歌时主题色是整块换掉的，直接传给着色器就是一次硬切。这里按帧向目标值
/// 靠拢（时间常数 0.45s 左右），视觉上就是流光「流」到新颜色。
///
/// 故意做成不带 `@Published` 的普通类：它每帧都会被读写，用 `@StateObject`
/// + `@Published` 会让 SwiftUI 每帧收到一次变更通知再重算一遍 body，得不偿失。
final class AuroraMixer {

    struct Colors {
        var base: SIMD3<Float>
        var first: SIMD3<Float>
        var second: SIMD3<Float>
        var third: SIMD3<Float>
    }

    private var current: Colors
    private var target: Colors
    private var targetPalette: ArtworkPalette?
    private var lastTime: CFTimeInterval = 0

    init() {
        let initial = Self.colors(for: .fallback)
        current = initial
        target = initial
    }

    func step(toward palette: ArtworkPalette, now: CFTimeInterval) -> Colors {
        if targetPalette != palette {
            targetPalette = palette
            target = Self.colors(for: palette)
        }
        let dt = Float(min(max(now - lastTime, 0), 0.1))
        lastTime = now
        // 0.45s 的时间常数：够慢，看得出是「流动」；够快，不至于拖到下一首已经放了半分钟。
        let k = 1 - exp(-dt / 0.45)
        current.base += (target.base - current.base) * k
        current.first += (target.first - current.first) * k
        current.second += (target.second - current.second) * k
        current.third += (target.third - current.third) * k
        return current
    }

    /// 三个光斑的取色：主色（亮）→ 主色（深）→ 次色。
    /// 同一色相的深浅两团叠在一起才有「弥散」的层次，第三团换色相才有流动感。
    private static func colors(for palette: ArtworkPalette) -> Colors {
        Colors(
            base: components(Theme.base),
            first: components(palette.glow),
            second: components(palette.primary),
            third: components(palette.secondary)
        )
    }

    private static func components(_ color: Color) -> SIMD3<Float> {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        UIColor(color).getRed(&r, green: &g, blue: &b, alpha: &a)
        return SIMD3(Float(r), Float(g), Float(b))
    }
}
