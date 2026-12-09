import SwiftUI
import UIKit

/// 牌堆调参的一组数值（值类型）。
///
/// 做成值类型而不是直接读单例：`AlbumDeck3D` 的 update 闭包每帧都会跑，
/// 引用类型会让「哪些参数变了」变得不可判断；结构体带 `Equatable`，
/// SwiftUI 就能只在真正改动的帧里重建 3D 场景。
struct DeckTuningValues: Equatable {

    /// 绕世界 X 轴（上下俯仰，正值 = 上沿朝观察者压下来）。
    var rotX: Double = 0
    /// 绕世界 Y 轴（左右转头，正值 = 右侧往屏幕里转）。
    var rotY: Double = 0
    /// 绕世界 Z 轴（屏幕平面内旋转，正值 = 顺时针）。
    var rotZ: Double = 0
    /// 相邻卡片的纵向间距倍率（1 = 原样）。
    var spacing: Double = 1
    /// 相机距离倍率（<1 更近更大，>1 更远更小）。
    var distance: Double = 1
    /// 卡片自身的缩放倍率。
    var scale: Double = 1
    /// 整摞牌的水平平移（屏幕点，正 = 向右）。
    var offsetX: Double = 0
    /// 整摞牌的垂直平移（屏幕点，正 = 向下）。
    var offsetY: Double = 0
    /// 单张卡倾角的倍率（0 = 全部立正，1 = 原样）。
    var tiltGain: Double = 1

    static let identity = DeckTuningValues()

    /// 歌词模式的停靠姿态 —— 真机调参调出来的那组数：
    /// `X +0.2°  Y +78.6°  Z 0°  间距 1.41  距离 1.01  缩放 1.00  偏移 -154,-8  倾角 0.98`。
    ///
    /// 效果是整摞牌绕竖直轴侧倒 78.6°、整体左移 154pt ——
    /// 让出右边 3/4 给歌词，只留一条侧脊在左边缘，还能上下滑着翻牌。
    static let lyricsDocked = DeckTuningValues(
        rotX: 0.17, rotY: 78.62, rotZ: 0,
        spacing: 1.41, distance: 1.01, scale: 1,
        offsetX: -154.48, offsetY: -8.05, tiltGain: 0.98
    )

    /// 两组参数之间线性插值。3D 场景每帧拿到的是插值后的值，
    /// 所以「牌堆侧倒」这件事是连续翻过去的，不是一帧跳过去。
    static func lerp(_ a: DeckTuningValues, _ b: DeckTuningValues, _ t: Double) -> DeckTuningValues {
        let k = min(max(t, 0), 1)
        func mix(_ x: Double, _ y: Double) -> Double { x + (y - x) * k }
        return DeckTuningValues(
            rotX: mix(a.rotX, b.rotX),
            rotY: mix(a.rotY, b.rotY),
            rotZ: mix(a.rotZ, b.rotZ),
            spacing: mix(a.spacing, b.spacing),
            distance: mix(a.distance, b.distance),
            scale: mix(a.scale, b.scale),
            offsetX: mix(a.offsetX, b.offsetX),
            offsetY: mix(a.offsetY, b.offsetY),
            tiltGain: mix(a.tiltGain, b.tiltGain)
        )
    }

    var isIdentity: Bool { self == .identity }

    /// 一行摘要：面板顶部与「数值贴片」共用，截图时能直接读出全部参数。
    var summaryLine1: String {
        String(format: "X %+.1f°   Y %+.1f°   Z %+.1f°", rotX, rotY, rotZ)
    }

    var summaryLine2: String {
        String(format: "间距 %.2f  距离 %.2f  缩放 %.2f  偏移 %+.0f,%+.0f  倾角 %.2f",
               spacing, distance, scale, offsetX, offsetY, tiltGain)
    }
}

/// 封面流实时调参的全局状态。
///
/// 用途：在真机上直接拖着看效果，不用改代码重装。参数落 UserDefaults，
/// 重启后还在；「复制参数」把当前值导成一段文本，直接贴给开发者即可复现。
///
/// 入口（见 `HomeView` / `SettingsView`，均为 Debug 构建）：
/// - 首页右上角的滑杆按钮
/// - 设置 → 调试 → 封面流调参
/// - 启动参数 `-deckTuning 1`
@MainActor
final class DeckTuning: ObservableObject {

    static let shared = DeckTuning()

    /// 面板是否展开。不持久化 —— 每次冷启动都从收起态开始。
    @Published var isPanelVisible: Bool = false

    /// 首页右上角那个调参按钮是否外显。**默认关闭**，由设置页的开关控制，
    /// 且落 UserDefaults —— 平时首页右上角只有搜索，不挂调试入口。
    @Published var buttonVisible: Bool = false

    /// 本次运行里打开过面板。数值贴片只在「调过参」之后才出现 ——
    /// 否则上次调参留下的残留值会让普通启动也挂一条贴片。
    @Published var wasOpened: Bool = false

    /// 开关面板。所有入口（工具栏按钮 / 启动参数）都走这里，
    /// 别直接改 `isPanelVisible` —— 之前用 `didSet` 联动 `wasOpened`，
    /// 在 `@Published` 里做副作用会让设置页那个 Toggle 的状态更新不落地。
    func setPanel(_ visible: Bool) {
        guard isPanelVisible != visible else { return }
        isPanelVisible = visible
        if visible { wasOpened = true }
    }

    /// 设置页：控制右上角调参按钮是否外显。关掉时顺手收起面板，
    /// 否则面板还开着、按钮却没了，只能靠面板里的「收起」。
    func setButtonVisible(_ visible: Bool) {
        guard buttonVisible != visible else { return }
        buttonVisible = visible
        defaults.set(visible, forKey: Self.prefix + "buttonVisible")
        if !visible { setPanel(false) }
    }

    /// 收起面板后是否在屏幕顶部留一条数值贴片（专为截图）。
    @Published var showBadge: Bool = true

    @Published var rotX: Double = 0 { didSet { save() } }
    @Published var rotY: Double = 0 { didSet { save() } }
    @Published var rotZ: Double = 0 { didSet { save() } }
    @Published var spacing: Double = 1 { didSet { save() } }
    @Published var distance: Double = 1 { didSet { save() } }
    @Published var scale: Double = 1 { didSet { save() } }
    @Published var offsetX: Double = 0 { didSet { save() } }
    @Published var offsetY: Double = 0 { didSet { save() } }
    @Published var tiltGain: Double = 1 { didSet { save() } }

    /// 每项参数的滑块范围与默认值。面板与重置都读这张表，避免两处写死。
    struct Spec {
        let key: String
        let title: String
        let range: ClosedRange<Double>
        let defaultValue: Double
        let format: String
        /// 面板上显示的当前值。
        func text(_ v: Double) -> String { String(format: format, v) }
    }

    static let specs: [Spec] = [
        .init(key: "rotX",     title: "绕 X 轴",   range: -60...60,   defaultValue: 0, format: "%+.1f°"),
        .init(key: "rotY",     title: "绕 Y 轴",   range: -80...80,   defaultValue: 0, format: "%+.1f°"),
        .init(key: "rotZ",     title: "绕 Z 轴",   range: -80...80,   defaultValue: 0, format: "%+.1f°"),
        .init(key: "spacing",  title: "间距",      range: 0.2...2.0,  defaultValue: 1, format: "%.2f×"),
        .init(key: "distance", title: "距离",      range: 0.6...1.8,  defaultValue: 1, format: "%.2f×"),
        .init(key: "scale",    title: "卡片缩放",  range: 0.5...1.2,  defaultValue: 1, format: "%.2f×"),
        .init(key: "offsetX",  title: "水平偏移",  range: -240...240, defaultValue: 0, format: "%+.0f"),
        .init(key: "offsetY",  title: "垂直偏移",  range: -400...400, defaultValue: 0, format: "%+.0f"),
        .init(key: "tiltGain", title: "单卡倾角",  range: 0...1.6,    defaultValue: 1, format: "%.2f×"),
    ]

    /// 按 key 取值 / 赋值。面板用字符串 key 驱动，省得写九遍几乎一样的行。
    func value(for key: String) -> Double {
        switch key {
        case "rotX": return rotX
        case "rotY": return rotY
        case "rotZ": return rotZ
        case "spacing": return spacing
        case "distance": return distance
        case "scale": return scale
        case "offsetX": return offsetX
        case "offsetY": return offsetY
        case "tiltGain": return tiltGain
        default: return 0
        }
    }

    func set(_ value: Double, for key: String) {
        switch key {
        case "rotX": rotX = value
        case "rotY": rotY = value
        case "rotZ": rotZ = value
        case "spacing": spacing = value
        case "distance": distance = value
        case "scale": scale = value
        case "offsetX": offsetX = value
        case "offsetY": offsetY = value
        case "tiltGain": tiltGain = value
        default: break
        }
    }

    func binding(for key: String) -> Binding<Double> {
        Binding(get: { self.value(for: key) }, set: { self.set($0, for: key) })
    }

    /// 传给 3D 场景的快照。
    var snapshot: DeckTuningValues {
        DeckTuningValues(rotX: rotX, rotY: rotY, rotZ: rotZ,
                         spacing: spacing, distance: distance, scale: scale,
                         offsetX: offsetX, offsetY: offsetY, tiltGain: tiltGain)
    }

    func reset() {
        for spec in Self.specs { set(spec.defaultValue, for: spec.key) }
    }

    /// 导出文本：一行摘要 + 一段 JSON。复制到剪贴板后直接发给开发者。
    var exportText: String {
        let s = snapshot
        return """
        封面流调参（\(AppVersion.display)）
        \(s.summaryLine1)
        \(s.summaryLine2)
        {
          "rotX": \(fmt(s.rotX)), "rotY": \(fmt(s.rotY)), "rotZ": \(fmt(s.rotZ)),
          "spacing": \(fmt(s.spacing)), "distance": \(fmt(s.distance)), "scale": \(fmt(s.scale)),
          "offsetX": \(fmt(s.offsetX)), "offsetY": \(fmt(s.offsetY)), "tiltGain": \(fmt(s.tiltGain))
        }
        """
    }

    func copyToPasteboard() {
        UIPasteboard.general.string = exportText
    }

    private func fmt(_ v: Double) -> String { String(format: "%.2f", v) }

    // MARK: - 持久化

    private static let prefix = "deckTune."
    private let defaults = UserDefaults.standard

    private init() {
        // init 里赋值不会触发 didSet，所以这里读回来的值不会被再写一遍。
        rotX = Self.read(defaults, "rotX", 0)
        rotY = Self.read(defaults, "rotY", 0)
        rotZ = Self.read(defaults, "rotZ", 0)
        spacing = Self.read(defaults, "spacing", 1)
        distance = Self.read(defaults, "distance", 1)
        scale = Self.read(defaults, "scale", 1)
        offsetX = Self.read(defaults, "offsetX", 0)
        offsetY = Self.read(defaults, "offsetY", 0)
        tiltGain = Self.read(defaults, "tiltGain", 1)

        // 按钮外显是持久的，默认关（没存过就 false）。
        buttonVisible = defaults.bool(forKey: Self.prefix + "buttonVisible")

        // 启动参数：`-deckTuning 1` 直接把面板打开，省得每次点。
        // 顺带把按钮也放出来，保持一致。
        if UserDefaults.standard.string(forKey: "deckTuning") == "1" {
            buttonVisible = true
            isPanelVisible = true
            // init 里赋值不触发 didSet / 也走不到 setPanel，这里手动置上。
            wasOpened = true
        }
    }

    private static func read(_ d: UserDefaults, _ key: String, _ fallback: Double) -> Double {
        (d.object(forKey: prefix + key) as? Double) ?? fallback
    }

    private func save() {
        let s = snapshot
        defaults.set(s.rotX, forKey: Self.prefix + "rotX")
        defaults.set(s.rotY, forKey: Self.prefix + "rotY")
        defaults.set(s.rotZ, forKey: Self.prefix + "rotZ")
        defaults.set(s.spacing, forKey: Self.prefix + "spacing")
        defaults.set(s.distance, forKey: Self.prefix + "distance")
        defaults.set(s.scale, forKey: Self.prefix + "scale")
        defaults.set(s.offsetX, forKey: Self.prefix + "offsetX")
        defaults.set(s.offsetY, forKey: Self.prefix + "offsetY")
        defaults.set(s.tiltGain, forKey: Self.prefix + "tiltGain")
    }
}
