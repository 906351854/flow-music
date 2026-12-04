import Foundation

/// 取流总入口。
///
/// 曲库、歌词、封面、登录都还是官方接口 —— 这一层只决定
/// 「播放地址从哪儿拿」。默认策略是**官方优先、脚本兜底**：
/// 官方明文接口对免费曲直接给完整 320k，又快又不依赖任何第三方；
/// 只有它只回 30 秒试听（VIP 曲）时才去动脚本。
///
/// 这样脚本整体挂掉时，受损范围只有 VIP 曲 —— 免费曲、启动、
/// 搜索、歌词、播放主流程都不受影响。
final class PlaybackSourceResolver {

    static let shared = PlaybackSourceResolver()

    private var playback: AppConfig.Playback? { AppConfig.shared.playback }

    private let lock = NSLock()

    /// 近期脚本取流失败的「曲目 + 档位」。降级链里 `exhigh` / `higher`
    /// 映射到同一个 320k，不去重会针对同一首歌反复调用脚本，
    /// 白白吃掉它自带的限流额度（有的明写「2 秒内最多 4 次」）。
    private var luoxueMisses: [String: Date] = [:]
    private let missTTL: TimeInterval = 90

    // MARK: - 对外描述

    var allowsLuoxue: Bool { playback?.allowsLuoxue ?? false }
    var isLuoxueOnly: Bool { playback?.isLuoxueOnly ?? false }
    var usesOfficial: Bool { playback?.usesOfficial ?? true }

    /// 设置页显示的当前取流方案。
    var engineName: String {
        guard let playback else { return "官方接口" }
        if playback.isLuoxueOnly { return "仅落雪音源" }
        if !playback.allowsLuoxue { return "仅官方接口" }
        return "官方优先 · 脚本兜底"
    }

    /// 我们的音质档位 → 落雪脚本的音质标识。
    /// 降级链里 `exhigh` / `higher` 都落在这一个值上，所以调用方要按它去重。
    func mappedQuality(for level: String) -> String {
        playback?.luoxue?.qualityMap[level] ?? "320k"
    }

    // MARK: - 取流

    func streamURL(for track: Track, level: String) async throws -> SongURLData? {
        // 只用脚本：没有官方结果可退，脚本失败时按配置决定要不要回头试官方。
        guard usesOfficial else {
            return try await luoxueStreamURL(for: track, level: level, mayFallBackToOfficial: true)
        }

        var official: SongURLData?
        var officialError: Error?
        do {
            official = try await MusicAPI.songURL(id: track.id, level: level)
        } catch {
            officialError = error
        }

        if let official, official.isPlayable {
            return official
        }

        // 官方只给试听、或干脆没给地址。不允许脚本时，把官方结果如实返回：
        // 试听会由 PlayerService 标成「仅提供试听片段」，不会假装是完整曲。
        guard allowsLuoxue, !isLuoxueMiss(track: track, level: level) else {
            if let official { return official }
            throw officialError ?? MusicAPIError.business(code: -110, message: nil)
        }

        do {
            // 官方刚试过，这里不必再回官方。
            return try await luoxueStreamURL(for: track, level: level, mayFallBackToOfficial: false)
        } catch {
            let sourceError = error
            noteLuoxueMiss(track: track, level: level)
            NSLog("[playback] 脚本取流失败（\(sourceError.localizedDescription)）")
            // 脚本不行就退回官方那份试听 —— 30 秒总比整首放不了好，
            // 而且上层会明确提示。官方什么都没有才把脚本的错报出去。
            if let official { return official }
            throw officialError ?? sourceError
        }
    }

    /// 脚本取流。`mayFallBackToOfficial` 只在「没先走官方」时打开，
    /// 避免同一次取流把官方接口打两遍。
    private func luoxueStreamURL(for track: Track,
                                 level: String,
                                 mayFallBackToOfficial: Bool) async throws -> SongURLData {
        do {
            let url = try await LuoxueMusicSource.shared.musicURL(for: track, level: level)
            // 脚本给的是直链，没有官方那套 code/br 字段，但档位要如实标出来，
            // 否则缓存 key 会退化成用户设置值，命中时汇报错档位。
            return SongURLData(id: track.id,
                               url: url,
                               br: nil,
                               size: nil,
                               md5: nil,
                               code: 200,
                               type: nil,
                               level: level,
                               freeTrialInfo: nil)
        } catch {
            let sourceError = error
            guard mayFallBackToOfficial, playback?.fallbackToNetease ?? true else { throw sourceError }

            // 「脚本没初始化 / 超时」这类错是用户能动手解决的，比官方那边的 -460 有用，
            // 所以官方也不成时仍然把脚本的错报出去。
            NSLog("[playback] 脚本取流失败（\(sourceError.localizedDescription)），回退官方接口")
            if let official = try? await MusicAPI.songURL(id: track.id, level: level),
               official.isPlayable {
                return official
            }
            throw sourceError
        }
    }

    // MARK: - 失败记忆

    private func missKey(track: Track, level: String) -> String {
        "\(track.id)-\(mappedQuality(for: level))"
    }

    private func isLuoxueMiss(track: Track, level: String) -> Bool {
        let key = missKey(track: track, level: level)
        lock.lock(); defer { lock.unlock() }
        guard let at = luoxueMisses[key] else { return false }
        if Date().timeIntervalSince(at) > missTTL {
            luoxueMisses.removeValue(forKey: key)
            return false
        }
        return true
    }

    private func noteLuoxueMiss(track: Track, level: String) {
        let key = missKey(track: track, level: level)
        lock.lock(); defer { lock.unlock() }
        // 顺手清掉过期的，表不会无限涨。
        let cutoff = Date().addingTimeInterval(-missTTL)
        luoxueMisses = luoxueMisses.filter { $0.value > cutoff }
        luoxueMisses[key] = Date()
    }
}

private extension SongURLData {
    /// 有地址且不是试听片段，才算「官方真的给了完整音频」。
    var isPlayable: Bool {
        guard let url, !url.isEmpty else { return false }
        return !isTrialOnly
    }
}
