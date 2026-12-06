# agent/DECISIONS.md

ADR 格式，追加，不改历史条目。

## D-001 专辑盒用 SwiftUI 几何拼装，不引 3D 引擎
日期：2026-12-06
背景：用户要求封面换成有厚度、光影、层次感的 3D 专辑盒。牌堆需要 9 个实体，每帧跟随手势改位姿。
备选：
- RealityKit / SceneKit：渲染质量高，但引入独立渲染通道，SwiftUI↔SceneKit 的位姿同步成本高；3D 引擎自身的 MSAA 与阴影让 120Hz 预算更难守。
- 离线预渲染盒子贴图：倾角变化时可见侧面会变，贴图只能做假侧面，透视对不上会更假。
- Metal 自绘：要重写图片纹理管线，与现有 `ArtworkStore` 缓存脱节。
决定：用 `rotation3DEffect` 手工拼装 5 个面（正面 + 四周），侧面可见性用倾角门控 `opacity`。
后果：盒子是「伪 3D」，没有真实深度缓冲与自阴影；极端倾角下需要手动处理遮挡顺序。收益是不新增渲染通道，全部走现有 layer tree。

## D-002 音频分析走 MTAudioProcessingTap，不改播放管线
日期：2026-12-06
背景：用户要求实时音频分析驱动的律动。现有播放器是 `AVPlayer` + `AVPlayerItem(url:)`，不是 `AVAudioEngine`，`installTap` 用不了。
备选：
- 改用 `AVAudioEngine` + `AVAudioPlayerNode`：能直接 `installTap`，但要重写整条管线（缓存、seek、卡顿看门狗、后台存活），与「不破坏现有播放」直接冲突。
- 假律动（BPM 估算/随机呼吸）：用户明确要求实时分析，假律动在节奏变化时会被看穿。
决定：在 `AVPlayerItem` 的 audio track 上挂 `MTAudioProcessingTap`，vDSP 做 FFT。**tap 只读不改音频缓冲区**。
后果：拿不到音频数据时会静默降级为「不律动」（无法 100% 保证律动可用）；但换来播放行为的零风险。`MTAudioProcessingTap` 对某些音频格式/路由可能无数据，需在实现时验证。

## D-003 流光用 MeshGradient，不用 Metal shader
日期：2026-12-06
背景：用户要求柔和连续的动态弥散流光，颜色随封面主题色变化。部署目标 iOS 26.1，`MeshGradient`（iOS 18+）可用。
备选：
- `MTKView` + 自写 fragment shader（domain-warped fbm）：质量上限最高，但需自管 `CADisplayLink`、纹理、生命周期；与 SwiftUI 同屏时两套刷新机制并存，有「双层撕裂」风险。
- 多层 `RadialGradient` + `TimelineView`（现状动态化）：需 6~8 层每帧改 center，SwiftUI 每帧重建多个渐变图层，开销高于单个 `MeshGradient`。
- `.blur()` 模糊彩色圆（现状 `AmbientFog`）：`blur(64)` 全屏每帧重算，已实测是封面动画的主要开销。
决定：`MeshGradient` 3×3 控制点，颜色取自主题色调色板，控制点由「时间 + 音频能量」驱动。
后果：流光的纹理丰富度不如 fbm shader（做不出细碎的丝绸质感），但换来了与 SwiftUI 动画系统同频、无撕裂风险、零额外渲染通道。Metal shader 留作后续升级路径。

## D-004 流光跟随正在播放的曲目（zed 拍板，覆盖原建议）
日期：2026-12-06
背景：用户要求「流光与专辑盒颜色随当前封面主题色变化」。现有 `AppBackground` 的环境雾跟随 `player.current`，代码注释明确写了「绑在浏览位置上，每停一张就整屏换一次色，看久了很晃」。
备选：
- 跟随浏览位置（原建议）：翻到哪张流光就是那张的主题色，与正中盒子同源。但继承「每停一张换一次色」的晃动风险。
- 跟随 `player.current`：与现有 `AppBackground` 行为一致，翻封面时流光不变。
决定：**跟随正在播放的曲目**（zed 明确选择，覆盖我的原建议）。`FlowAurora` 只替换首页的背景层，**不动 `AppBackground` 本身**。
后果：**颜色一致性有已知缺口** —— 浏览到 A 歌封面时，A 的盒子四周是 A 的主题色，但流光是正在播放的 B 歌的主题色，两者不同源。这违背了「流光与专辑盒用色同源」的理想状态，是 zed 明确接受的取舍（换来翻页时流光稳定不晃）。若日后想恢复同源，改 `FlowAurora` 的取色来源即可，盒子侧不需要动。

## D-005 主题色用 k-means，不用全图遍历或第三方库
日期：2026-12-06
背景：盒子四周和流光都要主题色，且必须与封面主色肉眼一致。
备选：
- 第三方 `UIImageColors` 类库：引依赖，多数实现遍历全图，对 600px 封面是数毫秒级。
- `CIAreaAverage`：只给单一平均色，封面会灰掉，达不到「四周用主题色渲染」的辨识度。
决定：vImage 降到 24×24 → k-means(k=3) → 取主簇/次簇 → 派生 `rim`（压暗提饱和）与 `glow`（提亮封顶）。
后果：单色/纯黑封面聚类会退化，需做饱和度下限兜底并回退到 `Theme` 色。24×24 的聚类精度对「主色」这个粒度足够，但取不到封面里的小面积点缀色。

## D-006 音频量以 30Hz 固定采样发布，不直接 @Published
日期：2026-12-06
背景：`MTAudioProcessingTap` 的回调频率由音频缓冲区决定（44.1kHz/1024 ≈ 每 23ms，且随格式变化）。
备选：
- 在 tap 回调里直接 `@Published`：不规则频率触发界面刷新，破坏 120Hz 的稳定节奏。
决定：tap 回调把结果写入原子缓冲；`AudioReactor` 用 30Hz 定时器采样 + 指数平滑（attack 0.15 / release 0.85）后发布。
后果：律动响应有最多 33ms 的延迟（低于人眼对音画同步的感知阈值 ~45ms）；换来界面刷新节奏的稳定。

## D-007 专辑盒改用 RealityKit 真 3D（取代 D-001）
日期：2026-12-06
背景：D-001 的 `rotation3DEffect` 拼面方案修完三个几何 bug（顶/底面旋转方向、侧脊只有 3.4pt、偏航压窄正面）后，
zed 装机仍判定「依然不可见，看起来还是 2D 的」，并要求「换成 3D，看别人怎么实现的，直接套用都可以」。
备选：
- 继续修伪 3D：平面图层系统没有真实深度，侧面可见性只能靠 `opacity` 门控，倾角一变就露馅；上限已经摸到。
- SceneKit：调研结论是 **iOS 26 已废弃**，直接排除。
- Metal 自绘：质量最好，但要重写图片纹理加载/圆角/缓存，与 `ArtworkStore` 脱节。
决定：`RealityView` + `MeshResource.generateBox(splitFaces: true)`，六面各自材质，真实深度缓冲。
后果：新增一个渲染通道（RealityKit）与一套深度排布数学（逐张不动点迭代防穿模、透视补偿保屏幕尺寸）。
收益是厚度、遮挡、透视一次到位，且无需再手写侧面可见性门控。
实现细节与踩过的坑见 DESIGN.md（面序、tone map 必须关、绕 X 旋转符号与 SwiftUI 相反）。

## D-008 流光用 SwiftUI `colorEffect` + Metal shader（取代 D-003）
日期：2026-12-06
背景：D-003 选 `MeshGradient`。实现时发现需求里的「律动」需要连续调制亮度与光斑半径，
`MeshGradient` 只能动控制点，表达不了亮度脉冲。
备选：
- 保持 `MeshGradient`：做不出鼓点提亮，律动感弱。
- `MTKView` + fbm shader：D-003 已否掉（双刷新机制撕裂风险）。
决定：`Rectangle().colorEffect(ShaderLibrary.flowAurora(...))`，三团高斯光斑 + 两次正弦域扭曲，
颜色与音频量全部由 Swift 侧按帧传入。
后果：着色器走 SwiftUI 自己的 layer 渲染，与布局/动画同频，没有 D-003 担心的撕裂问题；
代价是新增一个 `.metal` 文件，需要 Xcode 的 Metal Toolchain 组件（重装 Xcode 后不带，需 `xcodebuild -downloadComponent MetalToolchain`）。

## D-009 音频分析用 RMS + 一阶低通，不做 FFT；tap 必须绑定音轨（修订 D-002）
日期：2026-12-06
背景：实现 D-002 时发现两个事实。① 律动只需要「整体能量 / 低频 / 鼓点」三个量，FFT 的开销和复杂度都不划算。
② 用不带 track 的 `AVMutableAudioMixInputParameters()` 挂 tap，AVPlayer 会直接忽略 —— 实测 `prepare` 回调一次都没来，
音频正常播到 8.9s 但 tap 一个包都没收到。
决定：回调里只做 vDSP RMS + 一阶低通（140Hz）；`attach` 改为 async，先 `await asset.loadTracks(withMediaType: .audio)` 再绑定。
后果：低频能量是近似的（低通而非分频），但对「鼓点涨一圈」这个用途足够；
挂载多一次异步音轨加载，换来 tap 真正能收到数据。采样数必须用回调给的 `numberFrames`，
不能用 `mDataByteSize` 反推（缓冲区按最大帧数分配，尾部可能留着上一包的数据）。

## D-010 音频量由界面按帧读取，不发 @Published（取代 D-006）
日期：2026-12-06
背景：D-006 打算用 30Hz 定时器采样后 `@Published`。实测 tap 约每 100ms 一包（4474 帧/包 @44.1kHz），
即音频本身只有约 10Hz，用 30Hz 定时器采样既不必要也拿不到更细的信息。
备选：
- 30Hz 定时器 + `@Published`（D-006）：多一个定时器，且发布频率与显示刷新率不同频。
- 在 tap 回调里直接 `@Published`：实时线程发通知，会以不规则频率唤醒主线程。
决定：回调只把原始量写进 `os_unfair_lock` 保护的存储；界面在 `TimelineView` 每帧调 `snapshot()`，
平滑（rise 0.05 / fall 0.32）、衰减、静音判定全部在读取时做。
后果：律动响应受音频包间隔限制（约 100ms），但显示侧永远是 60/120Hz 的平滑曲线，不会抖动；
读不到数据时自然衰减到 0，不需要额外的停止逻辑。

## D-011 归一化系数按实测标定，不凭经验取值
日期：2026-12-06
背景：第一版把 level 归一化成 `rms / 0.26`、bass 归一化成 `low / 0.16`，实跑发现 level 整段顶在 1.0 ——
一饱和，节拍检测（靠相对峰值）就再也触发不了。
决定：实测正常响度流行乐的整段 RMS 落在 0.10~0.35、低频落在 0.035~0.16，
除数取在上限之上：`rms / 0.45`、`low / 0.26`。
后果：能量与节拍都有正常动态范围（实测 level 0.38~1.0，beat 按固定节奏稳定触发）。
教训：所有「看起来合理」的常量都必须先测再定，尤其是会饱和的归一化。
