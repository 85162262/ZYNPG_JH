import Foundation

/// 一轮问答 / 一条指令的执行记录，仪表上按“新→旧”倒序显示。
struct WorkBuddyTurn: Equatable {
    var question: String
    var answer: String
    var isCommand: Bool
}

/// 仪表端渲染用的只读快照。
struct WorkBuddySnapshot {
    var loggedIn = false
    var displayName = ""
    var listening = false
    var busy = false
    var transcript = ""
    var status = ""
    var turns: [WorkBuddyTurn] = []
    var focus = 0
}

/// WorkBuddy 在车机上的运行时：账号、语音、指令分发、AI 网关。
///
/// 分工是刻意的——能本机做的动作（开市场、放红果、切集）不发网络请求，
/// 只有自由长句才交给 AI 网关，所以没网时也还能用把件语音控制。
final class WorkBuddyHost {
    static let shared = WorkBuddyHost()

    private(set) var account: WorkBuddyAccount?
    private(set) var snapshot = WorkBuddySnapshot()

    /// 快照变化（主线程回调），`AppScreenHost` 据此重绘。
    var onUpdate: (() -> Void)?
    /// 执行本机指令，返回给用户看的一句话结果。
    var onCommand: ((WorkBuddyCommand) -> String?)?
    var onLog: ((String) -> Void)?

    private var askTask: Task<Void, Never>?

    private init() {
        account = WorkBuddyAccountStore.load()
        refreshLogin()

        // 网页登录态也算登录：仪表和市场行要一直显示，不用手动绑定账号。
        WorkBuddyWeb.shared.onLoginChange = { [weak self] _, _ in
            guard let self else { return }
            self.refreshLogin()
            self.publish()
        }

        let voice = WorkBuddyVoice.shared
        voice.onListeningChanged = { [weak self] listening in
            guard let self else { return }
            self.snapshot.listening = listening
            if listening {
                self.snapshot.transcript = ""
                self.snapshot.status = "请说话…"
            } else if self.snapshot.status == "请说话…" {
                self.snapshot.status = ""
            }
            self.publish()
        }
        voice.onPartial = { [weak self] text in
            guard let self else { return }
            self.snapshot.transcript = text
            self.publish()
        }
        voice.onFinal = { [weak self] text in
            self?.submit(text)
        }
        voice.onError = { [weak self] message in
            guard let self else { return }
            self.snapshot.status = message
            self.snapshot.listening = false
            self.publish()
        }
    }

    // MARK: - 账号

    /// 手动绑定账号优先，其次用网页登录态；两者任一成立就显示“已登录”。
    private func refreshLogin() {
        let manual = account?.loggedIn == true
        let web = WorkBuddyWeb.shared
        snapshot.loggedIn = manual || web.webLoggedIn
        if manual {
            snapshot.displayName = account?.displayName ?? ""
        } else if web.webLoggedIn {
            snapshot.displayName = web.webAccountName.isEmpty ? "网页账号" : web.webAccountName
        } else {
            snapshot.displayName = ""
        }
    }

    @discardableResult
    func bind(account name: String, token: String, nickname: String) -> String? {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let token = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return "账号不能为空" }
        guard token.count >= 6 else { return "访问令牌太短（至少 6 位）" }
        var updated = account ?? WorkBuddyAccount()
        updated.account = name
        updated.token = token
        updated.nickname = nickname.trimmingCharacters(in: .whitespacesAndNewlines)
        guard WorkBuddyAccountStore.save(updated) else { return "保存失败，请重试" }
        account = updated
        refreshLogin()
        snapshot.status = "已登录：\(updated.displayName)"
        onLog?("WorkBuddy：已登录（\(updated.displayName)）")
        publish()
        return nil
    }

    @discardableResult
    func updateGateway(_ url: String, model: String) -> String? {
        let url = url.trimmingCharacters(in: .whitespacesAndNewlines)
        if !url.isEmpty, !url.lowercased().hasPrefix("https://") {
            return "网关地址必须以 https:// 开头（iOS 默认禁止明文 HTTP）"
        }
        var updated = account ?? WorkBuddyAccount()
        updated.gateway = url
        updated.model = model.trimmingCharacters(in: .whitespacesAndNewlines)
        WorkBuddyAccountStore.save(updated)
        account = updated
        snapshot.status = url.isEmpty ? "已关闭 AI 网关" : "AI 网关已保存"
        publish()
        return nil
    }

    func logout() {
        WorkBuddyAccountStore.clear()
        account = nil
        refreshLogin()
        snapshot.turns = []
        snapshot.focus = 0
        snapshot.status = "已退出 WorkBuddy 账号"
        onLog?("WorkBuddy：已退出账号")
        publish()
    }

    // MARK: - 语音

    func toggleListening() {
        if snapshot.listening {
            WorkBuddyVoice.shared.stop()
        } else {
            startListening()
        }
    }

    func startListening() {
        guard !snapshot.listening else { return }
        snapshot.status = ""
        WorkBuddyVoice.shared.start()
        publish()
    }

    func stopListening() {
        if snapshot.listening { WorkBuddyVoice.shared.stop() }
        snapshot.transcript = ""
        if snapshot.status == "请说话…" { snapshot.status = "" }
        publish()
    }

    // MARK: - 指令

    /// 语音识别结果、手机端文字指令都从这里进来。
    func submit(_ raw: String) {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        stopListening()

        let command = WorkBuddyCommandParser.parse(text)
        onLog?("WorkBuddy：收到「\(text)」")

        switch command {
        case .ask(let question):
            // 网页版就绪时，自由语句直接填进 WorkBuddy 网页的输入框，由网页里的
            // Agent 回答（它本来就有完整的会话、工具和上下文）；只有网页没起来
            // 时才退回自建的 AI 网关。本地控制指令（打开红果、下一集…）不受影响。
            if WorkBuddyWeb.shared.isReady {
                WorkBuddyWeb.shared.send(question, autoSend: true) { ok in
                    if !ok { self.onLog?("WorkBuddy：网页里没找到输入框，这句话没发出去") }
                }
                record(question: question, answer: "已交给 WorkBuddy 网页处理", isCommand: false)
            } else {
                askAI(question)
            }
        default:
            let answer = onCommand?(command) ?? "已执行：\(command.title)"
            record(question: text, answer: answer, isCommand: true)
        }
    }

    func moveFocus(by delta: Int) {
        guard !snapshot.turns.isEmpty else { return }
        snapshot.focus = max(0, min(snapshot.turns.count - 1, snapshot.focus + delta))
        publish()
    }

    /// 离开 WorkBuddy 页时调用：停麦克风、收掉临时状态，但保留对话记录。
    func dismiss() {
        stopListening()
        snapshot.status = ""
        publish()
    }

    // MARK: - AI

    private func askAI(_ question: String) {
        guard let account, account.loggedIn else {
            record(question: question, answer: "未登录：先在手机上绑定 WorkBuddy 账号", isCommand: false)
            return
        }
        guard account.hasGateway else {
            record(question: question, answer: "未配置 AI 网关：手机「WorkBuddy › AI 网关」填入 https 地址与模型名", isCommand: false)
            return
        }
        askTask?.cancel()
        snapshot.busy = true
        snapshot.status = "WorkBuddy 正在回答…"
        publish()

        let history = snapshot.turns.filter { !$0.isCommand }.prefix(3).reversed()
        askTask = Task { [weak self] in
            guard let self else { return }
            do {
                let answer = try await WorkBuddyChat.ask(question, account: account, history: Array(history))
                await MainActor.run {
                    self.snapshot.busy = false
                    self.snapshot.status = ""
                    self.record(question: question, answer: answer, isCommand: false)
                }
            } catch {
                await MainActor.run {
                    self.snapshot.busy = false
                    self.snapshot.status = ""
                    let message = (error as? LocalizedError)?.errorDescription ?? "请求失败"
                    self.record(question: question, answer: message, isCommand: false)
                }
            }
        }
    }

    // MARK: - 内部

    private func record(question: String, answer: String, isCommand: Bool) {
        snapshot.turns.insert(WorkBuddyTurn(question: question, answer: answer, isCommand: isCommand), at: 0)
        if snapshot.turns.count > 20 { snapshot.turns.removeLast(snapshot.turns.count - 20) }
        snapshot.focus = 0
        snapshot.status = ""
        publish()
    }

    private func publish() {
        if Thread.isMainThread {
            onUpdate?()
        } else {
            DispatchQueue.main.async { [weak self] in self?.onUpdate?() }
        }
    }
}

/// 最小可用的 OpenAI 兼容对话客户端（/chat/completions）。
enum WorkBuddyChat {
    enum Failure: LocalizedError {
        case badEndpoint
        case http(Int, String)
        case empty
        case decoding

        var errorDescription: String? {
            switch self {
            case .badEndpoint: return "AI 网关地址无效"
            case .http(let code, let body): return "AI 网关返回 \(code)：\(body)"
            case .empty: return "AI 返回了空内容"
            case .decoding: return "AI 返回格式无法解析"
            }
        }
    }

    private struct Message: Codable {
        let role: String
        let content: String
    }

    private struct RequestBody: Codable {
        let model: String
        let messages: [Message]
        let temperature: Double
        let max_tokens: Int
    }

    private struct ResponseBody: Decodable {
        struct Choice: Decodable {
            struct Content: Decodable { let content: String }
            let message: Content
        }
        let choices: [Choice]
    }

    static func ask(_ question: String, account: WorkBuddyAccount, history: [WorkBuddyTurn]) async throws -> String {
        guard let url = account.chatEndpoint() else { throw Failure.badEndpoint }

        var messages: [Message] = [
            Message(role: "system", content: "你是车机语音助手 WorkBuddy，回答控制在 80 字以内，直接给结论，不要客套。"),
        ]
        for turn in history {
            messages.append(Message(role: "user", content: turn.question))
            messages.append(Message(role: "assistant", content: turn.answer))
        }
        messages.append(Message(role: "user", content: question))

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 25
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(account.token)", forHTTPHeaderField: "Authorization")
        request.httpBody = try JSONEncoder().encode(
            RequestBody(model: account.chatModel, messages: messages, temperature: 0.5, max_tokens: 320)
        )

        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            let body = String(data: data, encoding: .utf8) ?? ""
            throw Failure.http(status, String(body.prefix(120)))
        }
        guard let decoded = try? JSONDecoder().decode(ResponseBody.self, from: data),
              let content = decoded.choices.first?.message.content.trimmingCharacters(in: .whitespacesAndNewlines),
              !content.isEmpty else {
            throw data.isEmpty ? Failure.empty : Failure.decoding
        }
        return content
    }
}
