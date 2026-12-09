import SwiftUI
import RealityKit
import UIKit
import simd

/// 真 3D 牌堆：每张封面是一只**有厚度的专辑盒**，由 RealityKit 渲染。
///
/// ## 为什么换掉「伪 3D」
/// 上一版用 SwiftUI 的 `rotation3DEffect` 手工拼 5 个面，实拍证明读不出厚度：
/// 侧面要么方向写反被正面盖死，要么投影宽度只有 3.4pt（`厚度 × sin(偏航)`）。
/// RealityKit 有真正的深度缓冲、透视和遮挡 —— 厚度是几何本身的结果，不靠参数凑。
///
/// ## 三个关键实现点（都是实测/脚本验证过的，不是推断）
///
/// **1. 材质必须关掉 tone map，否则封面整体暗 15%。**
/// 实测默认 `UnlitMaterial` 会把白 255 压到 213、纯红压到 218。
/// `applyPostProcessToneMap: false` 后颜色像素级精确。
/// 但 `init(texture:)` 没有这个开关 —— 做法是先 `init(applyPostProcessToneMap: false)`，
/// 再把纹理写进 `baseColor`（`MaterialColorParameter.texture`）。
/// 实测：白 (255,255,255)、红 (255,1,0)，与源图一致。
///
/// **2. 相邻两张卡会互相穿插，必须做深度分层。**
/// 牌堆收紧之后相邻两张几乎完全重叠，直接摆在同一深度会穿模
/// （2D 时代靠 `zIndex` 硬压，所以看不出来）。
/// `depthSchedule` 按「逐张严格分层」求解 z；上下两侧倾角不同，所以各排一份。
///
/// **3. 每张卡露出多少，是按目标条带反解出来的，不是写死的位移公式。**
/// 早期用「等比衰减」的位移公式，实测发现倾角快速变化时投影高度跟着缩水，
/// 会把可见条带吃掉（第二张只剩 3.8pt）。
/// 现在给一串目标条带高度（参考图量出来的：上 46/42/38…，下 92/56/44…），
/// 用真实投影轮廓反解每张卡该在哪 —— 屏幕上的条带高度于是与目标逐张一致。
struct AlbumDeck3D: View {

    /// 牌堆当前窗口里的曲目。
    let tracks: [Track]
    /// 正中那张的连续位置：`visualIndex - drag / step`。
    let progress: CGFloat
    let metrics: DeckMetrics
    /// 正中那张是否被按住（按下时沉一点）。
    var pressed: Bool = false
    /// 调试期的整体位姿（轴向 / 间距 / 距离）。默认值等于「原样」，
    /// 所以正式使用时不传它，行为与调参功能引入前一致。
    var tuning: DeckTuningValues = .identity

    @StateObject private var model = DeckSceneModel()

    var body: some View {
        RealityView { content in
            model.setup(&content, metrics: metrics)
        } update: { _ in
            model.apply(
                tracks: tracks,
                progress: progress,
                metrics: metrics,
                pressed: pressed,
                tuning: tuning
            )
        }
    }
}

// MARK: - 场景

/// 牌堆场景：持有相机、共享网格和窗口内的盒子实体。
///
/// 每帧由 `AlbumDeck3D` 的 `update` 闭包驱动 —— 手势改的是 SwiftUI 状态，
/// 这里只负责把状态翻译成实体位姿，所以不会出现两套动画各走各的。
@MainActor
final class DeckSceneModel: ObservableObject {

    /// 相机竖直视场角。30° 相当于中长焦：梯形明显但不过火。
    static let fov: Float = 30
    /// 恒定偏航角。**取 0**：整摞牌正对屏幕，窄边是水平的（参考图就是这样）。
    /// 早先给 16° 是为了让左侧脊露出来，但牌堆收紧之后厚度已经由顶 / 底面那条
    /// 侧壁承担了，偏航反而让每条窄边都斜着，看着像一摞被拨歪的牌。
    static let yaw: Float = 0
    /// 盒体厚度占边长的比例。牌堆收紧之后每张只露一条窄边，
    /// 盒子太厚的话那条边全是侧壁、看不到封面 —— 8.5% 是「看得出厚度又看得见封面」的平衡点。
    ///
    /// 从 7% 提到 8.5% 是为了歌名：名字贴在**顶面 / 底面**上，
    /// 那两块平面的进深就是厚度，7% 时顶面投影只有 21pt，字挤不下。
    static let depthRatio: Float = 0.085
    /// 相邻两层之间的最小留空。
    /// 阴影平面比盒子大一圈，倾斜后它在 z 方向会多占一点，所以留空比原来宽。
    static let layerGap: Float = 26
    /// 深度排布算到第几层。
    static let maxLayers = 10

    /// 盒子圆角（占边长的比例）。真专辑盒的边角都不是绝对尖的，
    /// 有一点圆角能明显降低「CG 感」；太大就变成一张卡片了。
    static let cornerRatio: Float = 0.022

    /// 歌名贴在**顶面 / 底面**上，不是正面。
    ///
    /// 牌堆里往上的卡只露出顶面、往下的卡只露出底面 —— 名字写在那两块平面上，
    /// 正好落在唯一露得出来的地方，像一摞唱片的侧脊。
    /// 贴在正面反而会被前一张压住大半。
    ///
    /// 宽度占盒宽的比例（左右留一点边，避开圆角）。
    static let labelWidthRatio: Float = 0.92
    /// 标签高度占**厚度**的比例（上下留一点边，避开圆角）。
    static let labelFillRatio: Float = 0.92
    /// 标签沿表面法线抬起多少，避免和盒子表面 z-fighting。
    static let labelLift: Float = 0.9
    /// 阴影平面比盒子大多少（占边长的比例）。
    static let shadowGrowRatio: Float = 0.12
    /// 阴影最深处的不透明度。
    static let shadowOpacity: Float = 0.58

    /// 各面的明暗系数。0=正面 1=顶 2=背 3=底 4=右 5=左。
    /// 侧面全部关 tone map，所以这些系数就是屏幕上真实的明暗比。
    /// 左侧脊取 1.00（受光最足、最常被看到），顶面次之，底/右/背依次压暗。
    static let faceTone: [Float] = [1, 0.80, 0.42, 0.62, 0.52, 1.00]

    /// 目标可见条带（side = 360 时的 pt 值，按 side 等比缩放）。
    /// 往上是压得很平的一条条窄边；往下头一张露出大半个封面，之后迅速收紧。
    static let stripUp: [CGFloat] = [46, 42, 38, 35, 32, 30, 28, 26, 24, 22]
    static let stripDown: [CGFloat] = [92, 56, 44, 36, 30, 26, 22, 20, 18, 16]
    /// 条带表是按多大的边长量的。
    static let stripReferenceSide: CGFloat = 360
    /// 交棒时两张卡各往外让开多少（以该层条带宽度为单位）。
    /// 收紧之后两张卡几乎完全重叠，不让一下的话交棒那一瞬会叠成一团。
    /// 0.8 是光栅化量化后定的：再小，接缝面积明显变大；再大，交棒时卡片会「弹」一下。
    static let transitPush: CGFloat = 0.8

    private var root: Entity?
    private var camera: PerspectiveCamera?
    private var mesh: MeshResource?
    /// 网格是按哪一年的 `side` 建的。变了就得重建（转屏、灵动岛变化）。
    private var meshSide: CGFloat = 0
    private var distance: Float = 1
    private var scheduleUp: [Float] = [0]
    private var scheduleDown: [Float] = [0]
    private var travelUp: [CGFloat] = [0]
    private var travelDown: [CGFloat] = [0]
    private var stripScale: CGFloat = 1
    /// 往上 / 往下各要铺多少张才够盖住屏幕（不含交棒余量）。
    private var reachUp = 6
    private var reachDown = 6
    private var boxes: [Int: Box] = [:]

    private struct Box {
        let entity: ModelEntity
        /// 垫在盒子背后、比盒子大一圈的软阴影，用来交代前后遮挡关系。
        let shadow: ModelEntity
        /// 贴在正面顶部的歌名。
        let topLabel: ModelEntity
        /// 贴在正面底部的歌名。
        let bottomLabel: ModelEntity
        /// 这只盒子当前用的封面地址，用来判断要不要重新取图。
        var url: URL?
        /// 这只盒子当前写的歌名，用来判断要不要重画标签。
        var title: String?
        /// 主题色（`ArtworkPalette.rim`）。取到新值时要重刷 5 个侧面。
        var rim: UIColor
    }

    /// 纹理按 URL 缓存：同一张封面在窗口里进出多次不必重新生成。
    /// 窗口铺满屏幕之后同时持有二十来张，不设上限的话翻一遍大歌单就把内存吃光。
    private static var textureCache: [URL: TextureResource] = [:]
    private static var textureOrder: [URL] = []
    private static let textureLimit = 48

    /// 歌名标签纹理按「文字 + 尺寸」缓存。同一首歌的标签只画一次。
    private static var labelCache: [String: TextureResource] = [:]
    private static var labelOrder: [String] = []
    private static let labelLimit = 96

    /// 阴影纹理和尺寸有关（软边要按像素算），所以按尺寸缓存。
    private static var shadowCache: [Int: TextureResource] = [:]

    /// 共享的标签平面网格（尺寸跟着盒子走）。
    private var labelMesh: MeshResource?
    /// 共享的阴影平面网格。
    private var shadowMesh: MeshResource?
    /// 阴影贴图生成好之后的材质。贴图是异步画的，画好之前盒子先不带阴影。
    private var shadowMaterialCached: RealityKit.Material?

    // MARK: 搭建

    func setup(_ content: inout RealityViewCameraContent, metrics: DeckMetrics) {
        let entity = Entity()
        content.add(entity)
        root = entity

        let cam = PerspectiveCamera()
        cam.camera = PerspectiveCameraComponent(
            near: 20, far: 30000, fieldOfViewInDegrees: Self.fov
        )
        content.add(cam)
        camera = cam

        syncGeometry(metrics: metrics)
    }

    /// 相机距离：让 z=0 平面上「1 单位 = 1 屏幕点」。
    /// 可见高度 = 2·D·tan(fov/2)，令它等于视图高度即可。
    static func cameraDistance(height: CGFloat) -> Float {
        Float(height) / (2 * tan(Self.fov * .pi / 360))
    }

    /// 卡片边长变了才重建网格、相机位置、深度排布和位移表。
    private func syncGeometry(metrics: DeckMetrics) {
        guard metrics.side != meshSide else { return }
        meshSide = metrics.side

        let side = Float(metrics.side)
        // 正面预拉伸 1/cos(yaw)：偏航会把正面横向压窄成 cos(yaw) 倍，
        // 预拉伸正好抵消 —— 屏幕上的封面既不变小也不变形。
        let width = side / cos(Self.yaw * .pi / 180)
        let boxDepth = side * Self.depthRatio
        // 圆角不能超过厚度的一半，否则侧面会被圆角吃掉、厚度读不出来。
        let corner = min(side * Self.cornerRatio, boxDepth * 0.45)
        mesh = MeshResource.generateBox(
            width: width,
            height: side,
            depth: boxDepth,
            cornerRadius: corner,
            splitFaces: true
        )

        // 阴影平面：比盒子大一圈，垫在盒子正后方（稍后再往 -z 推一点）。
        let grow = side * Self.shadowGrowRatio
        shadowMesh = MeshResource.generatePlane(
            width: width + grow * 2,
            height: side + grow * 2,
            cornerRadius: 0
        )
        // 标签平面：贴在顶面 / 底面上，所以它的「高度」其实是盒子的厚度。
        // 宽度比盒子窄一点、高度比厚度矮一点，避开圆角。
        labelMesh = MeshResource.generatePlane(
            width: width * Self.labelWidthRatio,
            height: boxDepth * Self.labelFillRatio,
            cornerRadius: 0
        )

        distance = Self.cameraDistance(height: metrics.height)
        camera?.position = [0, 0, distance]
        scheduleUp = Self.depthSchedule(side: metrics.side, distance: distance, sign: -1)
        scheduleDown = Self.depthSchedule(side: metrics.side, distance: distance, sign: 1)
        stripScale = metrics.side / Self.stripReferenceSide
        solveTravel(metrics: metrics)

        // 网格尺寸变了，旧盒子的网格对不上，整体重建。
        for (_, box) in boxes { box.entity.removeFromParent() }
        boxes.removeAll()
        shadowMaterialCached = nil
        loadShadow(metrics: metrics)
    }

    /// 深度排布：让任意两张卡在 z 方向严格分层（前面的整层都在后面的整层之前）。
    ///
    /// 卡片在 z 方向占的宽度由三项构成（`R = Rx(-倾角)·Ry(偏航)` 的 z 行）：
    /// `半宽·cos(倾角)·sin(偏航) + 半高·sin(倾角) + 半厚·cos(倾角)·cos(偏航)`。
    /// 而实体尺寸又依赖深度（透视补偿），所以用不动点迭代求解。
    static func depthSchedule(side: CGFloat, distance: Float, sign: CGFloat) -> [Float] {
        let s = Float(side)
        let boxDepth = s * depthRatio
        let width = s / cos(yaw * .pi / 180)
        let yawRad = yaw * .pi / 180

        func extent(_ z: Float, _ ad: CGFloat) -> Float {
            let f = distance / (distance - z)
            let scale = Float(DeckPose.scale(ad)) / f
            let a = width * scale / 2
            let b = s * scale / 2
            let c = boxDepth * scale / 2
            let t = Float(abs(DeckPose.tilt(ad))) * .pi / 180
            return a * cos(t) * sin(yawRad) + b * sin(t) + c * cos(t) * cos(yawRad)
        }

        var zs: [Float] = [0]
        var extents: [Float] = [extent(0, 0)]
        for k in 1...maxLayers {
            let d = sign * CGFloat(k)
            var z = zs[k - 1] - extents[k - 1] - 200
            var e: Float = 0
            for _ in 0..<80 {
                e = extent(z, d)
                z = zs[k - 1] - extents[k - 1] - e - layerGap
            }
            zs.append(z)
            extents.append(e)
        }
        return zs
    }

    /// 连续深度：整数点上严格分层，中间线性插值。
    private func depth(at d: CGFloat) -> Float {
        let n = min(abs(d), CGFloat(Self.maxLayers))
        let i = Int(n)
        let table = d < 0 ? scheduleUp : scheduleDown
        guard i < Self.maxLayers else { return table[Self.maxLayers] }
        return table[i] + (table[i + 1] - table[i]) * Float(n - CGFloat(i))
    }

    // MARK: 投影轮廓与位移反解

    /// 第 d 张卡（位移取 0 时）轮廓相对**自身屏幕中心**的上下边界。
    /// 只取决于缩放 / 倾角 / 深度，与位移无关 —— 所以能拿它反解位移。
    private func silhouette(d: CGFloat, metrics: DeckMetrics) -> (top: CGFloat, bottom: CGFloat) {
        let z = depth(at: d)
        let scale = Float(DeckPose.scale(d)) / (distance / (distance - z))
        let width = Float(metrics.side) / cos(Self.yaw * .pi / 180)
        let height = Float(metrics.side)
        let boxDepth = height * Self.depthRatio
        let q = simd_quatf(angle: -Float(DeckPose.tilt(d)) * .pi / 180, axis: [1, 0, 0])
            * simd_quatf(angle: Self.yaw * .pi / 180, axis: [0, 1, 0])

        var top = CGFloat.greatestFiniteMagnitude
        var bottom = -CGFloat.greatestFiniteMagnitude
        for sx: Float in [-1, 1] {
            for sy: Float in [-1, 1] {
                for sz: Float in [-1, 1] {
                    let local = SIMD3<Float>(
                        sx * width / 2 * scale,
                        sy * height / 2 * scale,
                        sz * boxDepth / 2 * scale
                    )
                    let p = q.act(local)
                    let f = distance / (distance - (p.z + z))
                    // 世界 y = 0 对应屏幕中线，所以这里算出来的就是「相对自身中心」的偏移。
                    let screenY = -CGFloat(p.y) * CGFloat(f)
                    top = min(top, screenY)
                    bottom = max(bottom, screenY)
                }
            }
        }
        return (top, bottom)
    }

    /// 按目标条带反解每张卡的位移。
    ///
    /// 往上一张的可见条带 = 它的顶边 − 前一张的顶边；把目标条带代进去就能逐张推出位移。
    /// 往下同理，用底边。位移表只和网格尺寸有关，尺寸不变就不重算。
    private func solveTravel(metrics: DeckMetrics) {
        travelUp = [0]
        travelDown = [0]
        var reach = 1
        for k in 1...Self.maxLayers {
            let previous = silhouette(d: -CGFloat(k - 1), metrics: metrics)
            let current = silhouette(d: -CGFloat(k), metrics: metrics)
            travelUp.append(travelUp[k - 1] + (current.top - previous.top)
                           + Self.stripUp[k - 1] * stripScale)

            let previousDown = silhouette(d: CGFloat(k - 1), metrics: metrics)
            let currentDown = silhouette(d: CGFloat(k), metrics: metrics)
            travelDown.append(travelDown[k - 1] + (previousDown.bottom - currentDown.bottom)
                              + Self.stripDown[k - 1] * stripScale)

            // 这一张的边已经出屏了，就不必再往后铺。
            let top = metrics.centerY - travelUp[k] + current.top
            let bottom = metrics.centerY + travelDown[k] + currentDown.bottom
            if top > 0 { reachUp = k + 1 }
            if bottom < metrics.height { reachDown = k + 1 }
            reach = k
        }
        reachUp = min(reachUp + 1, Self.maxLayers)
        reachDown = min(reachDown + 1, Self.maxLayers)
        _ = reach
    }

    /// 第 d 张卡的纵向位移。整数点用反解出来的表，中间线性插值，
    /// 再叠加交棒时两张卡各自往外让的那一段。
    private func travel(at d: CGFloat) -> CGFloat {
        let n = min(abs(d), CGFloat(Self.maxLayers))
        let i = min(Int(n), Self.maxLayers - 1)
        let table = d < 0 ? travelUp : travelDown
        let strips = d < 0 ? Self.stripUp : Self.stripDown
        var base = table[i] + (table[i + 1] - table[i]) * (n - CGFloat(i))
        base += strips[min(i, strips.count - 1)] * stripScale * Self.transitPush
            * DeckPose.transit(d)
        return d < 0 ? -base : base
    }

    // MARK: 每帧

    func apply(
        tracks: [Track],
        progress: CGFloat,
        metrics: DeckMetrics,
        pressed: Bool,
        tuning: DeckTuningValues = .identity
    ) {
        syncGeometry(metrics: metrics)
        guard let mesh, let root else { return }

        // —— 整摞牌的整体位姿（调参用）——
        //
        // 三个轴都绕**世界原点**转，而原点就是正中那张卡的中心，
        // 所以看起来是「整摞牌绕中央倾倒」，不是绕屏幕角转 —— 左滑歌词要的
        // 那种「把牌堆往左侧掀过去」正是这个动作。
        // 平移直接给屏幕点（RealityKit 单位在这里等于 1pt，见 cameraDistance）。
        // 值为默认时下面三行退化成单位变换，不影响正常渲染。
        let qRoll = simd_quatf(angle: Float(tuning.rotZ) * .pi / 180, axis: [0, 0, 1])
        let qYaw = simd_quatf(angle: Float(tuning.rotY) * .pi / 180, axis: [0, 1, 0])
        let qPitch = simd_quatf(angle: Float(tuning.rotX) * .pi / 180, axis: [1, 0, 0])
        root.transform = Transform(
            scale: .one,
            rotation: qRoll * qYaw * qPitch,
            translation: [Float(tuning.offsetX), -Float(tuning.offsetY), 0]
        )

        // 相机距离倍率：改的是观察点远近，透视强度跟着变。
        // 网格与条带表是按基准距离反解的，这里只挪相机，不改那两张表 ——
        // 调参阶段要的是「看得见变化」，不是重新解一遍几何。
        let camDistance = distance * Float(tuning.distance)
        camera?.position = [0, 0, camDistance]

        let center = Int(progress.rounded())
        // 窗口按「铺满屏幕」算，而不是写死 9 张 —— 牌堆要一路顶到屏幕上下边缘。
        let lower = max(0, center - reachUp - 1)
        let upper = min(tracks.count - 1, center + reachDown + 1)
        let wanted = lower <= upper ? Set(lower...upper) : []

        // 滑出窗口的盒子直接回收 —— 大歌单也只持有窗口里这二十来只。
        for (index, box) in boxes where !wanted.contains(index) {
            box.entity.removeFromParent()
            boxes[index] = nil
        }

        for index in wanted {
            guard tracks.indices.contains(index) else { continue }
            let track = tracks[index]
            let d = CGFloat(index) - progress

            if boxes[index] == nil {
                let box = makeBox(track: track, mesh: mesh, metrics: metrics)
                root.addChild(box.entity)
                boxes[index] = box
            }
            guard var box = boxes[index] else { continue }

            if box.url != track.coverURL {
                box.url = track.coverURL
                boxes[index] = box
                loadArtwork(for: index, url: track.coverURL)
            }

            if box.title != track.name {
                box.title = track.name
                boxes[index] = box
                loadTitle(for: index, title: track.name, metrics: metrics)
            }

            // —— 位姿 ——
            let z = depth(at: d)
            let f = camDistance / (camDistance - z)
            let isCenter = abs(d) < 0.5

            // 屏幕坐标 → 世界坐标。y 轴反向（SwiftUI 向下为正，RealityKit 向上为正）。
            // 按下时整张往下沉 3pt：`pressed` 只在正中那张为真，
            // 这个位移配上缩小的 4.5%，就是「按下去一点、松手弹回来」。
            // 间距倍率只作用于牌堆内部的间隔，不影响正中那张的位置 ——
            // 乘的是 `travel`（相对正中一张的位移），所以正中的卡始终钉在 centerY。
            let screenY = metrics.centerY + travel(at: d) * CGFloat(tuning.spacing)
                + (pressed && isCenter ? 3 : 0)
            let worldY = -Float(screenY - metrics.height / 2) / f

            // 实体缩放 = 目标屏幕缩放 / 透视系数 —— 深度带来的缩小被抵消。
            let target = DeckPose.scale(d) * (pressed && isCenter ? 0.955 : 1)
            let entityScale = Float(target) / f * Float(tuning.scale)

            // 朝向：先偏航（露出侧脊），再按牌堆倾角绕 X 轴倒。
            // 倾角取负号：SwiftUI 的「正值 = 下沿朝观察者」对应 RealityKit 的负角。
            let qYaw = simd_quatf(angle: Self.yaw * .pi / 180, axis: [0, 1, 0])
            let qTilt = simd_quatf(
                angle: -Float(DeckPose.tilt(d) * tuning.tiltGain) * .pi / 180, axis: [1, 0, 0]
            )

            box.entity.transform = Transform(
                scale: SIMD3(repeating: entityScale),
                rotation: qTilt * qYaw,
                translation: [0, worldY, z]
            )

            // 标签让位：信息区（歌名 / 艺人 / 计数）浮在屏幕最下方，
            // 卡片上的标签如果正好落在那块区域里，就和它叠成一团。
            // 按标签的**屏幕位置**淡出，而不是按「第几张」——
            // 牌堆一直铺到播放条底下，靠后的卡也会落进信息区。
            //
            // 0.62：下方第一张卡的底面落在 70% 屏高，而信息区（歌名 / 艺人 /
            // 胶囊 + 计数）占 60%~76% —— 两者在空间上必然重叠，没有折中位置。
            // 当前曲目的信息比"下一首叫什么"更重要，所以让标签先淡出。
            let infoTop = Float(metrics.height) * 0.62
            let halfHeight = Float(metrics.side) * Float(DeckPose.scale(d)) * 0.5
            let centerScreenY = Float(screenY)

            box.topLabel.components.set(
                OpacityComponent(
                    opacity: Self.labelVisibility(y: centerScreenY - halfHeight, infoTop: infoTop)
                )
            )
            box.bottomLabel.components.set(
                OpacityComponent(
                    opacity: Self.labelVisibility(y: centerScreenY + halfHeight, infoTop: infoTop)
                )
            )
        }
    }

    /// 标签在屏幕上的纵向位置（点）→ 可见度。跨进信息区后 40pt 内淡出到 0。
    private static func labelVisibility(y: Float, infoTop: Float) -> Float {
        min(max((infoTop - y) / 40, 0), 1)
    }

    // MARK: 盒子

    private func makeBox(track: Track, mesh: MeshResource, metrics: DeckMetrics) -> Box {
        let rim = Self.rimColor(for: track.coverURL)
        let entity = ModelEntity(mesh: mesh, materials: Self.materials(front: nil, rim: rim))

        // 阴影：贴在盒子背面再往后一点点。它比盒子大一圈，
        // 所以在屏幕上会从盒子四周露出来一圈暗边 —— 前一张压着后一张的遮挡关系就靠它。
        let shadow = ModelEntity(
            mesh: shadowMesh ?? .generatePlane(width: 1, height: 1),
            materials: [shadowMaterialCached ?? Self.shadowMaterial(texture: nil, opacity: 0)]
        )
        shadow.position = [0, 0, -Float(metrics.side) * Self.depthRatio / 2 - 2]
        entity.addChild(shadow)

        // 歌名标签：贴在**顶面**和**底面**上，不是正面。
        //
        // 平面网格默认在 XY 平面、法线朝 +Z。绕 X 转 -90° 把法线转到 +Y（顶面），
        // 转 +90° 转到 -Y（底面）。两个方向都不镜像、文字都正立：
        // 顶面的局部 +Y 转完朝世界 -Z（远离观察者），倾斜后投影到屏幕上方；
        // 底面的局部 +Y 转完朝世界 +Z（朝向观察者），同样投影到屏幕上方。
        let topLabel = ModelEntity(
            mesh: labelMesh ?? .generatePlane(width: 1, height: 1),
            materials: [Self.labelMaterial(texture: nil)]
        )
        topLabel.orientation = simd_quatf(angle: -.pi / 2, axis: [1, 0, 0])
        topLabel.position = [0, Float(metrics.side) / 2 + Self.labelLift, 0]
        entity.addChild(topLabel)

        let bottomLabel = ModelEntity(
            mesh: labelMesh ?? .generatePlane(width: 1, height: 1),
            materials: [Self.labelMaterial(texture: nil)]
        )
        bottomLabel.orientation = simd_quatf(angle: .pi / 2, axis: [1, 0, 0])
        bottomLabel.position = [0, -Float(metrics.side) / 2 - Self.labelLift, 0]
        entity.addChild(bottomLabel)

        // `url` / `title` 故意留空：`apply` 靠「记录值 ≠ 曲目值」判断要不要取图 / 重画标签，
        // 这里填了就等于声明「已经取过」，纹理永远不会被加载。
        return Box(
            entity: entity,
            shadow: shadow,
            topLabel: topLabel,
            bottomLabel: bottomLabel,
            url: nil,
            title: nil,
            rim: rim
        )
    }

    /// 六个面的材质。0 正面（纹理或占位色），1~5 是主题色按面压暗。
    static func materials(front: TextureResource?, rim: UIColor) -> [RealityKit.Material] {
        var face = UnlitMaterial(applyPostProcessToneMap: false)
        if let front {
            face.color = .init(tint: .white, texture: MaterialParameters.Texture(front))
        } else {
            // 封面还没下载完：先给一个深色占位，不让空盒子亮成一片白。
            face.color = .init(tint: UIColor(white: 0.10, alpha: 1))
        }

        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        rim.getRed(&r, green: &g, blue: &b, alpha: &a)

        var list: [RealityKit.Material] = [face]
        for tone in faceTone.dropFirst() {
            list.append(UnlitMaterial(
                color: UIColor(red: r * CGFloat(tone),
                               green: g * CGFloat(tone),
                               blue: b * CGFloat(tone),
                               alpha: 1),
                applyPostProcessToneMap: false
            ))
        }
        return list
    }

    static func rimColor(for url: URL?) -> UIColor {
        let palette = ArtworkPalette.cached(url) ?? ArtworkPalette.fallback
        return UIColor(palette.rim)
    }

    // MARK: 阴影与歌名标签的材质

    /// 阴影材质：一张纯黑、四周带软边的贴图，半透明叠在后面的卡上。
    /// 用 `blending = .transparent` 才会真的按 alpha 混 —— 默认是 opaque，贴图的透明区会被当黑块画出来。
    static func shadowMaterial(texture: TextureResource?, opacity: Float) -> RealityKit.Material {
        var material = UnlitMaterial(applyPostProcessToneMap: false)
        let tint = UIColor(white: 0, alpha: CGFloat(opacity))
        if let texture {
            material.color = .init(tint: tint, texture: MaterialParameters.Texture(texture))
        } else {
            material.color = .init(tint: UIColor(white: 0, alpha: 0))
        }
        material.blending = .transparent(opacity: .init(floatLiteral: 1))
        // 阴影不该往深度缓冲里写东西，否则会挡住后面那张卡的正面。
        material.writesDepth = false
        // **必须关掉背面剔除**：平面网格的法线朝 +Z，而阴影垫在盒子背后，
        // 相机看到的是它的背面 —— 默认剔除掉就等于没有阴影。
        material.faceCulling = .none
        return material
    }

    /// 歌名标签材质：白字贴图，透明底。纹理还没生成时给一个全透明占位。
    static func labelMaterial(texture: TextureResource?) -> RealityKit.Material {
        var material = UnlitMaterial(applyPostProcessToneMap: false)
        if let texture {
            material.color = .init(tint: .white, texture: MaterialParameters.Texture(texture))
        } else {
            material.color = .init(tint: UIColor(white: 1, alpha: 0))
        }
        material.blending = .transparent(opacity: .init(floatLiteral: 1))
        material.writesDepth = false
        return material
    }

    /// 把歌名画成一张贴图（白字 + 柔和暗影，压在任何封面颜色上都读得出来）。
    ///
    /// 这张图会贴在顶面 / 底面上，所以宽高比非常扁（约 11:1）。
    /// 字号取条高的 58%：再大上下会碰到圆角，再小斜着看就糊了。
    @MainActor
    static func labelTexture(_ text: String, size: CGSize) async -> TextureResource? {
        let key = "\(text)|\(Int(size.width))x\(Int(size.height))"
        if let hit = labelCache[key] { return hit }

        let content = Text(text)
            .font(.system(size: size.height * 0.58, weight: .semibold, design: .rounded))
            .foregroundStyle(.white)
            .lineLimit(1)
            .truncationMode(.tail)
            .shadow(color: .black.opacity(0.85), radius: 3, x: 0, y: 1)
            .shadow(color: .black.opacity(0.5), radius: 10, x: 0, y: 2)
            .padding(.horizontal, size.height * 0.30)
            .frame(width: size.width, height: size.height)

        let renderer = ImageRenderer(content: content)
        renderer.scale = 3
        guard let cg = renderer.uiImage?.cgImage else { return nil }

        let texture = try? await TextureResource(
            image: cg,
            withName: "label-\(text.hashValue)",
            options: .init(semantic: .color, mipmapsMode: .allocateAndGenerateAll)
        )
        if let texture {
            if labelCache[key] == nil { labelOrder.append(key) }
            labelCache[key] = texture
            while labelOrder.count > labelLimit {
                let stale = labelOrder.removeFirst()
                labelCache[stale] = nil
            }
        }
        return texture
    }

    /// 给第 index 只盒子的顶面 / 底面标签换上歌名贴图。
    private func loadTitle(for index: Int, title: String, metrics: DeckMetrics) {
        let size = CGSize(
            width: metrics.side * CGFloat(Self.labelWidthRatio),
            height: metrics.side * CGFloat(Self.depthRatio) * CGFloat(Self.labelFillRatio)
        )
        Task { [weak self] in
            let texture = await Self.labelTexture(title, size: size)
            guard let self, let box = boxes[index], box.title == title else { return }
            let material = Self.labelMaterial(texture: texture)
            for label in [box.topLabel, box.bottomLabel] {
                guard var model = label.model else { continue }
                model.materials = [material]
                label.model = model
            }
        }
    }

    /// 阴影贴图：中间实、四周按距离淡出的一团黑。纯色 + 平面网格做不出软边，
    /// 所以这里现画一张（尺寸不大，生成一次缓存住）。
    ///
    /// 先用 CoreGraphics 画一块实心圆角矩形，再用 `CIGaussianBlur` 整体糊开 ——
    /// 试过 `CGContext.setShadow`，晕开范围不够，贴图边缘被平面边界切成硬边。
    @MainActor
    static func shadowTexture(size: CGSize) async -> TextureResource? {
        let key = Int(size.width) * 10000 + Int(size.height)
        if let hit = shadowCache[key] { return hit }

        // 实心区正好等于盒子大小：平面比盒子每边多 `grow`，inset 取同样的量，
        // 于是暗边从盒边开始、向外淡出，到平面边界时已经接近 0。
        let grow = CGFloat(Self.shadowGrowRatio)
        let inset = min(size.width, size.height) * (grow / (1 + grow * 2))
        let rect = CGRect(origin: .zero, size: size).insetBy(dx: inset, dy: inset)
        // **必须显式关掉 opaque**：`UIGraphicsImageRendererFormat.preferred()` 在新系统上
        // 可能给不透明格式，那样 `clear` 之后整块是黑的，模糊完全没有意义 ——
        // 表现就是阴影成一个硬边黑矩形。
        let format = UIGraphicsImageRendererFormat()
        format.opaque = false
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        let solid = renderer.image { context in
            context.cgContext.clear(CGRect(origin: .zero, size: size))
            context.cgContext.setFillColor(UIColor.black.cgColor)
            context.cgContext.addPath(
                UIBezierPath(roundedRect: rect, cornerRadius: inset * 0.5).cgPath
            )
            context.cgContext.fillPath()
        }
        guard let input = solid.cgImage else { return nil }

        // **不能加 `clampedToExtent()`**：它把边缘像素向外无限延伸，模糊之后
        // 平面边界处的 alpha 还是很高，crop 回来就是一圈硬边。
        // 输入图在矩形外本来就是全透明，直接模糊就会自然淡出到 0。
        let blurred = CIImage(cgImage: input)
            .applyingFilter("CIGaussianBlur", parameters: ["inputRadius": inset * 0.48])
            .cropped(to: CGRect(origin: .zero, size: size))
        // 必须显式要 RGBA8：默认格式可能给成 `noneSkipLast`（没有 alpha 通道），
        // 那样贴图整块不透明，阴影就成了一个硬边黑矩形。
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let output = CIContext().createCGImage(
                  blurred, from: blurred.extent,
                  format: .RGBA8, colorSpace: space
              ) else { return nil }

        let texture = try? await TextureResource(
            image: output,
            withName: "shadow-\(key)",
            options: .init(semantic: .color, mipmapsMode: .allocateAndGenerateAll)
        )
        if let texture { shadowCache[key] = texture }
        return texture
    }

    /// 阴影贴图按当前尺寸生成一次，之后每只盒子共用。
    private func loadShadow(metrics: DeckMetrics) {
        let side = Float(metrics.side)
        let grow = side * Self.shadowGrowRatio
        let size = CGSize(
            width: CGFloat(side / cos(Self.yaw * .pi / 180) + grow * 2),
            height: CGFloat(side + grow * 2)
        )
        Task { [weak self] in
            let texture = await Self.shadowTexture(size: size)
            guard let self, let texture else { return }
            let material = Self.shadowMaterial(texture: texture, opacity: Self.shadowOpacity)
            shadowMaterialCached = material
            for (_, box) in boxes {
                guard var model = box.shadow.model else { continue }
                model.materials = [material]
                box.shadow.model = model
            }
        }
    }

    private func setMaterials(_ materials: [RealityKit.Material], for index: Int) {
        guard let box = boxes[index], var model = box.entity.model else { return }
        model.materials = materials
        box.entity.model = model
    }

    // MARK: 取图与主题色

    private func loadArtwork(for index: Int, url: URL?) {
        guard let url else {
            setMaterials(Self.materials(front: nil, rim: Self.rimColor(for: nil)), for: index)
            return
        }

        // 命中纹理缓存：立刻换上去，不等异步。
        if let hit = Self.textureCache[url] {
            setMaterials(Self.materials(front: hit, rim: Self.rimColor(for: url)), for: index)
        }

        Task { [weak self] in
            guard let self else { return }

            // 主题色和封面并行取。
            async let paletteTask = ArtworkPalette.palette(for: url)
            let image = await ArtworkStore.shared.image(for: url)
            let palette = await paletteTask
            let rim = palette.map { UIColor($0.rim) } ?? Self.rimColor(for: url)

            // 期间这张卡可能已经滑出窗口，或者牌堆换了来源。
            guard boxes[index]?.url == url else { return }

            var texture = Self.textureCache[url]
            if texture == nil, let cg = image?.cgImage {
                texture = try? await TextureResource(
                    image: cg,
                    withName: "cover-\(url.lastPathComponent)",
                    options: .init(semantic: .color, mipmapsMode: .allocateAndGenerateAll)
                )
                if let texture { Self.cache(texture, for: url) }
            }

            guard boxes[index]?.url == url else { return }
            boxes[index]?.rim = rim
            setMaterials(Self.materials(front: texture, rim: rim), for: index)
        }
    }

    /// 先进先出地淘汰旧纹理。盒子自己持有材质，从缓存里删掉不影响已经在画的那些。
    private static func cache(_ texture: TextureResource, for url: URL) {
        if textureCache[url] == nil { textureOrder.append(url) }
        textureCache[url] = texture
        while textureOrder.count > textureLimit {
            let stale = textureOrder.removeFirst()
            textureCache[stale] = nil
        }
    }
}
