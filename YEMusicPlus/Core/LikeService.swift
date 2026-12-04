import Foundation
import os.log

/// 「我喜欢的音乐」的红心状态。
///
/// 网易没有「查一首歌是不是红心」的公开接口 —— `/api/song/like` 的 GET 变体
/// 全部只回 400，`/api/song/like/get` 要 weapi 加密，我们没有那套 key。
/// 所以状态从「我喜欢的音乐」歌单的曲目集合里推：登录后拉一次，
/// 之后本地维护，点一次改一次。
///
/// 代价是**只覆盖歌单前 1000 首**（接口一次给这么多）。对个人红心列表来说够用；
/// 超出部分打开时显示空心，点一下是「再红心一次」而不是取消 —— 不会丢数据。
@MainActor
final class LikeService: ObservableObject {

    static let shared = LikeService()

    enum Outcome {
        case ok
        case needLogin
        case failed(String)
    }

    /// 已红心的曲目 id。
    @Published private(set) var liked: Set<Int> = []
    /// 是否已经把歌单拉下来（失败时保持 false，按钮按「未红心」处理）。
    @Published private(set) var isReady = false
    /// 正在提交的曲目。用来给按钮一个即时的忙碌态，也不让同一首连点。
    @Published private(set) var pending: Set<Int> = []

    private(set) var likedPlaylistID: Int?
    private var loadTask: Task<Void, Never>?

    private let log = Logger(subsystem: "com.zed.yemusicplus", category: "like")

    private init() {}

    func isLiked(_ id: Int?) -> Bool {
        guard let id else { return false }
        return liked.contains(id)
    }

    func isPending(_ id: Int?) -> Bool {
        guard let id else { return false }
        return pending.contains(id)
    }

    // MARK: - 读取

    /// 首次用到时拉一次。失败不重试（下次冷启动再说），避免把 -460 顶高。
    func loadIfNeeded() {
        guard !isReady, loadTask == nil else { return }
        loadTask = Task { [weak self] in
            await self?.reload()
            self?.loadTask = nil
        }
    }

    /// 手动重来一次（设置页 / 重新登录后用）。
    func reload() async {
        guard MusicClient.shared.isLoggedIn else {
            liked = []
            likedPlaylistID = nil
            isReady = false
            return
        }

        do {
            await AccountStore.shared.loadIfNeeded()
            let uid: Int
            if let known = AccountStore.shared.profile?.userId {
                uid = known
            } else if let fetched = try await MusicAPI.account()?.userId {
                uid = fetched
            } else {
                return
            }

            let playlists = try await MusicAPI.userPlaylists(uid: uid)
            // specialType == 5 就是「我喜欢的音乐」；个别账号名字不同，退一步按名字找。
            let target = playlists.first(where: \.isLikedMusic)
                ?? playlists.first { $0.name.contains("喜欢的音乐") }
            guard let target else {
                log.notice("账号里没有「我喜欢的音乐」歌单")
                return
            }

            likedPlaylistID = target.id
            let detail = try await MusicAPI.playlistDetail(id: target.id)
            liked = Set(detail.tracks.map(\.id))
            isReady = true
            log.notice("红心歌单已载入 \(detail.tracks.count) 首")
        } catch {
            log.notice("红心歌单载入失败：\(error.localizedDescription, privacy: .public)")
        }
    }

    /// 退出登录时调用：立即回到空态，别让下一个账号看到上一个人的红心。
    func reset() {
        loadTask?.cancel()
        loadTask = nil
        liked = []
        pending = []
        likedPlaylistID = nil
        isReady = false
    }

    // MARK: - 写入

    func toggle(_ track: Track) async -> Outcome {
        guard MusicClient.shared.isLoggedIn else { return .needLogin }
        guard !pending.contains(track.id) else { return .ok }

        let wantLike = !liked.contains(track.id)

        // 先改本地：手指抬起来就该看到红心亮，而不是等一个来回。
        // 失败再回滚 —— 网络慢的时候这个差别很明显。
        if wantLike { liked.insert(track.id) } else { liked.remove(track.id) }
        pending.insert(track.id)
        defer { pending.remove(track.id) }

        do {
            try await MusicAPI.setSongLiked(id: track.id,
                                            liked: wantLike,
                                            likedPlaylistID: likedPlaylistID)
            return .ok
        } catch {
            if wantLike { liked.remove(track.id) } else { liked.insert(track.id) }
            if case MusicAPIError.needLogin = error { return .needLogin }
            return .failed(error.localizedDescription)
        }
    }
}
