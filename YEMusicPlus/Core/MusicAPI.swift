import Foundation

/// 只读接口封装。所有路径来自 `config.json` 的 `endpoints`，
/// 改协议时不用碰这里。
enum MusicAPI {

    private static var client: MusicClient { .shared }
    private static var config: AppConfig { .shared }

    // MARK: - 曲库

    /// `/cloudsearch/pc`，`type: 1` 为单曲。
    static func search(_ keyword: String, limit: Int = 30, offset: Int = 0) async throws -> [Track] {
        let data = try await client.eapi(path: config.endpoints.search, payload: [
            "s": keyword,
            "type": 1,
            "limit": limit,
            "offset": offset,
            "total": true,
        ])
        let response = try client.decoded(SearchResponse.self, from: data)
        return response.result?.songs ?? []
    }

    static func toplists() async throws -> [PlaylistSummary] {
        let data = try await client.eapi(path: config.endpoints.toplists)
        let response = try client.decoded(ToplistsResponse.self, from: data)
        return (response.list ?? []).map(PlaylistSummary.init(fromToplistDTO:))
    }

    static func playlistDetail(id: Int) async throws -> (summary: PlaylistSummary?, tracks: [Track]) {
        let data = try await client.eapi(path: config.endpoints.playlistDetail, payload: [
            "id": id,
            "n": 1000,
            "s": 8,
        ])
        let response = try client.decoded(PlaylistDetailResponse.self, from: data)
        guard let playlist = response.playlist else { return (nil, []) }
        return (PlaylistSummary(fromPlaylistDTO: playlist), playlist.tracks ?? [])
    }

    /// 只走明文接口，不做任何回退。上层用它判断「官方能不能直接给完整音频」。
    static func songURLPlain(id: Int, level: String) async throws -> SongURLData? {
        guard let plainPath = config.endpoints.songURLPlain else { return nil }
        let data = try await client.plain(path: plainPath, query: [
            "ids": "[\(id)]",
            "br": String(plainBitrate(for: level)),
        ])
        let response = try client.decoded(SongURLResponse.self, from: data)
        guard let first = response.data?.first,
              let url = first.url, !url.isEmpty else { return nil }
        return first
    }

    /// 取播放地址。两条路，顺序有讲究：
    ///
    /// 1. 明文公开接口 `/api/song/enhance/player/url` —— 不加密、不签名，也不进
    ///    -460 的风控计数。免费曲能直接拿满（实测 198.5s 的曲子拿到 198.6s 完整音频）。
    /// 2. 拿不到完整音频再回退 eapi —— 只有带会员 cookie 时才可能给无损。
    ///
    /// 明文接口对 VIP 曲只回 30 秒试听（`freeTrialInfo` 非空）。这不算成功，
    /// 但要记下来：万一 eapi 又被风控挡住，报「需要会员」比报「-460」准确得多。
    static func songURL(id: Int, level: String) async throws -> SongURLData? {
        var trialOnly: SongURLData?

        do {
            if let plain = try await songURLPlain(id: id, level: level) {
                if !plain.isTrialOnly { return plain }
                trialOnly = plain
            }
        } catch {
            NSLog("[songURL] 明文接口未取到：\(error.localizedDescription)")
        }

        // 没登录时 eapi 也是匿名身份，对 VIP 曲同样只给试听 ——
        // 那一次请求纯属白送，还会往 -460 的风控计数里添一笔。直接返回试听。
        guard client.isLoggedIn else {
            if let trialOnly { return trialOnly }
            return nil
        }

        do {
            let data = try await client.eapi(path: config.endpoints.songURL, payload: [
                "ids": "[\(id)]",
                "level": level,
                "encodeType": config.quality.encodeType,
            ])
            let response = try client.decoded(SongURLResponse.self, from: data)
            return response.data?.first
        } catch {
            if trialOnly != nil, let apiError = error as? MusicAPIError,
               case .rateLimited = apiError {
                throw MusicAPIError.business(code: -110, message: "该曲需要会员，当前只能试听 30 秒")
            }
            throw error
        }
    }

    /// 明文接口只认码率，不认 level。它最高给 320k，无损那档也只能降到 320k。
    private static func plainBitrate(for level: String) -> Int {
        switch level {
        case "standard": return 128000
        case "higher": return 192000
        default: return 320000
        }
    }

    static func lyric(id: Int) async throws -> String {
        let data = try await client.eapi(path: config.endpoints.lyric, payload: [
            "id": id, "lv": -1, "kv": -1, "tv": -1,
        ])
        let response = try client.decoded(LyricResponse.self, from: data)
        return response.lrc?.lyric ?? ""
    }

    /// 把接口返回的 http CDN 地址升到 https。
    /// ATS 会直接拦掉 http 音频且不给报错，表现为「点了没反应」。
    /// 签名在 path 里、不绑 scheme，所以换 scheme 后仍可访问（已实测 200）。
    static func playableURL(from raw: String?) -> URL? {
        guard let raw, !raw.isEmpty,
              var components = URLComponents(string: raw) else { return nil }
        components.scheme = "https"
        return components.url
    }

    // MARK: - 收藏（红心）

    /// 红心 / 取消红心。
    ///
    /// 网易没给「查单曲红心状态」的公开接口（`GET /api/song/like` 的各种变体
    /// 都只回 400），状态只能从「我喜欢的音乐」歌单里推，所以这里只管写。
    ///
    /// 主路径是老接口 `/api/song/like`；它对 cookie 敏感，偶尔会回参数错误，
    /// 那就退到「往歌单里增删曲目」—— 两者最终都落在「我喜欢的音乐」上。
    static func setSongLiked(id: Int, liked: Bool, likedPlaylistID: Int?) async throws {
        guard MusicClient.shared.isLoggedIn else { throw MusicAPIError.needLogin }
        let csrf = MusicClient.shared.cookie("__csrf") ?? ""

        var form = ["trackId": String(id), "like": liked ? "true" : "false"]
        if !csrf.isEmpty { form["csrf_token"] = csrf }

        do {
            let data = try await client.plainForm(path: "/api/song/like", form: form)
            _ = try client.decoded(LikeResponse.self, from: data)
            return
        } catch {
            guard let pid = likedPlaylistID else { throw error }
            NSLog("[like] song/like 失败（\(error.localizedDescription)），改走歌单增删")
            var body = [
                "op": liked ? "add" : "del",
                "pid": String(pid),
                "trackIds": "[\(id)]",
                "imme": "true",
            ]
            if !csrf.isEmpty { body["csrf_token"] = csrf }
            let data = try await client.plainForm(path: "/api/playlist/manipulate/tracks", form: body)
            _ = try client.decoded(LikeResponse.self, from: data)
            return
        }
    }


    static func qrKey() async throws -> String {
        let data = try await client.eapi(path: config.endpoints.qrUnikey, payload: [
            "type": config.qr.type,
        ])
        let response = try client.decoded(QRKeyResponse.self, from: data)
        return response.unikey
    }

    /// 扫码页地址：手机网易云扫这个 URL 即可。码里带 codekey。
    static func qrContentURL(unikey: String) -> URL? {
        URL(string: "https://\(config.upstream.webHost)/login?codekey=\(unikey)")
    }

    static func qrCheck(unikey: String) async throws -> QRCheckResponse {
        let data = try await client.eapi(path: config.endpoints.qrCheck, payload: [
            "key": unikey,
            "type": config.qr.type,
        ])
        // 800/801/802/803 都是正常流程状态，不能当业务错误抛出去。
        return try client.decoded(QRCheckResponse.self, from: data,
                                  allowing: [800, 801, 802, 803])
    }

    // MARK: - 推荐

    /// 每日推荐。实测**未登录**也能返回 30 首（`data.dailySongs`），
    /// 所以首页在没登录时也有内容，不会白屏。
    ///
    /// 结果按天缓存：一天之内反复启动 App 只打一次接口。
    /// 这个接口没什么时效性（每天只换一批），缓存收益远大于「每次都最新」。
    static func dailyRecommendations(limit: Int = 30) async throws -> [Track] {
        // 登录前后推荐结果不一样，用两个缓存槽，登录完自然拿到自己那份。
        let slot = client.isLoggedIn ? "user" : "guest"
        let key = "daily-\(slot)-\(limit)"

        if let cached = ResponseCache.data(for: key, maxAge: 6 * 60 * 60) {
            let response = try client.decoded(DailySongsResponse.self, from: cached)
            return response.data?.dailySongs ?? []
        }

        let data = try await client.eapi(path: config.endpoints.dailyRecommend, payload: [
            "limit": limit,
            "offset": 0,
            "total": true,
            "n": 1000,
        ])
        let response = try client.decoded(DailySongsResponse.self, from: data)
        // 先解码、后写缓存：错误体一旦进缓存，下次启动会被当成数据读出来，
        // 表现就是「明明网络好了，App 还一直报限流」。
        ResponseCache.store(data, for: key)
        return response.data?.dailySongs ?? []
    }

    static func account() async throws -> AccountResponse.Profile? {
        let data = try await client.eapi(path: config.endpoints.account)
        let response = try client.decoded(AccountResponse.self, from: data)
        return response.profile
    }

    /// 账号里的全部歌单，**包含**「我喜欢的音乐」（`specialType == 5`）。
    ///
    /// 缓存 3 分钟：资料库是标签页，来回切换会反复触发 `.task`，
    /// 不缓存的话每次切回来都打一遍接口，风控很容易把 deviceId 拉黑。
    static func userPlaylists(uid: Int, forceRefresh: Bool = false) async throws -> [PlaylistSummary] {
        let path = config.endpoints.userPlaylist ?? "/user/playlist"
        let key = "user-playlist-\(uid)"

        if !forceRefresh, let cached = ResponseCache.data(for: key, maxAge: 3 * 60) {
            let response = try client.decoded(UserPlaylistsResponse.self, from: cached)
            return (response.playlist ?? []).map(PlaylistSummary.init(fromPlaylistDTO:))
        }

        let data = try await client.eapi(path: path, payload: [
            "uid": uid,
            "limit": 1000,
            "offset": 0,
        ])
        let response = try client.decoded(UserPlaylistsResponse.self, from: data)
        ResponseCache.store(data, for: key)
        return (response.playlist ?? []).map(PlaylistSummary.init(fromPlaylistDTO:))
    }
}
