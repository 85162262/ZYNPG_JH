import Foundation
import UIKit

// MARK: - 数据模型

struct HongguoEpisode: Decodable {
    let index: Int
    let videoID: String
    let title: String?
    let locked: Bool

    enum CodingKeys: String, CodingKey {
        case index
        case videoID = "video_id"
        case title
        case locked
    }
}

struct HongguoDrama: Decodable, Identifiable {
    let seriesID: String
    let title: String
    let cover: String
    let coverFallback: String?
    let intro: String?
    let score: String?
    let episodeCount: Int?
    let vid: String?
    let vidList: [String]?
    let tags: [String]?
    let episodes: [HongguoEpisode]?
    /// 榜单接口给出的名次、热度文案；非榜单来源为空。
    let rank: Int?
    let rankBadge: String?
    let heat: String?
    let playCount: Int64?
    /// 剧场（上新日历）/ 预约列表里的上线与预约状态。其它来源为空。
    let reservationID: String?
    let upcoming: Bool?
    let reserved: Bool?
    let publishText: String?
    let publishTime: Int64?
    let showUpdateFrequency: String?

    var id: String { seriesID }

    enum CodingKeys: String, CodingKey {
        case seriesID = "series_id"
        case title
        case cover
        case coverFallback = "cover_fallback"
        case intro
        case score
        case episodeCount = "episode_count"
        case vid
        case vidList = "vid_list"
        case tags
        case episodes
        case rank
        case rankBadge = "rank_badge"
        case heat
        case playCount = "play_count"
        case reservationID = "reservation_id"
        case upcoming
        case reserved
        case publishText = "publish_text"
        case publishTime = "publish_time"
        case showUpdateFrequency = "show_update_frequency"
    }

    /// 还没上线、但核心给了预约 id 的剧才能预约 / 取消预约。
    var canReserve: Bool {
        upcoming == true && !(reservationID ?? "").isEmpty
    }

    var isUpcoming: Bool { upcoming == true }

    /// 第 index 集（从 1 开始）的 vid。优先用官方选集列表，其次用 vid_list。
    func videoID(forEpisode index: Int) -> String? {
        if let episode = episodes?.first(where: { $0.index == index }), !episode.videoID.isEmpty {
            return episode.videoID
        }
        if let list = vidList, list.indices.contains(index - 1) {
            return list[index - 1]
        }
        return nil
    }

    var episodeTotal: Int {
        if let count = episodeCount, count > 0 { return count }
        if let list = vidList, !list.isEmpty { return list.count }
        return episodes?.count ?? 0
    }
}

struct HongguoRankPayload: Decodable {
    let items: [HongguoDrama]
    let hasMore: Bool?
    let nextOffset: Int?
    let sessionId: String?
    /// 推荐流第二页起要原样带回的游标（核心把它们放在首页响应里）。
    let feedCell: String?
    let feedPlan: String?
    /// 剧场（`lists/calendar`）专有：日期轴与「待上线」段的续页游标。
    let calendar: HongguoCalendar?
    let nextSubscribeOffset: Int?

    enum CodingKeys: String, CodingKey {
        case items
        case hasMore = "has_more"
        case nextOffset = "next_offset"
        case sessionId = "session_id"
        case feedCell = "feed_cell"
        case feedPlan = "feed_plan"
        case calendar
        case nextSubscribeOffset = "next_subscribe_offset"
    }
}

/// 剧场页的日期轴。`dates` 是 `yyyyMMdd` 字符串，核心按 `date` 参数取当天剧目。
struct HongguoCalendar: Decodable {
    let dates: [String]?
    let defaultDate: String?
    let currentDate: String?

    enum CodingKeys: String, CodingKey {
        case dates
        case defaultDate = "default_date"
        case currentDate = "current_date"
    }
}

/// 日期轴上的一天：`value` 原样回传给核心，`label` / `sub` 是仪表上显示的文案。
struct HongguoCalendarDay: Equatable {
    let value: String
    let label: String
    let sub: String

    static let weekdayNames = ["日", "一", "二", "三", "四", "五", "六"]

    /// 把 `yyyyMMdd` 变成「今天 / 明天 / 周三」+「11/30」。
    static func day(_ raw: String, now: Date = Date()) -> HongguoCalendarDay? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd"
        guard let date = formatter.date(from: raw) else { return nil }
        formatter.dateFormat = "M/d"
        let sub = formatter.string(from: date)

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone.current
        let today = calendar.startOfDay(for: now)
        let target = calendar.startOfDay(for: date)
        let delta = calendar.dateComponents([.day], from: today, to: target).day ?? 0
        let label: String
        switch delta {
        case 0: label = "今天"
        case 1: label = "明天"
        case 2: label = "后天"
        default: label = "周\(weekdayNames[calendar.component(.weekday, from: date) - 1])"
        }
        return HongguoCalendarDay(value: raw, label: label, sub: sub)
    }
}

/// 排行榜页的子榜。`path` 与 Go 核心 `normalizeRankPath` 认的四个值一一对应。
struct HongguoRankTab: Equatable {
    let title: String
    let path: String

    static let all: [HongguoRankTab] = [
        HongguoRankTab(title: "短剧榜", path: "/rank/hot-drama"),
        HongguoRankTab(title: "真人剧", path: "/rank/hot-real-drama"),
        HongguoRankTab(title: "漫剧榜", path: "/rank/hot-comic-drama"),
        HongguoRankTab(title: "AI 剧", path: "/rank/hot-ai-drama"),
    ]
}

// MARK: - 观看历史
//
// 历史不走 iOS 自己的 UserDefaults，而是写进 Go 核心的本地记录库
// （`/api/v1/library`，落在 `hongguo-core` 数据目录），和 TV 端同一份结构：
// 真正起播才记一条，之后按周期与暂停/退出时保存集数、集内时间与时长。

struct HongguoLibraryEntry: Decodable, Identifiable {
    let drama: HongguoDrama
    let episode: Int?
    let videoID: String?
    let position: Double?
    let duration: Double?
    let completed: Bool?
    let lastPlayedAt: Int64?
    let favoriteAt: Int64?

    var id: String { drama.seriesID }

    enum CodingKeys: String, CodingKey {
        case drama
        case episode
        case videoID = "video_id"
        case position
        case duration
        case completed
        case lastPlayedAt = "last_played_at"
        case favoriteAt = "favorite_at"
    }

    /// 有过播放记录的条目才进历史页。
    var isHistory: Bool { (lastPlayedAt ?? 0) > 0 }

    /// 收藏过的条目（收藏页 / 详情页的「已收藏」状态都看它）。
    var isFavorite: Bool { (favoriteAt ?? 0) > 0 }

    /// 与 TV 端「历史筛选」规则一致：已知总集数且最近看到末集即算看完，
    /// 不要求末集自然播完。
    var isFinished: Bool {
        guard let total = drama.episodeCount, total > 0, let episode else { return false }
        return episode >= total
    }

    var progressRatio: Double {
        guard let duration, duration > 0, let position else { return 0 }
        return min(1, max(0, position / duration))
    }
}

struct HongguoLibraryData: Decodable {
    let entries: [HongguoLibraryEntry]
}

/// 写进本地记录库的短剧卡片。核心开着 `DisallowUnknownFields`，
/// 所以 drama 只能带它认识的字段，详情里的 reviews/related 之类一律不传。
struct HongguoLibraryDrama: Encodable {
    let seriesID: String
    let title: String
    let cover: String
    let coverFallback: String?
    let intro: String?
    let score: String?
    let episodeCount: Int?
    let tags: [String]?

    enum CodingKeys: String, CodingKey {
        case seriesID = "series_id"
        case title
        case cover
        case coverFallback = "cover_fallback"
        case intro
        case score
        case episodeCount = "episode_count"
        case tags
    }

    init(_ drama: HongguoDrama) {
        seriesID = drama.seriesID
        title = drama.title
        cover = drama.cover
        coverFallback = drama.coverFallback
        intro = drama.intro
        score = drama.score
        episodeCount = drama.episodeCount
        tags = drama.tags
    }
}

/// `/api/v1/library` 的播放进度写入。
struct HongguoProgressRequest: Encodable {
    let action = "progress"
    let drama: HongguoLibraryDrama
    let episode: Int
    let videoID: String
    let position: Double
    let duration: Double
    let completed: Bool

    enum CodingKeys: String, CodingKey {
        case action
        case drama
        case episode
        case videoID = "video_id"
        case position
        case duration
        case completed
    }

    init(drama: HongguoDrama, episode: Int, videoID: String, position: Double, duration: Double, completed: Bool) {
        self.drama = HongguoLibraryDrama(drama)
        self.episode = episode
        self.videoID = videoID
        self.position = position
        self.duration = duration
        self.completed = completed
    }
}

/// `/api/v1/library` 的收藏写入：`value` 为真表示收藏，为假表示取消。
struct HongguoFavoriteRequest: Encodable {
    let action = "favorite"
    let drama: HongguoLibraryDrama
    let value: Bool

    enum CodingKeys: String, CodingKey {
        case action
        case drama
        case value
    }

    init(drama: HongguoDrama, favorite: Bool) {
        self.drama = HongguoLibraryDrama(drama)
        value = favorite
    }
}

/// `/api/v1/reservation` 的应答：红果先受理，列表稍后才确认。
struct HongguoReservationAck: Decodable {
    let accepted: Bool?
    let confirmed: Bool?
}

struct HongguoProfile: Decodable {
    let uid: String?
    let name: String?
    let avatar: String?
    let phone: String?
}

struct HongguoQRLogin: Decodable {
    let id: String
    let state: String
    let image: String?
    let expiresAt: Int64?
    let error: String?

    enum CodingKeys: String, CodingKey {
        case id
        case state
        case image
        case expiresAt = "expires_at"
        case error
    }

    var isPending: Bool { state == "pending" }
    var isConfirmed: Bool { state == "confirmed" || state == "success" }

    /// 二维码是 `data:image/png;base64,...`，直接解成图片。
    var qrImage: UIImage? {
        guard let image, let comma = image.firstIndex(of: ",") else { return nil }
        let base64 = String(image[image.index(after: comma)...])
        guard let data = Data(base64Encoded: base64) else { return nil }
        return UIImage(data: data)
    }
}

struct HongguoSync: Decodable {
    let state: String?
    let pending: Int?
}

struct HongguoAccount: Decodable {
    let qrLoginAvailable: Bool?
    let qrLogin: HongguoQRLogin?
    let loggedIn: Bool
    let profile: HongguoProfile?
    let phase: String?
    let sync: HongguoSync?

    enum CodingKeys: String, CodingKey {
        case qrLoginAvailable = "qr_login_available"
        case qrLogin = "qr_login"
        case loggedIn = "logged_in"
        case profile
        case phase
        case sync
    }

    var displayName: String {
        if let name = profile?.name, !name.isEmpty { return name }
        return loggedIn ? "已登录" : "未登录"
    }
}

struct HongguoPlayInfo: Decodable {
    let path: String
    let quality: String?
    let vid: String?
    let mode: String?
    let videoWidth: Int?
    let videoHeight: Int?
    let videoCodec: String?

    enum CodingKeys: String, CodingKey {
        case path
        case quality
        case vid
        case mode
        case videoWidth = "video_width"
        case videoHeight = "video_height"
        case videoCodec = "video_codec"
    }
}

// MARK: - 响应缓存

/// 红果只读接口的响应缓存：内存 + Caches 目录落盘。
///
/// 核心本身是 loopback HTTP，重启 App 后再次拉同一份榜单/推荐流没有意义；
/// 这里按完整 URL 做 key，默认 10 分钟内直接复用，`force` 时跳过读取但
/// 仍写回最新结果。写操作（收藏 / 预约 / 登录）会整包失效。
private final class HongguoResponseCache {
    static let shared = HongguoResponseCache()

    private final class Entry {
        let data: Data
        let date: Date
        init(_ data: Data) {
            self.data = data
            self.date = Date()
        }
    }

    private let memory = NSCache<NSString, Entry>()
    private let lock = NSLock()
    private let directory: URL?

    private init() {
        memory.countLimit = 96
        directory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("HongguoResponseCache", isDirectory: true)
        if let directory {
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
    }

    func data(for request: URLRequest, maxAge: TimeInterval) -> Data? {
        guard let key = Self.key(for: request) else { return nil }
        lock.lock()
        let entry = memory.object(forKey: key as NSString)
        lock.unlock()
        if let entry, Date().timeIntervalSince(entry.date) <= maxAge { return entry.data }

        guard let path = fileURL(for: key),
              let attributes = try? FileManager.default.attributesOfItem(atPath: path.path),
              let modified = attributes[.modificationDate] as? Date,
              Date().timeIntervalSince(modified) <= maxAge,
              let data = try? Data(contentsOf: path) else { return nil }
        let fresh = Entry(data)
        lock.lock()
        memory.setObject(fresh, forKey: key as NSString)
        lock.unlock()
        return data
    }

    func store(_ data: Data, for request: URLRequest) {
        guard let key = Self.key(for: request) else { return }
        let entry = Entry(data)
        lock.lock()
        memory.setObject(entry, forKey: key as NSString)
        lock.unlock()
        if let path = fileURL(for: key) {
            try? data.write(to: path, options: .atomic)
        }
    }

    func clear() {
        lock.lock()
        memory.removeAllObjects()
        lock.unlock()
        guard let directory,
              let files = try? FileManager.default.contentsOfDirectory(at: directory,
                                                                      includingPropertiesForKeys: nil) else { return }
        for file in files { try? FileManager.default.removeItem(at: file) }
    }

    private func fileURL(for key: String) -> URL? {
        directory?.appendingPathComponent(key, isDirectory: false)
    }

    /// 完整 URL 做稳定短 key：保留一段可读 slug，尾部加 djb2 哈希避免重名。
    private static func key(for request: URLRequest) -> String? {
        guard let url = request.url else { return nil }
        let raw = url.absoluteString
        var hash: UInt64 = 5381
        for scalar in raw.unicodeScalars {
            hash = (hash &* 33) &+ UInt64(scalar.value)
        }
        let slug = raw.addingPercentEncoding(withAllowedCharacters: .alphanumerics)?.prefix(60) ?? "request"
        return "\(slug)-\(String(format: "%016llx", hash))"
    }
}

// MARK: - 客户端

/// 访问进程内 Go 核心的 loopback HTTP 接口。
final class HongguoAPI {
    enum Failure: LocalizedError {
        case coreUnavailable
        case server(String)
        case decoding

        var errorDescription: String? {
            switch self {
            case .coreUnavailable: return "红果核心未启动"
            case .server(let message): return message
            case .decoding: return "返回数据无法解析"
            }
        }
    }

    private let session: URLSession
    private let bridge: HongguoCoreBridge

    init(bridge: HongguoCoreBridge = .shared) {
        self.bridge = bridge
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 60
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        session = URLSession(configuration: configuration)
    }

    var isReady: Bool { bridge.baseURL != nil }

    /// 只读接口默认缓存 10 分钟；写操作后立即清掉。
    private static let cacheMaxAge: TimeInterval = 10 * 60
    private static let responseCache = HongguoResponseCache.shared

    /// 清掉所有红果响应缓存（登录态变化 / 收藏 / 预约后调用）。
    func clearCache() {
        Self.responseCache.clear()
    }

    /// 榜单：`path` 取 `HongguoRankTab.all` 里的四个值。核心的榜单是一次性的
    /// 整页（`RankRequest` 只认 path），所以没有续页。
    func rank(path: String = "/rank/hot-drama", force: Bool = false) async throws -> HongguoRankPayload {
        try await getCached("/api/v1/rank",
                            query: [URLQueryItem(name: "path", value: path)],
                            maxAge: Self.cacheMaxAge, force: force)
    }

    /// 推荐流。首页只要 `offset=0`；第二页起把首页响应里的 `feedCell` /
    /// `feedPlan` / `sessionID` 原样带回，核心才会接着同一流往下翻。
    func lists(kind: String, offset: Int = 0, sessionID: String? = nil,
               feedCell: String? = nil, feedPlan: String? = nil,
               force: Bool = false) async throws -> HongguoRankPayload {
        var query = [URLQueryItem(name: "offset", value: String(offset))]
        if let sessionID, !sessionID.isEmpty {
            query.append(URLQueryItem(name: "session_id", value: sessionID))
        }
        if let feedCell, !feedCell.isEmpty { query.append(URLQueryItem(name: "feed_cell", value: feedCell)) }
        if let feedPlan, !feedPlan.isEmpty { query.append(URLQueryItem(name: "feed_plan", value: feedPlan)) }
        return try await getCached("/api/v1/lists/\(kind)", query: query,
                                   maxAge: Self.cacheMaxAge, force: force)
    }

    /// 本机记录库（历史 / 收藏 / 点赞同在一棵树上）。
    func library() async throws -> [HongguoLibraryEntry] {
        let data: HongguoLibraryData = try await get("/api/v1/library", query: [])
        return data.entries
    }

    /// 写一条播放进度。核心按 series_id 去重，总是保留最后一次。
    func saveProgress(_ request: HongguoProgressRequest) async throws {
        let _: HongguoLibraryData = try await postJSON("/api/v1/library", body: request)
    }

    /// 收藏 / 取消收藏（只记在本机库，和 TV 端「收藏到本机」一致）。
    func setFavorite(drama: HongguoDrama, favorite: Bool) async throws -> [HongguoLibraryEntry] {
        let data: HongguoLibraryData = try await postJSON("/api/v1/library", body: HongguoFavoriteRequest(drama: drama, favorite: favorite))
        clearCache()
        return data.entries
    }

    /// 剧场（上新日历）。`date` 为空取今天；续页要把上一页的 `next_offset` /
    /// `next_subscribe_offset` 原样带回（首页不带 `subscribe_offset`）。
    func calendar(date: String?, offset: Int = 0, subscribeOffset: Int? = nil,
                  force: Bool = false) async throws -> HongguoRankPayload {
        var query = [URLQueryItem(name: "offset", value: String(offset))]
        if let subscribeOffset { query.append(URLQueryItem(name: "subscribe_offset", value: String(subscribeOffset))) }
        if let date, !date.isEmpty { query.append(URLQueryItem(name: "date", value: date)) }
        return try await getCached("/api/v1/lists/calendar", query: query,
                                   maxAge: Self.cacheMaxAge, force: force)
    }

    /// 我的预约。`upcoming` 为真是「待上线」，否则「已上线」；需要登录。
    /// 首页不带 `session_id`，续页带回上一页给的值。
    func reservations(upcoming: Bool, offset: Int = 0, sessionID: String? = nil,
                      force: Bool = false) async throws -> HongguoRankPayload {
        var query = [URLQueryItem(name: "offset", value: String(offset))]
        if upcoming { query.append(URLQueryItem(name: "mode", value: "upcoming")) }
        if offset > 0, let sessionID, !sessionID.isEmpty {
            query.append(URLQueryItem(name: "session_id", value: sessionID))
        }
        return try await getCached("/api/v1/lists/reservations", query: query,
                                   maxAge: Self.cacheMaxAge, force: force)
    }

    /// 预约 / 取消预约。红果只回「已受理」，列表要稍后刷新才确认。
    func setReservation(itemID: String, reserved: Bool) async throws {
        struct Body: Encodable {
            let itemID: String
            let reserved: Bool

            enum CodingKeys: String, CodingKey {
                case itemID = "item_id"
                case reserved
            }
        }
        let _: HongguoReservationAck = try await postJSON("/api/v1/reservation", body: Body(itemID: itemID, reserved: reserved))
        clearCache()
    }

    func detail(seriesID: String, force: Bool = false) async throws -> HongguoDrama {
        try await getCached("/api/v1/series/detail",
                            query: [URLQueryItem(name: "series_id", value: seriesID)],
                            maxAge: Self.cacheMaxAge, force: force)
    }

    func playInfo(seriesID: String, vid: String, range: Bool) async throws -> HongguoPlayInfo {
        var items = [
            URLQueryItem(name: "series_id", value: seriesID),
            URLQueryItem(name: "vid", value: vid),
            URLQueryItem(name: "fallback", value: "1"),
            URLQueryItem(name: "codec_mode", value: "default"),
        ]
        if range {
            items.append(URLQueryItem(name: "mode", value: "range"))
        }
        return try await get("/api/v1/play/info", query: items)
    }

    func account() async throws -> HongguoAccount {
        try await get("/api/v1/account", query: [])
    }

    func startQRLogin() async throws -> HongguoAccount {
        try await post("/api/v1/account/qr/start", body: [:])
    }

    func cancelQRLogin(id: String) async {
        let _: HongguoAccount? = try? await post("/api/v1/account/qr/cancel", body: ["id": id])
    }

    func qrStatus(id: String) async throws -> HongguoAccount {
        try await get("/api/v1/account/qr/status", query: [URLQueryItem(name: "id", value: id)])
    }

    /// 手机号验证码登录：先发码，再提交。国码默认 86。
    func sendCode(phone: String, countryCode: String = "86") async throws -> HongguoAccount {
        try await post("/api/v1/account/send-code", body: ["phone": phone, "country_code": countryCode])
    }

    func login(phone: String, code: String, countryCode: String = "86") async throws -> HongguoAccount {
        try await post("/api/v1/account/login", body: ["phone": phone, "code": code, "country_code": countryCode])
    }

    // MARK: - 传输

    private func request(path: String, query: [URLQueryItem], method: String, body: [String: String]?) throws -> URLRequest {
        guard let baseURL = bridge.baseURL,
              let resolvedURL = URL(string: path, relativeTo: baseURL),
              var components = URLComponents(url: resolvedURL, resolvingAgainstBaseURL: true) else {
            throw Failure.coreUnavailable
        }
        if !query.isEmpty { components.queryItems = query }
        guard let url = components.url else { throw Failure.coreUnavailable }
        var request = URLRequest(url: url)
        request.httpMethod = method
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        }
        return request
    }

    private func get<T: Decodable>(_ path: String, query: [URLQueryItem]) async throws -> T {
        try await send(request(path: path, query: query, method: "GET", body: nil))
    }

    /// 只读 GET 的缓存包装：命中 TTL 直接返回；`force` 跳过读取但写回最新结果。
    private func getCached<T: Decodable>(_ path: String, query: [URLQueryItem],
                                         maxAge: TimeInterval, force: Bool) async throws -> T {
        let req = try request(path: path, query: query, method: "GET", body: nil)
        if !force, let data = Self.responseCache.data(for: req, maxAge: maxAge),
           let cached = try? decode(data, as: T.self) {
            return cached
        }
        let data = try await sendData(req)
        let value = try decode(data, as: T.self)
        Self.responseCache.store(data, for: req)
        return value
    }

    private func post<T: Decodable>(_ path: String, body: [String: String]) async throws -> T {
        try await send(request(path: path, query: [], method: "POST", body: body))
    }

    /// 结构化请求体的 POST（历史进度这类嵌套对象走这里）。
    private func postJSON<T: Decodable, B: Encodable>(_ path: String, body: B) async throws -> T {
        guard let baseURL = bridge.baseURL,
              let url = URL(string: path, relativeTo: baseURL)?.absoluteURL else {
            throw Failure.coreUnavailable
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(body)
        return try await send(request)
    }

    private struct Envelope<T: Decodable>: Decodable {
        let ok: Bool?
        let data: T?
        let error: String?
    }

    private func send<T: Decodable>(_ request: URLRequest) async throws -> T {
        try decode(try await sendData(request), as: T.self)
    }

    private func sendData(_ request: URLRequest) async throws -> Data {
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status >= 400 {
            var message = ""
            if let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
               let serverMessage = object["error"] as? String {
                message = serverMessage
            } else {
                message = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            }
            throw Failure.server(message.isEmpty ? "HTTP \(status)" : message)
        }
        return data
    }

    private func decode<T: Decodable>(_ data: Data, as type: T.Type) throws -> T {
        let decoder = JSONDecoder()
        if let envelope = try? decoder.decode(Envelope<T>.self, from: data) {
            if let value = envelope.data, envelope.ok != false { return value }
            if let message = envelope.error { throw Failure.server(message) }
        }
        if let value = try? decoder.decode(T.self, from: data) { return value }
        throw Failure.decoding
    }
}
