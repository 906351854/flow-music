# ARCHITECTURE · 封面浏览 3D 化重构

本文件只描述**本轮重构引入**的架构。播放、音源、登录等既有架构见 README 与代码注释。

## 1. 现状约束（重构前必须承认的事实）

| 事实 | 出处 | 对方案的影响 |
|---|---|---|
| 播放器是 `AVPlayer` + `AVPlayerItem(url:)` | `PlayerService.swift` | **不能**用 `AVAudioEngine` 的 `installTap` 取音频；唯一可行路径是 `MTAudioProcessingTap` 挂在 `AVPlayerItem` 的音轨上 |
| 工程用 `PBXFileSystemSynchronizedRootGroup` | `project.pbxproj` | 新增 `.swift` / `.metal` 文件自动纳入 target，**无需改 pbxproj** |
| 部署目标 iOS 26.1 | `project.pbxproj` | RealityKit、`OpacityComponent`、`TextureResource(image:)`（iOS 18+）均可用 |
| 已开 `CADisableMinimumFrameDurationOnPhone` | `Info.plist` | 动画可跑 120Hz；**帧预算 8.3ms**，这是所有设计取舍的硬上限 |
| 封面已降到 600px 并内存缓存 | `ArtworkStore.swift` | 主题色提取必须复用这张图，不能二次下载 |
| 牌堆只渲染正中 ±4 共 9 张 | `HomeView.swift` | 3D 化后单卡开销会涨，9 张的预算必须重新核算 |
| 后台模式含 `audio` | `Info.plist` | 音频 tap 在后台仍会回调，但界面已不可见 —— 后台应停掉分析（**待实现**） |

## 2. 技术选型

### 2.1 专辑盒：RealityKit 真 3D

**决定**：用 `RealityView` + `MeshResource.generateBox(splitFaces: true)` 画真实长方体，
六面各自材质，靠真实深度缓冲解决遮挡。

**为什么不是 SwiftUI 几何拼装**：`rotation3DEffect` 拼 5 个面做不出厚度 ——
第一版把顶/底面旋转方向写反（往 +z 伸，被正面盖死），侧脊投影只有 3.4pt，
偏航还把正面压窄了 5pt。修完仍然「看起来还是 2D 的」：平面图层系统里
没有真实深度，侧面可见性只能靠 `opacity` 门控，倾角一变就露馅。

**为什么不是 SceneKit**：iOS 26 已废弃。

**为什么不是 Metal 自绘**：要自己实现图片纹理加载、圆角、缓存，等于重写一套图片管线。

**关键实现事实（都经实拍/脚本验证）**：

| 事实 | 结论 |
|---|---|
| `RealityView` 背景 | `RealityViewEnvironment.default` 用 SwiftUI 的 background style，即**透明**，可以叠在任意背景上 |
| `generateBox` 面序 | 0 正面(+Z) / 1 顶(+Y) / 2 背(-Z) / 3 底(-Y) / 4 右(+X) / 5 左(-X) |
| 纹理 UV | 正立未翻转 |
| tone map | 默认开启会把白 255→213、红 255→218；必须 `UnlitMaterial(applyPostProcessToneMap: false)` + `baseColor = .texture(...)` |
| 旋转符号 | RealityKit y 向上右手系：绕 X 正角 = **上沿**朝观察者（与 SwiftUI 相反），故 `qTilt` 取负 |
| 深度排布 | 逐张不动点迭代，292 对卡片无穿插（详见 DESIGN.md） |

### 2.2 主题色提取：vImage 降采样 + k-means

**决定**：把封面降到 24×24，在后台线程做 k-means（k=3），
按**色度加权**（面积 × 饱和度 × 明度合理性）而非面积排序，取主簇/次簇，
派生 `rim`（盒子四周）与 `glow`（流光）。

**理由**：24×24 = 576 像素的聚类是亚毫秒级，全部在后台，且只在封面首次出现时算一次、
结果按 URL 缓存，不在帧预算内。600px 全图遍历是数毫秒级且要占主线程。

**排序不用簇大小**：专辑封面的最大面积常常是近黑背景或近白留白，按面积排序会把主题色判成背景色。

**两个已修的坑**：
- 降采样返回的是**字节**（`side*side*4`），不是像素数。守卫写成 `== side*side` 时恒不成立，
  每张封面都静默走 `fallback`，盒子四周永远是同一个兜底色。
- vImage 的 `InitWithCGImage` 遇到非常规位图（灰度/16 位/alpha 排列不符）会直接失败，
  所以加了 CoreGraphics 重绘兜底，绝不能让提取整体掉回 `fallback`。

### 2.3 流光背景：SwiftUI `colorEffect` + Metal shader

**决定**：`Rectangle().colorEffect(ShaderLibrary.flowAurora(...))`，
着色器里三团高斯光斑 + 两次正弦域扭曲，颜色与音频量全部由 Swift 侧按帧传入。

**理由**：
- 需要「能量驱动亮度 + 鼓点驱动半径」的连续调制，`MeshGradient` 只能动控制点，做不出亮度脉冲。
- 不引入 `MTKView`：着色器走 SwiftUI 自己的 layer 渲染，刷新与布局/动画同频，
  没有两套刷新机制并存导致的撕裂风险。
- 着色器本身极轻（4 次 exp、8 次 sin，无纹理采样），全屏 120Hz 也在预算内。

**被否掉**：

| 方案 | 否掉的原因 |
|---|---|
| `MTKView` + 自写 fbm shader | 要自管 `CADisplayLink`、纹理、生命周期；与 SwiftUI 同屏时两套刷新机制并存，易撕裂 |
| `MeshGradient` | 做不出亮度脉冲；控制点插值也表达不了「鼓点涨一圈」 |
| 多层 `RadialGradient` + `TimelineView` | 需要 6~8 层每帧改 center，SwiftUI 每帧重建多个渐变图层 |
| `.blur()` 模糊的彩色圆（`AmbientFog` 的做法） | 全屏 `blur(64)` 每帧重算，是封面动画的主要开销 |

**工程前提**：`.metal` 文件需要 Xcode 的 Metal Toolchain 组件（`xcodebuild -downloadComponent MetalToolchain`）。

### 2.4 音频分析：`MTAudioProcessingTap` + vDSP

**决定**：`PlayerService` 装载 `AVPlayerItem` 时，先 `await asset.loadTracks(withMediaType: .audio)`
拿到音轨，再挂 `MTAudioProcessingTap`；回调里只做 RMS + 一阶低通（140Hz），**不做 FFT**。

**关键安全约束**：tap 的 process 回调**只读不写**音频缓冲区，不改 `audioTimePitchAlgorithm`、
不改播放速率。即使分析逻辑出 bug，最坏结果只是律动不动，**不会破坏播放**。

**两个必须记住的实现事实**：
- `AVMutableAudioMixInputParameters()` **不带 track** 造出来的参数会被 AVPlayer 直接忽略，
  tap 的 `prepare` 一次都不来。必须绑定真实音轨（因此 `attach` 是 async）。
- tap 回调里要用回调给的 `numberFrames` 算采样数，不能用 `mDataByteSize` 反推 ——
  缓冲区按最大帧数分配，尾部可能留着上一包的数据。

**被否掉**：

| 方案 | 否掉的原因 |
|---|---|
| 改用 `AVAudioEngine` + `AVAudioPlayerNode` | 要重写整条播放管线（缓存、seek、卡顿看门狗、后台存活），与「不破坏现有播放」直接冲突 |
| 假律动（按 BPM 估算或随机呼吸） | 用户明确要求实时分析；假律动在节奏变化时会被看穿 |
| 1024 点 FFT | 律动只需要「整体能量 / 低频 / 鼓点」三个量，FFT 的开销和复杂度都不划算 |

## 3. 模块划分

```
Support/
  ArtworkPalette.swift     新增 · 主题色提取 + 缓存 + 派生色（纯数据，无视图）
  AudioReactor.swift       新增 · 音频分析（单例，锁内原子量，界面按帧读取）
  FlowAurora.swift         新增 · 动态弥散流光背景 + 颜色插值器
  FlowAurora.metal         新增 · 流光片元着色器
  AppBackground.swift      不改 · 其他页面仍用它
Views/
  Components/
    AlbumDeck3D.swift      新增 · RealityKit 牌堆（实体、深度排布、取图、材质）
    DeckPose.swift         新增 · 2D/3D 共用的姿态数学（scale/transit/tilt/lyricsWeight）
  HomeView.swift           改动 · 牌堆换成 AlbumDeck3D；背景换成 FlowAurora；去掉渐隐遮罩
Player/
  PlayerService.swift      改动 · 装载 item 前挂 tap（await）
```

**依赖方向**（不允许反向）：

```
HomeView ──→ AlbumDeck3D ──→ ArtworkPalette ──→ ArtworkStore
   │              ↑
   │              └── DeckPose（纯数学，无依赖）
   │
   ├──→ FlowAurora ──→ ArtworkPalette
   │         └──→ AudioReactor ──→ (AVFoundation / Accelerate)
   │
   └──→ PlayerService ──→ AudioReactor
```

`ArtworkPalette` 是**颜色一致性的唯一来源**：专辑盒的 `rim` 与流光的 `glow`/`primary`/`secondary`
都从同一个类型派生，「颜色随封面主题色变化」由构造保证，而不是靠两处各自计算后碰巧一致。

## 4. 数据流

### 4.1 主题色

```
封面 URL
  → ArtworkStore.image(for:)        [已有缓存，600px]
  → ArtworkPalette.palette(for:)    [后台：24×24 降采样 → k-means → 派生色]
  → NSCache（按 URL）                [命中时 cached(_:) 同步返回]
  → AlbumDeck3D(rim:) / FlowAurora(glow:/primary:/secondary:)
```

同一 URL 的并发请求合并为单个 Task（照搬 `ArtworkStore` 的 inflight 模式）。

### 4.2 音频律动

```
AVPlayerItem.asset 的 audio track（await loadTracks）
  → MTAudioProcessingTap.process 回调 [实时音频线程]
  → RMS + 一阶低通 → level / bass / beat 写入 os_unfair_lock 保护的原始量
  → FlowAurora 每帧 snapshot() 读取并做平滑（rise 0.05 / fall 0.32）
  → 着色器 uniform
```

**为什么不 `@Published`**：tap 回调频率由音频缓冲区决定（实测约每 100ms 一包，随格式变化）。
从音频线程发 `@Published` 会以不规则频率触发界面刷新，破坏 120Hz 的稳定节奏。
改为「界面按显示刷新率主动读」，读得越快越顺，读不到也不卡。

### 4.3 背景与当前封面的绑定

**决定（zed 拍板）**：`FlowAurora` 跟随 `player.current`（正在播放的曲目）。
翻页时流光颜色不变，避免「每停一张就整屏换一次色」的晃动。

**颜色一致性的已知缺口**：专辑盒四周用的是**各自封面**的主题色，流光用的是**正在播放曲目**的主题色。
浏览到 A 歌封面时，A 的盒子是 A 的色，流光是正在播放的 B 歌的色。这是 zed 明确接受的取舍。

`FlowAurora` 只替换首页的背景层，**不动 `AppBackground` 本身**，其他页面行为零变化。

## 5. 性能预算（8.3ms / 帧 @120Hz）

| 项 | 预算 | 控制手段 |
|---|---|---|
| 9 张专辑盒 | ≤ 3.5ms | 窗口外实体回收；材质全部 `UnlitMaterial`（无光照计算）；无阴影、无 MSAA |
| 流光背景 | ≤ 1.5ms | 单个全屏着色器，无纹理采样；空闲时降到 60Hz |
| 主题色提取 | 0ms（不在帧内） | 后台线程 + 缓存，只在封面首次出现时算 |
| 音频分析 | 0ms（不在主线程） | 实时音频线程；主线程只做一次锁内读取 |
| SwiftUI 布局 | ≤ 1.5ms | 姿态数学外置到 `DeckPose`，手势不触发重排 |

**降级阶梯**（按实测帧率自动或手动降级）：

1. `lyricsOpen` 时流光降到 30Hz
2. 9 张 → 7 张（窗口收窄）
3. 盒子侧面压暗系数改为统一值（少算一个分支）
4. 流光半径固定，去掉音频调制

## 6. 已知风险

| 风险 | 概率 | 缓解 |
|---|---|---|
| **真机 120Hz 帧率未实测**（模拟器只有 Duo 外屏能截图） | 高 | 装机后用 Instruments 测；超出预算就按降级阶梯降档 |
| `MTAudioProcessingTap` 在某些音频格式/路由下拿不到数据 | 中 | tap 内做格式校验（非 32 位浮点就不分析）；拿不到就静默降级，不影响播放 |
| 着色器在低亮度/深色封面上过暗 | 低 | `rim` 亮度下限 0.38、`glow` 亮度下限 0.42；已按实测调过一轮 |
| 换 Xcode 后 Metal Toolchain 缺失导致编译失败 | 中 | 报错很明确（`cannot execute tool 'metal'`），`xcodebuild -downloadComponent MetalToolchain` 即可 |
| k-means 对单色封面（纯黑/纯白）失效 | 低 | 饱和度 < 0.12 判为单色，回退到 `Theme` 色 |
| tap 在后台持续消耗 CPU | 中 | 监听 `didEnterBackgroundNotification` 停分析（**待实现**） |
