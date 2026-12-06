# agent/RULES.md

**每次开工前必读。** 本文件是 YEMusicPlus 项目的技术约束与禁止事项。

## 本项目的硬约束

1. **不能破坏播放。** 音频分析 tap 只读不改音频缓冲区；不改 `audioTimePitchAlgorithm`、不改播放速率、不改缓存与 seek 逻辑。分析逻辑任何失败都必须静默降级为「不律动」。
2. **帧预算 8.3ms（120Hz）。** 任何新增的全屏效果都不得使用 `.blur()` —— `AmbientFog` 的 `blur(64)` 已是实测的主要开销，流光必须走 `MeshGradient` 这类 GPU 路径。
3. **颜色单一来源。** 专辑盒的 `rim` 与流光的 `glow` 必须来自同一个 `ArtworkPalette` 实例。禁止两处各自计算颜色。
4. **牌堆只渲染 9 张。** 这是大歌单不卡的第一道闸，不得放宽。
5. **不新增 `GeometryReader`。** 本项目已因几何回量吃过布局反馈环的亏（正在播放页封面缩放卡死）。新增视图一律用固定 frame + 变换。
6. **窄屏不溢出。** grid 列一律写 `minmax(0, 1fr)`，不能写 `1fr`（`1fr` 的最小尺寸是 `auto`，内容一宽就把容器顶破 —— 官网重构时踩过）。
7. **封面图只下一次。** 主题色提取必须复用 `ArtworkStore` 的 600px 缓存图，不得自己发请求。

## 代码风格

- 注释用中文，说明**为什么**这么写（尤其是被否掉的方案与踩过的坑），不写「这是什么」的废话注释。
- 新增文件放 `Support/`（纯逻辑/数据）或 `Views/Components/`（视图组件）。
- 工程用 `PBXFileSystemSynchronizedRootGroup`，**新增 `.swift` 文件不需要改 `project.pbxproj`**。
- Swift 版本 5.0，部署目标 iOS 26.1。

## 禁止事项

- ❌ 不改 `Core/MusicSource/` 下的落雪脚本逻辑（音源链路本轮不动）
- ❌ 不改 `Core/RequestCrypto.swift`、`Core/MusicClient.swift` 的请求与加密逻辑
- ❌ 不动 `AppBackground` 本身（其他页面共用），只在首页替换成 `FlowAurora`
- ❌ 不动 `NowPlayingView`（正在播放页是另一套交互）
- ❌ 不删除 `docs/*.jpg` 旧截图（页面已不引用，但不在本轮清理）
- ❌ 不提交 `screenshots/`（含账号昵称头像，已 gitignore）

## 验证方式

```bash
# 1. 编译（模拟器，验证语法与资源）
cd ~/YEMusicPlus && xcodebuild -project YEMusicPlus.xcodeproj -scheme YEMusicPlus \
  -configuration Debug -destination 'generic/platform=iOS Simulator' \
  -derivedDataPath build_sim build 2>&1 | grep -E "error:|warning:|BUILD "

# 2. 真机安装（绕过 xcodebuild 的 No Accounts 问题）
./tools/install_manual.sh

# 3. 控制台启动看日志（确认不闪退、HDR 正常）
xcrun devicectl device process launch --console --terminate-existing \
  --device 00008150-00144DCA2244401C com.zed.yemusicplus

# 4. 模拟器截图（验证观感）
xcrun simctl boot 2009DFBE-AE8E-4576-83B2-A7251C34177B
xcrun simctl install <D> build_sim/Build/Products/Debug-iphonesimulator/FlowMusic.app
xcrun simctl launch <D> com.zed.yemusicplus
xcrun simctl io <D> screenshot /tmp/shot.png
```

**注意**：`install_manual.sh` 依赖本机 `~/Library/Developer/Xcode/UserData/Provisioning Profiles/` 里的 profile（7 天过期）。过期时需在 Xcode GUI 按一次 ⌘R 换新 profile。

**网络**：WorkBuddy 沙箱代理偶发 502，此时直连是通的：
```bash
env -u HTTP_PROXY -u HTTPS_PROXY -u http_proxy -u https_proxy git push origin main
```
