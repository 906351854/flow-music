import SwiftUI
import RealityKit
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
/// 牌堆相邻两张倾角差 25°、屏幕间距只有 94pt，直接摆在同一深度会穿模
/// （2D 时代靠 `zIndex` 硬压，所以看不出来）。
/// `depthSchedule` 按「逐张严格分层」求解 z，并用脚本对 292 对卡片验证过不穿插。
///
/// **3. 屏幕尺寸靠实体缩放反向补偿，保持改造前的布局。**
/// z 越深透视把卡片压得越小，所以实体缩放取 `scale(d) / f`（`f` = 该深度的透视系数），
/// 位置同理除以 `f`。屏幕上的大小和位置与改造前完全一致，
/// 只多出真实透视带来的梯形（近边比远边大 8~18%）。
struct AlbumDeck3D: View {

    /// 牌堆当前窗口里的曲目。
    let tracks: [Track]
    /// 正中那张的连续位置：`index - drag / step`。
    let progress: CGFloat
    let metrics: DeckMetrics
    /// 歌词面板展开进度 0~1。
    let lyricsProgress: CGFloat
    /// 只画这一张（歌词模式下正中那张的顶层副本）。`nil` = 画整个窗口。
    var only: Int?
    /// 正中那张是否被按住（按下时沉一点）。
    var pressed: Bool = false

    @StateObject private var model = DeckSceneModel()

    var body: some View {
        RealityView { content in
            model.setup(&content, metrics: metrics)
        } update: { _ in
            model.apply(
                tracks: tracks,
                progress: progress,
                metrics: metrics,
                lyricsProgress: lyricsProgress,
                only: only,
                pressed: pressed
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
    /// 试过 40°，倾角大的卡片近边会被拉得很夸张。
    static let fov: Float = 30
    /// 恒定偏航角：让左侧脊始终可见（不偏航的话侧脊投影宽度为零）。
    static let yaw: Float = 18
    /// 盒体厚度占边长的比例。
    static let depthRatio: Float = 0.14
    /// 相邻两层之间的最小留空。
    static let layerGap: Float = 14
    /// 深度排布算到第几层（窗口里最多到 |d| = 4.5）。
    static let maxLayers = 5

    /// 各面的明暗系数。0=正面 1=顶 2=背 3=底 4=右 5=左。
    /// 侧面全部关 tone map，所以这些系数就是屏幕上真实的明暗比。
    /// 左侧脊取 1.00（受光最足、最常被看到），顶面次之，底/右/背依次压暗。
    static let faceTone: [Float] = [1, 0.80, 0.42, 0.62, 0.52, 1.00]

    private var root: Entity?
    private var camera: PerspectiveCamera?
    private var mesh: MeshResource?
    /// 网格是按哪一年的 `side` 建的。变了就得重建（转屏、灵动岛变化）。
    private var meshSide: CGFloat = 0
    private var schedule: [Float] = [0]
    private var boxes: [Int: Box] = [:]

    private struct Box {
        let entity: ModelEntity
        /// 这只盒子当前用的封面地址，用来判断要不要重新取图。
        var url: URL?
        /// 主题色（`ArtworkPalette.rim`）。取到新值时要重刷 5 个侧面。
        var rim: UIColor
    }

    /// 纹理按 URL 缓存：同一张封面在窗口里进出多次不必重新生成。
    private static var textureCache: [URL: TextureResource] = [:]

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

    /// 卡片边长变了才重建网格、相机位置和深度排布。
    private func syncGeometry(metrics: DeckMetrics) {
        guard metrics.side != meshSide else { return }
        meshSide = metrics.side

        let side = Float(metrics.side)
        // 正面预拉伸 1/cos(yaw)：偏航会把正面横向压窄成 cos(yaw) 倍，
        // 预拉伸正好抵消 —— 屏幕上的封面既不变小也不变形。
        let width = side / cos(Self.yaw * .pi / 180)
        mesh = MeshResource.generateBox(
            width: width,
            height: side,
            depth: side * Self.depthRatio,
            cornerRadius: 0,
            splitFaces: true
        )

        let distance = Self.cameraDistance(height: metrics.height)
        camera?.position = [0, 0, distance]
        schedule = Self.depthSchedule(side: metrics.side, distance: distance)

        // 网格尺寸变了，旧盒子的网格对不上，整体重建。
        for (_, box) in boxes { box.entity.removeFromParent() }
        boxes.removeAll()
    }

    /// 深度排布：让任意两张卡在 z 方向严格分层（前面的整层都在后面的整层之前）。
    ///
    /// 卡片在 z 方向占的宽度由三项构成（`R = Rx(-倾角)·Ry(偏航)` 的 z 行）：
    /// `半宽·cos(倾角)·sin(偏航) + 半高·sin(倾角) + 半厚·cos(倾角)·cos(偏航)`。
    /// 而实体尺寸又依赖深度（透视补偿），所以用不动点迭代求解。
    static func depthSchedule(side: CGFloat, distance: Float) -> [Float] {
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
            var z = zs[k - 1] - extents[k - 1] - 200
            var e: Float = 0
            for _ in 0..<80 {
                e = extent(z, CGFloat(k))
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
        guard i < Self.maxLayers else { return schedule[Self.maxLayers] }
        let f = Float(n - CGFloat(i))
        return schedule[i] + (schedule[i + 1] - schedule[i]) * f
    }

    // MARK: 每帧

    func apply(
        tracks: [Track],
        progress: CGFloat,
        metrics: DeckMetrics,
        lyricsProgress: CGFloat,
        only: Int?,
        pressed: Bool
    ) {
        syncGeometry(metrics: metrics)
        guard let mesh, let root else { return }

        let center = Int(progress.rounded())
        let wanted: Set<Int>
        if let only {
            wanted = [only]
        } else {
            let lower = max(0, center - 4)
            let upper = min(tracks.count - 1, center + 4)
            wanted = lower <= upper ? Set(lower...upper) : []
        }

        // 滑出窗口的盒子直接回收 —— 大歌单也只持有这 9 只。
        for (index, box) in boxes where !wanted.contains(index) {
            box.entity.removeFromParent()
            boxes[index] = nil
        }

        let distance = Self.cameraDistance(height: metrics.height)

        for index in wanted {
            guard tracks.indices.contains(index) else { continue }
            let track = tracks[index]
            let d = CGFloat(index) - progress

            if boxes[index] == nil {
                let box = makeBox(track: track, mesh: mesh)
                root.addChild(box.entity)
                boxes[index] = box
            }
            guard var box = boxes[index] else { continue }

            if box.url != track.coverURL {
                box.url = track.coverURL
                boxes[index] = box
                loadArtwork(for: index, url: track.coverURL)
            }

            // —— 位姿 ——
            let z = depth(at: d)
            let f = distance / (distance - z)
            let weight = DeckPose.lyricsWeight(d, progress: lyricsProgress)
            let isCenter = abs(d) < 0.5

            // 屏幕坐标 → 世界坐标。y 轴反向（SwiftUI 向下为正，RealityKit 向上为正）。
            let screenY = metrics.centerY + metrics.travel(d)
                + (pressed && isCenter ? 3 : 0)
            let screenX = metrics.width / 2 - metrics.width * 0.8 * weight
            let worldX = Float(screenX - metrics.width / 2) / f
            let worldY = -Float(screenY - metrics.height / 2) / f

            // 实体缩放 = 目标屏幕缩放 / 透视系数 —— 深度带来的缩小被抵消。
            let target = DeckPose.scale(d) * (1 - 0.30 * weight)
                * (pressed && isCenter ? 0.955 : 1)
            let entityScale = Float(target) / f

            // 朝向：先偏航（露出侧脊），再按牌堆倾角绕 X 轴倒，最后歌词模式绕 Y 轴内倾。
            // 倾角取负号：SwiftUI 的「正值 = 下沿朝观察者」对应 RealityKit 的负角。
            let qYaw = simd_quatf(angle: Self.yaw * .pi / 180, axis: [0, 1, 0])
            let qTilt = simd_quatf(
                angle: -Float(DeckPose.tilt(d)) * .pi / 180, axis: [1, 0, 0]
            )
            let qLyrics = simd_quatf(
                angle: Float(70 * weight) * .pi / 180, axis: [0, 1, 0]
            )

            box.entity.transform = Transform(
                scale: SIMD3(repeating: entityScale),
                rotation: qLyrics * qTilt * qYaw,
                translation: [worldX, worldY, z]
            )
            box.entity.components.set(
                OpacityComponent(opacity: Float(DeckPose.fade(d)))
            )
        }
    }

    // MARK: 盒子

    private func makeBox(track: Track, mesh: MeshResource) -> Box {
        let rim = Self.rimColor(for: track.coverURL)
        let entity = ModelEntity(mesh: mesh, materials: Self.materials(front: nil, rim: rim))
        entity.components.set(OpacityComponent(opacity: 1))
        // `url` 故意留空：`apply` 靠「记录的地址 ≠ 曲目地址」判断要不要取图，
        // 这里填了地址就等于声明「已经取过」，纹理永远不会被加载。
        return Box(entity: entity, url: nil, rim: rim)
    }

    /// 六个面的材质。0 正面（纹理或占位色），1~5 是主题色按面压暗。
    static func materials(front: TextureResource?, rim: UIColor) -> [RealityKit.Material] {
        var face = UnlitMaterial(applyPostProcessToneMap: false)
        if let front {
            face.baseColor = .texture(front)
        } else {
            // 封面还没下载完：先给一个深色占位，不让空盒子亮成一片白。
            face.baseColor = .color(UIColor(white: 0.10, alpha: 1))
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
                if let texture { Self.textureCache[url] = texture }
            }

            guard boxes[index]?.url == url else { return }
            boxes[index]?.rim = rim
            setMaterials(Self.materials(front: texture, rim: rim), for: index)
        }
    }
}
