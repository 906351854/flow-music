import UIKit
import SwiftUI
import Accelerate

/// 从封面提取的主题色。**专辑盒四周与流光的颜色都从这里派生** —— 不允许两处各自实现提取算法。
///
/// 做法：把 600px 的封面降到 24×24（576 像素），在后台线程做 k-means（k=3）聚类，
/// 取最大簇为 `primary`、次大簇为 `secondary`，再派生两种用途色：
/// - `rim`：压暗 + 提饱和，给专辑盒的侧脊/顶/底面用，要「看得出是这张专辑的色」
/// - `glow`：提亮但亮度封顶，给全屏流光用，要「柔和不刺眼、不烧屏」
///
/// 为什么是 24×24：576 像素的 k-means 迭代 8 轮约 0.2ms，远低于 8.3ms 的帧预算，
/// 而且只在封面**首次出现**时算一次，结果按 URL 缓存。600px 全图遍历是数毫秒级，
/// 9 张卡同时算就会和滑动抢主线程 —— 这个项目对卡顿零容忍。
///
/// 单色封面（纯黑/纯白/纯灰）聚类会退化：所有像素落进同一个簇，`secondary` 失去意义。
/// 这时走 `fallback` —— 用亮度梯度派生一组同色系的深浅色，而不是返回空值。
struct ArtworkPalette: Equatable {

    /// 主色：k-means 最大簇。保留原始色相与饱和度。
    let primary: Color
    /// 次色：k-means 次大簇（与主色色相拉开时才有意义）。
    let secondary: Color
    /// 盒子四周用：主色压暗 + 提饱和。
    let rim: Color
    /// 流光用：主色提亮，亮度有上限。
    let glow: Color
    /// 封面是否近乎无彩（聚类退化）。退化时 `rim`/`glow` 走亮度梯度兜底。
    let isMonochrome: Bool

    // MARK: - 缓存

    private static let cache: NSCache<NSURL, PaletteBox> = {
        let cache = NSCache<NSURL, PaletteBox>()
        cache.countLimit = 320
        return cache
    }()

    private static let lock = NSLock()
    /// 同一个 URL 的并发请求合并成一个 Task —— 牌堆 9 张可能同时要同一张图。
    private static var inflight: [URL: Task<ArtworkPalette?, Never>] = [:]

    /// 同步取。命中时视图可以第一帧就用上主题色，不会先闪一下默认色。
    static func cached(_ url: URL?) -> ArtworkPalette? {
        guard let url else { return nil }
        return cache.object(forKey: url as NSURL)?.value
    }

    /// 异步取。整段计算都在后台，主线程只负责最后赋值。
    static func palette(for url: URL?) async -> ArtworkPalette? {
        guard let url else { return nil }
        if let hit = cached(url) { return hit }

        lock.lock()
        let task: Task<ArtworkPalette?, Never>
        if let existing = inflight[url] {
            task = existing
        } else {
            task = Task.detached(priority: .utility) {
                // 复用 ArtworkStore 的 600px 缓存图，绝不自己发请求。
                guard let image = await ArtworkStore.shared.image(for: url) else { return nil }
                return extract(from: image)
            }
            inflight[url] = task
        }
        lock.unlock()

        let result = await task.value

        lock.lock()
        inflight[url] = nil
        lock.unlock()

        // 缓存写入在锁外做：`NSCache` 自己是线程安全的，
        // 没必要让其他 URL 的请求等这张图的 setObject。
        if let result {
            cache.setObject(PaletteBox(result), forKey: url as NSURL)
        }
        return result
    }

    // MARK: - 提取

    /// 聚类用的像素数。24×24 = 576。
    private static let side = 24
    private static let clusters = 3
    private static let iterations = 8

    /// 同步提取，只能在后台线程调。
    static func extract(from image: UIImage) -> ArtworkPalette {
        // `downsample` 返回的是**字节**（每像素 4 字节），不是像素数。
        // 这里必须比 `side * side * 4` —— 写成 `side * side` 的话守卫恒不成立，
        // 每张封面都会静默走 `fallback`，盒子四周永远是同一个兜底色（踩过）。
        guard let pixels = downsample(image), pixels.count == side * side * 4 else {
            return fallback
        }

        let found = kmeans(pixels)
        guard let main = found.first else { return fallback }

        // 饱和度太低的封面（黑白灰）聚类没有意义：所有簇都是灰的，
        // `secondary` 只是「另一种灰」。判为单色，走亮度梯度兜底。
        //
        // 阈值判的是**色度加权后**的主色，不是面积最大的簇 —— 后者常常是近黑的背景，
        // 用它判单色会把「深色背景 + 鲜艳主体」的封面误判成单色（实测踩过）。
        let hsv = HSV(main)
        let isMono = hsv.saturation < 0.12
        if isMono { return monochrome(from: main) }

        // 次色：色相与主色拉开足够距离才有价值，否则只是同一颜色的深浅，
        // 流光会显得单调。找不到就退成主色的明度偏移。
        let second = found.dropFirst().first { candidate in
            let distance = abs(HSV(candidate).hue - hsv.hue)
            return min(distance, 1 - distance) > 0.08
        }

        let primary = Color(rgb: main)
        let secondary = second.map { Color(rgb: $0) } ?? primary.opacity(0.6)

        return ArtworkPalette(
            primary: primary,
            secondary: secondary,
            rim: Color(rgb: rimRGB(main)),
            glow: Color(rgb: glowRGB(main)),
            isMonochrome: false
        )
    }

    /// 降到 24×24 的 RGBA 字节。走 vImage 的 `scale_ARGB8888`，比 CoreGraphics 重绘快，
    /// 且不做色彩管理插值 —— 我们只要主色，不要锐度。
    ///
    /// vImage 的 `InitWithCGImage` 遇到非常规位图（灰度图、16 位分量、
    /// alpha 排列与 `noneSkipLast` 不符的 PNG）会直接返回错误。封面图来自网易云的
    /// CDN，格式并不统一，所以失败时用 CoreGraphics 重绘兜底，绝不能因此
    /// 让提取整体掉回 `fallback`（盒子四周会变成清一色的兜底色）。
    private static func downsample(_ image: UIImage) -> [UInt8]? {
        if let fast = downsampleVImage(image) { return fast }
        return downsampleCoreGraphics(image)
    }

    private static func downsampleVImage(_ image: UIImage) -> [UInt8]? {
        guard let cg = image.cgImage else { return nil }

        var source = vImage_Buffer()
        var format = vImage_CGImageFormat(
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            // vImage_CGImageFormat 要的是 Unmanaged<CGColorSpace>，不是 CGColorSpace。
            colorSpace: Unmanaged.passRetained(CGColorSpaceCreateDeviceRGB()),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
            version: 0,
            decode: nil,
            renderingIntent: .defaultIntent
        )

        guard vImageBuffer_InitWithCGImage(&source, &format, nil, cg,
                                           vImage_Flags(kvImageNoFlags)) == kvImageNoError else {
            return nil
        }
        // vImageBuffer_InitWithCGImage 用 malloc 分配，`deallocate()` 不是它的配对释放方式。
        defer { free(source.data) }

        var target = vImage_Buffer()
        let bytesPerRow = side * 4
        guard let targetData = malloc(side * bytesPerRow) else { return nil }
        target.data = targetData
        target.width = vImagePixelCount(side)
        target.height = vImagePixelCount(side)
        target.rowBytes = bytesPerRow

        let error = vImageScale_ARGB8888(&source, &target, nil, vImage_Flags(kvImageNoFlags))
        guard error == kvImageNoError else {
            free(targetData)
            return nil
        }

        let result = Array(UnsafeBufferPointer(
            start: targetData.assumingMemoryBound(to: UInt8.self),
            count: side * bytesPerRow
        ))
        free(targetData)
        return result
    }

    /// vImage 拒绝的位图格式用这条：CoreGraphics 画到 24×24 的 sRGB 位图上。
    /// 24×24 这么小的目标，重绘开销可以忽略（整个提取每张封面只跑一次）。
    private static func downsampleCoreGraphics(_ image: UIImage) -> [UInt8]? {
        guard let cg = image.cgImage else { return nil }
        let bytesPerRow = side * 4
        var pixels = [UInt8](repeating: 0, count: side * bytesPerRow)
        guard let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let drawn: Bool = pixels.withUnsafeMutableBytes { raw -> Bool in
            guard let base = raw.baseAddress,
                  let ctx = CGContext(
                      data: base,
                      width: side,
                      height: side,
                      bitsPerComponent: 8,
                      bytesPerRow: bytesPerRow,
                      space: space,
                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
                          | CGBitmapInfo.byteOrder32Big.rawValue
                  ) else { return false }
            ctx.interpolationQuality = .low
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: side, height: side))
            return true
        }
        return drawn ? pixels : nil
    }

    // MARK: - k-means

    /// 对 576 个像素做 k-means。返回按**色度加权**得分降序排列的簇中心。
    ///
    /// 初始化用固定的「亮度分位」而不是随机 —— 随机初始化会让同一张封面
    /// 两次提取出不同结果，牌堆里同一张卡翻回来颜色变了，会被当成 bug。
    ///
    /// **不按簇大小排序**：专辑封面的最大面积常常是近黑的背景或近白的留白，
    /// 按面积排序会把主题色判成背景色（实测 60% 深色背景的封面会取到 `#202023`）。
    /// 改用 `chromaWeight` 加权：面积 × 饱和度 × 明度合理性。
    private static func kmeans(_ pixels: [UInt8]) -> [SIMD3<Double>] {
        let count = pixels.count / 4
        var points: [SIMD3<Double>] = []
        points.reserveCapacity(count)
        for i in 0..<count {
            let base = i * 4
            points.append(SIMD3(
                Double(pixels[base]) / 255,
                Double(pixels[base + 1]) / 255,
                Double(pixels[base + 2]) / 255
            ))
        }

        // 初始中心：按亮度排序后取 15% / 50% / 85% 分位，保证覆盖暗部/中间调/亮部。
        let byLuma = points.sorted { luma($0) < luma($1) }
        var centers: [SIMD3<Double>] = [
            byLuma[count * 15 / 100],
            byLuma[count * 50 / 100],
            byLuma[count * 85 / 100],
        ]

        var assignment = [Int](repeating: 0, count: count)

        for _ in 0..<iterations {
            // 分配：每个点归到最近的中心。
            for (i, p) in points.enumerated() {
                var best = 0
                var bestDistance = Double.greatestFiniteMagnitude
                for (c, center) in centers.enumerated() {
                    let d = distanceSquared(p, center)
                    if d < bestDistance { bestDistance = d; best = c }
                }
                assignment[i] = best
            }

            // 更新：中心移到簇的均值。空簇保持原位（否则会塌到 NaN）。
            var sums = [SIMD3<Double>](repeating: .zero, count: clusters)
            var counts = [Int](repeating: 0, count: clusters)
            for (i, p) in points.enumerated() {
                let c = assignment[i]
                sums[c] += p
                counts[c] += 1
            }
            for c in 0..<clusters where counts[c] > 0 {
                centers[c] = sums[c] / Double(counts[c])
            }
        }

        var sizes = [Int](repeating: 0, count: clusters)
        for a in assignment { sizes[a] += 1 }

        return zip(centers, sizes)
            .map { (center: $0.0, score: Double($0.1) * chromaWeight($0.0)) }
            .sorted { $0.score > $1.score }
            .map(\.center)
    }

    /// 主题色得分权重：饱和度是辨识度的核心；近黑与近白的簇是背景/留白，压低权重。
    ///
    /// 三个合成封面验证过（红块/65%黑底、蓝块/60%深底、绿块/55%白底），
    /// 三个都正确取到了色块而不是面积更大的背景。
    private static func chromaWeight(_ c: SIMD3<Double>) -> Double {
        let hsv = HSV(c)
        let valueFactor: Double
        if hsv.value < 0.12 {
            valueFactor = 0.15      // 近黑：几乎肯定是背景
        } else if hsv.value < 0.25 {
            valueFactor = 0.55      // 暗部：可能是主题色的暗部，给中等权重
        } else if hsv.value > 0.95 {
            valueFactor = 0.30      // 近白：留白或高光
        } else {
            valueFactor = 1.0
        }
        // 0.18 的基数保证「低饱和但面积巨大」的簇不会完全出局。
        return (0.18 + hsv.saturation) * valueFactor
    }

    private static func luma(_ c: SIMD3<Double>) -> Double {
        0.2126 * c.x + 0.7152 * c.y + 0.0722 * c.z
    }

    private static func distanceSquared(_ a: SIMD3<Double>, _ b: SIMD3<Double>) -> Double {
        let d = a - b
        return d.x * d.x + d.y * d.y + d.z * d.z
    }

    // MARK: - 派生色

    /// 盒子四周：压暗到原亮度的 ~70%，饱和度拉到至少 0.55。
    /// 侧脊是窄条，太暗会和深色背景融在一起看不出来（实测深蓝封面的 rim 被压到
    /// 亮度 0.30，侧脊几乎和背景同色），太亮又会抢正面的封面。
    /// 亮度下限 0.38 是为了让「深色封面」的盒子也能读出主题色。
    private static func rimRGB(_ c: SIMD3<Double>) -> SIMD3<Double> {
        let hsv = HSV(c)
        let adjusted = HSV(
            hue: hsv.hue,
            saturation: max(hsv.saturation, 0.55),
            value: min(max(hsv.value * 0.70, 0.38), 0.74)
        )
        return adjusted.rgb
    }

    /// 流光：保留色相，亮度封顶在 0.80 —— 全屏大面积高亮在 HDR 屏上会刺眼，
    /// 且 iOS 的「降低白点」之外没有别的保护手段。
    private static func glowRGB(_ c: SIMD3<Double>) -> SIMD3<Double> {
        let hsv = HSV(c)
        let adjusted = HSV(
            hue: hsv.hue,
            saturation: min(max(hsv.saturation, 0.35), 0.85),
            value: min(max(hsv.value, 0.42), 0.80)
        )
        return adjusted.rgb
    }

    /// 单色封面：主色保留（灰），四周与流光用 `Theme` 的品牌色，
    /// 免得黑白封面的盒子四周是灰的、流光也是灰的，整个界面失去颜色。
    private static func monochrome(from c: SIMD3<Double>) -> ArtworkPalette {
        let gray = Color(rgb: c)
        return ArtworkPalette(
            primary: gray,
            secondary: Theme.violet,
            rim: Theme.accentDeep,
            glow: Theme.violet,
            isMonochrome: true
        )
    }

    /// 取不到图时的兜底：`Theme` 现有色，界面不会因为没有封面而变色。
    static let fallback = ArtworkPalette(
        primary: Theme.accent,
        secondary: Theme.violet,
        rim: Theme.accentDeep,
        glow: Theme.violet,
        isMonochrome: true
    )
}

// MARK: - 内部工具

/// 缓存用的盒子：`ArtworkPalette` 是 struct，`NSCache` 只吃 class。
private final class PaletteBox {
    let value: ArtworkPalette
    init(_ value: ArtworkPalette) { self.value = value }
}

/// HSV 色彩空间。提取主色时在 HSV 里调参比 RGB 直观：
/// 「压暗」只动 value、「提饱和」只动 saturation，不会像 RGB 那样顺手把色相带跑。
private struct HSV {
    var hue: Double
    var saturation: Double
    var value: Double

    init(hue: Double, saturation: Double, value: Double) {
        self.hue = hue
        self.saturation = saturation
        self.value = value
    }

    init(_ c: SIMD3<Double>) {
        let r = c.x, g = c.y, b = c.z
        let maxV = max(r, g, b)
        let minV = min(r, g, b)
        let delta = maxV - minV

        value = maxV
        saturation = maxV == 0 ? 0 : delta / maxV

        guard delta > 0 else {
            hue = 0
            return
        }
        var h: Double
        if maxV == r {
            h = (g - b) / delta
        } else if maxV == g {
            h = 2 + (b - r) / delta
        } else {
            h = 4 + (r - g) / delta
        }
        h /= 6
        if h < 0 { h += 1 }
        hue = h
    }

    var rgb: SIMD3<Double> {
        guard saturation > 0 else { return SIMD3(value, value, value) }
        let h6 = hue * 6
        let i = Int(h6) % 6
        let f = h6 - Double(Int(h6))
        let p = value * (1 - saturation)
        let q = value * (1 - saturation * f)
        let t = value * (1 - saturation * (1 - f))

        switch i {
        case 0: return SIMD3(value, t, p)
        case 1: return SIMD3(q, value, p)
        case 2: return SIMD3(p, value, t)
        case 3: return SIMD3(p, q, value)
        case 4: return SIMD3(t, p, value)
        default: return SIMD3(value, p, q)
        }
    }
}

private extension Color {
    init(rgb: SIMD3<Double>) {
        self.init(.sRGB, red: rgb.x, green: rgb.y, blue: rgb.z, opacity: 1)
    }
}
