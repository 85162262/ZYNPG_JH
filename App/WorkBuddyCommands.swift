import Foundation

/// 一条语音指令。能本机执行的一律本机执行（离线可用、延迟低），
/// 没命中任何关键词的自由长句才走 AI 网关。
enum WorkBuddyCommand: Equatable {
    case openMarket
    case closeMarket
    case openHongguo
    case openRank
    case openHistory
    case openTheater
    case openFavorites
    case openReservations
    case favorite
    case unfavorite
    case reserve
    case unreserve
    case playPause
    case nextEpisode
    case previousEpisode
    case back
    case login
    case logout
    case help
    case ask(String)

    var title: String {
        switch self {
        case .openMarket: return "打开应用市场"
        case .closeMarket: return "退出应用市场"
        case .openHongguo: return "打开红果短剧"
        case .openRank: return "打开排行榜"
        case .openHistory: return "打开历史观看"
        case .openTheater: return "打开剧场"
        case .openFavorites: return "打开收藏"
        case .openReservations: return "打开我的预约"
        case .favorite: return "收藏"
        case .unfavorite: return "取消收藏"
        case .reserve: return "预约"
        case .unreserve: return "取消预约"
        case .playPause: return "播放 / 暂停"
        case .nextEpisode: return "下一集"
        case .previousEpisode: return "上一集"
        case .back: return "返回上一层"
        case .login: return "扫码登录"
        case .logout: return "退出 WorkBuddy 账号"
        case .help: return "指令说明"
        case .ask(let text): return text
        }
    }
}

enum WorkBuddyCommandParser {
    /// 顺序有意义：「关闭市场」必须先于「市场」，「红果」必须先于「播放」，
    /// 「播放历史」必须先于「播放」，「取消收藏 / 我的预约」必须先于单字的「收藏 / 预约」。
    private static let rules: [(keys: [String], command: WorkBuddyCommand)] = [
        (["退出市场", "关闭市场", "关掉市场", "收起市场", "回仪表", "退出应用"], .closeMarket),
        (["排行榜", "热播榜", "榜单", "排行"], .openRank),
        (["观看历史", "历史记录", "播放历史", "观看记录", "历史"], .openHistory),
        (["剧场", "上新日历", "日历", "上新"], .openTheater),
        (["我的预约", "预约列表", "预约记录", "打开预约", "查看预约", "预约页"], .openReservations),
        (["取消预约"], .unreserve),
        (["打开收藏", "我的收藏", "收藏列表", "查看收藏", "收藏页"], .openFavorites),
        (["取消收藏", "移出收藏"], .unfavorite),
        (["收藏这部", "收藏一下", "收藏它", "加收藏", "收藏"], .favorite),
        (["预约"], .reserve),
        (["红果", "短剧", "刷剧", "片库"], .openHongguo),
        (["打开市场", "进入市场", "应用市场", "回到市场", "打开应用"], .openMarket),
        (["扫码登录", "登录红果", "登录吧", "扫码"], .login),
        (["退出登录", "登出", "注销"], .logout),
        (["上一集", "上个集", "前一集", "上集"], .previousEpisode),
        (["下一集", "下个集", "后一集", "下集"], .nextEpisode),
        (["暂停", "继续播", "接着播", "播放", "停一下", "暂停一下"], .playPause),
        (["返回", "后退", "退回去", "返回上一层", "回去"], .back),
        (["帮助", "能做什么", "有什么指令", "指令说明", "你会什么"], .help),
    ]

    static func parse(_ raw: String) -> WorkBuddyCommand {
        let text = normalize(raw)
        guard !text.isEmpty else { return .ask(raw) }
        for rule in rules {
            if rule.keys.contains(where: { text.contains(normalize($0)) }) {
                return rule.command
            }
        }
        return .ask(raw.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// 去掉识别结果里的空格与标点，避免「打开 红果短剧。」匹配不上。
    private static func normalize(_ text: String) -> String {
        let dropped = CharacterSet.whitespacesAndNewlines
            .union(.punctuationCharacters)
            .union(.symbols)
        return String(text.unicodeScalars.filter { !dropped.contains($0) })
    }
}
