import ImageIO
import OSLog
import UIKit

/// 应用市场里的一张卡片。仪表端与 iPhone 端共用同一份目录。
struct MarketEntry: Identifiable {
    enum Action: Equatable {
        /// 红果短剧一个入口装下推荐、排行榜与历史观看（参考 TV 端的左侧栏）。
        case hongguo
        case workbuddy
        case games
        case weather
        case keyGuide

        /// 内容类入口：登录状态直接显示在这一行上（登录已并入刷剧流程）。
        var isVideo: Bool { self == .hongguo }
    }

    let id: String
    let title: String
    let subtitle: String
    let tint: UIColor
    let symbolName: String
    let badge: String?
    let action: Action

    var icon: UIImage? {
        UIImage(systemName: symbolName, withConfiguration: UIImage.SymbolConfiguration(pointSize: 28, weight: .semibold))
    }
}

// MARK: - 应用市场调试日志

/// 应用市场里每个应用一个日志分类。仪表投屏本身看不到 iPhone 日志，
/// 所以除了写进系统 os_log（可用 syslog 抓），也在设置页留一份可复制的文本。
enum AppLogCategory: String, CaseIterable {
    case market = "市场"
    case hongguo = "红果"
    case workbuddy = "WorkBuddy"
    case games = "小游戏"
    case weather = "天气"
    case keys = "按键"
}

struct AppLogEntry {
    let date: Date
    let category: AppLogCategory
    let message: String
}

final class AppDebugLog {
    static let shared = AppDebugLog()

    private let lock = NSLock()
    private var entries: [AppLogEntry] = []
    private let maxEntries = 600
    private let loggers: [AppLogCategory: OSLog] = Dictionary(
        uniqueKeysWithValues: AppLogCategory.allCases.map {
            ($0, OSLog(subsystem: "local.zynpg.jh.appmarket", category: $0.rawValue))
        }
    )

    /// 日志变化（主线程），设置页据此刷新。
    var onChange: (() -> Void)?

    private init() {}

    func log(_ category: AppLogCategory, _ message: String) {
        let entry = AppLogEntry(date: Date(), category: category, message: message)
        lock.lock()
        entries.append(entry)
        if entries.count > maxEntries { entries.removeFirst(entries.count - maxEntries) }
        lock.unlock()

        let line = "[\(category.rawValue)] \(message)"
        os_log("%{public}@", log: loggers[category]!, type: .info, line as NSString)
        DispatchQueue.main.async { [weak self] in self?.onChange?() }
    }

    /// 老代码都走各自 `onLog`，这里按文案前缀自动归类，避免到处改调用点。
    func logAuto(_ message: String) {
        let category: AppLogCategory
        if message.localizedCaseInsensitiveContains("workbuddy") {
            category = .workbuddy
        } else if message.contains("红果") || message.contains("核心") ||
                    message.localizedCaseInsensitiveContains("hongguo") {
            category = .hongguo
        } else if message.localizedCaseInsensitiveContains("天气") || message.contains("aqi") {
            category = .weather
        } else if message.contains("小游戏") || message.contains("贪吃蛇") ||
                    message.contains("俄罗斯") || message.contains("2048") {
            category = .games
        } else if message.contains("按键") || message.contains("把件") {
            category = .keys
        } else {
            category = .market
        }
        log(category, message)
    }

    func recent(filter: Set<AppLogCategory>? = nil) -> [AppLogEntry] {
        lock.lock()
        defer { lock.unlock() }
        guard let filter else { return entries }
        return entries.filter { filter.contains($0.category) }
    }

    func text(filter: Set<AppLogCategory>? = nil) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss.SSS"
        return recent(filter: filter).map {
            "\(formatter.string(from: $0.date))  [\($0.category.rawValue)]  \($0.message)"
        }.joined(separator: "\n")
    }

    func clear() {
        lock.lock()
        entries.removeAll()
        lock.unlock()
        DispatchQueue.main.async { [weak self] in self?.onChange?() }
    }
}

enum AppMarketCatalog {
    static let entries: [MarketEntry] = [
        MarketEntry(id: "hongguo", title: "红果短剧", subtitle: "推荐 · 排行榜 · 历史观看 · 把手控制",
                    tint: UIColor(red: 0.953, green: 0.365, blue: 0.482, alpha: 1),
                    symbolName: "play.rectangle.fill", badge: "已安装", action: .hongguo),
        MarketEntry(id: "workbuddy", title: "WorkBuddy", subtitle: "网页版 · 语音 / 键盘输入",
                    tint: UIColor(red: 0.45, green: 0.42, blue: 0.95, alpha: 1),
                    symbolName: "sparkles", badge: nil, action: .workbuddy),
        MarketEntry(id: "games", title: "小游戏合集", subtitle: "贪吃蛇 · 2048 · 俄罗斯方块",
                    tint: UIColor(red: 0.55, green: 0.45, blue: 0.92, alpha: 1),
                    symbolName: "gamecontroller.fill", badge: nil, action: .games),
        MarketEntry(id: "weather", title: "天气空气", subtitle: "实时天气 · AQI · 三天预报",
                    tint: UIColor(red: 0.28, green: 0.68, blue: 0.92, alpha: 1),
                    symbolName: "cloud.sun.fill", badge: nil, action: .weather),
        MarketEntry(id: "keys", title: "按键操作", subtitle: "把件键位一览",
                    tint: UIColor(red: 0.42, green: 0.76, blue: 0.58, alpha: 1),
                    symbolName: "keyboard.fill", badge: nil, action: .keyGuide),
    ]

    /// 把件在应用前台时的键位说明，顺序与仪表上展示的保持一致。
    ///
    /// 极核把件只有 上 / 下 / SET / BACK 四个键，没有左右。所有页面都按
    /// 列表顺序用上下键线性移动，这里不能再写“左右移动”这类做不到的操作。
    /// `*` 键的三个手势是用户可改的，文案必须按当前映射实时生成。
    static func keyGuide(for map: ZeehoKeyMapConfig = .load()) -> [(String, String)] {
        [
            ("↑ / ↓", "唯一移动键：市场、侧栏、片库、集数都按列表顺序上下走"),
            ("SET", "确认 / 进入内容 / 播放或暂停；WorkBuddy 页里是点选网页上高亮的按钮或链接"),
            ("BACK", "逐级返回：WorkBuddy 网页先退回上一层，到首页再回市场；侧栏回市场、市场回仪表"),
            ("播/停键", "WorkBuddy 默认已开语音输入；按一下重听 / 停止，识别结果直接进网页输入框"),
            ("红果侧栏", "移到哪一项，右侧就切到哪一页；最下面「账号」上按 SET 是扫码登录"),
            ("历史观看", "看到画面才记；每 10 秒与暂停、退出时保存集数和位置；历史页按 SET 接着播"),
            ("详情页", "右侧菜单上下选 播放 / 收藏 / 预约 / 选集，SET 执行；在「选集」上 ↑↓ 改集数，BACK 回菜单"),
            ("剧场 · 预约", "剧场按日期看排播，未上线的剧按 SET 直接预约（要登录）；我的预约分已上线 / 待上线"),
            ("小游戏", "↑↓ 选游戏，SET 开始；贪吃蛇 ↑↓ 相对转向、2048 ↑↓ 选方向 SET 滑动、俄罗斯方块 ↑↓ 左右移 SET 旋转"),
            ("天气空气", "↑↓ 切换预设城市，SET 重新取数；已授权定位时自动显示当前位置，30 分钟内用缓存"),
            ("* 短按", map.customShort == .openAppMarket
                ? "打开 / 关闭应用市场"
                : "\(map.customShort.title)（设置里可改为应用市场）"),
            ("* 长按", map.customLong == .openAppMarket ? "打开 / 关闭应用市场" : map.customLong.title),
            ("↑↓ 长按", "连发，快速翻过整页 / 连续切集"),
        ]
    }
}

/// 海报封面缓存：内存 + Caches 目录落盘，命中后不发起网络。
final class AppCoverCache {
    static let shared = AppCoverCache()

    private let cache = NSCache<NSString, UIImage>()
    private let session: URLSession
    private let queue = DispatchQueue(label: "local.zynpg.jh.cover-cache", qos: .utility)
    private let diskDirectory: URL?
    private var inFlight = Set<String>()

    /// 有新封面到达时回调，宿主据此触发一次重绘。
    var onLoaded: (() -> Void)?

    private init() {
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = 12
        configuration.requestCachePolicy = .returnCacheDataElseLoad
        session = URLSession(configuration: configuration)
        cache.countLimit = 120
        diskDirectory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("HongguoCovers", isDirectory: true)
        if let diskDirectory {
            try? FileManager.default.createDirectory(at: diskDirectory, withIntermediateDirectories: true)
        }
    }

    func cached(_ url: String) -> UIImage? {
        guard !url.isEmpty else { return nil }
        return cache.object(forKey: url as NSString)
    }

    /// 封面在页面上最大只画到 240×320（详情页），按这个尺寸解码就够了：
    /// 原图通常上千像素，整张解码再每帧缩小是按键卡顿的主因之一。
    private static let maxPixelSize = 512

    func load(_ url: String) {
        guard !url.isEmpty, cached(url) == nil, let target = URL(string: url) else { return }
        queue.async { [weak self] in
            guard let self, !self.inFlight.contains(url) else { return }
            self.inFlight.insert(url)

            // 先查磁盘：App 重启 / 核心重启后依旧能秒出封面，不必重新下载。
            if let path = self.fileURL(for: url),
               let data = try? Data(contentsOf: path),
               let image = Self.downsampled(data) {
                self.cache.setObject(image, forKey: url as NSString)
                self.inFlight.remove(url)
                DispatchQueue.main.async { self.onLoaded?() }
                return
            }

            self.session.dataTask(with: target) { [weak self] data, _, _ in
                guard let self else { return }
                defer { self.queue.async { [weak self] in self?.inFlight.remove(url) } }
                guard let data, let image = Self.downsampled(data) else { return }
                if let path = self.fileURL(for: url) {
                    try? data.write(to: path, options: .atomic)
                }
                self.cache.setObject(image, forKey: url as NSString)
                DispatchQueue.main.async { self.onLoaded?() }
            }.resume()
        }
    }

    /// 调试用：清空内存与磁盘封面。
    func clear() {
        cache.removeAllObjects()
        guard let diskDirectory,
              let files = try? FileManager.default.contentsOfDirectory(at: diskDirectory,
                                                                      includingPropertiesForKeys: nil) else { return }
        for file in files { try? FileManager.default.removeItem(at: file) }
    }

    private func fileURL(for url: String) -> URL? {
        guard let diskDirectory else { return nil }
        var hash: UInt64 = 5381
        for scalar in url.unicodeScalars {
            hash = (hash &* 33) &+ UInt64(scalar.value)
        }
        let slug = url.addingPercentEncoding(withAllowedCharacters: .alphanumerics)?.prefix(48) ?? "cover"
        return diskDirectory.appendingPathComponent("\(slug)-\(String(format: "%016llx", hash)).jpg",
                                                    isDirectory: false)
    }

    /// 用 ImageIO 直接按目标尺寸解码（在这里的后台队列上完成，不等第一次绘制）。
    /// 缩略图生成失败时退回原图。
    private static func downsampled(_ data: Data) -> UIImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        ]
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return UIImage(data: data)
        }
        return UIImage(cgImage: image)
    }
}
