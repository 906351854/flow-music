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

## D-012 排版改成「一摞摊开的唱片」：去掉渐隐，位移按目标条带反解
日期：2026-12-06
背景：zed 给了参考图（Rewind），要求「参考这张图重新做排版，而且上下不要渐隐，直接拉通整个页面」。
原排版是 coverflow 式的：等比衰减位移 + 逐张缩小 0.75 + 62° 侧立 + 1.6 张之后淡出 + 底部 mask 渐隐
+ 系统 `scrollEdgeEffectStyle(.soft)`。
备选：
- 只去掉渐隐、保留原位移公式：实测不行 —— 倾角快速变化时投影高度跟着缩水，会把可见条带吃掉
  （第二张只剩 3.8pt），条带高度不可控。
- 继续调等比衰减的系数：系数和条带高度之间没有解析关系，只能试。
决定：
1. 给一串目标条带高度（从参考图量出：上 46/42/38…，下 92/56/44…），用**真实投影轮廓**反解每张卡的位移。
   轮廓只取决于缩放/倾角/深度、与位移无关，所以能一次解出整张表。
2. 倾角上下不对称（上 58° / 下 44°）、缩放改成 0.94^n：整摞牌始终等宽，往上只露窄边、往下头一张露出大半个封面。
3. 偏航角 18° → **0**：zed 指出「封面都是往右倾斜的，跟参考图完全不一样」。牌堆收紧后厚度已由顶/底面侧壁承担，
   偏航只让每条窄边变斜。
4. 去掉 mask 渐隐与 `scrollEdgeEffectStyle`，窗口从写死 ±4 张改成按「铺满屏幕」动态算。
后果：屏幕上的条带高度与目标逐张一致，上下都真正拉通；代价是同时持有约 20 只盒子（纹理缓存加了 48 张的先进先出上限）。
已知限制：交棒中段两张卡到中心距离相等 → 深度必然相等 → 出现一条横向接缝。
光栅化量化：静止与大部分拖动区间 0 错位，仅 progress 0.40~0.55 之间有（峰值 16%）。
换「按排名严格分层」能彻底消除，但会在交棒中点引入约 250 单位的深度跳变，实拍判断跳变更突兀，故保留连续方案。

## D-013 歌词模式的封面左移量修正
日期：2026-12-06
背景：歌词展开时正中封面要浮在雾之上并让到左侧（设计注释：投影右缘约到 43% 屏宽）。
3D 化时左移量写成了 `0.8 × 屏宽`，封面整个跑出屏幕 —— 歌词模式下看不到封面。
决定：改成 `0.24 × 屏宽`。侧转 70° 后投影宽约 146pt，中心落在 0.26 屏宽处，右缘正好在 43%。
后果：歌词模式恢复「左封面、右歌词」的布局。这是既有 bug，与 D-012 的排版改动无关，顺手修掉。

## D-014 顶/底栏渐进模糊用 UIVisualEffectView + SwiftUI mask（不用 scrollEdgeEffectStyle）
日期：2026-12-06
背景：zed 要求「顶部和底栏使用 .soft 的渐进模糊」。原以为挂 `.scrollEdgeEffectStyle(.soft, for:)`
就行，查文档发现它只对**层级里的 scroll view** 生效（"for scroll views within this hierarchy"），
而首页牌堆是手势驱动的 3D 视图，不是 ScrollView —— 挂上去等于什么都没做。
备选：
- 借道 `CABackdropLayer` + 私有 `variableBlur` CAFilter（社区 VariableBlur 方案）：能做出真正的半径渐变，
  但依赖私有滤镜字符串，系统一改就失效。
- `CAGradientLayer` 挂 `UIVisualEffectView.layer.mask`：实测**不生效**，模糊层照旧满强度显示。
决定：`UIVisualEffectView` 做实时背景模糊，在 SwiftUI 侧用 `LinearGradient` 做 `.mask()`。
后果：模糊**半径固定、可见度渐变**（不是半径渐变），观感与 `.soft` 接近；全部公开 API。
代价：遮罩会让模糊层整体参与合成，实测在 Duo 外屏上正常工作。

## D-015 盒间阴影是贴图平面，不是光照投影
日期：2026-12-06
背景：zed 要求「专辑互相需要有阴影增加遮挡关系」。材质是 `UnlitMaterial`（为了保住封面原色关掉了 tone map），
不受光照，所以拿不到真实阴影贴图。
决定：每只盒子挂一个比它大一圈的平面，垫在盒子背后，贴一张「中间实、四周淡出」的黑图，半透明叠在后面的卡上。
踩过的四个坑（每一个都表现为「阴影是一个硬边黑矩形」）：
1. **平面被背面剔除**：网格法线朝 +Z，阴影垫在盒子背后，相机看到的是背面 → 必须 `faceCulling = .none`。
2. **`clampedToExtent()`**：模糊前加它会把边缘像素向外无限延伸，crop 回来边界处 alpha 仍很高 → 硬边。
3. **`UIGraphicsImageRendererFormat.preferred()` 可能给不透明格式**：`clear` 之后整块是黑的，模糊毫无意义 → 显式 `format.opaque = false`。
4. **`CIContext.createCGImage` 默认格式可能是 `noneSkipLast`**（无 alpha 通道）→ 必须显式 `format: .RGBA8`。
另外 `blending = .transparent(opacity:)` 必须显式设置（默认 opaque，贴图透明区会被当黑块画出来），
且 `writesDepth = false`（否则阴影会挡住后面那张卡的正面）。

## D-016 歌名标签按屏幕位置让位，不按「第几张」
日期：2026-12-06
背景：zed 要求「把歌名显示在 3D 专辑盒的顶部和底部」。上下各贴一条后，
落在屏幕下半屏的那条会和信息区（歌名 / 艺人 / 计数）叠成一团。
备选：按 `|d|` 让位（正中那张不显示底部标签）—— 实测不够：
下一张卡（d=+1）的**顶部**标签同样落在信息区里，还是会叠。
决定：按标签的**屏幕 y 坐标**淡出（跨进信息区上沿后 40pt 内渐隐），与它是第几张无关。
后果：牌堆拖动时标签会随位置自然淡入淡出；信息区永远干净。

## D-017 歌名贴顶面 / 底面，不贴正面
日期：2026-12-06
背景：zed 纠正需求 ——「我说的歌名放置在专辑盒的上下指的是上平面和下平面中」。
上一版把歌名贴在**正面**靠上 / 靠下各一条，看着像封面上的水印，而不是盒子的一部分。
决定：每只盒子在顶面（+Y）和底面（−Y）各贴一条。平面网格默认在 XY 平面、法线 +Z，
绕 X 转 −90° 得到 +Y（顶面）、+90° 得到 −Y（底面）。
厚度从 `side × 0.07` 提到 `0.085`：那两块平面的进深就是厚度，7% 时顶面投影只有 21pt，字挤不下。
后果：牌堆里往上的卡露出顶面、往下的卡露出底面，名字正好落在唯一露得出来的地方，
像一摞唱片的侧脊。两个方向都不镜像、文字都正立（顶面的局部 +Y 转完朝世界 −Z，
倾斜后投影到屏幕上方；底面朝世界 +Z，同样投影到上方）。
已知限制：下方第一张卡的底面落在 70% 屏高，而信息区占 60%~76%，空间上必然重叠。
当前曲目的信息更重要，标签按屏幕 y 坐标在 62% 之后淡出。

## D-018 翻页动画必须过一层 `Animatable` 包装
日期：2026-12-06
背景：zed 反馈「封面上下轻点的操作的动画缺失」。原代码 `withAnimation { index = target }`
改的是 `Int`，SwiftUI 不对 Int 做插值 —— 但真正的原因更深一层：
即使换成 `CGFloat` 的 `visualIndex`，`withAnimation` 对普通 @State 也只做**渲染层**插值，
传给子视图的参数是一次性跳到终点的。实测 `AlbumDeck3D` 的 update 闭包在翻页时
只被调用一次（progress 12.000000 → 13.000000，中间一个点都没有）。
决定：新增 `AnimatedDeck: View, Animatable` 包装 `AlbumDeck3D`，
把 `progress` 暴露成 `animatableData`。SwiftUI 于是逐帧插值并重建 body，
RealityKit 拿到 12.05 / 12.15 / 12.26 … 这样的中间位置。
动画用 `.snappy(duration: 0.38, extraBounce: 0.03)`。
实测：0.38s 内约 22 帧，末端过冲 0.008 后回落。
后果：所有改变牌堆位置的操作（点击翻页、跟随播放器、松手吸附）都走同一条路径，
不再有两套动画各走各的。

## D-019 删除首页横滑歌词；越界阻尼改用 UIScrollView 的 rubber band
日期：2026-12-06
背景：zed 要求「右划显示歌词的操作可以删除了」「增加滑动的顺滑度按照苹果官方的规范重新设计滑动阻尼」。
① 首页的横滑手势与牌堆拖动抢事件（要判轴向、要防斜拖打架），而歌词在正在播放页已有入口
（点封面切换），首页这套是重复的。
② 越界阻尼原来是 `offset *= 0.35` —— 一越过边界就突然变慢，手感像「撞到墙」。
决定：
- 删除 HomeView 的整套歌词模式（`lyricsOpen` / `lyricsProgress` / `dragAxis` /
  `lyricsLayer` / `finishLyricsDrag` / `loadLyrics` / `HOME_LYRICS` 调试钩子），
  `AlbumDeck3D` 的 `lyricsProgress` / `only` 参数一并去掉。`AmbientFog` 与 `LyricsPanel`
  仍被正在播放页使用，保留。
- 越界阻尼改成 `f(x) = (x·d·c)/(d + c·|x|)`，`c = 0.55`（Apple 的系数），`d = side × 0.6`。
  起手 1:1 跟手、越拖越沉、渐近上限 `d·c`。
- 竖向拖动全程 `disablesAnimations`：上一次吸附的 spring 还没跑完时按下手指，
  新值会被那个 spring 平滑掉，手感就是「发黏、滑不动」。
后果：首页只剩一条纵向手势，轴向判定彻底消失；松手吸附从当前屏幕位置继续（不跳一张再弹回）。

## D-021 顶栏模糊弱 40%，拖动改惯性滑行，正中点击不再误触
日期：2026-12-07
背景：zed 三条反馈 ——「上下渐进模糊强度改弱百分之40」「滑动的时候会误触播放」
「长距离滑动没有惯性缓缓停下，滑动超过一定数量还会弹回去」。
三条的根因分别是：
1. `SoftEdgeBlur` 的 mask 从 alpha 1.0 起算，顶栏 132pt 内一直是满强度。
2. `centerHitTarget` 用的是 `Button`，和舞台的 `simultaneousGesture(deckDrag)` 并行识别 ——
   从封面上开始滑牌时 Button 仍判成一次 tap，松手就顺带切歌。
3. `endVerticalDrag` 里 `let limit = fastScroll ? 8 : 2`，一次最多认 2 张，
   长滑被硬截断后取整回最近整数，观感就是「滑过头又弹回来」。

决定：
- 模糊：mask 的 alpha 整体乘 0.6（1.0/0.45 → 0.60/0.27）。
  `UIVisualEffectView` 的半径是材质预设，公开 API 改不了，能调的是「这层模糊有多实」。
  副作用是卡片文字会透到导航栏标题下面，所以把标题投影加重到 0.9 / radius 12。
- 误触：`centerHitTarget` 换成 `DragGesture(minimumDistance: 0)` + `simultaneousGesture`。
  位移超过 8pt 置 `centerDragged`，抬起时只收按压态、不触发播放。
- 惯性：按 `UIScrollView.DecelerationRate.normal`（0.998）的减速模型，
  总滑行距离 `v0 · τ`（τ = -1/(1000·ln 0.998) ≈ 0.4995s）。
  目标 = 当前连续位置 − 惯性距离 / 步长，取整后只 clamp 到数组边界，**不再限制张数**。
  动画用 `timingCurve(0.16, 0.62, 0.28, 1)`，时长 `0.28 + 距离×0.085`（上限 1.8s）。
  步长方向优先看速度：快速轻扫时位移可能很小，只看位移会把方向判反。
后果：实测速度 → 张数：200pt/s ≈ 1 张，1000 ≈ 5–10 张，3000 ≈ 15–23 张，时长 0.37–1.8s。

## D-022 顶部歌单入口改成「横向分段条 + 下拉玻璃网格」
日期：2026-12-07
背景：zed 给了两张参考图 —— iOS 相机的模式选择器（横向分段、选中项胶囊高亮）和
相机的液态玻璃控制面板（三列圆形图标网格）。要求「左右动切换歌单，下滑展开二级菜单」。
备选：
- 保留原来的 sheet（歌单列表）：信息密度高，但要点一下、再选一下，两跳。
- `Picker(.segmented)`：系统分段控件不能横向滚动，歌单几十个时排不下。
决定：
1. 顶部换成 `SourceSegmentedBar`：`ScrollView(.horizontal)` + `scrollTargetBehavior(.viewAligned)`
   + `scrollPosition(id:anchor:.center)`。左右滑，松手后居中项生效。
   切换动作放在 `onScrollPhaseChange == .idle` —— `scrollPosition` 在滑动过程中是连续更新的，
   每帧切一次歌单会把接口打爆。
2. 下滑展开 `SourceGlassMenu`：`.glassEffect(.regular, in: RoundedRectangle(cornerRadius: 40))`，
   三列圆形图标网格（58pt，黑色 30% 底 + 白色 SF Symbol）。
3. 歌单清单抽成 `HomeSourceStore`，分段条和菜单共用，删掉 `HomeSourcePicker`。
后果：
- 抓条放在面板**底部**：面板从屏幕顶部落下来，收起是往上推，把手该在手指自然落点那一侧。
  （参考图那种在顶部的，是往上弹的 sheet，方向相反。）
- 面板宽度跟内容区走。Duo 模拟器的 TabView 页面只有 358pt、且贴左，这是模拟器的显示方式；
  真机 iPhone Air 没有横向安全区，`maxWidth: .infinity` 就是全屏减 16。
  期间试过 `containerRelativeFrame`、`UIScreen.bounds`、`window.bounds`、`nativeBounds` 反算，
  在 Duo 上都拿不到 466 —— **不要在模拟器的安全区上浪费时间**。

## D-023 顶部改 pull-down 歌单 + 内联搜索；模糊对齐 App Store（取代 D-022 的形态）
日期：2026-12-07
背景：zed 三条 ——「搜索按钮改为 COMBO BOXES 的样式，按下的时候隐藏其他 TOOLBARS」
「顶部歌单切换改为 PULL-DOWN BUTTONS 的样式」「顶部高斯模糊改为和 App Store 一样的尺寸和模糊强度」。
D-022 的分段条 + 玻璃网格在真机上被判定不合适，整块替换。
决定：
1. 歌单入口换 `Menu` + `.menuStyle(.button)`：label 是「当前歌单名 + chevron.down」，
   菜单里按 每日推荐 → 漫游 → 我喜欢的音乐 → 自建歌单 排，当前项用 `Label(_, systemImage: "checkmark")`。
   删除 `SourceSegmentedBar` / `SourceGlassMenu`（D-022 的两个组件），`HomeSourceStore` 保留。
2. 搜索改成导航栏内联：`searchActive` 时 toolbar 只留 combo box 输入框 + 取消，
   头像 / 歌单 / 搜索圆钮全部收起。输入停顿 380ms 打 `MusicAPI.search`，
   结果从导航栏下方落下来（毛玻璃圆角面板 + TrackRow，最多 24 首）。
   空输入不显示面板。
3. 顶部模糊：高度 176 → **106**（状态栏 + 导航栏），材质
   `.systemUltraThinMaterialDark` → **`.systemThinMaterialDark`**，
   mask 从「满强度到 52% 再长渐隐」改成「整块均匀，最后 6% 收边」——
   App Store 的导航栏就是这个观感：一块均匀的磨砂，下边缘接近硬切。
后果：导航栏下方会有一条比较清楚的分界（App Store 也是），牌堆滑到那里会被截断得比较干脆。
`onSearchTap` 参数保留但首页不再使用（`SearchView` sheet 仍从资料库等入口打开）。

## D-024 搜索框回系统样式，顶部模糊回 `.soft` 形状，歌单按钮上玻璃
日期：2026-12-07
背景：zed 三条 ——「搜索按钮用搜索框控件」「模糊你就用官方默认的 .soft 模糊」
「每日推荐这个也换上液态玻璃按钮」。
D-023 里那版搜索框是 combo box 的观感（黑底 + 描边 + 右侧下拉箭头），偏重；
顶部模糊做成了均匀 + 6% 收边，接近硬切。
决定：
1. 搜索框去掉描边和下拉箭头，改成系统搜索框的样子：`Color.white.opacity(0.11)` 圆角 10 底、
   左边放大镜、占位「搜索」、有内容时出 `xmark.circle.fill`。
2. 顶部模糊的 mask 回到 `.soft` 的渐进形状：0 处满强度、0.55 处仍满、1 处到零。
   高度仍是 106（状态栏 + 导航栏），材质仍是 `.systemThinMaterialDark`。
3. 歌单 pull-down 的 label 加 `.glassEffect(.regular.interactive(), in: Capsule())`，
   和头像、搜索钮同一种材质。
后果：导航栏的三件东西（头像、歌单、搜索）视觉上成套；顶部模糊往下逐渐化开，
牌堆滑进导航栏时是「慢慢清晰」而不是被一条线切断。

## D-025 搜索框换成 UISearchTextField；歌单钮对齐 33pt；菜单防闪
日期：2026-12-07
背景：zed 三条 ——「搜索用 SEARCH FIELDS 控件」「每日推荐这个按钮也和旁边两个按钮统一高度」
「播放歌曲的时候展开菜单的文字会同步闪烁」。
决定：
1. 新增 `Support/SystemSearchField.swift`，包 `UISearchTextField`。
   之前手拼的版本在放大镜粗细、清除钮、光标、圆角上总差一点；
   `.searchable` 又不能塞进 toolbar 的 principal 位。
   `autoFocus` 用 Coordinator 里的 `didFocus` 只触发一次，避免每次 update 都抢键盘。
2. 歌单 pull-down 的 label 设 `.frame(height: 33)`，和头像、搜索圆钮齐平。
3. 闪烁的根因：HomeView 用 `@EnvironmentObject` 观察 player，播放时 `currentTime`
   持续发布 → body 频繁重算 → toolbar 里的 `Menu` 每次重建 → 系统弹窗内容跟着重排。
   把歌单按钮抽成 `SourceMenuButton: View, Equatable`（比较 sources + current），
   外面加 `.equatable()`，参数没变就跳过 body，菜单内容不重建。
   闭包 `onPick` 不参与比较 —— 它固定指向 `pick(_:)`，行为不随状态变化。

## D-026 顶部彻底去掉模糊；搜索框从搜索钮位置展开
日期：2026-12-07
背景：zed 给了酷安的顶部栏截图 ——「这才叫统一高度」「搜索框还是凭空出现的，
要从搜索按钮这里弹出来」「模糊效果太差直接给我去掉」。
决定：
1. 顶部 `SoftEdgeBlur` 整块删掉，换成一层接近实色的压暗：
   118pt 高，顶部 0.88 黑、0.70 处仍 0.84、0.90 处 0.40、底端到零。
   先试过 0.46 和 0.68 —— 卡片上的白字压不住，会和「每日推荐」叠在一起；
   0.88 才把它挡到不干扰的亮度。**这是去掉模糊的必然代价**：牌堆不再「透」到导航栏里。
2. 搜索框移到 `topBarTrailing`，加 `.transition(.scale(scale: 0.06, anchor: .trailing))`，
   从搜索钮的位置向左展开，不再从导航栏中间长出来；「取消」移到 leading。
3. 搜索框高度 33（和两侧圆钮齐平），`UISearchTextField` 的圆角取 16.5（高度一半，胶囊）。
   宽度不写死，交给 trailing 位自适应。
遗留：Duo 模拟器的导航栏右侧有一个系统圆形按钮（约 30pt），会把 trailing 区域截短，
搜索框右边因此留一截空。真机 iPhone Air 没有这个按钮。

## D-027 上下遮罩全删；歌单改自绘下拉；三钮按像素对齐到 150px
日期：2026-12-07
背景：zed 连续反馈 ——「不要压暗，让你去掉就去掉」「不要压暗…上下都去掉…
统一高度很难吗」。D-026 去掉了模糊但换成 0.88 黑的实色压暗，仍然属遮罩；
顶部三钮虽然代码都写 33pt，截图里中间胶囊明显比两侧矮。
决定：
1. 删除 `Support/SoftEdgeBlur.swift`，顶部压暗层整块移除。
   上下不再有任何模糊/压暗，牌堆拉通整屏。代价：卡片上的歌名会直接压到导航栏，
   不再有遮罩把它挡住 —— 这是 zed 明确接受的取舍。
2. 弃用系统 `Menu`，改普通 `Button` + 根 `ZStack` 里的 `sourceMenuLayer`
   （`GeometryReader` 拿整屏尺寸，点遮罩空白处收起）。
   实测系统 `Menu` 的胶囊 53pt vs 两侧圆钮 45pt，换 `.borderlessButton` 仍不干净。
   `SourceMenuButton` 保持 `Equatable`，比较 current + isOpen，播放时 body 重算不重建按钮。
3. 两侧圆钮 `Circle()` → `Capsule()` 无效果 —— 同心外环是 iOS 26 玻璃对 33×33
   正方形的渲染方式，不是形状参数的问题。
   像素实测（Duo @3x）：圆钮外环 150px，33pt 胶囊只有 100px，49pt 胶囊 156px，
   **47pt 胶囊 150px**。最终中间取 47pt，三者高度和垂直中心一致。
后果：代码里三个数字不再相同（33/47/33），但像素高度一致。以后若改玻璃材质或
系统版本，需重新截图量一次，不能只看 `frame(height:)` 的数值。

## D-028 双层玻璃改单层；歌单回系统 Menu（原生 Context Menu）
日期：2026-12-07
背景：zed ——「想办法把这个双层液态玻璃按钮改成单层的」
「点击每日推荐展开的菜单要改成 Context menus」。
决定：
1. 双层玻璃的根因不是形状参数，而是**工具栏 Button 自带一层玻璃**：
   实测四种组合 —— 手写 `.glassEffect(in: Circle/Capsule)`、`.buttonStyle(.glass)`
   配 33×33 或 44×33，两侧圆钮始终有同心外环；改 `.buttonStyle(.plain)` 后立刻变单层。
   最终两侧头像 / 搜索都用 `.plain`（保留系统自带那层），中间 `Menu` 的 label 33pt，
   三者像素高度同为 150px，不需要 D-027 的 47pt 补偿。
2. 菜单回系统 `Menu` + `.menuStyle(.button)`。iOS 26 的系统 `Menu` 弹出的就是
   原生 Context Menu（模糊背景、系统形变动画、点空白收起）。
   SwiftUI 当前 SDK 只有长按式 `.contextMenu(menuItems:)`；
   `.contextMenuTrigger(isActive:)` 并不存在于 Xcode 27 的 swiftinterface（网上资料有误），
   UIKit `UIContextMenuInteraction` 也没有公开的编程式 present API，故点击触发只能走 `Menu`。
   `SourceMenuButton` 保持 `Equatable`（比较 sources + current），播放时不重建、不闪。
后果：D-027 里为补偿双层外环而设的 47pt 已回退到 33pt；
D-027 的自绘下拉层已删除。以后若系统工具栏玻璃行为变化，需重新截图核对层数。

## D-029 头像填满玻璃；搜索取消钉最右；播放条缩短下移
日期：2026-12-07
背景：zed 四条 ——「头像框的大小尽可能填满液态玻璃按钮」
「搜索功能展开后取消按钮的位置放在最右边」「下方的正在播放的 bar 缩短一些」
「下移对齐手机的屏幕圆角」。
决定：
1. 头像图片 29 → 32pt（玻璃按钮 33pt），占位人形图标 13 → 19pt。
2. 搜索态的两个控件用**两个独立的 `ToolbarItem(.topBarTrailing)`**：
   搜索框在前、「取消」在后（最右）。iOS 26 工具栏会把它们融进同一块玻璃。
   踩坑：塞进同一个 trailing `HStack` + 固定宽度 `UISearchTextField` 会让整条 toolbar
   布局失败、控件全部消失；放 `.principal` 则 UIViewRepresentable 不渲染。
3. 播放条 dock 左右 padding 16 → 28pt（缩短），底部 padding 4 → 0。
   `safeAreaInset(spacing: -16)` 被 SwiftUI 钳回 0，改在 dock 上 `.offset(y: 20)`
   才真正下移；视觉上贴近屏幕底圆角，安全区占位不变。
后果：播放条下移 20pt 后会盖住一点牌堆（卡片本身通屏，计数文字在其上方，不受影响）。

## D-030 播放条偏移 24pt；搜索结果面板不透明 + 右侧留白
日期：2026-12-07
背景：zed ——「底部太低了，改到 24 呢」「搜索的时候右边那个音乐的时间漏出去了」
「搜索的时候文字穿帮了」（附真机截图）。
决定：
1. 播放条 `.offset(y:)` 3 → 24pt。D-029 的 20pt 之后又试过 3pt，
   zed 以真机截图为准定到 24pt。
2. 穿帮根因是牌堆本身，不是面板材质。zed 追加要求「背景面板要透明的」，
   所以面板保持 `.ultraThinMaterial` 透明玻璃；改在搜索时给 `content` 加
   `.opacity(searchActive ? 0 : 1)` 隐藏牌堆（不用条件移除，避免关闭搜索后 3D 重建）。
   这样透出来的是干净的 FlowAurora 流光，既有透明质感又没有封面/歌名穿帮。
3. 面板内容加 `.padding(.horizontal, 12).padding(.top, 6)`：
   TrackRow 撑满面板宽度，时长贴右边缘、首行落在圆角外；缩进后时长收进圆角内。
后果：搜索面板变为实色，与首页流光的渐变背景有明确分界；这是消除穿帮的必要代价。

## D-031 搜索结果改全页列表，去掉浮动面板框
日期：2026-12-07
背景：zed ——「如果把搜索单独做个背景就不要这个框了，直接整个瀑布流页面」。
决定：牌堆淡出后背景已干净，浮动圆角玻璃框多余。结果从 overlay 顶部的小面板
改为铺满整页的 ScrollView（`frame(maxWidth/maxHeight: .infinity, alignment: .top)`），
去掉圆角/玻璃/边框/阴影/`maxHeight: 360`；过渡从 `.move(edge: .top)` 改 `.opacity`。
列表左右 padding 16pt 让时长不贴边。底部播放条由 safeAreaInset 占位，不遮列表。
后果：搜索态视觉与普通列表页一致，不再有浮层感；D-030 的面板玻璃/缩进已被本条取代。

## D-032 播放条高度对齐 iOS 搜索框 44pt
日期：2026-12-07
背景：zed 发 iOS 设置页搜索框截图，要求「底栏的高度参考这张图」。
实测参考图搜索框宽约 1110px、高约 145px（宽高比 ≈7.7:1），
按 iOS 标准搜索栏换算即 44pt。
决定：PlayerBar 非嵌入模式 `.padding(.vertical, 7 → 4)`，
条高 36（封面）+ 4×2 = **44pt**；圆角 22 配 44 高形成完美胶囊，与搜索框同形态。
嵌入模式（标签栏内）不受影响，仍为 0。
后果：底部 safeAreaInset 占位随之减少 6pt，主页信息区略下移。

## D-033 播放条对齐 iOS 搜索框的高度（offset 24 → 3pt）
日期：2026-12-07
背景：zed 发左右对比图（左 iOS 设置页、右 App），在左图"面容 ID 与密码"行
写了"这里"并画紫色线，明确「把右边的 bar 对齐左边的」。
之前为了贴合 home indicator 把 offset 从 3 一味下调到 24/32，
32pt 时播放条压住小白条被否，回退 24 后仍比参照的搜索框低一截。
决定：重新对照标注图测量 —— 左图搜索框中心距屏底约 53pt，
右图播放条 offset=24 时中心距底约 32pt，低了约 21pt；
offset 回到 **3pt** 后中心距底约 53pt，两者胶囊中心齐平。
真机截图 + 并排对比确认：播放条与搜索框同一水平线，且不再压 home indicator
（播放条底到小白条约 24px / 8pt）。
后果：D-029/030 的 24pt 被本条取代。教训：zed 说的"贴合小白条"是**不重叠前提下的
参照对齐**，不是无限下移；以他给的对比图标注为准，不要按数字外推。

## D-034 播放条高度对齐右侧红心钮（44 → 50pt）
日期：2026-12-07
背景：zed 在同一张对比图上继续标注「播放条的高度也对齐右边的按钮」。
标注图右半边除播放条外唯一的圆钮是右侧红心收藏钮，代码里是 50×50pt；
D-032 把播放条压到 44pt（对齐 iOS 搜索框），比红心钮矮 6pt，上下各差 3pt。
决定：非嵌入模式 `.padding(.vertical, 4 → 7)`，条高 36+7×2 = **50pt**；
胶囊圆角 22 → 25（50 高的一半，保持完美胶囊）。
`dock` 是 HStack 默认居中对齐，两者等高后垂直中心自动齐平，无需额外 frame。
嵌入模式（Dock 里）不受影响，仍为 0 padding。
后果：D-032 的 44pt 被本条取代。澄清：D-033 定的 offset=3pt 只管**垂直位置**
（播放条中心对齐左图搜索框），D-034 管**自身高度**（对齐右侧红心钮），两条不冲突。
真机截图确认播放条与红心钮顶底齐平，且未压到 home indicator。

## D-035 Duo 适配暂缓，API 路径已查清（0.6.0 不含）
日期：2026-12-08
背景：zed 要求给 Duo 做专门适配 —— 头像 / 搜索 / 爱心按 Apple 标准放进右侧状态栏，
内屏做横屏适配，并让竖向封面流随铰链展开角度连续变成横向。
本轮先做发布，适配暂缓（zed 指示："先不要适配 duo 了，直接上传"）。
调研结论（已被临时探针 DuoProbe 验证，探针已随提交回退删除）：
- 铰链状态有两条取法：SwiftUI 的 `.onHingeChange { old, new in }`，
  回调里 `DeviceHingeContext.hinge?.angle`（`SwiftUI.Angle`）+ `.status`
  （closed / partiallyOpen / fullyOpen），可用度 iOS 27.1+；
  UIKit 的 `UIHingeInteraction`（挂到 UIView 上）回调里给 `UIHinge.angle`（弧度）与
  `UIHinge.status`，同样 iOS 27.1+。项目部署目标 26.1，需 `#available` 包裹。
- Duo 模拟器（iOS 27.1 runtime，设备名 "iPhone Duo"）可用于验证；
  `simctl install/launch` 在当前沙箱下会被 SIGKILL 打断，真机验证走
  `xcrun devicectl` 那条路（见 tools/install_manual.sh）。
- 封面流轴向连续变形的技术路线：牌堆当前沿世界 Y 轴排布、每张绕 X 轴倾斜，
  要变成横向，最省事的是对整摞牌施加绕 Z 轴的 R_z(θ) 旋转（θ 由铰链角度驱动），
  卡片自身姿态仍用 R_x(tilt) —— 合成 R_z(θ)·R_x(tilt) 后，
  堆叠方向随 θ 从纵向连续转到横向，倾角轴也跟着从 X 转到 Y。
  需要另算一条"横向条带"解算表（当前 stripUp/stripDown 是按纵向投影反解的）。
决定：0.6.0 只做发布，Duo 适配单独立项；上述结论写进本 ADR 以免下次重新查。
后果：Duo 适配相关代码未进入 0.6.0；`YEMusicPlusApp.swift` 保持 `RootView()` 入口。

## D-036 封面流调参面板（仅 Debug）：把姿态试出来再固化
日期：2026-12-09
背景：zed 要重做「左滑出歌词」，构图的落点靠嘴说不清 —— 整摞牌该绕哪个轴倒、
倒多少度、让出多宽，只能边看边调。要求做一个 App 内可实时拖参数、能看到数值的工具，
调好后截图把数值发回来。
决定：新增 `Support/DeckTuning.swift` + `Views/Components/DeckTuningPanel.swift`。
- 九个参数：绕 X / Y / Z 轴（度）、间距倍率、相机距离倍率、卡片缩放、
  水平 / 垂直平移（屏幕点）、单卡倾角倍率。
- 全部作用于 `DeckSceneModel.apply` 的**整摞牌根节点**：绕世界原点（正中那张的中心）
  旋转 + 平移；间距乘在 `travel` 上（正中那张不动）；距离只挪相机。
- 值落 `UserDefaults`（`deckTune.*`），重启不丢；面板每行右侧用等宽字体显示当前值，
  收起后另有屏幕顶部「数值贴片」，所以**截图即数据**。
- 「复制参数」导出备注 + JSON，直接贴回来就能复现。
- 入口（Debug）：首页右上角滑杆按钮 / 设置 → 调试 / 启动参数 `-deckTuning 1`。
  面板打开时 `baseTuning = 面板值`，否则用 `identity` —— 保证发布路径不带调试姿态。
后果：发布包不含该入口（`#if DEBUG`）。真机上的实际数值由 zed 调出并已固化为
`DeckTuningValues.lyricsDocked`（见 D-037）。

## D-037 左滑歌词回归：牌堆侧倒让出右侧 3/4
日期：2026-12-09
背景：zed 要求把左滑歌词加回来，构图是「整摞封面绕 y 轴往右倾斜到屏幕左侧，
歌词从屏幕右边滑入」，并把 cover flow 的可滑区缩到左边 1/4、右边 3/4 留给歌词，
全局右滑恢复。姿态沿用 D-036 在真机上调出的数值：
`X +0.17°  Y +78.62°  Z 0°  间距 1.41  距离 1.01  缩放 1.00  偏移 -154.48,-8.05  倾角 0.98`
（已固化为 `DeckTuningValues.lyricsDocked`）。
决定：
1. **姿态插值必须走 Animatable**：`AnimatedDeck.animatableData` 改成
   `AnimatablePair(progress, blend)`。只当普通参数传的话，RealityKit 的 update 闭包
   在动画期间只收到一次终值 —— 和 0.5.0 翻页动画踩的是同一个坑。
2. **非线性曲线**用 `spring(response: 0.62, dampingFraction: 0.82)`：有加速段、
   末端轻微过冲；`easeInOut` 是匀速收敛，掀开一叠唱片没有重量。
3. **手势分区**：
   - 左滑进入：整屏可起手，判定 `|dx| > 26` 且 `|dx| > |dy| × 1.5`，不与上下翻牌抢；
   - 歌词态下牌堆拖动按**起手位置**限制在左 1/4：起点超过 1/4 直接判给歌词滚动，
     整笔跳过（松手也不补吸附），避免牌堆和歌词滚动互相拽；
   - 右滑退出：牌堆区和歌词区都能触发。歌词面板盖在舞台上，触摸先落到它的
     ScrollView，所以那一层要**单独再挂一次**右滑。
4. 歌词层在牌堆态不挂载 —— 否则播放进度每刷新一次都要养一个 ScrollView。
5. 信息区（歌名 / 艺人 / 计数）随 `blend` 淡出；正中封面的点击区同步左移到
   左 1/4 的中心，否则「点封面播放」会点在空白处。
后果：**正常模式下翻牌仍是整屏可拖**，只有歌词态才缩到左 1/4。
「可滑区限制在左 1/4」按「歌词态分区」实现 —— 把正常模式也限死在左边缘会反直觉
（封面明明在屏幕中央，却只能在最左边拖动）。此处理若与 zed 本意不符，改
`deckDrag` 里的那一个 `if` 即可。
