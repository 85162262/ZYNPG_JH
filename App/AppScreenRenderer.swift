import CoreVideo
import UIKit
import VideoToolbox

/// 应用画面（1024×600）的状态，仪表推流直接消费它。
struct AppScreenState {
    enum Page: Equatable {
        case market
        /// 红果短剧主页：左侧栏 + 右侧内容区（参考 TV 端布局）。
        case hongguo
        case detail
        case player
        case workbuddy
        case games
        case weather
    }

    /// 红果页的三个焦点区。
    ///
    /// TV 端靠左右键在侧栏与内容之间来回；极核把件只有上下键，所以把这两维
    /// 压成一条线性层级：侧栏 →（工具条：榜单子榜 / 历史筛选）→ 内容。
    /// 每一层里 ↑↓ 线性移动，走到头再按 ↓ 进下一层，下一层的开头按 ↑ 回上一层；
    /// BACK 从任何一层都先回侧栏，侧栏上再按才回市场。
    enum HongguoZone: Equatable {
        case sidebar
        case toolbar
        case content
    }

    /// 左侧栏的频道。
    enum HongguoTab: Equatable, CaseIterable {
        case recommend
        case rank
        /// 剧场：TV 端的「上新日历」，按日期看当天上线 / 待上线的剧，可直接预约。
        case theater
        case history
        case favorites
        /// 我的预约：已上线 / 待上线。
        case reservations

        var title: String {
            switch self {
            case .recommend: return "推荐"
            case .rank: return "排行榜"
            case .theater: return "剧场"
            case .history: return "历史"
            case .favorites: return "收藏"
            case .reservations: return "我的预约"
            }
        }
    }

    /// 详情页右侧菜单的行。把件只有上下键，收藏 / 预约 / 选集各占一行线性排列。
    enum DetailRow: Int, CaseIterable {
        case play
        case favorite
        case reserve
        case episode
    }

    var page: Page = .market
    var focus: Int = 0
    var items: [HongguoDrama] = []
    var selected: HongguoDrama?
    var episode: Int = 1
    /// 续播位置（秒）。从历史进入、或详情里有上次观看记录时非零，起播前先定位到这里。
    var resumePosition: Double = 0
    var playing = false
    var progress: Double = 0
    var status = ""
    var account: HongguoAccount?
    var qrImage: UIImage?
    var qrState: String?
    /// 扫码是为了继续播放某一集（而不是单纯登录），浮层上据此给出提示。
    var loginResumesPlayback = false
    var keyGuideVisible = false
    var coreReady = false
    /// WorkBuddy 页的快照，由 `WorkBuddyHost` 推送过来。
    var workbuddy = WorkBuddySnapshot()
    /// WorkBuddy 网页版投屏的最新画面（1024×600）。
    var webFrame: UIImage?
    /// 网页焦点导航的当前项（"3/21 · 新建任务"）。
    var webFocus = ""
    /// 网页加载状态：空表示正常，否则是“正在加载 / 加载失败”的原因。
    var webStatus = ""
    /// 网页已加载但快照还没到时要给不同提示，避免一直写“正在打开网页”。
    var webReady = false
    /// 核心未就绪时的具体原因（未安装 / 启动中 / 启动失败），直接显示在右上角。
    var coreStatus = ""
    var loading = false
    /// 小游戏 / 天气页的渲染快照。
    var miniGame = MiniGameSnapshot()
    var weather = WeatherSnapshot()

    // MARK: 红果页

    var zone: HongguoZone = .sidebar
    /// 侧栏焦点：`0..<HongguoSidebar.items.count` 是频道，等于 `accountIndex` 是底部的账号 / 登录入口。
    var sidebarFocus = 0
    var tab: HongguoTab = .recommend
    /// 当前榜单子榜下标（`HongguoRankTab.all`）。
    var rankTab = 0
    var toolbarFocus = 0
    /// 历史筛选：0 全部 / 1 未看完 / 2 已看完。
    var historyFilter = 0
    var history: [HongguoLibraryEntry] = []
    /// 推荐流还有下一页。
    var hasMore = false
    var loadingMore = false

    // 剧场：日期轴 + 当天剧目
    var theaterDays: [HongguoCalendarDay] = []
    var theaterDateIndex = 0
    var theaterItems: [HongguoDrama] = []
    // 我的预约：0 已上线 / 1 待上线
    var reservationMode = 0
    var reservationItems: [HongguoDrama] = []
    /// 剧场 / 预约列表还有下一页。
    var listHasMore = false
    var listLoadingMore = false
    /// 详情页右侧菜单的焦点行（`DetailRow.rawValue`）。
    var detailRow = DetailRow.play.rawValue
    /// 本机记下的预约状态。红果的预约接口只回「已受理」，列表要稍后才确认，
    /// 所以用户刚按下的预约 / 取消先按这里显示（和 TV 端 `reservationOverrides` 一致）。
    var reservedOverrides: [String: Bool] = [:]

    func isReserved(_ drama: HongguoDrama) -> Bool {
        reservedOverrides[drama.seriesID] ?? (drama.reserved == true)
    }

    /// 历史页按筛选过滤后的条目（按最近观看倒序）。
    var filteredHistory: [HongguoLibraryEntry] {
        let all = history.filter(\.isHistory).sorted { ($0.lastPlayedAt ?? 0) > ($1.lastPlayedAt ?? 0) }
        switch historyFilter {
        case 1: return all.filter { !$0.isFinished }
        case 2: return all.filter(\.isFinished)
        default: return all
        }
    }

    /// 收藏页：按收藏时间倒序。
    var favorites: [HongguoLibraryEntry] {
        history.filter(\.isFavorite).sorted { ($0.favoriteAt ?? 0) > ($1.favoriteAt ?? 0) }
    }

    func isFavorite(_ seriesID: String) -> Bool {
        history.first { $0.drama.seriesID == seriesID }?.isFavorite == true
    }

    /// 内容区当前展示的卡片数（随频道变化）。
    var contentCount: Int {
        switch tab {
        case .recommend, .rank: return items.count
        case .theater: return theaterItems.count
        case .history: return filteredHistory.count
        case .favorites: return favorites.count
        case .reservations: return reservationItems.count
        }
    }

    /// 当前频道在工具条上选中的下标；写回时落到各自的状态字段。
    var toolbarSelected: Int {
        get {
            switch tab {
            case .rank: return rankTab
            case .theater: return theaterDateIndex
            case .history: return historyFilter
            case .reservations: return reservationMode
            default: return 0
            }
        }
        set {
            switch tab {
            case .rank: rankTab = newValue
            case .theater: theaterDateIndex = newValue
            case .history: historyFilter = newValue
            case .reservations: reservationMode = newValue
            default: break
            }
        }
    }

    /// 工具条上的选项文案（榜单子榜 / 剧场日期 / 历史筛选 / 预约状态），空数组表示该频道没有工具条。
    var toolbarItems: [String] {
        switch tab {
        case .rank: return HongguoRankTab.all.map(\.title)
        case .theater: return theaterDays.map { "\($0.label) \($0.sub)" }
        case .history: return ["全部", "未看完", "已看完"]
        case .reservations: return ["已上线", "待上线"]
        default: return []
        }
    }

    var hasToolbar: Bool { !toolbarItems.isEmpty }

    /// 详情页右侧菜单实际有的行（能预约的剧才多出「预约」一行）。
    var detailRows: [DetailRow] {
        guard let drama = selected else { return [.play, .favorite, .episode] }
        return drama.canReserve ? [.play, .favorite, .reserve, .episode] : [.play, .favorite, .episode]
    }
}

/// 左侧栏的频道定义：标题、SF Symbol、对应频道。
enum HongguoSidebar {
    struct Item {
        let title: String
        let symbol: String
        let tab: AppScreenState.HongguoTab
    }

    static let items: [Item] = [
        Item(title: "推荐", symbol: "flame.fill", tab: .recommend),
        Item(title: "排行榜", symbol: "chart.bar.fill", tab: .rank),
        Item(title: "剧场", symbol: "calendar.fill", tab: .theater),
        Item(title: "历史", symbol: "clock.fill", tab: .history),
        Item(title: "收藏", symbol: "heart.fill", tab: .favorites),
        Item(title: "我的预约", symbol: "bell.fill", tab: .reservations),
    ]

    /// 侧栏底部的账号 / 登录入口在焦点序列里的下标。
    static var accountIndex: Int { items.count }

    /// 侧栏一共可停留的位置数。
    static var count: Int { items.count + 1 }
}

/// 把 `AppScreenState` 画进一张 BGRA 的 `CVPixelBuffer`，交给 `ZeehoOutput` 推流。
///
/// 配色与层级沿用 TV 端（`hongguo-tv/core/cmd/hongguotv/ui/app.css`）：
/// 深色底 `#0c0d12`、左侧栏 `#15151c`、主区 `#111217`、品牌粉 `#f35d7b`；
/// 当前频道粉底、焦点项白描边，两者分开表示（和 TV 端“区分当前页面与当前焦点”一致）。
final class AppScreenRenderer {
    static let width = 1024
    static let height = 600

    private static let background = UIColor(red: 0.047, green: 0.051, blue: 0.071, alpha: 1)
    private static let sidebar = UIColor(red: 0.082, green: 0.082, blue: 0.110, alpha: 1)
    private static let surface = UIColor(red: 0.067, green: 0.071, blue: 0.090, alpha: 1)
    private static let card = UIColor(red: 0.145, green: 0.149, blue: 0.192, alpha: 1)
    private static let cardFocused = UIColor(red: 0.165, green: 0.170, blue: 0.216, alpha: 1)
    private static let accent = UIColor(red: 0.953, green: 0.365, blue: 0.482, alpha: 1)
    private static let accentSoft = UIColor(red: 0.953, green: 0.365, blue: 0.482, alpha: 0.22)
    private static let accentText = UIColor(red: 0.976, green: 0.471, blue: 0.576, alpha: 1)
    private static let secondary = UIColor(red: 0.773, green: 0.773, blue: 0.808, alpha: 1)
    private static let tertiary = UIColor(red: 0.612, green: 0.612, blue: 0.659, alpha: 1)
    private static let faint = UIColor(red: 0.467, green: 0.475, blue: 0.522, alpha: 1)
    private static let heat = UIColor(red: 1.0, green: 0.545, blue: 0.145, alpha: 1)
    private static let rankColors: [UIColor] = [
        UIColor(red: 1.0, green: 0.255, blue: 0.243, alpha: 1),
        UIColor(red: 1.0, green: 0.549, blue: 0.180, alpha: 1),
        UIColor(red: 1.0, green: 0.776, blue: 0.110, alpha: 1),
    ]
    private static let rankOther = UIColor(red: 0.522, green: 0.525, blue: 0.569, alpha: 1)

    /// 侧栏宽度与 TV 端 200px 一致；内容区左右各留 32px。
    private static let sidebarWidth: CGFloat = 200
    private static let contentX: CGFloat = 232
    private static let contentRight: CGFloat = 1000
    private static let footerY: CGFloat = 566

    private var pool: CVPixelBufferPool?

    init() {
        let poolAttributes: [CFString: Any] = [kCVPixelBufferPoolMinimumBufferCountKey: 3]
        let pixelAttributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey: Self.width,
            kCVPixelBufferHeightKey: Self.height,
            kCVPixelBufferBytesPerRowAlignmentKey: Self.width * 4,
            kCVPixelBufferIOSurfacePropertiesKey: [:],
        ]
        var created: CVPixelBufferPool?
        let status = CVPixelBufferPoolCreate(kCFAllocatorDefault, poolAttributes as CFDictionary,
                                             pixelAttributes as CFDictionary, &created)
        pool = status == kCVReturnSuccess ? created : nil
    }

    // MARK: - 入口

    func render(_ state: AppScreenState, playerFrame: CVPixelBuffer?) -> CVPixelBuffer? {
        guard let buffer = dequeue() else { return nil }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)
        guard let context = CGContext(data: base, width: Self.width, height: Self.height,
                                      bitsPerComponent: 8, bytesPerRow: bytesPerRow,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else {
            return nil
        }
        // 转成左上原点，这样可以直接用 UIKit 的绘制 API 和常见坐标。
        context.translateBy(x: 0, y: CGFloat(Self.height))
        context.scaleBy(x: 1, y: -1)
        UIGraphicsPushContext(context)
        defer { UIGraphicsPopContext() }

        Self.background.setFill()
        UIBezierPath(rect: CGRect(x: 0, y: 0, width: Self.width, height: Self.height)).fill()

        switch state.page {
        case .market: drawMarket(state)
        case .hongguo: drawHongguo(state)
        case .detail: drawDetail(state)
        case .player: drawPlayer(state, frame: playerFrame)
        case .workbuddy: drawWorkBuddy(state)
        case .games: drawGames(state)
        case .weather: drawWeather(state)
        }

        if state.keyGuideVisible {
            drawKeyGuide()
        } else if let qrImage = state.qrImage, state.page != .player {
            drawQRLogin(state, image: qrImage)
        }
        if !state.status.isEmpty && !state.keyGuideVisible {
            drawStatus(state.status)
        }
        return buffer
    }

    // MARK: - 应用市场

    /// 极核把件只有上/下键，所以市场画成纵向列表：焦点线性移动、列表跟随滚动，
    /// 不再依赖左右键在网格里换列（之前的 3 列网格在纯上下键下有一半卡片选不到）。
    private func drawMarket(_ state: AppScreenState) {
        drawHeader(title: "应用市场", trailing: accountLine(state))

        let entries = AppMarketCatalog.entries
        let originX: CGFloat = 40
        let originY: CGFloat = 112
        let rowHeight: CGFloat = 92
        let gap: CGFloat = 12
        let width = CGFloat(Self.width) - originX * 2
        let visibleRows = 4

        let maxFirst = max(0, entries.count - visibleRows)
        let first = min(maxFirst, max(0, state.focus - (visibleRows - 1)))

        // 登录已经并进内容入口，所以在「红果短剧」这一行直接显示账号状态。
        let accountBadge = loginBadge(state)
        let workbuddyBadge = state.workbuddy.loggedIn
            ? (state.workbuddy.displayName.isEmpty ? "已登录" : "已登录 · \(state.workbuddy.displayName)")
            : "未登录 · 手机登录"
        for (index, entry) in entries.enumerated() where index >= first && index < first + visibleRows {
            let row = index - first
            let rect = CGRect(x: originX, y: originY + CGFloat(row) * (rowHeight + gap),
                              width: width, height: rowHeight)
            let badge = entry.action.isVideo ? accountBadge
                : (entry.action == .workbuddy ? workbuddyBadge : entry.badge)
            drawMarketRow(entry, in: rect, focused: index == state.focus, badge: badge)
        }

        drawFooterHint("↑↓ 选择（\(min(state.focus + 1, entries.count))/\(entries.count)）· SET 打开 · BACK 返回仪表")
    }

    private func drawMarketRow(_ entry: MarketEntry, in rect: CGRect, focused: Bool, badge: String?) {
        let path = UIBezierPath(roundedRect: rect, cornerRadius: 16)
        (focused ? Self.cardFocused : Self.card).setFill()
        path.fill()

        if focused {
            Self.accent.setStroke()
            path.lineWidth = 3
            path.stroke()
            let bar = CGRect(x: rect.minX + 3, y: rect.minY + 16, width: 6, height: rect.height - 32)
            Self.accent.setFill()
            UIBezierPath(roundedRect: bar, cornerRadius: 3).fill()
        }

        let iconRect = CGRect(x: rect.minX + 26, y: rect.midY - 28, width: 56, height: 56)
        let iconPath = UIBezierPath(roundedRect: iconRect, cornerRadius: 14)
        entry.tint.withAlphaComponent(focused ? 0.95 : 0.75).setFill()
        iconPath.fill()
        let symbol = entry.icon?.withTintColor(.white, renderingMode: .alwaysTemplate)
        drawImage(symbol, in: iconRect.insetBy(dx: 13, dy: 13), contentMode: .scaleAspectFit)

        let textX = iconRect.maxX + 24
        let trailingWidth: CGFloat = 190
        let textWidth = rect.maxX - textX - trailingWidth - 16
        drawText(entry.title, at: CGPoint(x: textX, y: rect.midY - 30),
                 font: .systemFont(ofSize: 26, weight: .semibold), color: .white, width: textWidth)
        drawText(entry.subtitle, at: CGPoint(x: textX, y: rect.midY + 3),
                 font: .systemFont(ofSize: 15, weight: .regular), color: Self.secondary, width: textWidth)

        if focused {
            drawText("SET 打开 ›", at: CGPoint(x: rect.maxX - trailingWidth - 16, y: rect.midY - 11),
                     font: .systemFont(ofSize: 17, weight: .semibold), color: Self.accent,
                     width: trailingWidth, alignment: .right)
        } else if let badge {
            drawText(badge, at: CGPoint(x: rect.maxX - trailingWidth - 16, y: rect.midY - 9),
                     font: .systemFont(ofSize: 14, weight: .medium), color: entry.tint,
                     width: trailingWidth, alignment: .right)
        }
    }

    // MARK: - 红果：左侧栏 + 内容区

    private func drawHongguo(_ state: AppScreenState) {
        let surfaceRect = CGRect(x: Self.sidebarWidth, y: 0,
                                 width: CGFloat(Self.width) - Self.sidebarWidth, height: CGFloat(Self.height))
        Self.surface.setFill()
        UIBezierPath(rect: surfaceRect).fill()
        drawSidebar(state)
        drawHongguoTopBar(state)
        switch state.tab {
        case .recommend: drawRecommend(state)
        case .rank: drawRankList(state)
        case .theater: drawTheater(state)
        case .history: drawHistory(state)
        case .favorites: drawFavorites(state)
        case .reservations: drawReservations(state)
        }
        drawHongguoFooter(state)
    }

    /// 左侧栏：品牌 → 频道 → 底部账号 / 登录。当前频道粉底，焦点白描边。
    private func drawSidebar(_ state: AppScreenState) {
        let width = Self.sidebarWidth
        Self.sidebar.setFill()
        UIBezierPath(rect: CGRect(x: 0, y: 0, width: width, height: CGFloat(Self.height))).fill()
        UIColor(white: 1, alpha: 0.04).setFill()
        UIBezierPath(rect: CGRect(x: width - 1, y: 0, width: 1, height: CGFloat(Self.height))).fill()

        let mark = CGRect(x: 24, y: 20, width: 30, height: 30)
        Self.accent.setFill()
        UIBezierPath(roundedRect: mark, cornerRadius: 9).fill()
        drawSymbol("play.fill", in: mark.insetBy(dx: 9, dy: 9), color: .white)
        drawText("红果短剧", at: CGPoint(x: 63, y: 23), font: .systemFont(ofSize: 21, weight: .bold),
                 color: .white, width: 120)

        for (index, item) in HongguoSidebar.items.enumerated() {
            let rect = CGRect(x: 15, y: 78 + CGFloat(index) * 57, width: width - 30, height: 52)
            drawSidebarRow(rect, symbol: item.symbol, text: item.title,
                           isActive: item.tab == state.tab,
                           focused: state.zone == .sidebar && state.sidebarFocus == index)
        }

        let lineY: CGFloat = 512
        UIColor(white: 1, alpha: 0.08).setFill()
        UIBezierPath(rect: CGRect(x: 15, y: lineY, width: width - 30, height: 1)).fill()
        let loggedIn = state.account?.loggedIn == true
        let accountText = loggedIn
            ? (state.account?.displayName ?? "已登录")
            : (state.coreReady ? "未登录 · 扫码登录" : "核心未就绪")
        drawSidebarRow(CGRect(x: 15, y: 526, width: width - 30, height: 54),
                       symbol: loggedIn ? "person.crop.circle.fill" : "person.crop.circle",
                       text: accountText,
                       isActive: false,
                       focused: state.zone == .sidebar && state.sidebarFocus == HongguoSidebar.accountIndex,
                       dimText: !loggedIn)
    }

    private func drawSidebarRow(_ rect: CGRect, symbol: String, text: String, isActive: Bool, focused: Bool,
                                dimText: Bool = false) {
        let path = UIBezierPath(roundedRect: rect, cornerRadius: 13)
        if isActive && focused {
            UIColor(red: 0.953, green: 0.365, blue: 0.482, alpha: 0.42).setFill()
        } else if isActive {
            Self.accentSoft.setFill()
        } else if focused {
            UIColor(white: 1, alpha: 0.17).setFill()
        }
        if isActive || focused { path.fill() }

        let iconColor: UIColor = focused ? .white : (isActive ? Self.accentText : Self.secondary)
        drawSymbol(symbol, in: CGRect(x: rect.minX + 16, y: rect.midY - 13, width: 26, height: 26), color: iconColor)

        let textColor: UIColor
        if focused {
            textColor = .white
        } else if isActive {
            textColor = Self.accentText
        } else if dimText {
            textColor = Self.tertiary
        } else {
            textColor = Self.secondary
        }
        drawText(text, at: CGPoint(x: rect.minX + 58, y: rect.midY - 12),
                 font: .systemFont(ofSize: 19, weight: isActive || focused ? .bold : .regular),
                 color: textColor, width: rect.width - 70)

        if focused {
            UIColor.white.setStroke()
            path.lineWidth = 2
            path.stroke()
        }
    }

    /// 内容区顶栏：频道标题 + 工具条（榜单子榜 / 历史筛选）+ 右侧核心 / 加载状态。
    private func drawHongguoTopBar(_ state: AppScreenState) {
        let titleFont = UIFont.systemFont(ofSize: 26, weight: .bold)
        let title = state.tab.title
        let titleY: CGFloat = 20
        drawText(title, at: CGPoint(x: Self.contentX, y: titleY), font: titleFont, color: .white, width: 160)

        var trailing = ""
        var trailingColor = Self.tertiary
        if !state.coreReady {
            trailing = state.coreStatus.isEmpty ? "核心未就绪" : state.coreStatus
            trailingColor = Self.accentText
        } else if state.loading {
            trailing = "正在加载…"
        } else if state.loadingMore || state.listLoadingMore {
            trailing = "正在加载更多…"
        } else {
            switch state.tab {
            case .history, .favorites:
                trailing = "\(state.contentCount) 部"
            case .theater:
                trailing = state.theaterDateIndex < state.theaterDays.count ? "\(state.theaterDays[state.theaterDateIndex].label) · \(state.contentCount) 部" : ""
            case .reservations:
                trailing = "\(state.reservationMode == 1 ? "待上线" : "已上线") · \(state.contentCount) 部"
            default:
                break
            }
        }
        if !trailing.isEmpty {
            // 有工具条时右侧只留 260px，免得压到「AI 剧」那一枚。
            let trailingWidth: CGFloat = state.hasToolbar ? 260 : 420
            drawText(trailing, at: CGPoint(x: Self.contentRight - trailingWidth, y: 30),
                     font: .systemFont(ofSize: 14), color: trailingColor, width: trailingWidth, alignment: .right)
        }

        let items = state.toolbarItems
        guard !items.isEmpty else { return }
        let x = Self.contentX + measure(title, font: titleFont) + 32
        // 右侧留给状态文案；日期轴很长时只画焦点附近的那几枚，跟着焦点开窗滚动。
        let available = Self.contentRight - (trailing.isEmpty ? 0 : 260) - x
        let font = UIFont.systemFont(ofSize: 17)
        let widest = items.map { measure($0, font: font) + 36 }.max() ?? 0
        let visible = max(1, min(items.count, Int(available / (widest + 10))))
        let first = min(max(0, state.toolbarFocus - visible / 2), max(0, items.count - visible))
        var chipX = x
        for index in first..<min(items.count, first + visible) {
            let text = items[index]
            let active = index == state.toolbarFocus
            let focused = state.zone == .toolbar && state.toolbarFocus == index
            let width = measure(text, font: font) + 36
            let rect = CGRect(x: chipX, y: 16, width: width, height: 40)
            drawChip(rect, text: text, active: active, focused: focused)
            chipX += width + 10
        }
        if first > 0 || first + visible < items.count {
            let more = first > 0 ? "‹ 更多" : "更多 ›"
            drawText(more, at: CGPoint(x: chipX + 2, y: 26), font: .systemFont(ofSize: 13),
                     color: Self.faint, width: 56)
        }
    }

    /// 工具条上的一个选项。激活态沿用 TV 端 `.history-filter`：粉字、淡粉底、粉描边；
    /// 焦点态另加白描边，两者可以叠加。
    private func drawChip(_ rect: CGRect, text: String, active: Bool, focused: Bool) {
        let path = UIBezierPath(roundedRect: rect, cornerRadius: 12)
        (active ? Self.accent.withAlphaComponent(0.12) : Self.card).setFill()
        path.fill()
        path.lineWidth = 2
        if active {
            Self.accent.setStroke()
            path.stroke()
        }
        let textColor: UIColor = focused ? .white : (active ? Self.accentText : Self.secondary)
        drawText(text, at: CGPoint(x: rect.minX, y: rect.minY + 10),
                 font: .systemFont(ofSize: 17, weight: active ? .semibold : .regular),
                 color: textColor, width: rect.width, alignment: .center)
        if focused {
            UIColor.white.setStroke()
            path.lineWidth = 2
            path.stroke()
        }
    }

    private func drawHongguoFooter(_ state: AppScreenState) {
        let hint: String
        switch state.zone {
        case .sidebar:
            hint = state.sidebarFocus == HongguoSidebar.accountIndex
                ? "↑↓ 选择 · SET 扫码登录 · BACK 返回应用市场"
                : "↑↓ 切换频道 · SET 进入\(state.hasToolbar ? "筛选" : "内容") · BACK 返回应用市场"
        case .toolbar:
            hint = "↑↓ 切换 · ↓ 进入列表 · ↑ 回侧栏 · BACK 回侧栏"
        case .content:
            let count = state.contentCount
            let noun: String
            switch state.tab {
            case .recommend, .rank, .favorites: noun = "查看"
            case .theater, .reservations: noun = Self.contentNoun(state)
            case .history: noun = "继续播放"
            }
            hint = count > 0
                ? "↑↓ 选择（\(min(state.focus + 1, count))/\(count)）· SET \(noun) · ↑ 到顶回侧栏 · BACK 回侧栏"
                : "暂无内容 · BACK 回侧栏"
        }
        drawFooterHint(hint, from: Self.contentX)
    }

    /// 剧场 / 预约页焦点卡的 SET 动作文案：未上线的剧是预约，其余是查看。
    private static func contentNoun(_ state: AppScreenState) -> String {
        let items = state.tab == .theater ? state.theaterItems : state.reservationItems
        guard items.indices.contains(state.focus) else { return "查看" }
        let drama = items[state.focus]
        guard drama.canReserve else { return "查看" }
        return state.isReserved(drama) ? "取消预约" : "预约"
    }

    // MARK: - 剧场 / 预约 / 收藏：海报网格

    /// 网格里的一张卡：海报 + 角标 + 标题 + 一行说明。
    private struct GridCard {
        let drama: HongguoDrama
        let badge: String?
        let badgeColor: UIColor
        let meta: String
    }

    private func drawTheater(_ state: AppScreenState) {
        let cards = state.theaterItems.map { drama -> GridCard in
            if drama.isUpcoming {
                return GridCard(drama: drama, badge: state.isReserved(drama) ? "已预约" : "待上线",
                                badgeColor: state.isReserved(drama) ? Self.accent : Self.heat,
                                meta: [drama.publishText ?? "", Self.episodeLine(drama)].filter { !$0.isEmpty }.joined(separator: " · "))
            }
            return GridCard(drama: drama, badge: nil, badgeColor: Self.accent,
                            meta: ["当日上线", Self.episodeLine(drama)].joined(separator: " · "))
        }
        if cards.isEmpty {
            let message = state.loading ? "正在加载剧场…" : "这一天暂无排播 · 换个日期看看"
            drawCenterMessage(message, besideSidebar: true)
            return
        }
        drawGrid(cards, state: state)
    }

    private func drawReservations(_ state: AppScreenState) {
        let upcoming = state.reservationMode == 1
        let cards = state.reservationItems.map { drama -> GridCard in
            GridCard(drama: drama,
                     badge: !drama.isUpcoming ? "已预约"
                         : (state.isReserved(drama) ? "已预约 · 待上线" : "已取消预约"),
                     badgeColor: state.isReserved(drama) ? Self.accent : Self.faint,
                     meta: [drama.isUpcoming ? (drama.publishText ?? "待上线") : Self.episodeLine(drama),
                            drama.showUpdateFrequency ?? ""].filter { !$0.isEmpty }.joined(separator: " · "))
        }
        if cards.isEmpty {
            let message: String
            if state.loading {
                message = "正在加载预约…"
            } else if state.account?.loggedIn != true {
                message = "登录后查看你的预约 · 侧栏底部「账号」扫码登录"
            } else {
                message = upcoming ? "还没有待上线的预约 · 去剧场挑一部" : "还没有已上线的预约"
            }
            drawCenterMessage(message, besideSidebar: true)
            return
        }
        drawGrid(cards, state: state)
    }

    private func drawFavorites(_ state: AppScreenState) {
        let entries = state.favorites
        if entries.isEmpty {
            drawCenterMessage("还没有收藏 · 在详情页的「收藏」上按 SET", besideSidebar: true)
            return
        }
        let cards = entries.map { entry in
            GridCard(drama: entry.drama, badge: entry.isHistory ? "看过第 \(entry.episode ?? 1) 集" : nil,
                     badgeColor: Self.heat, meta: Self.episodeLine(entry.drama))
        }
        drawGrid(cards, state: state)
    }

    private static func episodeLine(_ drama: HongguoDrama) -> String {
        drama.episodeTotal > 0 ? "共 \(drama.episodeTotal) 集" : ""
    }

    /// 5 列 × 2 行的海报网格，跟随焦点滚动（与推荐页同一套尺寸）。
    private func drawGrid(_ cards: [GridCard], state: AppScreenState) {
        let columns = 5
        let size = CGSize(width: 128, height: 192)
        let gap: CGFloat = 20
        let x0 = Self.sidebarWidth + (CGFloat(Self.width) - Self.sidebarWidth - (CGFloat(columns) * size.width + CGFloat(columns - 1) * gap)) / 2
        let pitch: CGFloat = 228
        let row = state.focus / columns
        let firstRow = max(0, row - 1)

        for (index, card) in cards.enumerated() {
            let itemRow = index / columns
            guard itemRow >= firstRow && itemRow < firstRow + 2 else { continue }
            let column = index % columns
            let rect = CGRect(x: x0 + CGFloat(column) * (size.width + gap),
                              y: 92 + CGFloat(itemRow - firstRow) * pitch,
                              width: size.width, height: size.height)
            let focused = state.zone == .content && index == state.focus
            drawPoster(card.drama, in: rect, focused: focused)
            if let badge = card.badge {
                drawCornerBadge(badge, on: rect, color: card.badgeColor)
            }
            drawText(card.drama.title, at: CGPoint(x: rect.minX, y: rect.maxY + 6),
                     font: .systemFont(ofSize: 15, weight: focused ? .semibold : .regular),
                     color: focused ? .white : Self.secondary, width: rect.width)
            if !card.meta.isEmpty {
                drawText(card.meta, at: CGPoint(x: rect.minX, y: rect.maxY + 28),
                         font: .systemFont(ofSize: 13), color: Self.tertiary, width: rect.width)
            }
        }
    }

    /// 海报左上角的小角标（待上线 / 已预约 / 看过第 N 集）。
    private func drawCornerBadge(_ text: String, on rect: CGRect, color: UIColor) {
        let font = UIFont.systemFont(ofSize: 11, weight: .semibold)
        let width = measure(text, font: font) + 16
        let badge = CGRect(x: rect.minX + 8, y: rect.minY + 8, width: min(width, rect.width - 16), height: 20)
        color.withAlphaComponent(0.92).setFill()
        UIBezierPath(roundedRect: badge, cornerRadius: 6).fill()
        drawText(text, at: CGPoint(x: badge.minX, y: badge.minY + 3),
                 font: font, color: .white, width: badge.width, alignment: .center)
    }

    // MARK: - 推荐：海报网格（5 列 × 2 行，跟随焦点滚动）

    private func drawRecommend(_ state: AppScreenState) {
        let items = state.items
        if items.isEmpty {
            if state.loading {
                drawCenterMessage("正在获取推荐…", besideSidebar: true)
            } else if state.account?.loggedIn != true {
                drawCenterMessage("未登录 · 正在打开扫码登录", besideSidebar: true)
            } else {
                drawCenterMessage("暂无内容 · 检查网络后重试", besideSidebar: true)
            }
            return
        }
        let columns = 5
        let size = CGSize(width: 128, height: 192)
        let gap: CGFloat = 20
        let x0 = Self.sidebarWidth + (CGFloat(Self.width) - Self.sidebarWidth - (CGFloat(columns) * size.width + CGFloat(columns - 1) * gap)) / 2
        let pitch: CGFloat = 228
        let row = state.focus / columns
        let firstRow = max(0, row - 1)

        for (index, drama) in items.enumerated() {
            let itemRow = index / columns
            guard itemRow >= firstRow && itemRow < firstRow + 2 else { continue }
            let column = index % columns
            let rect = CGRect(x: x0 + CGFloat(column) * (size.width + gap),
                              y: 92 + CGFloat(itemRow - firstRow) * pitch,
                              width: size.width, height: size.height)
            let focused = state.zone == .content && index == state.focus
            drawPoster(drama, in: rect, focused: focused)
            drawText(drama.title, at: CGPoint(x: rect.minX, y: rect.maxY + 6),
                     font: .systemFont(ofSize: 15, weight: focused ? .semibold : .regular),
                     color: focused ? .white : Self.secondary, width: rect.width)
        }
    }

    private func drawPoster(_ drama: HongguoDrama, in rect: CGRect, focused: Bool) {
        let path = UIBezierPath(roundedRect: rect, cornerRadius: 10)
        Self.card.setFill()
        path.fill()
        if let image = AppCoverCache.shared.cached(drama.cover) {
            UIGraphicsGetCurrentContext()?.saveGState()
            path.addClip()
            drawImage(image, in: rect, contentMode: .scaleAspectFill)
            UIGraphicsGetCurrentContext()?.restoreGState()
        } else {
            AppCoverCache.shared.load(drama.cover)
            drawText("海报加载中", at: CGPoint(x: rect.minX + 12, y: rect.midY - 8),
                     font: .systemFont(ofSize: 13), color: Self.tertiary, width: rect.width - 24)
        }
        if focused {
            UIColor.white.setStroke()
            path.lineWidth = 3
            path.stroke()
        }
    }

    // MARK: - 排行榜：长卡列表（名次 / 海报 / 标题 / 简介 / 热度）

    private func drawRankList(_ state: AppScreenState) {
        let items = state.items
        if items.isEmpty {
            drawCenterMessage(state.loading ? "正在加载榜单…" : "暂无内容 · 检查网络后重试", besideSidebar: true)
            return
        }
        let visible = 4
        let first = max(0, min(state.focus - (visible - 1), max(0, items.count - visible)))
        for (index, drama) in items.enumerated() where index >= first && index < first + visible {
            let rect = CGRect(x: Self.contentX - 8, y: 88 + CGFloat(index - first) * 110, width: 776, height: 104)
            drawRankRow(drama, rank: index + 1, in: rect,
                        focused: state.zone == .content && index == state.focus)
        }
    }

    private func drawRankRow(_ drama: HongguoDrama, rank: Int, in rect: CGRect, focused: Bool) {
        let path = UIBezierPath(roundedRect: rect, cornerRadius: 12)
        UIColor(white: 1, alpha: focused ? 0.05 : 0).setFill()
        path.fill()
        UIColor(white: 1, alpha: 0.06).setFill()
        UIBezierPath(rect: CGRect(x: rect.minX + 12, y: rect.maxY - 1, width: rect.width - 24, height: 1)).fill()
        if focused {
            UIColor.white.setStroke()
            path.lineWidth = 2
            path.stroke()
        }

        // 名次：前三名红 / 橙 / 黄，其余灰（TV 端 `.rank-row-rank`）
        let rankRect = CGRect(x: rect.minX, y: rect.minY, width: 52, height: rect.height)
        let rankColor = rank >= 1 && rank <= Self.rankColors.count ? Self.rankColors[rank - 1] : Self.rankOther
        let rankFont = UIFont.systemFont(ofSize: rank >= 100 ? 20 : 26, weight: .bold)
        drawText("\(rank)", at: CGPoint(x: rankRect.minX, y: rect.midY - rankFont.lineHeight / 2),
                 font: rankFont, color: focused ? .white : rankColor, width: rankRect.width, alignment: .center)

        let poster = CGRect(x: rect.minX + 60, y: rect.minY + 7, width: 70, height: 90)
        drawPoster(drama, in: poster, focused: false)

        let textX = poster.maxX + 18
        let textWidth = rect.maxX - textX - 150
        drawText(drama.title, at: CGPoint(x: textX, y: rect.minY + 16),
                 font: .systemFont(ofSize: 18, weight: .bold), color: .white, width: textWidth)
        var meta: [String] = []
        if drama.episodeTotal > 0 { meta.append("共 \(drama.episodeTotal) 集") }
        if let tags = drama.tags, !tags.isEmpty { meta.append(tags.prefix(2).joined(separator: " · ")) }
        if !meta.isEmpty {
            drawText(meta.joined(separator: "   "), at: CGPoint(x: textX, y: rect.minY + 46),
                     font: .systemFont(ofSize: 13), color: Self.secondary, width: textWidth)
        }
        if let intro = drama.intro, !intro.isEmpty {
            drawText(intro, at: CGPoint(x: textX, y: rect.minY + 70),
                     font: .systemFont(ofSize: 13), color: Self.faint, width: textWidth)
        }

        var heatText = drama.heat ?? ""
        if heatText.isEmpty, let playCount = drama.playCount, playCount > 0 { heatText = Self.countText(playCount) }
        if !heatText.isEmpty {
            drawText("热度 \(heatText)", at: CGPoint(x: rect.maxX - 150, y: focused ? rect.minY + 20 : rect.midY - 10),
                     font: .systemFont(ofSize: 15, weight: .bold), color: Self.heat, width: 140, alignment: .right)
        }
        if focused {
            let pill = CGRect(x: rect.maxX - 124, y: rect.minY + 54, width: 114, height: 30)
            Self.accent.setFill()
            UIBezierPath(roundedRect: pill, cornerRadius: 9).fill()
            drawText("SET 查看 ›", at: CGPoint(x: pill.minX, y: pill.minY + 6),
                     font: .systemFont(ofSize: 14, weight: .bold), color: .white, width: pill.width, alignment: .center)
        }
    }

    // MARK: - 历史：海报网格 + 进度条 + “继续第 N 集”

    private func drawHistory(_ state: AppScreenState) {
        let entries = state.filteredHistory
        if entries.isEmpty {
            drawCenterMessage(state.history.filter(\.isHistory).isEmpty
                ? "还没有观看记录 · 看过一集后会自动记在这里"
                : "这个筛选下暂无记录", besideSidebar: true)
            return
        }
        let columns = 5
        let size = CGSize(width: 120, height: 180)
        let gap: CGFloat = 24
        let total = CGFloat(columns) * size.width + CGFloat(columns - 1) * gap
        let x0 = Self.sidebarWidth + (CGFloat(Self.width) - Self.sidebarWidth - total) / 2
        let pitch: CGFloat = 236
        let row = state.focus / columns
        let firstRow = max(0, row - 1)

        for (index, entry) in entries.enumerated() {
            let itemRow = index / columns
            guard itemRow >= firstRow && itemRow < firstRow + 2 else { continue }
            let column = index % columns
            let rect = CGRect(x: x0 + CGFloat(column) * (size.width + gap),
                              y: 92 + CGFloat(itemRow - firstRow) * pitch,
                              width: size.width, height: size.height)
            let focused = state.zone == .content && index == state.focus
            drawPoster(entry.drama, in: rect, focused: focused)

            // 进度条贴在海报底边（看了一半的卡片一眼能认出来）
            if !entry.isFinished, entry.progressRatio > 0 {
                let track = CGRect(x: rect.minX + 10, y: rect.maxY - 10, width: rect.width - 20, height: 4)
                UIColor(white: 0, alpha: 0.55).setFill()
                UIBezierPath(roundedRect: track, cornerRadius: 2).fill()
                var filled = track
                filled.size.width = track.width * CGFloat(entry.progressRatio)
                Self.accent.setFill()
                UIBezierPath(roundedRect: filled, cornerRadius: 2).fill()
            }
            if entry.isFinished {
                let label = "已看完"
                let badgeWidth = measure(label, font: .systemFont(ofSize: 11, weight: .semibold)) + 16
                let badge = CGRect(x: rect.maxX - badgeWidth - 8, y: rect.minY + 8, width: badgeWidth, height: 20)
                UIColor(red: 0.047, green: 0.051, blue: 0.071, alpha: 0.82).setFill()
                UIBezierPath(roundedRect: badge, cornerRadius: 6).fill()
                drawText(label, at: CGPoint(x: badge.minX, y: badge.minY + 3),
                         font: .systemFont(ofSize: 11, weight: .semibold), color: .white, width: badge.width, alignment: .center)
            }

            drawText(entry.drama.title, at: CGPoint(x: rect.minX, y: rect.maxY + 6),
                     font: .systemFont(ofSize: 15, weight: .semibold), color: .white, width: rect.width)
            var meta = entry.isFinished ? "已看完 · 第 \(entry.episode ?? 0) 集" : "继续第 \(entry.episode ?? 1) 集"
            if !entry.isFinished, let position = entry.position, position > 1, entry.duration ?? 0 > 0 {
                meta += " · \(Self.clock(position))"
            }
            meta += " · \(Self.relativeTime(entry.lastPlayedAt ?? 0))"
            drawText(meta, at: CGPoint(x: rect.minX, y: rect.maxY + 28),
                     font: .systemFont(ofSize: 13), color: Self.tertiary, width: rect.width)
        }
    }

    // MARK: - WorkBuddy

    /// WorkBuddy 页现在是网页版投屏：整屏就是 `workbuddy.cn/app` 的画面，
    /// 只叠两个小胶囊（标题、状态）和一行底部提示，尽量不挡内容。
    private func drawWorkBuddy(_ state: AppScreenState) {
        if let frame = state.webFrame {
            frame.draw(in: CGRect(x: 0, y: 0, width: Self.width, height: Self.height))
        } else {
            let message: String
            if !state.webStatus.isEmpty {
                message = state.webStatus
            } else if state.webReady {
                message = "网页已加载 · 正在抓取画面…"
            } else {
                message = "正在打开 WorkBuddy 网页…"
            }
            drawCenterMessage(message)
        }

        // TV 式轻量 HUD：网页自己已经画了侧栏、标题、登录入口和输入框，
        // 原生这边不再常驻叠标题/账号/键位三块胶囊——那样会把 TV 版布局挡住。
        // 只有在加载/出错时才在右上角给一条窄提示；焦点也在右下角小条显示，
        // 且只在实际按过 ↑↓ 后出现（见 state.webFocus）。
        if !state.webStatus.isEmpty {
            let text = state.webStatus
            let width = min(520, CGFloat(text.count * 12 + 24))
            let rect = CGRect(x: CGFloat(Self.width) - width - 12, y: 8,
                              width: width, height: 22)
            UIColor(white: 0, alpha: 0.55).setFill()
            UIBezierPath(roundedRect: rect, cornerRadius: 11).fill()
            drawText(text, at: CGPoint(x: rect.minX + 10, y: rect.minY + 4),
                     font: .systemFont(ofSize: 11), color: Self.accent,
                     width: rect.width - 20, alignment: .right)
        }

        if !state.webFocus.isEmpty {
            let width = min(420, CGFloat(state.webFocus.count + 2) * 11 + 22)
            let rect = CGRect(x: CGFloat(Self.width) - width - 12,
                              y: CGFloat(Self.height) - 28,
                              width: width, height: 22)
            UIColor(white: 0, alpha: 0.5).setFill()
            UIBezierPath(roundedRect: rect, cornerRadius: 11).fill()
            drawText(state.webFocus, at: CGPoint(x: rect.minX + 10, y: rect.minY + 4),
                     font: .systemFont(ofSize: 11), color: .white,
                     width: rect.width - 20, alignment: .right)
        }
    }

    // MARK: - 小游戏合集

    private func drawGames(_ state: AppScreenState) {
        let game = state.miniGame
        drawHeader(title: "小游戏合集", trailing: "最高分 \(game.best)", showBack: true)

        if game.phase == .menu {
            let kinds = MiniGameSnapshot.Kind.allCases
            let rowHeight: CGFloat = 118
            let top: CGFloat = 128
            for (index, kind) in kinds.enumerated() {
                let rect = CGRect(x: 56, y: top + CGFloat(index) * rowHeight,
                                  width: CGFloat(Self.width) - 112, height: rowHeight - 16)
                let focused = index == game.menuIndex
                let path = UIBezierPath(roundedRect: rect, cornerRadius: 16)
                (focused ? Self.cardFocused : Self.card).setFill()
                path.fill()
                if focused {
                    Self.accent.setStroke()
                    path.lineWidth = 3
                    path.stroke()
                }
                let symbol: String
                switch kind {
                case .snake: symbol = "circle.grid.3x3.fill"
                case .tetris: symbol = "square.stack.3d.up.fill"
                case .game2048: symbol = "number"
                }
                drawSymbol(symbol, in: CGRect(x: rect.minX + 22, y: rect.midY - 24,
                                              width: 48, height: 48),
                           color: focused ? Self.accent : Self.secondary)
                drawText(kind.title, at: CGPoint(x: rect.minX + 92, y: rect.midY - 34),
                         font: .systemFont(ofSize: 26, weight: .semibold), color: .white, width: 320)
                drawText(kind.subtitle, at: CGPoint(x: rect.minX + 92, y: rect.midY + 4),
                         font: .systemFont(ofSize: 16), color: Self.secondary, width: 560)
            }
            drawFooterHint("↑↓ 选择 · SET 开始 · BACK 回应用市场")
            return
        }

        // 游戏中：左侧棋盘 + 右侧说明。
        let boardRect = CGRect(x: 56, y: 116, width: 660, height: 430)
        UIColor(white: 0, alpha: 0.35).setFill()
        UIBezierPath(roundedRect: boardRect, cornerRadius: 18).fill()

        let cols = max(1, game.cols)
        let rows = max(1, game.rows)
        let cell = min((boardRect.width - 32) / CGFloat(cols),
                       (boardRect.height - 32) / CGFloat(rows))
        let gridWidth = cell * CGFloat(cols)
        let gridHeight = cell * CGFloat(rows)
        let originX = boardRect.midX - gridWidth / 2
        let originY = boardRect.midY - gridHeight / 2

        for row in 0..<rows {
            for col in 0..<cols {
                let index = row * cols + col
                let rect = CGRect(x: originX + CGFloat(col) * cell + 1,
                                  y: originY + CGFloat(row) * cell + 1,
                                  width: cell - 2, height: cell - 2)
                let value = index < game.cells.count ? game.cells[index] : 0
                var fill = UIColor(white: 1, alpha: 0.05)
                var text = ""
                switch game.kind {
                case .snake:
                    if value == 1 { fill = Self.accent.withAlphaComponent(0.7) }
                    else if value == 2 { fill = Self.accent }
                    else if value == 3 { fill = Self.heat }
                case .tetris:
                    if value > 0 {
                        let palette: [UIColor] = [.systemTeal, .systemBlue, .systemOrange,
                                                  .systemYellow, .systemGreen, .systemPurple, .systemRed]
                        fill = palette[(value - 1) % palette.count].withAlphaComponent(0.85)
                    }
                case .game2048:
                    if value > 0 {
                        text = "\(value)"
                        let level = Int(log2(Double(value)))
                        let tints: [UIColor] = [.systemGray3, .systemGray2, .systemTeal, .systemBlue,
                                                .systemGreen, .systemOrange, .systemRed, .systemPurple]
                        fill = tints[min(level, tints.count - 1)].withAlphaComponent(0.88)
                    }
                }
                fill.setFill()
                UIBezierPath(roundedRect: rect, cornerRadius: min(8, cell / 4)).fill()
                if !text.isEmpty {
                    let size: CGFloat = value >= 100 ? 24 : value >= 10 ? 30 : 34
                    drawText(text, at: CGPoint(x: rect.minX, y: rect.midY - size / 2 - 2),
                             font: .systemFont(ofSize: size, weight: .bold), color: .white,
                             width: rect.width, alignment: .center)
                }
            }
        }

        let infoX: CGFloat = 748
        drawText("得分", at: CGPoint(x: infoX, y: 152), font: .systemFont(ofSize: 17),
                 color: Self.secondary, width: 220)
        drawText("\(game.score)", at: CGPoint(x: infoX, y: 182),
                 font: .systemFont(ofSize: 48, weight: .bold), color: .white, width: 220)
        drawText("最高分", at: CGPoint(x: infoX, y: 250), font: .systemFont(ofSize: 17),
                 color: Self.secondary, width: 220)
        drawText("\(game.best)", at: CGPoint(x: infoX, y: 278),
                 font: .systemFont(ofSize: 30, weight: .semibold), color: Self.accent, width: 220)
        if game.kind == .tetris {
            drawText("下一个", at: CGPoint(x: infoX, y: 350), font: .systemFont(ofSize: 17),
                     color: Self.secondary, width: 220)
            let palette: [UIColor] = [.systemTeal, .systemBlue, .systemOrange,
                                      .systemYellow, .systemGreen, .systemPurple, .systemRed]
            let color = palette[(game.nextPiece) % palette.count]
            color.withAlphaComponent(0.85).setFill()
            UIBezierPath(roundedRect: CGRect(x: infoX, y: 382, width: 64, height: 64),
                         cornerRadius: 12).fill()
        }
        if game.paused {
            drawText("已暂停", at: CGPoint(x: infoX, y: 470), font: .systemFont(ofSize: 22, weight: .semibold),
                     color: Self.heat, width: 220)
        } else if game.over {
            drawText("游戏结束", at: CGPoint(x: infoX, y: 470), font: .systemFont(ofSize: 22, weight: .semibold),
                     color: Self.accent, width: 220)
        }
        drawFooterHint(game.status)
    }

    // MARK: - 天气空气

    private func drawWeather(_ state: AppScreenState) {
        let weather = state.weather
        drawHeader(title: "天气空气", trailing: weather.updatedAt.isEmpty ? "" : "更新 \(weather.updatedAt)", showBack: true)

        if weather.days.isEmpty && !weather.status.isEmpty {
            drawCenterMessage(weather.status)
            drawFooterHint("↑↓ 切换城市 · SET 重新获取 · BACK 回应用市场")
            return
        }

        // 当前天气主卡
        let main = CGRect(x: 56, y: 116, width: 600, height: 300)
        UIColor(white: 1, alpha: 0.05).setFill()
        UIBezierPath(roundedRect: main, cornerRadius: 20).fill()

        drawText(weather.city, at: CGPoint(x: main.minX + 28, y: main.minY + 24),
                 font: .systemFont(ofSize: 26, weight: .semibold), color: .white, width: 300)
        drawText("\(weather.temperature)°", at: CGPoint(x: main.minX + 28, y: main.minY + 66),
                 font: .systemFont(ofSize: 92, weight: .bold), color: .white, width: 320)
        drawText(weather.condition, at: CGPoint(x: main.minX + 32, y: main.minY + 180),
                 font: .systemFont(ofSize: 26, weight: .medium), color: Self.accent, width: 300)
        drawText("体感 \(weather.feelsLike)° · 湿度 \(weather.humidity)% · 风速 \(weather.wind)km/h",
                 at: CGPoint(x: main.minX + 32, y: main.minY + 224),
                 font: .systemFont(ofSize: 17), color: Self.secondary, width: 540)
        drawSymbol(weather.symbol, in: CGRect(x: main.maxX - 170, y: main.minY + 40,
                                              width: 128, height: 128), color: Self.accent)

        // 空气质量卡
        let air = CGRect(x: 680, y: 116, width: CGFloat(Self.width) - 736, height: 300)
        UIColor(white: 1, alpha: 0.05).setFill()
        UIBezierPath(roundedRect: air, cornerRadius: 20).fill()
        drawText("空气质量", at: CGPoint(x: air.minX + 24, y: air.minY + 24),
                 font: .systemFont(ofSize: 20, weight: .semibold), color: .white, width: 200)
        let aqiColor = weather.aqiColor
        UIColor(red: aqiColor.r, green: aqiColor.g, blue: aqiColor.b, alpha: 1).setFill()
        UIBezierPath(roundedRect: CGRect(x: air.minX + 24, y: air.minY + 74, width: 200, height: 62),
                     cornerRadius: 14).fill()
        drawText("AQI \(weather.aqi)  \(weather.aqiText)", at: CGPoint(x: air.minX + 38, y: air.minY + 92),
                 font: .systemFont(ofSize: 22, weight: .bold), color: .white, width: 180)
        drawText(String(format: "PM2.5  %.0f μg/m³", weather.pm25),
                 at: CGPoint(x: air.minX + 24, y: air.minY + 162),
                 font: .systemFont(ofSize: 18), color: Self.secondary, width: 240)
        drawText(String(format: "PM10   %.0f μg/m³", weather.pm10),
                 at: CGPoint(x: air.minX + 24, y: air.minY + 196),
                 font: .systemFont(ofSize: 18), color: Self.secondary, width: 240)
        if weather.isLocating {
            drawText("正在定位…", at: CGPoint(x: air.minX + 24, y: air.minY + 244),
                     font: .systemFont(ofSize: 15), color: Self.tertiary, width: 240)
        }

        // 三天预报
        drawText("未来三天", at: CGPoint(x: 56, y: 448), font: .systemFont(ofSize: 20, weight: .semibold),
                 color: .white, width: 200)
        let cardWidth: CGFloat = 270
        let gap: CGFloat = 18
        for (index, day) in weather.days.enumerated() {
            let rect = CGRect(x: 56 + CGFloat(index) * (cardWidth + gap), y: 482,
                              width: cardWidth, height: 68)
            UIColor(white: 1, alpha: 0.06).setFill()
            UIBezierPath(roundedRect: rect, cornerRadius: 12).fill()
            let label = index == 0 ? "今天" : index == 1 ? "明天" : shortDate(day.date)
            drawText(label, at: CGPoint(x: rect.minX + 14, y: rect.minY + 10),
                     font: .systemFont(ofSize: 15, weight: .medium), color: Self.secondary, width: 90)
            drawText("\(day.low)° / \(day.high)°", at: CGPoint(x: rect.minX + 14, y: rect.minY + 34),
                     font: .systemFont(ofSize: 20, weight: .semibold), color: .white, width: 150)
            drawSymbol(Self.conditionSymbol(day.code), in: CGRect(x: rect.maxX - 54, y: rect.minY + 16,
                                                                  width: 40, height: 40),
                       color: Self.accent)
        }

        drawFooterHint(weather.status.isEmpty
            ? "↑↓ 切换城市 · SET 重新获取 · BACK 回应用市场"
            : weather.status)
    }

    private static func conditionSymbol(_ code: Int) -> String {
        switch code {
        case 0: return "sun.fill"
        case 1, 2: return "cloud.sun.fill"
        case 3: return "cloud.fill"
        case 45, 48: return "cloud.fog.fill"
        case 51...57, 80...82: return "cloud.drizzle.fill"
        case 61...67: return "cloud.rain.fill"
        case 71...77, 85, 86: return "cloud.snow.fill"
        case 95...99: return "cloud.bolt.rain.fill"
        default: return "cloud.fill"
        }
    }

    private func shortDate(_ date: String) -> String {
        let parts = date.split(separator: "-")
        guard parts.count == 3 else { return date }
        return "\(parts[1])/\(parts[2])"
    }

    // MARK: - 播放

    private func drawPlayer(_ state: AppScreenState, frame: CVPixelBuffer?) {
        if let frame {
            let image = Self.image(from: frame)
            if let image {
                let target = Self.aspectFit(size: image.size,
                                            in: CGRect(x: 0, y: 0, width: Self.width, height: Self.height))
                drawImage(image, in: target, contentMode: .scaleAspectFit)
            }
        } else {
            drawCenterMessage(state.loading ? "正在准备播放…" : "等待画面")
        }

        let title = state.selected?.title ?? "红果短剧"
        let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                                  colors: [UIColor(white: 0, alpha: 0.75).cgColor,
                                           UIColor(white: 0, alpha: 0).cgColor] as CFArray,
                                  locations: [0, 1])
        if let gradient, let ctx = UIGraphicsGetCurrentContext() {
            ctx.saveGState()
            ctx.drawLinearGradient(gradient, start: CGPoint(x: 0, y: 0),
                                   end: CGPoint(x: 0, y: 96), options: [])
            ctx.restoreGState()
        }
        drawText("\(title) · 第 \(state.episode) 集", at: CGPoint(x: 32, y: 25),
                 font: .systemFont(ofSize: 24, weight: .semibold), color: .white, width: 760)

        let bar = CGRect(x: 32, y: 566, width: CGFloat(Self.width) - 64, height: 6)
        UIColor(white: 1, alpha: 0.25).setFill()
        UIBezierPath(roundedRect: bar, cornerRadius: 3).fill()
        let filled = CGRect(x: bar.minX, y: bar.minY,
                            width: bar.width * CGFloat(max(0, min(1, state.progress))), height: bar.height)
        Self.accent.setFill()
        UIBezierPath(roundedRect: filled, cornerRadius: 3).fill()

        drawText(state.playing ? "▶ 播放中" : "❚❚ 暂停", at: CGPoint(x: 32, y: 520),
                 font: .systemFont(ofSize: 16, weight: .medium), color: .white, width: 300)
        drawText("SET 播放/暂停 · ↑↓ 切集 · BACK 返回详情", at: CGPoint(x: 300, y: 522),
                 font: .systemFont(ofSize: 14), color: Self.secondary, width: 690)
    }

    // MARK: - 详情

    private func drawDetail(_ state: AppScreenState) {
        guard let drama = state.selected else { return }
        let total = max(1, drama.episodeTotal)
        let episode = min(state.episode, total)
        drawHeader(title: drama.title, trailing: accountLine(state), showBack: true)

        let poster = CGRect(x: 40, y: 108, width: 240, height: 320)
        drawPoster(drama, in: poster, focused: false)

        // 左边是剧情信息，右边一列是操作菜单（把件只有上下键，操作只能竖着排）。
        let textX = poster.maxX + 28
        let textWidth: CGFloat = 420
        var y: CGFloat = 116

        drawText(drama.title, at: CGPoint(x: textX, y: y), font: .systemFont(ofSize: 32, weight: .bold),
                 color: .white, width: textWidth)
        y += 46

        var meta: [String] = []
        if let score = drama.score, !score.isEmpty { meta.append("评分 \(score)") }
        if drama.episodeTotal > 0 { meta.append("共 \(drama.episodeTotal) 集" ) }
        if drama.isUpcoming { meta.append(drama.publishText ?? "待上线") }
        if let tags = drama.tags, !tags.isEmpty { meta.append(tags.prefix(2).joined(separator: " · ")) }
        drawText(meta.joined(separator: "   "), at: CGPoint(x: textX, y: y),
                 font: .systemFont(ofSize: 16), color: Self.secondary, width: textWidth)
        y += 30

        if let intro = drama.intro, !intro.isEmpty {
            drawText(intro, at: CGPoint(x: textX, y: y), font: .systemFont(ofSize: 15),
                     color: Self.tertiary, width: textWidth, maxLines: 6)
        }

        let menuX: CGFloat = 752
        let menuWidth: CGFloat = 232
        let rows = state.detailRows
        let focusedIndex = min(max(0, state.detailRow), rows.count - 1)
        var menuY: CGFloat = 112
        for (index, row) in rows.enumerated() {
            let rect = CGRect(x: menuX, y: menuY, width: menuWidth, height: 54)
            let focused = index == focusedIndex
            switch row {
            case .play:
                let resume = state.resumePosition > 0
                drawMenuRow(rect, focused: focused, prominent: true,
                            text: (resume ? "▶ 续播第 \(episode) 集" : "▶ 播放第 \(episode) 集"),
                            detail: "")
            case .favorite:
                let saved = state.isFavorite(drama.seriesID)
                drawMenuRow(rect, focused: focused, prominent: false,
                            text: saved ? "已收藏" : "收藏",
                            detail: saved ? "SET 取消" : "SET 收藏")
            case .reserve:
                let reserved = state.isReserved(drama)
                drawMenuRow(rect, focused: focused, prominent: false,
                            text: reserved ? "已预约" : "预约上线提醒",
                            detail: reserved ? "SET 取消预约" : "SET 预约")
            case .episode:
                drawMenuRow(rect, focused: focused, prominent: false,
                            text: "选集", detail: "第 \(episode) / \(total) 集")
            }
            menuY += 64
        }

        if state.resumePosition > 0 {
            drawText("上次看到 \(Self.clock(state.resumePosition))，从这里接着播", at: CGPoint(x: menuX, y: menuY + 4),
                     font: .systemFont(ofSize: 14), color: Self.secondary, width: menuWidth, maxLines: 2)
        } else if state.loading {
            drawText("正在加载详情…", at: CGPoint(x: menuX, y: menuY + 4),
                     font: .systemFont(ofSize: 14), color: Self.tertiary, width: menuWidth)
        }

        let hint: String
        switch rows[focusedIndex] {
        case .play:
            hint = "SET 播放 · ↑↓ 选择操作 · BACK 返回列表"
        case .favorite:
            hint = state.isFavorite(drama.seriesID)
                ? "SET 取消收藏 · ↑↓ 选择操作 · BACK 返回列表"
                : "SET 收藏到本机 · ↑↓ 选择操作 · BACK 返回列表"
        case .reserve:
            hint = state.isReserved(drama)
                ? "SET 取消预约 · ↑↓ 选择操作 · BACK 返回列表"
                : "SET 预约，上线后在「我的预约」里看 · ↑↓ 选择操作 · BACK 返回列表"
        case .episode:
            hint = "↑↓ 选集（第 \(episode)/\(total) 集）· SET 播放该集 · BACK 回到操作菜单"
        }
        drawFooterHint(hint)
    }

    /// 详情页菜单的一行。`prominent` 是主按钮（播放），其余是普通卡片；焦点加白描边。
    private func drawMenuRow(_ rect: CGRect, focused: Bool, prominent: Bool, text: String, detail: String) {
        let path = UIBezierPath(roundedRect: rect, cornerRadius: prominent ? 27 : 14)
        if prominent {
            (focused ? Self.accent : Self.accent.withAlphaComponent(0.78)).setFill()
        } else {
            (focused ? Self.cardFocused : Self.card).setFill()
        }
        path.fill()
        if focused {
            UIColor.white.setStroke()
            path.lineWidth = 2
            path.stroke()
        }

        if prominent {
            drawText(text, at: CGPoint(x: rect.minX + 22, y: rect.minY + 16),
                     font: .systemFont(ofSize: 19, weight: .semibold), color: .white,
                     width: rect.width - 40, alignment: .center)
            return
        }
        let textColor: UIColor = focused ? .white : Self.secondary
        drawText(text, at: CGPoint(x: rect.minX + 18, y: rect.minY + 16),
                 font: .systemFont(ofSize: 17, weight: focused ? .semibold : .regular),
                 color: textColor, width: rect.width * 0.55)
        drawText(detail, at: CGPoint(x: rect.minX + rect.width * 0.5, y: rect.minY + 18),
                 font: .systemFont(ofSize: 14), color: focused ? .white : Self.tertiary,
                 width: rect.width * 0.5 - 18, alignment: .right)
    }

    // MARK: - 登录

    private func drawQRLogin(_ state: AppScreenState, image: UIImage) {
        UIColor(white: 0, alpha: 0.72).setFill()
        UIBezierPath(rect: CGRect(x: 0, y: 0, width: Self.width, height: Self.height)).fill()

        let panel = CGRect(x: 322, y: 92, width: 380, height: 420)
        UIColor(white: 0.09, alpha: 0.98).setFill()
        UIBezierPath(roundedRect: panel, cornerRadius: 22).fill()

        drawText("扫码登录红果", at: CGPoint(x: panel.minX + 32, y: panel.minY + 28),
                 font: .systemFont(ofSize: 24, weight: .bold), color: .white, width: panel.width - 64)

        let qrRect = CGRect(x: panel.midX - 130, y: panel.minY + 84, width: 260, height: 260)
        UIColor.white.setFill()
        UIBezierPath(roundedRect: qrRect, cornerRadius: 12).fill()
        drawImage(image, in: qrRect.insetBy(dx: 10, dy: 10), contentMode: .scaleAspectFit)

        let hint: String
        switch state.qrState {
        case "pending": hint = state.loginResumesPlayback ? "用手机红果 App 扫码，登录后自动接着播" : "用手机红果 App 扫码登录"
        case "scanned": hint = "已扫码，请在手机上确认"
        case "expired": hint = "二维码已失效，按 SET 刷新"
        default: hint = "正在生成二维码…"
        }
        drawText(hint, at: CGPoint(x: panel.minX + 32, y: panel.maxY - 56),
                 font: .systemFont(ofSize: 16), color: Self.secondary, width: panel.width - 64)
    }

    // MARK: - 公共绘制

    private func drawHeader(title: String, trailing: String, showBack: Bool = false) {
        UIColor(red: 0.078, green: 0.086, blue: 0.11, alpha: 1).setFill()
        UIBezierPath(rect: CGRect(x: 0, y: 0, width: Self.width, height: 88)).fill()

        var x: CGFloat = 40
        if showBack {
            drawText("‹", at: CGPoint(x: 36, y: 22), font: .systemFont(ofSize: 34, weight: .medium),
                     color: Self.secondary, width: 24)
            x = 72
        }
        drawText(title, at: CGPoint(x: x, y: 26), font: .systemFont(ofSize: 30, weight: .bold),
                 color: .white, width: 640)
        let width = CGFloat(Self.width) - 40 - 300
        drawText(trailing, at: CGPoint(x: CGFloat(Self.width) - 40 - width, y: 34),
                 font: .systemFont(ofSize: 15), color: Self.secondary, width: width, alignment: .right)
    }

    /// - Parameter from: 起始 x。红果页要避开 200px 左侧栏，从内容区起排。
    private func drawFooterHint(_ text: String, from x: CGFloat = 40) {
        drawText(text, at: CGPoint(x: x, y: Self.footerY),
                 font: .systemFont(ofSize: 14), color: Self.faint, width: CGFloat(Self.width) - x - 24)
    }

    private func drawStatus(_ text: String) {
        let rect = CGRect(x: 40, y: CGFloat(Self.height) - 66, width: CGFloat(Self.width) - 80, height: 30)
        UIColor(white: 0, alpha: 0.55).setFill()
        UIBezierPath(roundedRect: rect, cornerRadius: 15).fill()
        drawText(text, at: CGPoint(x: rect.minX + 14, y: rect.minY + 6),
                 font: .systemFont(ofSize: 14), color: .white, width: rect.width - 28)
    }

    /// - Parameter besideSidebar: 红果页有 200px 左侧栏，居中要按内容区算而不是整屏。
    private func drawCenterMessage(_ text: String, besideSidebar: Bool = false) {
        let x = besideSidebar ? Self.sidebarWidth : 0
        let width = CGFloat(Self.width) - x
        drawText(text, at: CGPoint(x: x, y: CGFloat(Self.height) / 2 - 12),
                 font: .systemFont(ofSize: 20), color: Self.secondary, width: width, alignment: .center)
    }

    private func drawKeyGuide() {
        UIColor(white: 0, alpha: 0.86).setFill()
        UIBezierPath(rect: CGRect(x: 0, y: 0, width: Self.width, height: Self.height)).fill()

        drawText("按键操作", at: CGPoint(x: 56, y: 44), font: .systemFont(ofSize: 30, weight: .bold),
                 color: .white, width: 400)

        // 11 行 × 40px：从 96 排到 600 以内，不能压到底部那行「按 BACK 关闭」。
        let rows = AppMarketCatalog.keyGuide()
        let pitch: CGFloat = 40
        let top: CGFloat = 92
        for (index, (key, description)) in rows.enumerated() {
            let y = top + CGFloat(index) * pitch
            let keyRect = CGRect(x: 56, y: y, width: 150, height: 36)
            UIColor(white: 1, alpha: 0.12).setFill()
            UIBezierPath(roundedRect: keyRect, cornerRadius: 9).fill()
            drawText(key, at: CGPoint(x: keyRect.minX + 12, y: keyRect.minY + 8),
                     font: .systemFont(ofSize: 15, weight: .medium), color: .white, width: keyRect.width - 20)
            drawText(description, at: CGPoint(x: 222, y: y + 7),
                     font: .systemFont(ofSize: 16), color: Self.secondary, width: 748)
        }

        drawText("按 BACK 或 SET 关闭", at: CGPoint(x: 56, y: top + CGFloat(rows.count) * pitch + 10),
                 font: .systemFont(ofSize: 15), color: Self.tertiary, width: 600)
    }

    private func accountLine(_ state: AppScreenState) -> String {
        guard state.coreReady else {
            return state.coreStatus.isEmpty ? "核心未就绪" : state.coreStatus
        }
        if let account = state.account, account.loggedIn {
            return account.displayName
        }
        return "未登录 · 进片库自动扫码"
    }

    /// 市场行右侧的登录状态。登录已并入内容入口，不再有独立的「红果账号」项。
    private func loginBadge(_ state: AppScreenState) -> String? {
        guard state.coreReady, let account = state.account else { return nil }
        return account.loggedIn ? "已登录 · \(account.displayName)" : "未登录 · 需扫码"
    }

    /// 符号图按「名字 | 字号 | 颜色」缓存：每帧要画十来个，不必每次重新渲染模板图。
    private let symbolCache = NSCache<NSString, UIImage>()

    private func drawSymbol(_ name: String, in rect: CGRect, color: UIColor) {
        let pointSize = min(rect.width, rect.height)
        let key = "\(name)|\(pointSize)|\(color.description)" as NSString
        let tinted = symbolCache.object(forKey: key) ?? {
            let configuration = UIImage.SymbolConfiguration(pointSize: pointSize, weight: .semibold)
            let symbol = UIImage(systemName: name, withConfiguration: configuration) ?? UIImage(systemName: name)
            guard let symbol else { return nil }
            let image = symbol.withTintColor(color, renderingMode: .alwaysTemplate)
            symbolCache.setObject(image, forKey: key)
            return image
        }()
        guard let tinted else { return }
        drawImage(tinted, in: rect, contentMode: .scaleAspectFit)
    }

    private func measure(_ text: String, font: UIFont) -> CGFloat {
        (text as NSString).size(withAttributes: [.font: font]).width
    }

    /// 把播放量按 TV 端习惯缩成「1.2亿 / 3.4万」。
    private static func countText(_ value: Int64) -> String {
        if value >= 100_000_000 {
            return String(format: "%.1f亿", Double(value) / 100_000_000)
        }
        if value >= 10_000 {
            return String(format: "%.1f万", Double(value) / 10_000)
        }
        return "\(value)"
    }

    /// 秒数转 mm:ss / h:mm:ss。
    static func clock(_ seconds: Double) -> String {
        let total = Int(max(0, seconds).rounded())
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        return hours > 0 ? String(format: "%d:%02d:%02d", hours, minutes, secs) : String(format: "%02d:%02d", minutes, secs)
    }

    /// 毫秒时间戳转「刚刚 / N 分钟前 / N 小时前 / N 天前 / M月d日」。
    static func relativeTime(_ millis: Int64) -> String {
        guard millis > 0 else { return "" }
        let date = Date(timeIntervalSince1970: Double(millis) / 1000)
        let delta = Date().timeIntervalSince(date)
        if delta < 60 { return "刚刚" }
        if delta < 3600 { return "\(Int(delta / 60)) 分钟前" }
        if delta < 86_400 { return "\(Int(delta / 3600)) 小时前" }
        if delta < 86_400 * 7 { return "\(Int(delta / 86_400)) 天前" }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "M月d日"
        return formatter.string(from: date)
    }

    private func drawText(_ text: String, at point: CGPoint, font: UIFont, color: UIColor,
                          width: CGFloat, alignment: NSTextAlignment = .left, maxLines: Int = 1) {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = alignment
        paragraph.lineBreakMode = maxLines > 1 ? .byTruncatingTail : .byTruncatingTail
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: color,
            .paragraphStyle: paragraph,
        ]
        let height = CGFloat(maxLines) * font.lineHeight
        (text as NSString).draw(in: CGRect(x: point.x, y: point.y, width: width, height: height),
                                withAttributes: attributes)
    }

    private enum ContentMode { case scaleAspectFill, scaleAspectFit }

    private func drawImage(_ image: UIImage?, in rect: CGRect, contentMode: ContentMode = .scaleAspectFit) {
        guard let image, let cgImage = image.cgImage else { return }
        let sourceSize = CGSize(width: cgImage.width, height: cgImage.height)
        let target: CGRect
        switch contentMode {
        case .scaleAspectFit: target = Self.aspectFit(size: sourceSize, in: rect)
        case .scaleAspectFill: target = Self.aspectFill(size: sourceSize, in: rect)
        }
        // UIImage.draw 已经处理方向与翻转，直接用当前 UIKit 上下文绘制。
        UIImage(cgImage: cgImage, scale: 1, orientation: image.imageOrientation).draw(in: target)
    }

    private static func aspectFit(size: CGSize, in rect: CGRect) -> CGRect {
        guard size.width > 0, size.height > 0 else { return rect }
        let scale = min(rect.width / size.width, rect.height / size.height)
        let width = size.width * scale
        let height = size.height * scale
        return CGRect(x: rect.midX - width / 2, y: rect.midY - height / 2, width: width, height: height)
    }

    private static func aspectFill(size: CGSize, in rect: CGRect) -> CGRect {
        guard size.width > 0, size.height > 0 else { return rect }
        let scale = max(rect.width / size.width, rect.height / size.height)
        let width = size.width * scale
        let height = size.height * scale
        return CGRect(x: rect.midX - width / 2, y: rect.midY - height / 2, width: width, height: height)
    }

    private static func image(from buffer: CVPixelBuffer) -> UIImage? {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        var cgImage: CGImage?
        VTCreateCGImageFromCVPixelBuffer(buffer, options: nil, imageOut: &cgImage)
        guard let cgImage else { return nil }
        return UIImage(cgImage: cgImage)
    }

    private func dequeue() -> CVPixelBuffer? {
        guard let pool else { return nil }
        var buffer: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &buffer) == kCVReturnSuccess else {
            return nil
        }
        return buffer
    }
}
