import SwiftUI

/// 牌堆几何：把「离正中多远」换算成位移 / 缩放 / 倾角 / 透明度。
///
/// 这套数是牌堆的**设计**部分，和怎么画无关 —— 早先的 2D 版本和现在的真 3D 版本
/// 共用同一份，所以换渲染后端不会改手感：卡片之间的间距、逐级缩小、倾角曲线、
/// 淡出节奏全部保持原样，3D 只是换了一种方式把它们画出来。
struct DeckMetrics {
    let width: CGFloat
    let height: CGFloat
    let side: CGFloat
    let centerY: CGFloat
    let step: CGFloat

    init(size: CGSize) {
        width = size.width
        height = size.height
        // 牌堆比之前大一圈，左右各留 30pt 左右，接近通屏。
        side = max(150, min(size.width - 62, size.height * 0.38, 340))
        centerY = size.height * 0.40
        // 间距拉开：相邻两张露出的卡边更宽，才看得出「一摞」而不是「一张」。
        step = max(58, side * 0.34)
    }

    /// 纵向位移。用等比衰减累加：相邻两张靠得开，越往后越挤，
    /// 于是后半摞牌会叠得更紧，屏幕上看起来就是一摞由疏到密的卡片。
    func travel(_ d: CGFloat) -> CGFloat {
        let n = abs(d)
        guard n > 0.0001 else { return 0 }
        let falloff: CGFloat = 0.84
        var distance = step * (1 - pow(falloff, n)) / (1 - falloff)
        // 交棒时两张卡各往外让 26% 的步长，把重叠从 64% 压到 40% 左右 ——
        // 角度收小之后卡片投影变高，不让这一步就会在同一位置叠死。
        let f = abs(d - d.rounded()) / 0.5
        distance += step * 0.26 * f * f
        return d > 0 ? distance : -distance
    }
}

/// 单张卡的姿态。`d` = 这张卡离正中多少张（带符号，往下为正）。
enum DeckPose {

    /// 缩放：正中 1.08，往后每张乘 0.75。
    static func scale(_ d: CGFloat) -> CGFloat {
        let n = min(abs(d), 4)
        let base = 1.08 * pow(0.75, n)
        // 交棒瞬间（正停在两张之间）两张卡大小一样、都接近正面，叠着像双重曝光。
        // 让它们一起退 7%，谁都别在那一刻「等于中心那张」。两端导数为 0，不会抖。
        return base * (1 - 0.07 * transit(d))
    }

    /// 0 = 正好停在一张上，1 = 正停在两张正中间。
    static func transit(_ d: CGFloat) -> CGFloat {
        let f = abs(d - d.rounded()) / 0.5
        return f * f
    }

    /// 翻转角：正中 0°，紧邻那张约 37°，第二张 59°，再往外 62° 封顶。
    ///
    /// 用 smoothstep 把「开始转」推迟到偏离 0.10 张之后，中心那一段几乎保持正面，
    /// 角度等卡片已经拉开距离了才追上来：中间是摊开的，两头才卷起来。
    /// 两端导数为 0，所以过渡处没有折角。
    ///
    /// 符号约定（2D 与 3D 共用）：**正值 = 往下倒**，即卡片的下沿朝观察者转过来。
    static func tilt(_ d: CGFloat) -> CGFloat {
        let n = min(abs(d), 3)
        let start: CGFloat = 0.10        // 离开中心这么多才开始有角度
        let full: CGFloat = 1.70         // 到这里到达最大角
        let maxAngle: CGFloat = 62       // 侧立的上限：再大会缩成一条板

        guard n > start else { return 0 }
        let t = min((n - start) / (full - start), 1)
        let eased = t * t * (3 - 2 * t)  // smoothstep
        let angle = maxAngle * eased
        return d < 0 ? -angle : angle
    }

    /// 越往外越淡。前两张保持全实 —— 它们才是「一摞牌」的轮廓，
    /// 再往后已经开始侧立，全部实心叠起来像一扇百叶窗而不是一叠专辑。
    static func fade(_ d: CGFloat) -> Double {
        let n = abs(d)
        guard n > 1.6 else { return 1 }
        return max(0, 1 - Double(n - 1.6) * 0.62)
    }

    /// 歌词模式下第 d 张的位移/倾斜权重：正中那张 1，往外一张线性衰减到 0。
    /// 乘上全局展开进度，拖到一半时牌堆跟着走到一半。
    static func lyricsWeight(_ d: CGFloat, progress: CGFloat) -> CGFloat {
        max(0, 1 - abs(d)) * progress
    }
}
