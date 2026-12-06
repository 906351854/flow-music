# DEVELOPMENT · 封面浏览 3D 化重构

对应需求：见 `REQUIREMENTS.md` REQ-101 ~ REQ-104。

## 里程碑

| 里程碑 | 完成标志 | 状态 |
|---|---|---|
| **M1 主题色** | 任意封面能取出稳定的 `primary/secondary/rim/glow`，单色封面不崩，缓存命中同步返回 | ✅ |
| **M2 专辑盒** | 9 张牌全部换成 3D 盒，倾角变化时侧面可见性正确，**浏览/播放/歌词/按压行为零回退** | ✅ |
| **M3 流光** | 首页背景换成动态弥散流光，颜色随主题色平滑过渡，无 `.blur()` | ✅ |
| **M4 律动** | 播放时流光随能量/低频律动；暂停/无 tap 时自动静止 | ✅（后台停分析待补） |
| **M5 验收** | 真机 120Hz 帧率达标（实测），全部功能用例通过 | ⏳ 待真机 |

## 任务拆分

### T-001 主题色提取（对应 REQ-101）· M1 ✅
内容：`Support/ArtworkPalette.swift`。24×24 降采样 → k-means(k=3) → 派生 `rim`（侧面用）与 `glow`（流光用）。按 URL 缓存，并发请求合并。
实现中修掉的问题：
- 降采样返回**字节**（`side*side*4`），守卫写成 `== side*side` 恒不成立 → 每张封面静默走 `fallback`，盒子四周永远是同一个兜底色。
- vImage `InitWithCGImage` 遇到非常规位图直接失败 → 加 CoreGraphics 重绘兜底。
- `rim` 亮度下限从 0.30 提到 0.38，否则深色封面的侧脊和深色背景融在一起。

### T-002 3D 专辑盒（对应 REQ-101）· M2 ✅
内容：`Views/Components/AlbumDeck3D.swift`（RealityKit 真 3D）+ `Views/Components/DeckPose.swift`（2D/3D 共用的姿态数学）。
原计划的 `rotation3DEffect` 拼面方案（`AlbumBox.swift`）已废弃删除，理由见 D-007。
实现中修掉的问题：
- `makeBox` 里把 `url` 初始化成 `track.coverURL`，导致「地址变了才取图」的判断永不成立，封面纹理永远不加载（全黑）。改为 `url: nil`。
- tone map 默认开启会把封面压暗（白 255→213），必须 `UnlitMaterial(applyPostProcessToneMap: false)` + `baseColor = .texture(...)`。
- 深度排布用固定系数的二次式必然发散（越深 → 透视补偿放大实体 → 占位又变大），改为逐张不动点迭代。
- **未做**：随倾角移动的高光条、底部投影。

### T-003 动态弥散流光（对应 REQ-102）· M3 ✅
内容：`Support/FlowAurora.swift` + `Support/FlowAurora.metal`。三团高斯光斑 + 两次正弦域扭曲，颜色/时间/音频量全部由 Swift 侧按帧传入；`AuroraMixer` 负责主题色逐帧插值。
原计划的 `MeshGradient` 已换掉（做不出亮度脉冲），理由见 D-008。
实现中修掉的问题：
- 光斑半径 0.36 时三团互相盖满整屏，糊成均匀渐变、看不出流动 → 收到 0.27。
- `.metal` 文件需要 Metal Toolchain 组件，重装 Xcode 后不带：`xcodebuild -downloadComponent MetalToolchain`（约 840MB）。

### T-004 音频分析与律动（对应 REQ-103）· M4 ✅
内容：`Support/AudioReactor.swift`；`PlayerService` 装载 item **之前** `await AudioReactor.shared.attach(to: item)`。
原计划的「1024 点 FFT + 30Hz 定时器 + `@Published`」已换掉（见 D-009、D-010），改为 RMS + 一阶低通，界面按帧读取。
实现中修掉的问题：
- 不带 track 的 `AVMutableAudioMixInputParameters()` 会被 AVPlayer 忽略，tap 的 `prepare` 一次都不来 → 必须先 `await asset.loadTracks(withMediaType: .audio)` 再绑定。
- 采样数必须用回调给的 `numberFrames`，用 `mDataByteSize` 反推会把上一包的残留算进来。
- 归一化系数按实测标定（`rms/0.45`、`low/0.26`），第一版除数太小导致整段饱和、节拍检测失效（见 D-011）。
- **未做**：退到后台后停止分析。

### T-005 律动接入流光（对应 REQ-103）· M4 ✅
内容：`FlowAurora` 每帧调 `AudioReactor.shared.snapshot()`，`level` → 亮度增益、`bass`/`beat` → 光斑半径、`beat` → 顶部提亮。

### T-006 性能与降级（对应 REQ-104）· M5 ⏳
内容：真机测 120Hz 帧率（封面开合 + 快速拖动 + 播放中）；按 ARCHITECTURE.md 的降级阶梯调整档位；结果写入 `TESTING.md`。
依赖：真机（iPhone Air，无线调试）。

### T-007 功能回归（对应 REQ-104）· M5 ⏳
内容：逐条跑 `TESTING.md` 用例：播放/暂停/切歌/拖动吸附/长按快翻/点击封面播放/歌词展开/搜索/红心/切来源/登录态。

## 本轮不做（明确排除）

| 不做 | 原因 |
|---|---|
| 改用 `AVAudioEngine` 重写播放管线 | 与「不破坏现有播放」直接冲突 |
| `MTKView` 自建渲染通道 | 与 SwiftUI 双刷新机制并存有撕裂风险（`colorEffect` 已足够） |
| 专辑盒的真实感贴图（纸纹、塑料反光） | 本轮目标是几何厚度 + 主题色，贴图属过度设计 |
| 歌词页/搜索页的流光化 | 用户只要求封面浏览界面；`AppBackground` 保持原样 |
| 盒子在 `NowPlayingView` 的复用 | 正在播放页是点击切歌词的另一套交互，本轮不动 |

## 风险与待验证假设

| 假设 | 验证方式 | 结果 |
|---|---|---|
| `MTAudioProcessingTap` 能在当前 `AVPlayerItem(url:)` 管线拿到 PCM | 打日志确认 buffer 回调 | ✅ 成立（每包 4474 帧 @44.1kHz，约 10 包/秒） |
| RealityKit 材质能保住封面的原始颜色 | 截图取像素比对 | ✅ 成立（关 tone map 后像素级精确） |
| 9 个 3D 盒 + 全屏着色器在 120Hz 下守得住 | 真机 Instruments 实测 | ⏳ **未验证**，超出预算就按降级阶梯降档 |
| k-means 在 24×24 上稳定收敛 | 3 张真实封面验证 | ✅ 成立（蓝/紫/红三张都取到各自主色） |

## 待办区（范围外发现的问题，滚动追加）

- 后台停止音频分析（REQ-103 验收项）。
- `prefers-reduced-motion` 时流光停止流动。
- 专辑盒的高光条与投影（REQ-101 验收项），等帧率有富余再补。
