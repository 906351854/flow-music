import Foundation

/// 落雪音源的对外门面：负责「找脚本 → 跑起来 → 取一条能播的地址」。
///
/// 设计上有意做成「按顺序试」：音源失效太频繁，把候选脚本排成一个列表，
/// 第一个能初始化的就启用，用户不用关心是哪一个在工作。
final class LuoxueMusicSource {

    static let shared = LuoxueMusicSource()

    private let runtime = LuoxueRuntime()
    private let store = LuoxueScriptStore.shared
    private let lock = NSLock()

    private var info: LuoxueScriptInfo?
    private var loading: Task<LuoxueScriptInfo, Error>?
    private(set) var lastError: String?

    private var config: AppConfig.Playback.Luoxue? {
        AppConfig.shared.playback?.luoxue
    }

    /// 当前生效的脚本名与它支持的源，设置页要显示。
    var activeDescription: String {
        lock.lock(); defer { lock.unlock() }
        guard let info else { return "未加载" }
        let sources = info.sources.keys.sorted().joined(separator: "/")
        return "\(info.scriptName) · \(sources)"
    }

    // MARK: - 加载

    func ensureLoaded() async throws -> LuoxueScriptInfo {
        lock.lock()
        if let info {
            lock.unlock()
            return info
        }
        if let loading {
            lock.unlock()
            return try await loading.value
        }
        let task = Task<LuoxueScriptInfo, Error> { try await self.performLoad() }
        loading = task
        lock.unlock()

        do {
            let result = try await task.value
            lock.lock()
            info = result
            loading = nil
            lastError = nil
            lock.unlock()
            return result
        } catch {
            lock.lock()
            loading = nil
            lastError = error.localizedDescription
            lock.unlock()
            throw error
        }
    }

    /// 强制换脚本重来（设置页「重新加载音源」用）。
    /// 同时也清掉失效记录 —— 用户点这个就是为了让脚本重新试一次。
    func reload() async throws -> LuoxueScriptInfo {
        lock.lock()
        info = nil
        loading = nil
        lastError = nil
        lock.unlock()
        clearDead()
        return try await ensureLoaded()
    }

    /// 手动指定启用某个已安装脚本。
    func activate(scriptNamed name: String) async throws -> LuoxueScriptInfo {
        store.activeName = name
        return try await reload()
    }

    private func performLoad() async throws -> LuoxueScriptInfo {
        let candidates = await candidateScripts()
        guard !candidates.isEmpty else {
            throw LuoxueError.scriptFailed("没有可用的音源脚本（下载失败或列表为空）")
        }

        var failures: [String] = []
        // 已知失效的排到最后：还能用的时候不去撞它，全员失效时仍然给一次机会。
        let dead = deadSnapshot()
        let ordered = candidates.filter { !dead.contains($0.0) } + candidates.filter { dead.contains($0.0) }

        for (name, script) in ordered {
            do {
                let loaded = try await runtime.load(script: script, scriptName: name)
                store.activeName = name
                NSLog("[luoxue] 已启用脚本 \(name)，支持源：\(loaded.sources.keys.sorted())")
                return loaded
            } catch {
                let message = "\(name)：\(error.localizedDescription)"
                failures.append(message)
                NSLog("[luoxue] 加载失败 \(message)")
            }
        }

        throw LuoxueError.scriptFailed("所有音源都不可用\n" + failures.joined(separator: "\n"))
    }

    /// 内置脚本的落盘名。打包时带一份已验证可用的脚本（qingliang），
    /// 这样首次启动、或 GitHub 不可达时也能直接播，不用先等下载。
    private static let bootstrapName = "qingliang"

    /// 本地已装的优先，缺的按配置里的地址下载。
    private func candidateScripts() async -> [(String, String)] {
        var result: [(String, String)] = []
        var seen = Set<String>()

        // 1. 用户当前选中的脚本
        if let active = store.activeName,
           let text = store.script(named: active),
           !text.isEmpty {
            result.append((active, text))
            seen.insert(active)
        }

        // 2. 内置脚本兜底
        seedBundledScriptIfNeeded()
        if !seen.contains(Self.bootstrapName),
           let text = store.script(named: Self.bootstrapName),
           !text.isEmpty {
            result.append((Self.bootstrapName, text))
            seen.insert(Self.bootstrapName)
        }

        // 3. 配置里的候选脚本
        for entry in (config?.scripts ?? []) {
            let name = LuoxueScriptStore.sanitize(entry.name)
            if seen.contains(name) { continue }

            if let text = store.script(named: name), !text.isEmpty {
                result.append((name, text))
                seen.insert(name)
                continue
            }

            do {
                let saved = try await store.download(urlString: entry.url, name: name)
                if let text = store.script(named: saved), !text.isEmpty {
                    result.append((saved, text))
                    seen.insert(saved)
                }
            } catch {
                NSLog("[luoxue] 下载 \(entry.name) 失败：\(error.localizedDescription)")
            }
        }

        return result
    }

    private func seedBundledScriptIfNeeded() {
        // 旧版本把 yuningxi 的副本写成了 bootstrap.js，它的唯一上游接口已停用
        // （410 外部接口已停用），留着只会拖慢失败重试，直接清掉。
        if store.hasScript(named: "bootstrap") {
            store.remove(named: "bootstrap")
        }
        guard !store.hasScript(named: Self.bootstrapName) else { return }
        guard let url = Bundle.main.url(forResource: "luoxue-bootstrap", withExtension: "js"),
              let text = try? String(contentsOf: url, encoding: .utf8),
              text.count > 200 else { return }
        _ = try? store.save(script: text, named: Self.bootstrapName)
        NSLog("[luoxue] 已释放内置脚本到 \(store.directoryPath)")
    }

    // MARK: - 取流

    /// 脚本「加载成功、取流失败」的记录，落盘保留 24 小时。
    ///
    /// 音源接口随时会挂，但脚本本身照样能初始化 —— 光看「加载成功」判断不出可用性。
    /// 只存内存的话每次冷启动都会把已经死掉的脚本再撞一遍（每个 3–5 秒超时），
    /// 一首歌要等十几秒才出声。落盘之后，第二天会自动重试一次。
    private static let deadTTL: TimeInterval = 24 * 3600
    private var deadCache: [String: Date]?

    private var deadFileURL: URL {
        URL(fileURLWithPath: store.directoryPath).appendingPathComponent("dead.json")
    }

    private func loadDeadLocked() -> [String: Date] {
        if let deadCache { return deadCache }
        let map = (try? Data(contentsOf: deadFileURL))
            .flatMap { try? JSONDecoder().decode([String: Date].self, from: $0) } ?? [:]
        deadCache = map
        return map
    }

    private func persistDeadLocked(_ map: [String: Date]) {
        guard let data = try? JSONEncoder().encode(map) else { return }
        try? data.write(to: deadFileURL, options: .atomic)
    }

    /// 当前仍处于失效期的脚本名。过期的顺手清掉，表不会无限涨。
    private func deadSnapshot() -> Set<String> {
        lock.lock(); defer { lock.unlock() }
        let now = Date()
        let map = loadDeadLocked()
        let alive = map.filter { $0.value > now }
        if alive.count != map.count {
            deadCache = alive
            persistDeadLocked(alive)
        }
        return Set(alive.keys)
    }

    private func markDead(_ name: String) {
        lock.lock(); defer { lock.unlock() }
        var map = loadDeadLocked()
        map[name] = Date().addingTimeInterval(Self.deadTTL)
        deadCache = map
        persistDeadLocked(map)
        NSLog("[luoxue] 标记 \(name) 失效，24 小时内不再尝试")
    }

    private func clearDead() {
        lock.lock(); defer { lock.unlock() }
        deadCache = [:]
        try? FileManager.default.removeItem(at: deadFileURL)
    }

    /// 设置页展示用：有多少脚本正处于「已知失效」状态。
    var deadDescription: String {
        let names = deadSnapshot().sorted()
        return names.isEmpty ? "无" : names.joined(separator: "、")
    }

    func musicURL(for track: Track, level: String) async throws -> String {
        let key = config?.sourceKey ?? "wy"
        let wanted = config?.qualityMap[level] ?? "320k"
        let musicInfo = Self.musicInfo(for: track)
        var dead = deadSnapshot()

        // 快路径：当前脚本没失败过，直接用。
        lock.lock()
        let current = info
        lock.unlock()

        if let current, !dead.contains(current.scriptName),
           let qualities = current.sources[key] {
            let quality = Self.pickQuality(wanted: wanted, available: qualities)
            do {
                return try await runtime.musicURL(source: key, quality: quality, musicInfo: musicInfo)
            } catch {
                NSLog("[luoxue] \(current.scriptName) 取流失败：\(error.localizedDescription)")
                markDead(current.scriptName)
                dead.insert(current.scriptName)
                lock.lock(); lastError = error.localizedDescription; lock.unlock()
            }
        }

        // 换下一个脚本。只动本地已有的 —— 失败路径上再去下载只会更慢。
        var failures: [String] = []
        for (name, script) in localScripts() where !dead.contains(name) {
            do {
                let loaded = try await runtime.load(script: script, scriptName: name)
                guard let qualities = loaded.sources[key] else { continue }
                let quality = Self.pickQuality(wanted: wanted, available: qualities)
                let url = try await runtime.musicURL(source: key, quality: quality, musicInfo: musicInfo)
                lock.lock()
                info = loaded
                lastError = nil
                lock.unlock()
                store.activeName = name
                NSLog("[luoxue] 已切到脚本 \(name)")
                return url
            } catch {
                markDead(name)
                dead.insert(name)
                failures.append("\(name)：\(error.localizedDescription)")
                NSLog("[luoxue] \(name) 取流失败：\(error.localizedDescription)")
            }
        }

        if failures.isEmpty {
            throw LuoxueError.scriptFailed("没有可用的音源脚本（已失效的会在 24 小时后重试，也可手动重新加载）")
        }
        throw LuoxueError.scriptFailed("没有脚本能取到播放地址\n" + failures.joined(separator: "\n"))
    }

    /// 本地已装的脚本，按 config 里的顺序优先。
    private func localScripts() -> [(String, String)] {
        var result: [(String, String)] = []
        var seen = Set<String>()
        seedBundledScriptIfNeeded()

        for entry in (config?.scripts ?? []) {
            let name = LuoxueScriptStore.sanitize(entry.name)
            if seen.contains(name) { continue }
            if let text = store.script(named: name), !text.isEmpty {
                result.append((name, text))
                seen.insert(name)
            }
        }
        for name in store.installedNames() where !seen.contains(name) {
            if let text = store.script(named: name), !text.isEmpty {
                result.append((name, text))
                seen.insert(name)
            }
        }
        return result
    }

    /// 音质从高到低。落雪脚本只认这几个标识。
    private static let qualityRank = ["128k", "320k", "flac", "flac24bit", "master"]

    /// 要的那档没有时，退到「不超过它的最高一档」；全都比它低就取最低可用。
    static func pickQuality(wanted: String, available: [String]) -> String {
        let valid = available
            .filter { qualityRank.contains($0) }
            .sorted { rank($0) < rank($1) }
        guard !valid.isEmpty else { return wanted }

        guard let want = qualityRank.firstIndex(of: wanted) else {
            return valid.last ?? wanted
        }
        let lower = valid.filter { (qualityRank.firstIndex(of: $0) ?? -1) <= want }
        return lower.last ?? valid.first ?? wanted
    }

    private static func rank(_ quality: String) -> Int {
        qualityRank.firstIndex(of: quality) ?? -1
    }

    /// 落雪脚本拿到的 `musicInfo`。字段名沿用 LX 的约定：
    /// 网易云源认 `songmid`，其它平台认 `hash`，两个都给上更稳。
    static func musicInfo(for track: Track) -> [String: Any] {
        var info: [String: Any] = [
            "songmid": String(track.id),
            "songId": track.id,
            "id": track.id,
            "name": track.name,
            "singer": track.artistLine,
            "albumName": track.album.name,
            "albumId": track.album.id,
            "interval": track.durationMS / 1000,
            "duration": track.durationMS,
        ]
        if let pic = track.album.picUrl, !pic.isEmpty {
            info["picUrl"] = pic
        }
        return info
    }
}
