import CoreVideo
import UIKit

/// 应用市场在仪表上的运行时：维护页面状态、消费把件按键、产出 1024×600 画面。
///
/// 生命周期由 `NativeReceiver` 驱动：应用前台时按键不再注入 CarPlay，
/// 而是交给这里；`ZeehoOutput` 每帧向 `currentFrame()` 取画面。
final class AppScreenHost {
    static let shared = AppScreenHost()

    private let api = HongguoAPI()
    private let bridge = HongguoCoreBridge.shared
    private let renderer = AppScreenRenderer()
    private let player = HongguoPlayer()

    private var state = AppScreenState()
    private var frame: CVPixelBuffer?
    private let frameLock = NSLock()

    private(set) var isActive = false
    private var ticker: Timer?
    private var qrTask: Task<Void, Never>?
    private var qrID: String?
    /// 二维码异常日志去重：轮询每 2 秒一次，同一个问题只记一条。
    private var qrLastIssueKey = ""
    private var statusWork: DispatchWorkItem?
    private var webStatusToken: UUID?

    var onLog: ((String) -> Void)?
    var onActiveChange: ((Bool) -> Void)?

    /// 核心还在启动时要执行的动作。核心就绪后自动补跑，避免用户按了一次
    /// “红果短剧”只得到一句“核心未启动”、页面停在空列表里。
    private var pendingAction: (() -> Void)?
    /// 登录成功后要自动继续的动作（播放某一集）。登录与刷剧合并后，
    /// 未登录点播放不再是“播放准备失败”，而是先扫码、扫完自动接着播。
    private var pendingAfterLogin: (() -> Void)?
    /// 本次进市场已经登录过一次。避免「登录成功 → 刷新片库 → 又判成未登录 → 再弹码」的死循环。
    private var didCompleteLogin = false

    // MARK: 红果页数据缓存

    /// 推荐流：侧栏来回切频道不该每次都重拉，各频道第一次进才取，之后用缓存。
    private var recommendCache: [HongguoDrama] = []
    private var recommendHasMore = false
    private var recommendOffset = 0
    private var recommendSessionID: String?
    private var recommendCell: String?
    private var recommendPlan: String?
    /// 榜单按子榜 path 缓存（每个子榜一整页，没有续页）。
    private var rankCache: [String: [HongguoDrama]] = [:]
    /// 剧场续页游标：`offset` 走当日已上线段，`subscribeOffset` 进入待上线段后才出现。
    private var theaterOffset = 0
    private var theaterSubscribeOffset: Int?
    /// 剧场页当前正在请求的日期，响应回来时核对，避免切了日期还把旧数据画上去。
    private var theaterDate: String?
    /// 预约列表续页：首页不带 `session_id`，续页带回上一页给的值。
    private var reservationOffset = 0
    private var reservationSessionID: String?
    /// 剧场 / 预约的整页缓存：来回切频道、路过时用缓存直接显示，不再打上游。
    /// 写操作（预约 / 取消 / 登录刷新）传 force 跳过缓存。
    private var theaterCache: [String: (items: [HongguoDrama], days: [HongguoCalendarDay],
                                        dateIndex: Int, hasMore: Bool, offset: Int,
                                        subscribeOffset: Int?)] = [:]
    private var reservationCache: [String: (items: [HongguoDrama], hasMore: Bool,
                                            offset: Int, sessionID: String?)] = [:]
    /// 本地记录库是磁盘快照，切页节流 1 秒即可；写操作后仍会立刻重读。
    private var lastLibraryFetch = Date.distantPast

    /// 当前正在播的那一集的 vid，写历史时要用。
    private var playingVideoID: String?
    /// 本次起播已经解出画面并写过一次历史。真正的“看过”以它为准。
    private var historyRecorded = false
    /// 本次进市场已经读过一次本地记录库。
    private var libraryLoaded = false

    init() {
        player.onEnded = { [weak self] in
            guard let self, self.isActive else { return }
            // 末集播完先落一笔 completed，再切下一集；切集时不再覆盖这条。
            self.saveProgress(completed: true)
            self.playNextEpisode()
        }
        player.onFailed = { [weak self] message in
            guard let self, self.isActive else { return }
            self.showStatus("播放中断：\(message)")
        }
        player.onProgress = { [weak self] _, _ in
            guard let self, self.isActive, self.state.page == .player else { return }
            self.saveProgress()
        }
        AppCoverCache.shared.onLoaded = { [weak self] in
            guard let self, self.isActive else { return }
            self.render()
        }

        // WorkBuddy：账号与语音都在它自己那边，这里只负责把它推来的快照画出去，
        // 以及把“打开红果 / 下一集”这类指令真正执行掉。
        WorkBuddyHost.shared.onUpdate = { [weak self] in
            guard let self else { return }
            self.state.workbuddy = WorkBuddyHost.shared.snapshot
            if self.isActive { self.render() }
        }
        WorkBuddyHost.shared.onCommand = { [weak self] command in
            self?.perform(command)
        }
        WorkBuddyHost.shared.onLog = { [weak self] message in
            self?.onLog?(message)
        }

        // WorkBuddy 页现在是 `workbuddy.cn/app` 的网页投屏：网页自己渲染，
        // 这里只接收抓下来的 1024×600 帧并转给渲染器。
        let web = WorkBuddyWeb.shared
        web.onFrame = { [weak self] image in
            guard let self else { return }
            self.state.webFrame = image
            if self.isActive, self.state.page == .workbuddy { self.render() }
        }
        // 用订阅而不是单个闭包：手机端网页窗口也会订阅状态，
        // 之前后打开的窗口会把这里的回调顶掉，仪表文案就永远不更新。
        webStatusToken = web.addStatusListener { [weak self] text in
            guard let self else { return }
            self.state.webStatus = text
            self.state.webReady = web.isReady
            if self.isActive, self.state.page == .workbuddy { self.render() }
        }
        web.onFocus = { [weak self] text in
            guard let self else { return }
            self.state.webFocus = text
            if self.isActive, self.state.page == .workbuddy { self.render() }
        }
        web.onLog = { [weak self] message in
            self?.onLog?(message)
        }

        // 天气服务拿到定位 / 接口结果后更新仪表页面。
        let weather = AppWeatherService.shared
        weather.onUpdate = { [weak self] in
            guard let self else { return }
            self.state.weather = weather.snapshot
            if self.isActive, self.state.page == .weather { self.render() }
        }
        weather.onLog = { [weak self] message in
            AppDebugLog.shared.log(.weather, message)
            self?.onLog?(message)
        }
    }

    // MARK: - 生命周期

    func activate() {
        guard !isActive else { return }
        isActive = true
        state = AppScreenState()
        state.page = .market
        state.coreReady = bridge.state.isRunning
        state.coreStatus = bridge.state.isRunning ? "" : bridge.state.detail
        state.account = nil
        state.qrImage = nil
        state.qrState = nil
        state.focus = 0
        didCompleteLogin = false
        recommendCache = []
        recommendHasMore = false
        rankCache = [:]
        libraryLoaded = false
        render()
        onActiveChange?(true)
        onLog?("应用市场：已进入（\(bridge.state.detail)；符号\(bridge.symbolsResolved ? "已" : "未")解析）")

        if !bridge.state.isRunning {
            showStatus("正在启动红果核心…")
            bridge.start { [weak self] result in
                guard let self, self.isActive else { return }
                self.applyCore(result)
                if result.isRunning {
                    self.refreshAccount()
                    self.flushPendingAction()
                } else {
                    self.showStatus(result.detail)
                }
                self.render()
            }
        } else {
            refreshAccount()
        }
        startTicker()
    }

    func deactivate() {
        guard isActive else { return }
        isActive = false
        pendingAction = nil
        pendingAfterLogin = nil
        stopTicker()
        qrTask?.cancel()
        qrTask = nil
        if let qrID {
            Task { await api.cancelQRLogin(id: qrID) }
        }
        qrID = nil
        if state.page == .player {
            saveProgress()
        }
        player.stop()
        WorkBuddyHost.shared.dismiss()
        WorkBuddyWeb.shared.suspend()
        onActiveChange?(false)
        onLog?("应用市场：已返回仪表")
    }

    /// 供推流线程调用，永远返回最近一次合成好的画面。
    func currentFrame() -> CVPixelBuffer? {
        frameLock.lock()
        defer { frameLock.unlock() }
        return frame
    }

    func handleOnMain(_ control: CarPlayControl) -> Bool {
        if Thread.isMainThread { return handle(control) }
        return DispatchQueue.main.sync { handle(control) }
    }

    // MARK: - 按键

    private func handle(_ control: CarPlayControl) -> Bool {
        guard isActive else { return false }

        if state.keyGuideVisible {
            if control == .back || control == .select || control == .home {
                state.keyGuideVisible = false
                render()
            }
            return true
        }

        if state.qrImage != nil {
            switch control {
            case .back, .home:
                dismissQRLogin()
            case .select:
                refreshQRLogin()
            default:
                break
            }
            return true
        }

        switch state.page {
        case .market: handleMarket(control)
        case .hongguo: handleHongguo(control)
        case .detail: handleDetail(control)
        case .player: handlePlayer(control)
        case .workbuddy: handleWorkBuddy(control)
        case .games: handleGames(control)
        case .weather: handleWeather(control)
        }
        return true
    }

    /// 极核把件只有 上 / 下 / SET / BACK 四个键，没有左右。
    /// 所有页面统一把「上 / 下」当作唯一的移动键，按列表顺序线性遍历，
    /// 保证每一项都能被选中（之前市场页 ±3、首页 ±5 会跳过整列，永远选不到）。
    private func handleMarket(_ control: CarPlayControl) {
        let count = AppMarketCatalog.entries.count
        state.focus = min(state.focus, max(0, count - 1))
        switch control {
        case .knobPrevious, .previous:
            state.focus = max(0, state.focus - 1)
        case .knobNext, .next:
            state.focus = min(count - 1, state.focus + 1)
        case .select:
            activateEntry(AppMarketCatalog.entries[state.focus])
            return
        case .back, .home:
            deactivate()
            return
        default:
            return
        }
        render()
    }

    private func activateEntry(_ entry: MarketEntry) {
        switch entry.action {
        case .hongguo:
            AppDebugLog.shared.log(.market, "打开应用：红果短剧")
            openHongguo(tab: .recommend)
        case .workbuddy:
            // 关键：必须走 openWorkBuddy() 启动网页 + 抓帧。原来这里只切页面，
            // 网页从未 start()，仪表就一直停在“正在打开 WorkBuddy 网页…”。
            AppDebugLog.shared.log(.market, "打开应用：WorkBuddy")
            openWorkBuddy()
        case .games:
            AppDebugLog.shared.log(.games, "打开应用：小游戏合集")
            openGames()
        case .weather:
            AppDebugLog.shared.log(.weather, "打开应用：天气空气")
            openWeather()
        case .keyGuide:
            AppDebugLog.shared.log(.keys, "打开应用：按键操作说明")
            state.keyGuideVisible = true
            render()
        }
    }

    // MARK: 小游戏

    private func openGames() {
        if !isActive { activate() }
        MiniGameEngine.shared.toMenu()
        state.page = .games
        state.miniGame = MiniGameEngine.shared.snapshot
        render()
    }

    private func handleGames(_ control: CarPlayControl) {
        let consumed = MiniGameEngine.shared.handle(control)
        state.miniGame = MiniGameEngine.shared.snapshot
        if !consumed {
            // BACK 从游戏中先回游戏列表，列表上再按才回市场。
            if state.miniGame.phase == .menu {
                state.page = .market
                state.focus = AppMarketCatalog.entries.firstIndex { $0.action == .games } ?? 0
            }
        }
        render()
    }

    // MARK: 天气空气

    private func openWeather() {
        if !isActive { activate() }
        state.page = .weather
        state.weather = AppWeatherService.shared.snapshot
        AppWeatherService.shared.activate()
        render()
    }

    private func handleWeather(_ control: CarPlayControl) {
        switch control {
        case .knobPrevious, .previous:
            AppWeatherService.shared.moveCity(-1)
        case .knobNext, .next:
            AppWeatherService.shared.moveCity(1)
        case .select:
            AppWeatherService.shared.refresh(force: true)
        case .back, .home:
            state.page = .market
            state.focus = AppMarketCatalog.entries.firstIndex { $0.action == .weather } ?? 0
        default:
            return
        }
        render()
    }

    // MARK: 红果页：侧栏 → 工具条 → 内容

    /// 从市场或语音指令进入红果页。保留账号 / 核心状态等与页面无关的字段。
    private func openHongguo(tab: AppScreenState.HongguoTab) {
        if !isActive { activate() }
        stopPlaybackSavingProgress()
        state.page = .hongguo
        state.zone = .sidebar
        state.tab = tab
        state.sidebarFocus = HongguoSidebar.items.firstIndex { $0.tab == tab } ?? 0
        state.toolbarFocus = state.toolbarSelected
        state.focus = 0
        state.selected = nil
        state.playing = false
        cancelPendingTabLoad()
        loadTab()
        render()
    }

    /// 侧栏移动时只切显示，真正发请求延后一下：从「推荐」划到「预约」会路过
    /// 五个频道，不延后的话每个都发一次上游请求，最后停下的那个反而最慢。
    /// SET 进下一层（或走到头按 ↓）时立刻兑现，不让用户等定时器。
    private var tabLoadWork: DispatchWorkItem?

    private func cancelPendingTabLoad() {
        tabLoadWork?.cancel()
        tabLoadWork = nil
    }

    private func scheduleTabLoad() {
        cancelPendingTabLoad()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.tabLoadWork = nil
            self.loadTab()
        }
        tabLoadWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
    }

    private func flushTabLoad() {
        guard let work = tabLoadWork else { return }
        work.cancel()
        tabLoadWork = nil
        loadTab()
    }

    private func switchTab(_ tab: AppScreenState.HongguoTab) {
        guard state.tab != tab else { return }
        AppDebugLog.shared.log(.hongguo, "切换频道 → \(tab.title)")
        state.tab = tab
        state.toolbarFocus = state.toolbarSelected
        state.focus = 0
        state.listHasMore = false
        state.listLoadingMore = false
        scheduleTabLoad()
    }

    private func handleHongguo(_ control: CarPlayControl) {
        switch state.zone {
        case .sidebar: handleSidebar(control)
        case .toolbar: handleToolbar(control)
        case .content: handleContent(control)
        }
    }

    /// 侧栏：↑↓ 在 频道 + 账号 之间移动，移到频道上就切页；
    /// SET 进下一层（账号上是扫码登录）；↓ 走到头也进下一层；BACK 回市场。
    private func handleSidebar(_ control: CarPlayControl) {
        let count = HongguoSidebar.count
        state.sidebarFocus = min(max(0, state.sidebarFocus), count - 1)
        switch control {
        case .knobPrevious, .previous:
            state.sidebarFocus = max(0, state.sidebarFocus - 1)
        case .knobNext, .next:
            if state.sidebarFocus < count - 1 {
                state.sidebarFocus += 1
            } else {
                enterNextZone()
                render()
                return
            }
        case .select:
            if state.sidebarFocus == HongguoSidebar.accountIndex {
                startQRLogin()
            } else {
                enterNextZone()
            }
            render()
            return
        case .back, .home:
            backToMarket()
            return
        default:
            return
        }
        syncTabWithSidebar()
        render()
    }

    /// 侧栏焦点落在哪个频道上，右侧就显示哪一页（TV 端“当前页面”跟随侧栏）。
    private func syncTabWithSidebar() {
        guard state.sidebarFocus < HongguoSidebar.items.count else { return }
        switchTab(HongguoSidebar.items[state.sidebarFocus].tab)
    }

    private func enterNextZone() {
        flushTabLoad()
        state.zone = state.hasToolbar ? .toolbar : .content
        state.toolbarFocus = state.toolbarSelected
        state.focus = min(state.focus, max(0, state.contentCount - 1))
    }

    /// 工具条（榜单子榜 / 剧场日期 / 历史筛选 / 预约状态）：移动即选中并刷新内容；SET / 走到头进内容；BACK 回侧栏。
    /// 选项很多时（日期轴）工具条只画焦点附近几枚，这里只管逻辑下标。
    private func handleToolbar(_ control: CarPlayControl) {
        let count = state.toolbarItems.count
        guard count > 0 else {
            state.zone = .content
            render()
            return
        }
        state.toolbarFocus = min(max(0, state.toolbarFocus), count - 1)
        switch control {
        case .knobPrevious, .previous:
            if state.toolbarFocus > 0 {
                state.toolbarFocus -= 1
            } else {
                toolbarExitUpward()
                return
            }
        case .knobNext, .next:
            if !toolbarReachedEnd() {
                state.toolbarFocus += 1
            } else {
                state.zone = .content
                render()
                return
            }
        case .select:
            state.zone = .content
            render()
            return
        case .back, .home:
            state.zone = .sidebar
            state.sidebarFocus = HongguoSidebar.items.firstIndex { $0.tab == state.tab } ?? 0
            render()
            return
        default:
            return
        }
        applyToolbarSelection()
        render()
    }

    /// 走到工具条最后一枚再按 ↓：日期轴 / 榜单子榜可能还有没画出来的选项，只有真的到末尾才进内容。
    private func toolbarReachedEnd() -> Bool {
        state.toolbarFocus >= state.toolbarItems.count - 1
    }

    /// 走到工具条第一枚再按 ↑：回到侧栏（焦点落在当前频道上）。
    private func toolbarExitUpward() {
        state.zone = .sidebar
        state.sidebarFocus = HongguoSidebar.items.firstIndex { $0.tab == state.tab } ?? 0
        render()
    }

    private func applyToolbarSelection() {
        guard state.toolbarSelected != state.toolbarFocus else { return }
        state.toolbarSelected = state.toolbarFocus
        switch state.tab {
        case .rank:
            state.focus = 0
            loadRank(path: HongguoRankTab.all[min(state.rankTab, HongguoRankTab.all.count - 1)].path)
        case .theater:
            state.focus = 0
            loadTheater(reset: true)
        case .reservations:
            state.focus = 0
            loadReservations(reset: true)
        case .history:
            state.focus = 0
        default:
            break
        }
    }

    /// 内容区：↑↓ 线性移动；到顶再 ↑ 回上一层；SET 打开；BACK 回侧栏；推荐 / 剧场 / 预约到底自动续页。
    private func handleContent(_ control: CarPlayControl) {
        let count = state.contentCount
        guard count > 0 else {
            switch control {
            case .back, .home, .knobPrevious, .previous:
                state.zone = state.hasToolbar ? .toolbar : .sidebar
            default:
                break
            }
            render()
            return
        }
        state.focus = min(state.focus, count - 1)
        switch control {
        case .knobPrevious, .previous:
            if state.focus > 0 {
                state.focus -= 1
            } else {
                state.zone = state.hasToolbar ? .toolbar : .sidebar
                state.toolbarFocus = state.toolbarSelected
                render()
                return
            }
        case .knobNext, .next:
            if state.focus < count - 1 {
                state.focus += 1
            } else if hasMoreForCurrentTab, !isLoadingMore {
                // 到底再按 ↓：原地续页，不动焦点
                loadMoreForCurrentTab()
                render()
                return
            }
        case .select:
            activateContentItem()
            return
        case .back, .home:
            state.zone = .sidebar
            state.sidebarFocus = HongguoSidebar.items.firstIndex { $0.tab == state.tab } ?? 0
            render()
            return
        default:
            return
        }
        // 距末尾 3 项时预取下一页（与 TV 端一致），滚到底不用等
        if hasMoreForCurrentTab, !isLoadingMore,
           state.focus >= count - 3 {
            loadMoreForCurrentTab()
        }
        render()
    }

    private var hasMoreForCurrentTab: Bool {
        switch state.tab {
        case .recommend: return state.hasMore
        case .theater, .reservations: return state.listHasMore
        default: return false
        }
    }

    private var isLoadingMore: Bool {
        state.loadingMore || state.listLoadingMore
    }

    private func loadMoreForCurrentTab() {
        switch state.tab {
        case .recommend: loadMoreRecommend()
        case .theater: loadMoreTheater()
        case .reservations: loadMoreReservations()
        default: break
        }
    }

    /// 剧场 / 预约页里焦点卡上按 SET：未上线且可预约的剧是预约 / 取消预约，其余进详情。
    private func activateScheduleItem(_ drama: HongguoDrama) {
        if drama.canReserve {
            toggleReservation(drama)
        } else {
            openDetail(drama)
        }
    }

    private func activateContentItem() {
        switch state.tab {
        case .recommend, .rank:
            guard state.items.indices.contains(state.focus) else { return }
            openDetail(state.items[state.focus])
        case .theater:
            guard state.theaterItems.indices.contains(state.focus) else { return }
            activateScheduleItem(state.theaterItems[state.focus])
        case .reservations:
            guard state.reservationItems.indices.contains(state.focus) else { return }
            activateScheduleItem(state.reservationItems[state.focus])
        case .history:
            let entries = state.filteredHistory
            guard entries.indices.contains(state.focus) else { return }
            openHistoryEntry(entries[state.focus])
        case .favorites:
            let entries = state.favorites
            guard entries.indices.contains(state.focus) else { return }
            openDetail(entries[state.focus].drama)
        }
    }

    private func backToMarket() {
        stopPlaybackSavingProgress()
        state.page = .market
        state.focus = 0
        state.selected = nil
        render()
    }

    /// 离开播放页（但不退出市场）前把进度落盘并停掉播放器，避免画面切走后声音还在响。
    private func stopPlaybackSavingProgress() {
        guard state.page == .player else { return }
        saveProgress()
        player.stop()
        state.playing = false
    }

    // MARK: 详情 / 播放

    /// 详情页右侧菜单：↑↓ 在 播放 / 收藏 / 预约 / 选集 之间移动，SET 执行。
    /// 「选集」行是下一层：在那里 ↑↓ 改集数，BACK 先回到操作菜单，再按才返回列表。
    private func handleDetail(_ control: CarPlayControl) {
        guard let drama = state.selected else { return }
        let rows = state.detailRows
        state.detailRow = min(max(0, state.detailRow), rows.count - 1)
        let row = rows[state.detailRow]

        if row == .episode {
            switch control {
            case .previous, .knobPrevious:
                changeDetailEpisode(by: -1)
            case .next, .knobNext:
                changeDetailEpisode(by: 1)
            case .select:
                startPlayback()
                return
            case .back, .home:
                state.detailRow = AppScreenState.DetailRow.play.rawValue
            default:
                return
            }
            render()
            return
        }

        switch control {
        case .previous, .knobPrevious, .next, .knobNext:
            let index = rows.firstIndex(of: row) ?? 0
            let delta = (control == .previous || control == .knobPrevious) ? -1 : 1
            let next = min(max(0, index + delta), rows.count - 1)
            state.detailRow = rows[next].rawValue
        case .select:
            switch row {
            case .play:
                startPlayback()
                return
            case .favorite:
                toggleFavorite(drama)
                return
            case .reserve:
                toggleReservation(drama)
                return
            case .episode:
                break
            }
        case .back, .home:
            player.stop()
            state.playing = false
            state.loading = false
            state.page = .hongguo
            // 从哪个频道进的就回哪个频道，焦点仍在原来那张卡上
            state.zone = .content
            state.toolbarFocus = state.toolbarSelected
            render()
            refreshLibraryPage()
            return
        default:
            return
        }
        render()
    }

    private func changeDetailEpisode(by delta: Int) {
        guard let drama = state.selected else { return }
        let total = max(1, drama.episodeTotal)
        let next = max(1, min(total, state.episode + delta))
        guard next != state.episode else { return }
        state.episode = next
        state.resumePosition = 0
    }

    private func handlePlayer(_ control: CarPlayControl) {
        switch control {
        case .select:
            if player.isPlaying { saveProgress() }
            player.toggle()
            state.playing = player.isPlaying
            render()
        case .previous:
            player.seek(by: -10)
            render()
        case .next:
            player.seek(by: 10)
            render()
        case .knobPrevious:
            changeEpisode(by: -1)
        case .knobNext:
            changeEpisode(by: 1)
        case .playPause:
            if player.isPlaying { saveProgress() }
            player.toggle()
            state.playing = player.isPlaying
            render()
        case .back, .home:
            // 记下当前位置再走，详情页的按钮就变成“继续播放第 N 集”
            saveProgress()
            state.resumePosition = player.currentTime
            player.pause()
            state.playing = false
            state.page = .detail
            render()
        default:
            break
        }
    }

    /// WorkBuddy 页的按键：↑↓ 在网页可交互元素间移动焦点，SET 点击当前元素，
    /// BACK 先退回网页上一层、已在首页才回市场。键盘/语音在这台 iPhone 上完成。
    private func handleWorkBuddy(_ control: CarPlayControl) {
        let web = WorkBuddyWeb.shared
        switch control {
        case .select:
            web.focusActivate()
        case .playPause:
            // 播/停键留作语音快捷键：开车时按一下就说话，识别结果落到输入框。
            if WorkBuddyHost.shared.snapshot.listening {
                WorkBuddyHost.shared.stopListening()
                showStatus("已停止说话")
            } else {
                WorkBuddyHost.shared.startListening()
                showStatus("请说话…")
            }
        case .knobPrevious, .previous:
            web.focusMove(-1)
        case .knobNext, .next:
            web.focusMove(1)
        case .back, .home:
            // 网页能退就退一层；已经在首页就回应用市场。
            if web.canGoBack {
                web.goBack()
            } else {
                WorkBuddyHost.shared.stopListening()
                web.suspend()
                state.page = .market
                state.focus = AppMarketCatalog.entries.firstIndex { $0.action == .workbuddy } ?? 0
                render()
            }
        default:
            break
        }
    }

    /// 手机上打开 WorkBuddy 页：启动网页、切到该页、开始投屏。
    func openWorkBuddy() {
        if !isActive { activate() }
        state.page = .workbuddy
        state.focus = 0
        let web = WorkBuddyWeb.shared
        AppDebugLog.shared.log(.workbuddy, "仪表进入投屏页：ready=\(web.isReady) status=\(web.statusText)")
        state.webReady = web.isReady
        state.webStatus = web.statusText == "未启动"
            ? "正在打开 WorkBuddy 网页…"
            : web.statusText
        state.webFocus = ""
        web.start()
        web.publishStatus()
        // 页面可能早已就绪（只是被 suspend），进来时重建一次焦点高亮。
        if web.isReady { web.focusReset() }
        // 默认语音输入：进 WorkBuddy 页就开麦，识别结果直接进网页输入框；
        // 播/停键可随时重听。键盘仍可在手机上用，但不是默认输入方式。
        if !WorkBuddyHost.shared.snapshot.listening {
            WorkBuddyHost.shared.startListening()
            AppDebugLog.shared.log(.workbuddy, "默认语音输入已开启")
        }
        render()
    }

    /// 手机上点「语音指令」：仪表切到 WorkBuddy 页并立刻开始收音。
    func openWorkBuddyAndListen() {
        openWorkBuddy()
        WorkBuddyHost.shared.startListening()
    }

    /// 本机指令的执行端。返回一句话结果，WorkBuddy 页会把它记进对话列表。
    private func perform(_ command: WorkBuddyCommand) -> String? {
        switch command {
        case .openMarket:
            backToMarket()
            return "已打开应用市场"
        case .closeMarket:
            deactivate()
            return "已退出应用市场"
        case .openHongguo:
            openHongguo(tab: .recommend)
            return "正在打开红果短剧"
        case .openRank:
            openHongguo(tab: .rank)
            return "正在打开排行榜"
        case .openHistory:
            openHongguo(tab: .history)
            return "正在打开历史观看"
        case .openTheater:
            openHongguo(tab: .theater)
            return "正在打开剧场"
        case .openFavorites:
            openHongguo(tab: .favorites)
            return "正在打开收藏"
        case .openReservations:
            openHongguo(tab: .reservations)
            return "正在打开我的预约"
        case .favorite:
            return setFavoriteFromVoice(true)
        case .unfavorite:
            return setFavoriteFromVoice(false)
        case .reserve:
            return setReservationFromVoice(true)
        case .unreserve:
            return setReservationFromVoice(false)
        case .playPause:
            switch state.page {
            case .player:
                if player.isPlaying { saveProgress() }
                player.toggle()
                state.playing = player.isPlaying
                render()
                return player.isPlaying ? "已继续播放" : "已暂停"
            case .detail:
                startPlayback()
                return "开始播放第 \(state.episode) 集"
            default:
                return "当前不在播放页，先选一部短剧"
            }
        case .nextEpisode:
            guard state.selected != nil else { return "先选一部短剧" }
            changeEpisode(by: 1)
            return "已切到第 \(state.episode) 集"
        case .previousEpisode:
            guard state.selected != nil else { return "先选一部短剧" }
            changeEpisode(by: -1)
            return "已切到第 \(state.episode) 集"
        case .back:
            return goBack()
        case .login:
            startQRLogin()
            return "已弹出扫码登录"
        case .logout:
            WorkBuddyHost.shared.logout()
            WorkBuddyWeb.shared.reset()
            return "已退出 WorkBuddy 网页账号"
        case .help:
            return "可说：打开市场 / 红果短剧 / 排行榜 / 剧场 / 历史 / 收藏 / 我的预约 / 播放 / 暂停 / 下一集 / 上一集 / 收藏这部 / 预约 / 返回 / 登录"
        case .ask:
            return nil
        }
    }

    /// 语音里的「收藏这部 / 取消收藏」：对象是详情页里的剧，否则是列表上焦点那张卡。
    private func setFavoriteFromVoice(_ favorite: Bool) -> String {
        guard let drama = voiceTargetDrama() else { return "先选一部短剧" }
        let current = state.isFavorite(drama.seriesID)
        guard current != favorite else { return favorite ? "这部已经在收藏里了" : "这部还没有收藏" }
        toggleFavorite(drama)
        return favorite ? "已收藏到本机" : "已取消收藏"
    }

    private func setReservationFromVoice(_ reserve: Bool) -> String {
        guard let drama = voiceTargetDrama() else { return "先选一部短剧" }
        guard drama.canReserve else { return "这部剧已经上线或暂不开放预约" }
        let current = state.isReserved(drama)
        guard current != reserve else { return reserve ? "已经预约过了" : "这部还没有预约" }
        toggleReservation(drama)
        return reserve ? "已提交预约" : "已取消预约"
    }

    /// 语音指令作用的对象：详情 / 播放页是当前这部剧，列表页是焦点卡。
    private func voiceTargetDrama() -> HongguoDrama? {
        switch state.page {
        case .detail, .player:
            return state.selected
        case .hongguo:
            switch state.tab {
            case .recommend, .rank: return state.items.indices.contains(state.focus) ? state.items[state.focus] : nil
            case .theater: return state.theaterItems.indices.contains(state.focus) ? state.theaterItems[state.focus] : nil
            case .reservations: return state.reservationItems.indices.contains(state.focus) ? state.reservationItems[state.focus] : nil
            case .history, .favorites:
                let entries = state.tab == .history ? state.filteredHistory : state.favorites
                return entries.indices.contains(state.focus) ? entries[state.focus].drama : nil
            }
        default:
            return nil
        }
    }

    private func goBack() -> String {
        switch state.page {
        case .workbuddy:
            WorkBuddyHost.shared.dismiss()
            WorkBuddyWeb.shared.suspend()
            state.page = .market
            state.focus = 0
            render()
            return "已返回应用市场"
        case .player:
            saveProgress()
            state.resumePosition = player.currentTime
            player.pause()
            state.playing = false
            state.page = .detail
            render()
            return "已返回详情"
        case .detail:
            if state.detailRows.indices.contains(state.detailRow),
               state.detailRows[state.detailRow] == .episode {
                state.detailRow = AppScreenState.DetailRow.play.rawValue
                render()
                return "已回到操作菜单"
            }
            player.stop()
            state.playing = false
            state.loading = false
            state.page = .hongguo
            state.zone = .content
            render()
            refreshLibraryPage()
            return "已返回列表"
        case .hongguo:
            if state.zone != .sidebar {
                state.zone = .sidebar
                state.sidebarFocus = HongguoSidebar.items.firstIndex { $0.tab == state.tab } ?? 0
                render()
                return "已回到侧栏"
            }
            backToMarket()
            return "已返回应用市场"
        case .games:
            MiniGameEngine.shared.toMenu()
            state.miniGame = MiniGameEngine.shared.snapshot
            state.page = .market
            state.focus = AppMarketCatalog.entries.firstIndex { $0.action == .games } ?? 0
            render()
            return "已返回应用市场"
        case .weather:
            state.page = .market
            state.focus = AppMarketCatalog.entries.firstIndex { $0.action == .weather } ?? 0
            render()
            return "已返回应用市场"
        case .market:
            deactivate()
            return "已退出应用市场"
        }
    }

    // MARK: - 数据

    private func applyCore(_ result: HongguoCoreBridge.State) {
        AppDebugLog.shared.log(.hongguo, "核心状态：running=\(result.isRunning) detail=\(result.detail)")
        state.coreReady = result.isRunning
        state.coreStatus = result.isRunning ? "" : result.detail
    }

    /// 核心未就绪时的统一入口。
    ///
    /// - 运行中：返回 true，调用方直接发请求。
    /// - 启动中 / 未启动：把动作排队，返回 false，等核心就绪后由
    ///   `flushPendingAction()` 补跑（调用方保持加载态即可）。
    /// - 未安装 / 启动失败：返回 false 并在仪表上给出具体原因。
    private func requireCore(_ action: @escaping () -> Void) -> Bool {
        switch bridge.state {
        case .running:
            return true
        case .starting:
            pendingAction = action
            state.coreReady = false
            state.coreStatus = bridge.state.detail
            showStatus("红果核心正在启动，就绪后自动继续…")
            return false
        case .stopped:
            pendingAction = action
            state.coreReady = false
            state.coreStatus = bridge.state.detail
            showStatus("正在启动红果核心…")
            bridge.start { [weak self] result in
                guard let self, self.isActive else { return }
                self.applyCore(result)
                if result.isRunning {
                    self.refreshAccount()
                    self.flushPendingAction()
                } else {
                    self.pendingAction = nil
                    self.state.loading = false
                    self.showStatus(result.detail)
                }
                self.render()
            }
            return false
        case .unavailable, .failed:
            state.coreReady = false
            state.coreStatus = bridge.state.detail
            showStatus(bridge.state.detail)
            return false
        }
    }

    private func flushPendingAction() {
        guard let action = pendingAction else { return }
        pendingAction = nil
        action()
    }

    private func refreshAccount(completion: ((HongguoAccount?) -> Void)? = nil) {
        guard bridge.state.isRunning else {
            DispatchQueue.main.async { completion?(self.state.account) }
            return
        }
        Task { [weak self] in
            guard let self else { return }
            let account = try? await self.api.account()
            DispatchQueue.main.async {
                self.state.account = account
                self.render()
                completion?(account)
            }
        }
    }

    /// 红果页当前频道对应的数据。推荐 / 榜单各频道第一次进才取，之后用缓存；
    /// 历史 / 收藏每次都读一遍本地库；剧场 / 预约按日期或状态取。
    private func loadTab(force: Bool = false) {
        cancelPendingTabLoad()
        switch state.tab {
        case .recommend:
            loadRecommend(force: force)
        case .rank:
            let path = HongguoRankTab.all[min(state.rankTab, HongguoRankTab.all.count - 1)].path
            loadRank(path: path, force: force)
        case .theater:
            loadTheater(reset: force, force: force)
        case .history, .favorites:
            if force || Date().timeIntervalSince(lastLibraryFetch) > 1.0 {
                refreshLibraryPage()
            }
        case .reservations:
            loadReservations(reset: force, force: force)
        }
    }

    private func loadRecommend(force: Bool = false) {
        guard state.tab == .recommend else { return }
        preloadLibrary()
        if !force, !recommendCache.isEmpty {
            state.items = recommendCache
            state.hasMore = recommendHasMore
            state.loading = false
            state.focus = min(state.focus, max(0, state.items.count - 1))
            render()
            return
        }
        state.items = []
        state.hasMore = false
        state.focus = 0
        state.loading = true
        render()

        guard requireCore({ [weak self] in self?.loadRecommend(force: force) }) else {
            // 排队等核心时保持加载态；未安装/启动失败则收起转圈。
            state.loading = !(bridge.state == .starting || bridge.state == .stopped)
            render()
            return
        }
        fetchRecommend(offset: 0, sessionID: nil, feedCell: nil, feedPlan: nil, force: force)
    }

    private func fetchRecommend(offset: Int, sessionID: String?, feedCell: String?, feedPlan: String?,
                                force: Bool = false) {
        // 首页走 tab/v（不带 feed_cell），续页带首页给的 feed_cell / feed_plan 走 cell/change。
        let first = feedCell == nil
        Task { [weak self] in
            guard let self else { return }
            do {
                let page = try await self.api.lists(kind: "recommend", offset: offset,
                                                    sessionID: sessionID, feedCell: feedCell, feedPlan: feedPlan,
                                                    force: force)
                DispatchQueue.main.async {
                    guard self.isActive, self.state.page == .hongguo else { return }
                    let known = Set(self.recommendCache.map(\.seriesID))
                    let fresh = page.items.filter { !known.contains($0.seriesID) }
                    if first {
                        self.recommendCache = page.items
                    } else {
                        self.recommendCache.append(contentsOf: fresh)
                    }
                    // 与 TV 端一致：游标一律取响应里的（首页经 tab/v 不带 next_offset，续页按 0 发）；
                    // 续页没有新内容就地停止，避免到底后一直空转。
                    self.recommendHasMore = page.hasMore == true && (first || !fresh.isEmpty)
                    self.recommendOffset = page.nextOffset ?? 0
                    self.recommendSessionID = page.sessionId ?? sessionID
                    self.recommendCell = page.feedCell ?? feedCell
                    self.recommendPlan = page.feedPlan ?? feedPlan
                    // 请求期间用户可能已经切走：缓存照存，但只更新当前频道
                    guard self.state.tab == .recommend else { return }
                    self.applyPage()
                    for item in fresh { AppCoverCache.shared.load(item.cover) }
                    if first { self.offerLoginOnEnterHongguo() }
                }
            } catch {
                DispatchQueue.main.async {
                    guard self.isActive, self.state.page == .hongguo, self.state.tab == .recommend else { return }
                    self.state.loading = false
                    self.state.loadingMore = false
                    self.state.status = (error as? LocalizedError)?.errorDescription ?? "内容加载失败"
                    self.render()
                    self.scheduleStatusClear()
                    if first { self.offerLoginOnEnterHongguo() }
                }
            }
        }
    }

    /// 把推荐流缓存落到当前页面上（焦点跟着收口）。
    private func applyPage() {
        state.items = recommendCache
        state.hasMore = recommendHasMore
        state.loading = false
        state.loadingMore = false
        state.focus = min(state.focus, max(0, state.items.count - 1))
        render()
    }

    private func loadMoreRecommend() {
        guard state.tab == .recommend, state.hasMore, !state.loadingMore, bridge.state.isRunning else { return }
        state.loadingMore = true
        render()
        fetchRecommend(offset: recommendOffset, sessionID: recommendSessionID,
                       feedCell: recommendCell, feedPlan: recommendPlan)
    }

    private func loadRank(path: String, force: Bool = false) {
        guard state.tab == .rank else { return }
        preloadLibrary()
        let tab = HongguoRankTab.all.firstIndex { $0.path == path } ?? 0
        if !force, let cached = rankCache[path], !cached.isEmpty {
            state.items = cached
            state.hasMore = false
            state.loading = false
            state.focus = min(state.focus, max(0, cached.count - 1))
            render()
            return
        }
        state.items = []
        state.hasMore = false
        state.focus = 0
        state.loading = true
        render()

        guard requireCore({ [weak self] in self?.loadRank(path: path, force: force) }) else {
            state.loading = !(bridge.state == .starting || bridge.state == .stopped)
            render()
            return
        }
        Task { [weak self] in
            guard let self else { return }
            do {
                let page = try await self.api.rank(path: path, force: force)
                DispatchQueue.main.async {
                    guard self.isActive, self.state.page == .hongguo else { return }
                    self.rankCache[path] = page.items
                    for item in page.items { AppCoverCache.shared.load(item.cover) }
                    guard self.state.tab == .rank, self.state.rankTab == tab else { return }
                    self.state.items = page.items
                    self.state.hasMore = false
                    self.state.loading = false
                    self.state.focus = min(self.state.focus, max(0, page.items.count - 1))
                    self.render()
                }
            } catch {
                DispatchQueue.main.async {
                    guard self.isActive, self.state.page == .hongguo,
                          self.state.tab == .rank, self.state.rankTab == tab else { return }
                    self.state.loading = false
                    self.state.status = (error as? LocalizedError)?.errorDescription ?? "榜单加载失败"
                    self.render()
                    self.scheduleStatusClear()
                }
            }
        }
    }

    /// 历史 / 收藏页：每次进都重读本地库（播放与收藏都会改动它）。
    private func refreshLibraryPage() {
        guard state.page == .hongguo, state.tab == .history || state.tab == .favorites else { return }
        guard requireCore({ [weak self] in self?.refreshLibraryPage() }) else { return }
        state.loading = state.history.isEmpty
        render()
        fetchLibrary(onLibraryPage: true)
    }

    /// 进推荐 / 榜单时顺带读一次本地库：详情页要靠它知道“上次看到第几集”“是否收藏过”。
    private func preloadLibrary() {
        guard bridge.state.isRunning, !libraryLoaded else { return }
        fetchLibrary(onLibraryPage: false)
    }

    private func fetchLibrary(onLibraryPage: Bool) {
        guard bridge.state.isRunning else { return }
        lastLibraryFetch = Date()
        Task { [weak self] in
            guard let self else { return }
            let entries = try? await self.api.library()
            DispatchQueue.main.async {
                guard self.isActive, let entries else { return }
                self.libraryLoaded = true
                self.state.history = entries
                guard onLibraryPage, self.state.page == .hongguo,
                      self.state.tab == .history || self.state.tab == .favorites else { return }
                self.state.loading = false
                self.state.focus = min(self.state.focus, max(0, self.state.contentCount - 1))
                for entry in self.state.history where entry.isHistory || entry.isFavorite {
                    AppCoverCache.shared.load(entry.drama.cover)
                }
                self.render()
            }
        }
    }

    // MARK: - 剧场 / 预约

    private func currentTheaterDate() -> String? {
        state.theaterDays.indices.contains(state.theaterDateIndex) ? state.theaterDays[state.theaterDateIndex].value : nil
    }

    /// 剧场（上新日历）。`reset` 为真换一天重取（清空、焦点回顶）；为假是原地刷新（预约后核对列表）。
    private func loadTheater(reset: Bool, force: Bool = false) {
        guard state.tab == .theater else { return }
        let date = currentTheaterDate()
        let key = date ?? ""
        if !reset, !force, let cached = theaterCache[key] {
            state.theaterItems = cached.items
            state.theaterDays = cached.days
            state.theaterDateIndex = cached.dateIndex
            state.listHasMore = cached.hasMore
            state.listLoadingMore = false
            state.loading = false
            state.focus = min(state.focus, max(0, cached.items.count - 1))
            theaterOffset = cached.offset
            theaterSubscribeOffset = cached.subscribeOffset
            theaterDate = date
            render()
            return
        }
        if reset {
            state.theaterItems = []
            state.listHasMore = false
            state.focus = 0
        }
        state.loading = true
        render()

        guard requireCore({ [weak self] in self?.loadTheater(reset: reset, force: force) }) else {
            state.loading = !(bridge.state == .starting || bridge.state == .stopped)
            render()
            return
        }
        theaterOffset = 0
        theaterSubscribeOffset = nil
        theaterDate = date
        Task { [weak self] in
            guard let self else { return }
            do {
                let page = try await self.api.calendar(date: date, force: force)
                DispatchQueue.main.async {
                    guard self.isActive, self.state.page == .hongguo, self.state.tab == .theater,
                          self.theaterDate == date else { return }
                    self.applyCalendar(page, appending: false)
                    self.theaterDate = self.currentTheaterDate()
                    self.theaterCache[self.theaterDate ?? key] = (
                        items: self.state.theaterItems, days: self.state.theaterDays,
                        dateIndex: self.state.theaterDateIndex, hasMore: self.state.listHasMore,
                        offset: self.theaterOffset, subscribeOffset: self.theaterSubscribeOffset)
                    self.state.loading = false
                    self.state.focus = min(self.state.focus, max(0, self.state.theaterItems.count - 1))
                    for item in self.state.theaterItems { AppCoverCache.shared.load(item.cover) }
                    self.render()
                }
            } catch {
                DispatchQueue.main.async {
                    guard self.isActive, self.state.page == .hongguo, self.state.tab == .theater,
                          self.theaterDate == date else { return }
                    self.state.loading = false
                    self.state.status = (error as? LocalizedError)?.errorDescription ?? "剧场加载失败"
                    self.render()
                    self.scheduleStatusClear()
                }
            }
        }
    }

    /// 把核心的响应落到剧场页上。日期轴只在序列变化时重建，用户停在哪一天要保持。
    private func applyCalendar(_ page: HongguoRankPayload, appending: Bool) {
        if !appending, let dates = page.calendar?.dates, !dates.isEmpty {
            let days = dates.compactMap { HongguoCalendarDay.day($0) }
            if days.map(\.value) != state.theaterDays.map(\.value) {
                let previous = currentTheaterDate() ?? page.calendar?.defaultDate
                state.theaterDays = days
                if let previous, let index = days.firstIndex(where: { $0.value == previous }) {
                    state.theaterDateIndex = index
                } else if let today = page.calendar?.defaultDate, let index = days.firstIndex(where: { $0.value == today }) {
                    state.theaterDateIndex = index
                } else {
                    state.theaterDateIndex = 0
                }
            }
        }
        let known = Set(state.theaterItems.map(\.seriesID))
        let fresh = appending ? page.items.filter { !known.contains($0.seriesID) } : page.items
        if appending {
            state.theaterItems.append(contentsOf: fresh)
        } else {
            state.theaterItems = page.items
        }
        theaterOffset = page.nextOffset ?? theaterOffset
        // 核心只在进入「待上线」段时才给这个游标，没有就沿用上一页的。
        if let subscribe = page.nextSubscribeOffset {
            theaterSubscribeOffset = subscribe
        }
        // 核心已保证 has_more 只在游标前进时为真；这里再挡一次「翻页没有新内容」的空转。
        state.listHasMore = page.hasMore == true && !fresh.isEmpty
    }

    private func loadMoreTheater() {
        guard state.tab == .theater, state.listHasMore, !state.listLoadingMore, bridge.state.isRunning else { return }
        state.listLoadingMore = true
        render()
        let date = currentTheaterDate()
        let offset = theaterOffset
        let subscribe = theaterSubscribeOffset
        Task { [weak self] in
            guard let self else { return }
            do {
                let page = try await self.api.calendar(date: date, offset: offset, subscribeOffset: subscribe)
                DispatchQueue.main.async {
                    guard self.isActive, self.state.page == .hongguo, self.state.tab == .theater,
                          self.theaterDate == date else { return }
                    self.applyCalendar(page, appending: true)
                    self.theaterCache[self.theaterDate ?? ""] = (
                        items: self.state.theaterItems, days: self.state.theaterDays,
                        dateIndex: self.state.theaterDateIndex, hasMore: self.state.listHasMore,
                        offset: self.theaterOffset, subscribeOffset: self.theaterSubscribeOffset)
                    self.state.listLoadingMore = false
                    self.state.focus = min(self.state.focus, max(0, self.state.theaterItems.count - 1))
                    for item in self.state.theaterItems { AppCoverCache.shared.load(item.cover) }
                    self.render()
                }
            } catch {
                DispatchQueue.main.async {
                    guard self.isActive, self.state.page == .hongguo, self.state.tab == .theater else { return }
                    self.state.listLoadingMore = false
                    self.state.listHasMore = false
                    self.render()
                }
            }
        }
    }

    /// 我的预约：已上线 / 待上线。需要登录；未登录时列表为空，页面上给登录提示。
    private func loadReservations(reset: Bool, force: Bool = false) {
        guard state.tab == .reservations else { return }
        let upcoming = state.reservationMode == 1
        let key = upcoming ? "upcoming" : "online"
        if !reset, !force, let cached = reservationCache[key] {
            state.reservationItems = cached.items
            state.listHasMore = cached.hasMore
            state.listLoadingMore = false
            state.loading = false
            state.focus = min(state.focus, max(0, cached.items.count - 1))
            reservationOffset = cached.offset
            reservationSessionID = cached.sessionID
            render()
            return
        }
        if reset {
            state.reservationItems = []
            state.listHasMore = false
            state.focus = 0
        }
        state.loading = true
        render()

        guard requireCore({ [weak self] in self?.loadReservations(reset: reset, force: force) }) else {
            state.loading = !(bridge.state == .starting || bridge.state == .stopped)
            render()
            return
        }
        Task { [weak self] in
            guard let self else { return }
            do {
                let page = try await self.api.reservations(upcoming: upcoming, force: force)
                DispatchQueue.main.async {
                    guard self.isActive, self.state.page == .hongguo, self.state.tab == .reservations,
                          self.state.reservationMode == (upcoming ? 1 : 0) else { return }
                    self.state.reservationItems = page.items
                    self.reservationOffset = page.nextOffset ?? 0
                    self.reservationSessionID = page.sessionId
                    self.state.listHasMore = page.hasMore == true && (page.nextOffset ?? 0) > 0
                    self.reservationCache[key] = (items: self.state.reservationItems,
                                                 hasMore: self.state.listHasMore,
                                                 offset: self.reservationOffset,
                                                 sessionID: self.reservationSessionID)
                    self.state.loading = false
                    self.state.focus = min(self.state.focus, max(0, self.state.reservationItems.count - 1))
                    for item in page.items { AppCoverCache.shared.load(item.cover) }
                    self.render()
                }
            } catch {
                DispatchQueue.main.async {
                    guard self.isActive, self.state.page == .hongguo, self.state.tab == .reservations,
                          self.state.reservationMode == (upcoming ? 1 : 0) else { return }
                    self.state.loading = false
                    // 未登录是预期内的情况：页面中间已经有登录提示，不再弹错误条。
                    if self.state.account?.loggedIn == true {
                        self.state.status = (error as? LocalizedError)?.errorDescription ?? "预约加载失败"
                        self.scheduleStatusClear()
                    }
                    self.render()
                }
            }
        }
    }

    private func loadMoreReservations() {
        guard state.tab == .reservations, state.listHasMore, !state.listLoadingMore, bridge.state.isRunning else { return }
        let upcoming = state.reservationMode == 1
        let key = upcoming ? "upcoming" : "online"
        state.listLoadingMore = true
        render()
        let offset = reservationOffset
        let sessionID = reservationSessionID
        Task { [weak self] in
            guard let self else { return }
            do {
                let page = try await self.api.reservations(upcoming: upcoming, offset: offset, sessionID: sessionID)
                DispatchQueue.main.async {
                    guard self.isActive, self.state.page == .hongguo, self.state.tab == .reservations,
                          self.state.reservationMode == (upcoming ? 1 : 0) else { return }
                    let known = Set(self.state.reservationItems.map(\.seriesID))
                    let fresh = page.items.filter { !known.contains($0.seriesID) }
                    self.state.reservationItems.append(contentsOf: fresh)
                    self.reservationOffset = page.nextOffset ?? offset
                    self.reservationSessionID = page.sessionId ?? sessionID
                    self.state.listHasMore = page.hasMore == true && !fresh.isEmpty
                    self.reservationCache[key] = (items: self.state.reservationItems,
                                                 hasMore: self.state.listHasMore,
                                                 offset: self.reservationOffset,
                                                 sessionID: self.reservationSessionID)
                    self.state.listLoadingMore = false
                    self.state.focus = min(self.state.focus, max(0, self.state.reservationItems.count - 1))
                    for item in fresh { AppCoverCache.shared.load(item.cover) }
                    self.render()
                }
            } catch {
                DispatchQueue.main.async {
                    guard self.isActive, self.state.page == .hongguo, self.state.tab == .reservations else { return }
                    self.state.listLoadingMore = false
                    self.state.listHasMore = false
                    self.render()
                }
            }
        }
    }

    /// 收藏 / 取消收藏：只记在本机库，接口会回最新的整份记录。
    private func toggleFavorite(_ drama: HongguoDrama) {
        let target = !state.isFavorite(drama.seriesID)
        guard requireCore({ [weak self] in self?.toggleFavorite(drama) }) else { return }
        Task { [weak self] in
            guard let self else { return }
            do {
                let entries = try await self.api.setFavorite(drama: drama, favorite: target)
                DispatchQueue.main.async {
                    guard self.isActive else { return }
                    self.state.history = entries
                    self.libraryLoaded = true
                    self.showStatus(target ? "已收藏到本机" : "已取消收藏")
                    self.render()
                }
            } catch {
                DispatchQueue.main.async {
                    guard self.isActive else { return }
                    self.showStatus("收藏操作失败：\((error as? LocalizedError)?.errorDescription ?? "未知错误")")
                    self.render()
                }
            }
        }
    }

    /// 预约 / 取消预约：红果只回「已受理」，这里先按用户操作改显示，再后台核对列表。
    private func toggleReservation(_ drama: HongguoDrama) {
        guard let itemID = drama.reservationID, drama.canReserve else {
            showStatus("这部剧暂不开放预约")
            return
        }
        let target = !state.isReserved(drama)
        guard requireCore({ [weak self] in self?.toggleReservation(drama) }) else { return }
        guard requireLogin({ [weak self] in self?.toggleReservation(drama) }) else { return }
        showStatus(target ? "正在预约…" : "正在取消预约…")
        Task { [weak self] in
            guard let self else { return }
            do {
                try await self.api.setReservation(itemID: itemID, reserved: target)
                DispatchQueue.main.async {
                    guard self.isActive else { return }
                    self.state.reservedOverrides[drama.seriesID] = target
                    self.showStatus(target ? "已预约，上线后到「我的预约」里看" : "已取消预约")
                    self.render()
                    // 红果的列表稍后才确认这条变更：原地刷新一次，不清空、不动焦点。
                    switch self.state.tab {
                    case .theater: self.loadTheater(reset: false, force: true)
                    case .reservations: self.loadReservations(reset: false, force: true)
                    default: break
                    }
                }
            } catch {
                DispatchQueue.main.async {
                    guard self.isActive else { return }
                    self.showStatus("预约未确认成功：\((error as? LocalizedError)?.errorDescription ?? "未知错误")")
                    self.render()
                }
            }
        }
    }

    // MARK: - 登录（已并入刷剧流程）

    /// 需要登录才能继续的动作：先确认账号状态，未登录就盖二维码并排队，
    /// 登录成功后自动补跑。返回 true 表示当前已登录、调用方可以直接继续。
    private func requireLogin(_ action: @escaping () -> Void) -> Bool {
        if let account = state.account, account.loggedIn { return true }
        pendingAfterLogin = action
        guard bridge.state.isRunning else { return false }
        guard state.qrImage == nil else { return false }
        refreshAccount { [weak self] account in
            guard let self, self.isActive else { return }
            if account?.loggedIn == true {
                let pending = self.pendingAfterLogin
                self.pendingAfterLogin = nil
                pending?()
            } else {
                self.startQRLogin()
            }
        }
        return false
    }

    /// 进推荐频道时顺带把登录入口给出来：不再需要先回市场选「红果账号」。
    /// 只在推荐频道弹——榜单与历史不登录也能看，没必要一进红果就挡二维码。
    private func offerLoginOnEnterHongguo() {
        guard bridge.state.isRunning, !didCompleteLogin, state.page == .hongguo,
              state.tab == .recommend, state.qrImage == nil, state.account?.loggedIn != true else { return }
        refreshAccount { [weak self] account in
            guard let self, self.isActive, self.state.page == .hongguo, self.state.tab == .recommend else { return }
            guard account?.loggedIn != true, self.state.qrImage == nil else { return }
            self.startQRLogin()
        }
    }

    /// 登录成功后的统一收尾：关掉浮层、刷新当前频道、补跑排队动作。
    private func completeLogin(_ account: HongguoAccount) {
        qrTask?.cancel()
        qrTask = nil
        qrID = nil
        qrLastIssueKey = ""
        didCompleteLogin = true
        // 登录前拉到的可能是限流/通用内容，登录后全部按新身份重取。
        api.clearCache()
        state.account = account
        state.qrImage = nil
        state.qrState = nil
        state.status = ""
        render()
        onLog?("红果：登录成功（\(account.displayName)）")

        let action = pendingAfterLogin
        pendingAfterLogin = nil
        if let action {
            action()
        } else if state.page == .hongguo {
            // 未登录时推荐常被限流或推的是通用内容，登录后就地刷新一次。
            loadTab(force: true)
        } else {
            showStatus("登录成功：\(account.displayName)")
        }
    }

    /// 打开详情。有观看记录时直接停在上次的集数与位置；`playNow` 用于历史页一键续播。
    private func openDetail(_ drama: HongguoDrama, playNow: Bool = false) {
        state.selected = drama
        state.episode = 1
        state.resumePosition = 0
        state.detailRow = AppScreenState.DetailRow.play.rawValue
        state.page = .detail
        state.loading = true
        state.playing = false
        applyResume(for: drama.seriesID, total: drama.episodeTotal)
        render()
        AppCoverCache.shared.load(drama.cover)

        Task { [weak self] in
            guard let self else { return }
            let detail = try? await self.api.detail(seriesID: drama.seriesID)
            DispatchQueue.main.async {
                guard self.isActive, self.state.page == .detail, self.state.selected?.seriesID == drama.seriesID else { return }
                if let detail {
                    self.state.selected = detail
                    if !detail.cover.isEmpty {
                        AppCoverCache.shared.load(detail.cover)
                    }
                    // 总集数以详情为准，只收口不重算：用户在这几百毫秒里按过上下键就不该被覆盖
                    let total = max(1, detail.episodeTotal)
                    self.state.episode = min(max(1, self.state.episode), total)
                }
                self.state.loading = false
                self.render()
                if playNow { self.startPlayback() }
            }
        }
    }

    /// 从历史卡片进入：按 TV 端做法直接续播，不先停在详情页。
    private func openHistoryEntry(_ entry: HongguoLibraryEntry) {
        openDetail(entry.drama, playNow: true)
    }

    /// 按本地记录决定停在上次的集数、从哪里接着播。
    ///
    /// 与 TV 端一致：`completed` 只在单集播完时为真；末集播完就从第一集重看，
    /// 中间集播完则进下一集，没播完则留在该集的保存位置。
    private func applyResume(for seriesID: String, total: Int) {
        guard let entry = state.history.first(where: { $0.drama.seriesID == seriesID && $0.isHistory }) else {
            state.episode = 1
            state.resumePosition = 0
            return
        }
        let count = max(1, total)
        var episode = max(1, entry.episode ?? 1)
        var position = entry.position ?? 0
        if entry.completed == true {
            position = 0
            episode = episode >= count ? 1 : episode + 1
        }
        state.episode = min(episode, count)
        state.resumePosition = position
    }

    private func startPlayback() {
        guard let drama = state.selected else { return }
        guard let vid = drama.videoID(forEpisode: state.episode) ?? fallbackVideoID(for: drama) else {
            showStatus("该集暂无可播放地址")
            return
        }
        guard requireCore({ [weak self] in self?.startPlayback() }) else {
            state.loading = !(bridge.state == .starting || bridge.state == .stopped)
            render()
            return
        }
        // 匿名身份取播放地址会被上游风控（HTTP 200 + 空包），所以这里不再硬闯：
        // 未登录直接盖二维码，扫完自动回来接着播这一集。
        guard requireLogin({ [weak self] in self?.startPlayback() }) else {
            state.loading = false
            render()
            showStatus("登录后才能播放，请用手机红果 App 扫码")
            return
        }
        guard let baseURL = bridge.baseURL else {
            state.loading = false
            showStatus("红果核心地址无效，请退出市场后重进")
            return
        }
        state.loading = true
        state.status = "正在准备第 \(state.episode) 集…"
        render()

        Task { [weak self] in
            guard let self else { return }
            do {
                let info = try await self.api.playInfo(seriesID: drama.seriesID, vid: vid, range: true)
                DispatchQueue.main.async {
                    guard self.isActive else { return }
                    guard let url = Self.mediaURL(path: info.path, base: baseURL) else {
                        self.state.loading = false
                        self.showStatus("播放地址无效")
                        return
                    }
                    self.state.loading = false
                    self.state.page = .player
                    self.state.playing = true
                    self.state.progress = 0
                    self.state.status = ""
                    self.playingVideoID = vid
                    self.historyRecorded = false
                    let resume = self.state.resumePosition
                    self.state.resumePosition = 0
                    self.player.load(url: url, autoplay: true, startAt: resume)
                    self.render()
                    self.onLog?("红果：开始播放 \(drama.title) 第 \(self.state.episode) 集\(resume > 0 ? "（从 \(Int(resume)) 秒续播）" : "")")
                }
            } catch {
                DispatchQueue.main.async {
                    guard self.isActive else { return }
                    self.state.loading = false
                    let message = (error as? LocalizedError)?.errorDescription ?? "播放准备失败"
                    self.showStatus("播放准备失败：\(message)")
                }
            }
        }
    }

    /// 详情接口偶尔不带 vid 列表：用历史里记下的那一集 vid 兜底（历史卡片进来的情形）。
    private func fallbackVideoID(for drama: HongguoDrama) -> String? {
        guard let entry = state.history.first(where: { $0.drama.seriesID == drama.seriesID && $0.isHistory }),
              entry.episode == state.episode, let vid = entry.videoID, !vid.isEmpty else { return nil }
        return vid
    }

    private static func mediaURL(path: String, base: URL) -> URL? {
        guard !path.isEmpty else { return nil }
        if path.hasPrefix("http://") || path.hasPrefix("https://") {
            return URL(string: path)
        }
        return URL(string: path, relativeTo: base)
    }

    private func changeEpisode(by delta: Int) {
        guard let drama = state.selected else { return }
        // 上/下键长按会连发，上一集的播放地址还没回来时别再叠加请求。
        guard !state.loading else { return }
        let total = max(1, drama.episodeTotal)
        let next = max(1, min(total, state.episode + delta))
        guard next != state.episode else { return }
        if player.isPlaying { saveProgress() }
        state.episode = next
        state.resumePosition = 0
        player.stop()
        startPlayback()
    }

    private func playNextEpisode() {
        guard let drama = state.selected else { return }
        let total = max(1, drama.episodeTotal)
        guard state.episode < total else {
            showStatus("已是最后一集")
            return
        }
        changeEpisode(by: 1)
    }

    // MARK: - 观看历史

    /// 写一条播放进度到核心的本地记录库。
    ///
    /// 只在真正解出画面之后才写（`historyRecorded` 由 `tick()` 置位），
    /// 每 10 秒的周期回调与暂停 / 退出 / 切集都会调用；最后一次为准。
    private func saveProgress(completed: Bool = false) {
        guard state.page == .player, historyRecorded, let drama = state.selected,
              let vid = playingVideoID, bridge.state.isRunning else { return }
        let request = HongguoProgressRequest(drama: drama,
                                              episode: state.episode,
                                              videoID: vid,
                                              position: player.currentTime,
                                              duration: player.duration,
                                              completed: completed)
        Task { [weak self] in
            guard let self else { return }
            do {
                try await self.api.saveProgress(request)
                DispatchQueue.main.async {
                    // 保存接口不回数据；记一次库已变脏，下次进推荐 / 榜单 / 历史时重新读。
                    guard self.isActive else { return }
                    self.libraryLoaded = false
                }
            } catch {
                self.onLog?("红果：历史保存失败：\((error as? LocalizedError)?.errorDescription ?? "未知错误")")
            }
        }
    }

    /// 从二维码开始到扫完的整套流程。
    private func startQRLogin() {
        guard requireCore({ [weak self] in self?.startQRLogin() }) else {
            return
        }
        state.loginResumesPlayback = pendingAfterLogin != nil
        showStatus("正在获取登录二维码…")
        Task { [weak self] in
            guard let self else { return }
            do {
                let account = try await self.api.startQRLogin()
                DispatchQueue.main.async {
                    guard self.isActive else { return }
                    self.state.account = account
                    self.applyQR(account)
                    self.pollQR()
                }
            } catch {
                let detail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                DispatchQueue.main.async {
                    guard self.isActive else { return }
                    // 仪表上只有一条短暂状态条，日志要留下完整原因与核心状态，否则事后无法追溯。
                    self.onLog?("红果：二维码获取失败（核心 \(self.bridge.state.detail)）：\(detail)")
                    self.showStatus("二维码获取失败：\(detail)", log: false)
                }
            }
        }

    }

    private func refreshQRLogin() {
        // 刷新二维码不该丢掉“扫完接着播”的排队动作。
        let pending = pendingAfterLogin
        dismissQRLogin()
        pendingAfterLogin = pending
        startQRLogin()
    }

    private func applyQR(_ account: HongguoAccount) {
        guard let qr = account.qrLogin else {
            state.qrState = nil
            logQRIssue("no-qrlogin", "红果：二维码响应里没有 qrLogin（已登录=\(account.loggedIn)）")
            return
        }
        qrID = qr.id
        state.qrState = qr.state
        if let image = qr.qrImage {
            state.qrImage = image
            state.status = ""
            qrLastIssueKey = ""
        } else if !qr.state.isEmpty {
            // 二维码数据里带错误/过期状态时，光看仪表提示猜不出原因，记进日志。
            logQRIssue("image-\(qr.id)",
                       "红果：二维码图片不可用（state=\(qr.state)，error=\(qr.error ?? "无")，data=\(qr.image?.prefix(20) ?? "空")）")
        }
        render()
    }

    private func logQRIssue(_ key: String, _ message: String) {
        guard key != qrLastIssueKey else { return }
        qrLastIssueKey = key
        onLog?(message)
    }

    private func pollQR() {
        qrTask?.cancel()
        guard let id = qrID else { return }
        qrTask = Task { [weak self] in
            guard let self else { return }
            for _ in 0..<90 {
                if Task.isCancelled { return }
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                if Task.isCancelled { return }
                guard let account = try? await self.api.qrStatus(id: id) else { continue }
                await MainActor.run {
                    guard self.isActive else { return }
                    self.state.account = account
                    if account.loggedIn {
                        self.completeLogin(account)
                    } else {
                        self.applyQR(account)
                    }
                }
            }
        }
    }

    private func dismissQRLogin() {
        qrTask?.cancel()
        qrTask = nil
        if let qrID {
            Task { await api.cancelQRLogin(id: qrID) }
        }
        qrID = nil
        qrLastIssueKey = ""
        // 用户按 BACK 跳过登录：排队动作一并丢弃，别在下次登录时突然自己播起来。
        pendingAfterLogin = nil
        state.qrImage = nil
        state.qrState = nil
        state.status = ""
        render()
    }

    // MARK: - 手机号登录（在手机上输入，仪表显示结果）

    /// 仪表只有 1024×600 且无触摸，手机号与验证码在 iPhone 端输入，
    /// 这样不用在仪表上再做一套数字键盘。
    func requestSMSCode(phone: String, completion: @escaping (String?) -> Void) {
        guard bridge.state.isRunning else {
            completion(bridge.state.detail)
            return
        }
        Task { [weak self] in
            guard let self else { return }
            do {
                _ = try await self.api.sendCode(phone: phone)
                DispatchQueue.main.async { completion(nil) }
            } catch {
                let message = (error as? LocalizedError)?.errorDescription ?? "验证码发送失败"
                self.onLog?("红果：短信验证码发送失败：\(message)")
                DispatchQueue.main.async { completion(message) }
            }
        }
    }

    func loginWithPhone(phone: String, code: String, completion: @escaping (String?) -> Void) {
        Task { [weak self] in
            guard let self else { return }
            do {
                let account = try await self.api.login(phone: phone, code: code)
                DispatchQueue.main.async {
                    if account.loggedIn {
                        self.onLog?("红果：手机号登录成功")
                        self.completeLogin(account)
                        completion(nil)
                    } else {
                        self.state.account = account
                        self.render()
                        completion("账号还需二次验证，请按仪表提示继续")
                    }
                }
            } catch {
                let message = (error as? LocalizedError)?.errorDescription ?? "登录失败"
                self.onLog?("红果：手机号登录失败：\(message)")
                DispatchQueue.main.async { completion(message) }
            }
        }
    }

    // MARK: - 渲染

    private func startTicker() {
        stopTicker()
        let timer = Timer(timeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            self?.tick()
        }
        RunLoop.main.add(timer, forMode: .common)
        ticker = timer
    }

    private func stopTicker() {
        ticker?.invalidate()
        ticker = nil
    }

    private var gameTickCounter = 0

    private func tick() {
        guard isActive else { return }
        if state.page == .games {
            // 30fps 定时器里每 4 拍推进一次游戏，约 7.5fps，够用又不烫手。
            gameTickCounter += 1
            if gameTickCounter >= 4 {
                gameTickCounter = 0
                MiniGameEngine.shared.tick()
                state.miniGame = MiniGameEngine.shared.snapshot
                render()
            }
            return
        }
        guard state.page == .player else { return }
        // 第一帧解出来才算“看过”：这时候才把这部剧写进历史。
        if player.hasDeliveredFrames, !historyRecorded {
            historyRecorded = true
            saveProgress()
        }
        guard state.playing else { return }
        state.progress = player.progress
        render()
    }

    /// 绘制放到后台串行队列，按键处理不再等整屏画完。
    ///
    /// 主线程只做两件事：拷一份状态快照、取一帧播放画面，然后交给渲染队列。
    /// 渲染进行中又来了新状态时，只保留最新一份，画完当前这帧接着画它——
    /// 十张海报接连到达、长按连发按键都只合成必要的帧。
    private let renderQueue = DispatchQueue(label: "local.zynpg.jh.appscreen.render", qos: .userInitiated)
    private let renderLock = NSLock()
    private var pendingRender: (state: AppScreenState, playerFrame: CVPixelBuffer?)?
    private var renderScheduled = false

    /// 在主线程取快照并排队绘制；不在主线程时先回主线程。
    private func render() {
        guard isActive else { return }
        if !Thread.isMainThread {
            DispatchQueue.main.async { [weak self] in self?.render() }
            return
        }
        let snapshot = state
        let playerFrame = snapshot.page == .player ? player.copyFrame() : nil
        renderLock.lock()
        let alreadyScheduled = renderScheduled
        pendingRender = (snapshot, playerFrame)
        renderScheduled = true
        renderLock.unlock()
        guard !alreadyScheduled else { return }
        renderQueue.async { [weak self] in self?.drainRenders() }
    }

    private func drainRenders() {
        while true {
            renderLock.lock()
            guard let job = pendingRender else {
                renderScheduled = false
                renderLock.unlock()
                return
            }
            pendingRender = nil
            renderLock.unlock()
            guard let buffer = renderer.render(job.state, playerFrame: job.playerFrame) else { continue }
            frameLock.lock()
            frame = buffer
            frameLock.unlock()
        }
    }

    /// 状态提示按当前页面归类：红果页里的二维码失败等提示必须进「红果」日志，
    /// 不能一律写成「应用市场」，否则在设置页按红果过滤时看不到。
    private var statusLogPrefix: String {
        switch state.page {
        case .hongguo, .detail, .player: return "红果"
        case .workbuddy: return "WorkBuddy"
        case .games: return "小游戏"
        case .weather: return "天气"
        case .market: return "应用市场"
        }
    }

    private func showStatus(_ text: String, log: Bool = true) {
        state.status = text
        render()
        scheduleStatusClear()
        if log { onLog?("\(statusLogPrefix)：\(text)") }
    }

    private func scheduleStatusClear() {
        statusWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.isActive else { return }
            self.state.status = ""
            self.render()
        }
        statusWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.2, execute: work)
    }
}