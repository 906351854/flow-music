import SwiftUI

/// 牌堆几何：把「离正中多远」换算成缩放 / 倾角。
///
/// 这套数是牌堆的**设计**部分，和怎么画无关 —— 早先的 2D 版本和现在的真 3D 版本
/// 共用同一份，所以换渲染后端不会改手感。
///
/// ## 排版参照的是「一摞唱片摊在眼前」，不是 coverflow
/// - 正中那张最大、正面朝你，占屏宽约 85%；
/// - 往上是压得很平的一条条窄边（46 / 42 / 38 … pt），一路顶到导航栏底下；
/// - 往下头一张露出得多（约 92pt），之后迅速收紧（56 / 44 / 36 …），一路压到播放条底下；
/// - **上下都不做渐隐** —— 牌堆是拉通整个页面的，边缘不该有雾。
///
/// 位移不写死在这里：每张卡露出多少是由「目标条带高度」反解出来的，
/// 而反解要用到真实的投影轮廓（跟缩放 / 倾角 / 深度都有关），
/// 所以放在 `DeckSceneModel` 里和网格一起算 —— 见 `AlbumDeck3D.swift`。
struct DeckMetrics {
    let width: CGFloat
    let height: CGFloat
    let side: CGFloat
    let centerY: CGFloat
    /// 手指往上拖这么多算翻一张（露出的是下方那张，它露得宽）。
    let stepDown: CGFloat
    /// 手指往下拖这么多算翻一张（露出的是上方那张，它只露一条窄边）。
    let stepUp: CGFloat

    init(size: CGSize) {
        width = size.width
        height = size.height
        // 正中那张接近通屏：左右各留 30pt。
        side = max(150, min(size.width - 60, size.height * 0.40, 360))
        // 参考图里正中那张的中心在屏高 47% 左右 —— 下面留给信息区，上面留给标题。
        centerY = size.height * 0.47
        // 两侧露出的宽度不同，手指距离跟着分开算，拖多少牌就走多少，两个方向都跟手。
        // 数值取的是反解出来的第一张位移（side=360 时约 64 / 100pt），差一点点不影响手感。
        stepUp = max(40, side * 0.18)
        stepDown = max(64, side * 0.28)
    }

    /// 这次拖动该用哪一侧的步长。位移为 0 时无所谓（`progress == index`）。
    func step(for drag: CGFloat) -> CGFloat {
        drag < 0 ? stepDown : stepUp
    }
}

/// 单张卡的姿态。`d` = 这张卡离正中多少张（带符号，往下为正）。
enum DeckPose {

    /// 缩放：正中 1.0，往后每张乘 0.94 —— 参考图里往上的窄边只窄一点点，
    /// 整摞牌始终是「一摞等宽的唱片」，不是一摞越缩越小的卡片。
    ///
    /// **除正中那张外整体再小 10%**：正中那张是主角，四周是配角，
    /// 一样大就没有主次了。10% 的差在屏幕上约 36pt，一眼能分出谁在正中。
    /// 过渡放在 `|d|` 0.35~0.85 之间（smoothstep），交棒时是连续变化，不会跳。
    static func scale(_ d: CGFloat) -> CGFloat {
        let n = min(abs(d), 8)
        let t = min(max((n - 0.35) / 0.5, 0), 1)
        let supporting = 1 - 0.10 * (t * t * (3 - 2 * t))
        // 交棒瞬间（正停在两张之间）两张卡大小一样，叠着像双重曝光，让它们一起退 5%。
        // 两端导数为 0，不会抖。
        return pow(0.94, n) * supporting * (1 - 0.05 * transit(d))
    }

    /// 0 = 正好停在一张上，1 = 正停在两张正中间。
    static func transit(_ d: CGFloat) -> CGFloat {
        let f = abs(d - d.rounded()) / 0.5
        return f * f
    }

    /// 翻转角：**上下不对称** —— 往上的压得更平（58°，只露窄窄一条），
    /// 往下的收得少（44°，头一张要露出大半个封面）。参考图就是这个比例。
    ///
    /// 用 smoothstep 把「开始转」推迟到偏离 0.10 张之后，中心那一段保持正面，
    /// 角度等卡片已经拉开距离了才追上来。两端导数为 0，过渡处没有折角。
    ///
    /// 符号约定（2D 与 3D 共用）：**正值 = 往下倒**，即卡片的下沿朝观察者转过来。
    static func tilt(_ d: CGFloat) -> CGFloat {
        let n = min(abs(d), 3)
        let start: CGFloat = 0.10        // 离开中心这么多才开始有角度
        let full: CGFloat = 1.30         // 到这里到达最大角
        let maxAngle: CGFloat = d < 0 ? 58 : 44

        guard n > start else { return 0 }
        let t = min((n - start) / (full - start), 1)
        let eased = t * t * (3 - 2 * t)  // smoothstep
        let angle = maxAngle * eased
        return d < 0 ? -angle : angle
    }

    /// 歌词模式下第 d 张的位移/倾斜权重：正中那张 1，往外一张线性衰减到 0。
    /// 乘上全局展开进度，拖到一半时牌堆跟着走到一半。
    static func lyricsWeight(_ d: CGFloat, progress: CGFloat) -> CGFloat {
        max(0, 1 - abs(d)) * progress
    }
}
