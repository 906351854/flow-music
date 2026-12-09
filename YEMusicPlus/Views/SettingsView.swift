import SwiftUI

/// 设置页。从资料库右上角的齿轮进入。
///
/// 只放三类东西：缓存（这次新增）、播放（音质）、关于。
/// 风格和资料库一致 —— 雾底 + 玻璃卡片，不再引入新的视觉语言。
struct SettingsView: View {

    @EnvironmentObject private var player: PlayerService
    @ObservedObject private var cache = AudioCacheStore.shared
    /// 封面流调参（仅调试构建可见）。
    @ObservedObject private var tuning = DeckTuning.shared

    @AppStorage(AudioCacheStore.Key.enabled) private var cacheEnabled = true
    @AppStorage(AudioCacheStore.Key.capMB) private var capMB = 512
    /// 歌词排版对齐，和 AppleMusicLyricsView 共享同一个 key。
    @AppStorage("lyrics.alignment") private var lyricsAlignment = LyricsAlignment.leading.rawValue

    @State private var confirmClear = false

    @State private var sourceStatus = ""
    @State private var sourceError: String?
    @State private var reloadingSource = false

    private let capOptions = [256, 512, 1024, 2048]

    var body: some View {
        ZStack {
            AppBackground()

            ScrollView {
                VStack(spacing: 16) {
                    cacheCard
                    playbackCard
                    lyricsCard
                    sourceCard
                    #if DEBUG
                    tuningCard
                    #endif
                    aboutCard
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 28)
            }
            .softTopEdge()
        }
        .navigationTitle("设置")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("清空缓存", isPresented: $confirmClear, titleVisibility: .visible) {
            Button("清空", role: .destructive) { cache.clear() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("已缓存的 \(cache.fileCount) 首歌会被删除，下次播放需要重新下载。")
        }
        .onChange(of: capMB) { _, _ in cache.enforceLimit() }
        .onAppear { cache.enforceLimit() }
    }

    // MARK: - 缓存

    private var cacheCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            SectionHeader(title: "缓存", subtitle: "听过的歌存本机")

            Toggle(isOn: $cacheEnabled) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("缓存播放过的歌曲")
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(.white)
                    Text("下次播放直接读本地，省流量，也少打扰服务端")
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .tint(Theme.accent)

            if cacheEnabled {
                Divider().overlay(Theme.hairline)

                HStack {
                    Text("容量上限")
                        .font(.system(size: 13))
                        .foregroundStyle(.white.opacity(0.85))
                    Spacer(minLength: 12)
                    Picker("容量上限", selection: $capMB) {
                        ForEach(capOptions, id: \.self) { size in
                            Text("\(size) MB").tag(size)
                        }
                    }
                    .pickerStyle(.menu)
                    .tint(Theme.accent)
                }

                VStack(alignment: .leading, spacing: 7) {
                    HStack(alignment: .firstTextBaseline) {
                        Text("已用 \(byteText(cache.usedBytes))")
                            .font(.system(size: 12, design: .rounded))
                            .foregroundStyle(.white.opacity(0.78))
                        Spacer(minLength: 8)
                        Text("\(cache.fileCount) 首 · 上限 \(capMB) MB")
                            .font(.system(size: 11))
                            .foregroundStyle(Theme.tertiaryText)
                    }

                    usageBar
                }

                Button {
                    confirmClear = true
                } label: {
                    Text("清空缓存")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(cache.fileCount > 0
                                         ? Color(red: 0.98, green: 0.45, blue: 0.45)
                                         : Theme.tertiaryText)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 11)
                        .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(cache.fileCount == 0)
                .background(.white.opacity(0.06),
                            in: RoundedRectangle(cornerRadius: 14, style: .continuous))

                Text("关闭后不再缓存新歌，已缓存的仍可播放。缓存放在系统「可清理」空间里，存储吃紧时可能被系统回收；清除 App 数据也会一并清掉。")
                    .font(.system(size: 10.5))
                    .foregroundStyle(Theme.tertiaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(16)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
    }

    private var usageBar: some View {
        GeometryReader { geo in
            let ratio = cache.capBytes > 0
                ? min(Double(cache.usedBytes) / Double(cache.capBytes), 1)
                : 0
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(.white.opacity(0.10))
                Capsule()
                    .fill(Theme.accent)
                    .frame(width: max(4, geo.size.width * ratio))
                    .animation(.easeOut(duration: 0.35), value: cache.usedBytes)
            }
        }
        .frame(height: 5)
    }

    // MARK: - 播放

    private var playbackCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionHeader(title: "播放")

            ForEach(AppConfig.shared.quality.levels) { level in
                Button {
                    player.qualityLevel = level.id
                } label: {
                    HStack {
                        Text(level.name)
                            .font(.system(size: 13.5))
                            .foregroundStyle(.white.opacity(0.9))
                        Spacer(minLength: 12)
                        if player.qualityLevel == level.id {
                            Image(systemName: "checkmark")
                                .font(.system(size: 12, weight: .bold))
                                .foregroundStyle(Theme.accent)
                        }
                    }
                    .padding(.vertical, 7)
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
            }

            Text("没有对应音源时自动往下降档，不会直接报错。")
                .font(.system(size: 10.5))
                .foregroundStyle(Theme.tertiaryText)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
    }

    // MARK: - 歌词

    private var lyricsCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeader(title: "歌词", subtitle: "左滑出的歌词页排版")

            HStack {
                Text("对齐方式")
                    .font(.system(size: 13))
                    .foregroundStyle(.white.opacity(0.85))
                Spacer(minLength: 12)
                Picker("歌词对齐", selection: $lyricsAlignment) {
                    Text("左对齐").tag(LyricsAlignment.leading.rawValue)
                    Text("居中").tag(LyricsAlignment.center.rawValue)
                }
                .pickerStyle(.menu)
                .tint(Theme.accent)
            }

            Text("当前行放大、逐字扫亮的锚点会跟随对齐方式一起变。")
                .font(.system(size: 10.5))
                .foregroundStyle(Theme.tertiaryText)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
    }

    // MARK: - 音源

    private var sourceCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionHeader(title: "音源", subtitle: "播放地址从哪儿取")

            infoRow("取流方案", PlaybackSourceResolver.shared.engineName)
            if PlaybackSourceResolver.shared.allowsLuoxue {
                infoRow("当前脚本", sourceStatus.isEmpty ? "未加载" : sourceStatus)
                infoRow("已知失效", LuoxueMusicSource.shared.deadDescription)
            }

            if let sourceError {
                Text(sourceError)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.orange.opacity(0.9))
                    .fixedSize(horizontal: false, vertical: true)
            }

            Button {
                guard !reloadingSource else { return }
                reloadingSource = true
                Task {
                    do {
                        _ = try await LuoxueMusicSource.shared.reload()
                        sourceStatus = LuoxueMusicSource.shared.activeDescription
                        sourceError = nil
                    } catch {
                        sourceError = error.localizedDescription
                    }
                    reloadingSource = false
                }
            } label: {
                HStack(spacing: 6) {
                    if reloadingSource {
                        ProgressView().controlSize(.mini).tint(Theme.accent)
                    }
                    Text(reloadingSource ? "正在加载…" : "重新加载音源")
                        .font(.system(size: 12, weight: .medium))
                }
                .foregroundStyle(Theme.accent)
                .padding(.vertical, 5)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .disabled(reloadingSource)

            Text("默认「官方优先」：免费曲直接走官方接口，只有官方只给 30 秒试听（会员曲）时才动用脚本。脚本接口随时会失效，取流失败一次就会被停用 24 小时，不会重复拖慢播放；想让它们立刻重试，点上面的「重新加载音源」。换源只要往脚本目录里丢一个 .js。")
                .font(.system(size: 10.5))
                .foregroundStyle(Theme.tertiaryText)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .task {
            guard PlaybackSourceResolver.shared.allowsLuoxue else { return }
            do {
                _ = try await LuoxueMusicSource.shared.ensureLoaded()
                sourceStatus = LuoxueMusicSource.shared.activeDescription
                sourceError = nil
            } catch {
                sourceError = error.localizedDescription
            }
        }
    }

    #if DEBUG
    // MARK: - 调试

    /// 封面流调参开关。只在调试构建里出现 —— 发布包不编译这一段。
    private var tuningCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeader(title: "调试", subtitle: "封面流实时调参")

            Toggle(isOn: Binding(
                get: { tuning.buttonVisible },
                set: { tuning.setButtonVisible($0) }
            )) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("显示调参按钮")
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(.white)
                    Text("打开后首页右上角出现一个滑杆按钮，点它展开调参面板。默认关闭，平时不占位置。")
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .tint(Theme.accent)

            // 状态直读 `DeckTuning`：按钮到底放没放出来，这一行就能看出来。
            Text(tuning.buttonVisible ? "当前：按钮已显示" : "当前：按钮已隐藏")
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .foregroundStyle(tuning.buttonVisible ? Theme.accent : Theme.tertiaryText)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
    }
    #endif

    // MARK: - 关于

    private var aboutCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionHeader(title: "关于")

            infoRow("版本", AppVersion.display)
            infoRow("音质", player.qualityLabel)

            Link(destination: URL(string: "https://github.com/906351854/flow-music")!) {
                HStack {
                    Text("项目主页")
                        .font(.system(size: 12))
                        .foregroundStyle(Theme.secondaryText)
                    Spacer(minLength: 12)
                    Text("GitHub")
                        .font(.system(size: 12))
                        .foregroundStyle(Theme.accent)
                    Image(systemName: "arrow.up.right")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(Theme.accent.opacity(0.8))
                }
            }
            .buttonStyle(.plain)

            Text("非官方客户端，仅在本机使用。音乐版权归各权利人所有。")
                .font(.system(size: 10.5))
                .foregroundStyle(Theme.tertiaryText)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 2)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
    }

    private func infoRow(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label)
                .font(.system(size: 12))
                .foregroundStyle(Theme.secondaryText)
            Spacer(minLength: 12)
            Text(value)
                .font(.system(size: 12, design: .rounded))
                .foregroundStyle(.white.opacity(0.78))
                .lineLimit(1)
        }
    }

    private func byteText(_ bytes: Int) -> String {
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useMB, .useKB]
        formatter.countStyle = .file
        return formatter.string(fromByteCount: Int64(bytes))
    }
}
