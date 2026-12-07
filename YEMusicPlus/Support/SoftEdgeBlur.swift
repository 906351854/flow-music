import SwiftUI
import UIKit

/// 顶栏 / 底栏的渐进模糊（progressive blur）。
///
/// ## 为什么不用 `.scrollEdgeEffectStyle(.soft, for:)`
/// 那个 modifier 的文档原话是 "Configures the scroll edge effect style **for scroll views
/// within this hierarchy**" —— 它只对层级里的 scroll view 生效。
/// 首页的牌堆不是 ScrollView（是手势驱动的 3D 视图），挂上去等于什么都没做。
///
/// 这里用公开 API 复刻同样的观感：`UIVisualEffectView` 做实时背景模糊，
/// 外面在 SwiftUI 侧套一层 `LinearGradient` 当 mask —— mask 的 alpha 决定模糊层的可见度，
/// 于是模糊强度从边缘到内侧连续衰减，正是 `.soft` 的样子。
///
/// 渐变 mask 用 SwiftUI 的 `.mask()` 而不是 `CAGradientLayer`：后者挂在
/// `UIVisualEffectView.layer.mask` 上实测不生效（模糊层照旧满强度显示）。
///
/// 与 `VariableBlur` 那类实现（借道 `CABackdropLayer` + 私有 `variableBlur` 滤镜）的区别：
/// 这里是**模糊半径固定、可见度渐变**，而不是**半径渐变**。
/// 观感几乎一样，但全部走公开 API，不会有私有滤镜被系统改掉的风险。
struct SoftEdgeBlur: View {

    enum Direction {
        /// 靠上的一端最模糊，往下逐渐清晰（顶部状态栏 / 导航栏）。
        case blurredTopClearBottom
        /// 靠下的一端最模糊，往上逐渐清晰（底部播放条）。
        case blurredBottomClearTop
    }

    let direction: Direction

    var body: some View {
        BlurBackdrop()
            .mask(
                LinearGradient(
                    stops: stops,
                    startPoint: direction == .blurredTopClearBottom ? .top : .bottom,
                    endPoint: direction == .blurredTopClearBottom ? .bottom : .top
                )
            )
    }

    /// 两端的渐变不同：顶部要一直压到导航栏标题下方（那一段文字最密），
    /// 底部只要盖住播放条本身，满强度区就短一些。
    private var stops: [Gradient.Stop] {
        switch direction {
        case .blurredTopClearBottom:
            // 0.52 × 176 ≈ 91pt：正好是「每日推荐」这行字的底边。
            // 也就是说从屏幕顶到标题下方都是满强度，之后才往外渐隐 ——
            // 之前 0.40 × 132 在标题处只剩一半，卡片上的字会透上来。
            return [
                .init(color: .black, location: 0),
                .init(color: .black, location: 0.52),
                .init(color: .black.opacity(0.45), location: 0.82),
                .init(color: .clear, location: 1),
            ]
        case .blurredBottomClearTop:
            return [
                .init(color: .black, location: 0),
                .init(color: .black, location: 0.40),
                .init(color: .black.opacity(0.45), location: 0.75),
                .init(color: .clear, location: 1),
            ]
        }
    }
}

/// 纯背景模糊，不带任何 mask。
private struct BlurBackdrop: UIViewRepresentable {
    func makeUIView(context: Context) -> UIVisualEffectView {
        let view = UIVisualEffectView(effect: UIBlurEffect(style: .systemUltraThinMaterialDark))
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ uiView: UIVisualEffectView, context: Context) {}
}
