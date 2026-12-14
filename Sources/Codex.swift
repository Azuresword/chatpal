import AppKit
import Foundation

// MARK: - Finding and checking the Codex CLI

/// The Codex command-line program already on this Mac, signed in with the user's ChatGPT account.
enum LocalCodex {
    static func findBinary(override: String) -> URL? {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser
        if !override.isEmpty {
            let path = (override as NSString).expandingTildeInPath
            return fm.isExecutableFile(atPath: path) ? URL(fileURLWithPath: path) : nil
        }
        var candidates = ["/opt/homebrew/bin/codex", "/usr/local/bin/codex"]
        candidates += [".local/bin/codex", ".npm-global/bin/codex", ".bun/bin/codex", ".cargo/bin/codex"]
            .map { home.appendingPathComponent($0).path }
        // npm installs under nvm live beside the node they were installed with; newest node first.
        let nvm = home.appendingPathComponent(".nvm/versions/node")
        let nodes = ((try? fm.contentsOfDirectory(atPath: nvm.path)) ?? [])
            .sorted { $0.compare($1, options: .numeric) == .orderedDescending }
        candidates += nodes.map { nvm.appendingPathComponent($0).appendingPathComponent("bin/codex").path }
        return candidates.first { fm.isExecutableFile(atPath: $0) }.map { URL(fileURLWithPath: $0) }
    }

    /// An empty folder to run in, so Codex has no project to look at.
    static var workDir: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ChatPal/codex-cwd", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func process(_ exe: URL, _ arguments: [String]) -> Process {
        let proc = Process()
        proc.executableURL = exe
        proc.arguments = arguments
        proc.currentDirectoryURL = workDir
        // The npm launcher is a node script; node sits next to it. An app started from the
        // Dock gets a bare PATH, so put that folder first.
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = exe.deletingLastPathComponent().path + ":" + (env["PATH"] ?? "/usr/bin:/bin") + ":/usr/local/bin:/opt/homebrew/bin"
        proc.environment = env
        return proc
    }

    /// Whether Codex is signed in; nil when that could not be determined.
    static func loggedIn(_ exe: URL) async -> Bool? {
        await withCheckedContinuation { done in
            DispatchQueue.global().async {
                let proc = process(exe, ["login", "status"])
                let out = Pipe()
                proc.standardOutput = out
                proc.standardError = out
                proc.standardInput = FileHandle.nullDevice
                guard (try? proc.run()) != nil else { return done.resume(returning: nil) }
                let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                proc.waitUntilExit()
                if text.localizedCaseInsensitiveContains("not logged in") { return done.resume(returning: false) }
                done.resume(returning: text.localizedCaseInsensitiveContains("logged in") ? true : (proc.terminationStatus == 0 ? true : false))
            }
        }
    }

    /// Names of the MCP servers in the user's Codex config. They are switched off for this
    /// app's server: none are needed to rewrite a chat message, and starting them is slow.
    static func configuredMCPServers() -> [String] {
        let path = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex/config.toml").path
        guard let text = try? String(contentsOfFile: path, encoding: .utf8),
              let re = try? NSRegularExpression(pattern: #"^\[mcp_servers\.("[^"]+"|[A-Za-z0-9_-]+)\]\s*$"#, options: .anchorsMatchLines)
        else { return [] }
        let ns = text as NSString
        return re.matches(in: text, range: NSRange(location: 0, length: ns.length)).map { ns.substring(with: $0.range(at: 1)) }
    }
}

// MARK: - A long-lived Codex app server

/// Talks to `codex app-server` over stdio (newline-delimited JSON-RPC).
///
/// Starting Codex and scanning the user's skills costs several seconds, and that cost is paid
/// on the first turn of every thread. So this keeps one process and one thread alive and sends
/// each request as another turn: the first request of a conversation takes about five seconds
/// longer, the rest a second or two. The price is that earlier requests stay in the thread as
/// background, which is why a thread belongs to one conversation and is replaced when the
/// user starts a new one.
///
/// Every request counts against the user's ChatGPT plan, the same allowance their own Codex
/// work draws on, so nothing here spends a request the user did not ask for.
actor CodexServer {
    static let shared = CodexServer()

    private var proc: Process?
    private var input: FileHandle?
    private var generation = 0
    private var key = ""
    private var nextID = 1
    private var pending: [Int: CheckedContinuation<[String: Any], Error>] = [:]

    private var model = ""
    private var threadID: String?
    private var turnsInThread = 0

    private struct Turn {
        let threadID: String
        var id: String?
        var emit: ((String) -> Void)?
        var done: CheckedContinuation<Void, Error>?
        var result: Result<Void, Error>?
        var failure: String?
        var streamedItems: Set<String> = []
        var cancelled = false
    }
    private var turn: Turn?

    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    /// What the model is told once per thread. Each request then carries its own instructions.
    private static let baseInstructions = """
    You are the engine behind a chat-assistant app. Each user message is a complete request with its own instructions: follow them exactly and reply with only the output they ask for, in the layout they give. Earlier turns in this thread are earlier requests about the same chat; treat them as background, never as something to continue or refer to. You have no tools here, so answer directly.
    """

    // MARK: Public

    /// Sends one request and streams the reply through `emit`.
    func run(config: LLMConfig, prompt: String, image: LLMImage?, emit: @escaping (String) -> Void) async throws {
        await acquire()
        defer { release() }
        try Task.checkCancellation()
        try await ensureThread(config)

        var imagePath: String?
        if let image {
            let ext = ["image/png": "png", "image/webp": "webp", "image/gif": "gif"][image.mediaType] ?? "jpg"
            let url = LocalCodex.workDir.appendingPathComponent("shot-\(UUID().uuidString).\(ext)")
            try image.data.write(to: url)
            imagePath = url.path
        }
        defer { if let imagePath { try? FileManager.default.removeItem(atPath: imagePath) } }
        try await runTurn(text: prompt, imagePath: imagePath, emit: emit)
    }

    /// Starts the server and opens a thread ahead of the first request. No model call is made.
    func prepare(config: LLMConfig) async {
        await acquire()
        defer { release() }
        try? await ensureThread(config)
    }

    /// Drops the current thread so the next conversation starts clean.
    func newThread() {
        threadID = nil
        turnsInThread = 0
    }

    // MARK: Server and thread

    private func ensureServer(_ config: LLMConfig) async throws {
        guard let exe = config.executable else { throw LLMError(message: "没找到本机的 Codex 程序") }
        let wanted = exe.path + "|" + config.model
        if proc == nil || !(proc?.isRunning ?? false) || wanted != key {
            try await start(exe: exe, model: config.model)
            key = wanted
        }
    }

    private func ensureThread(_ config: LLMConfig) async throws {
        try await ensureServer(config)
        // A thread that has grown long is replaced, so old requests don't pile up as context.
        if threadID == nil || turnsInThread >= 30 {
            let result = try await request("thread/start", [
                "approvalPolicy": "never", "sandbox": "read-only", "ephemeral": true,
                "cwd": LocalCodex.workDir.path, "model": model,
                "baseInstructions": CodexServer.baseInstructions,
            ])
            guard let id = (result["thread"] as? [String: Any])?["id"] as? String else {
                throw LLMError(message: "Codex 没有建立会话")
            }
            threadID = id
            turnsInThread = 0
        }
    }

    /// How much of the plan's allowance is used, as the account reports it.
    func usage(config: LLMConfig) async -> (percent: Int, resets: Date?)? {
        await acquire()
        defer { release() }
        guard (try? await ensureServer(config)) != nil,
              let result = try? await request("account/rateLimits/read", [:]),
              let primary = (result["rateLimits"] as? [String: Any])?["primary"] as? [String: Any],
              let used = primary["usedPercent"] as? NSNumber else { return nil }
        let resets = (primary["resetsAt"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue) }
        return (used.intValue, resets)
    }

    private func start(exe: URL, model wantedModel: String) async throws {
        stop()
        var args = ["app-server"]
        for name in LocalCodex.configuredMCPServers() { args += ["-c", "mcp_servers.\(name).enabled=false"] }
        // No completion hook, no project docs, and none of the agent tooling: this is plain text in, text out.
        args += ["-c", "notify=[]", "-c", "project_doc_max_bytes=0"]
        for feature in ["plugins", "apps", "hooks", "multi_agent", "shell_tool", "unified_exec", "image_generation",
                        "skill_search", "tool_suggest", "browser_use", "computer_use", "goals"] {
            args += ["--disable", feature]
        }
        let proc = LocalCodex.process(exe, args)
        let stdin = Pipe(), stdout = Pipe()
        proc.standardInput = stdin
        proc.standardOutput = stdout
        proc.standardError = FileHandle.nullDevice
        do { try proc.run() } catch { throw LLMError(message: "启动本机 Codex 失败：\(error.localizedDescription)") }
        self.proc = proc
        self.input = stdin.fileHandleForWriting
        generation += 1
        let mine = generation
        let reader = stdout.fileHandleForReading
        Task.detached { [weak self] in
            do {
                for try await line in reader.bytes.lines { await self?.handle(line) }
            } catch {}
            await self?.ended(mine)
        }

        _ = try await request("initialize", ["clientInfo": ["name": "chatpal", "title": "ChatPal", "version": "1.0"]])
        send(["method": "initialized"])

        if !wantedModel.isEmpty {
            model = wantedModel
        } else {
            // The model in the user's Codex config may not be available to a ChatGPT login,
            // so ask which models this account can use and take its default.
            let list = (try await request("model/list", [:]))["data"] as? [[String: Any]] ?? []
            let pick = list.first { $0["isDefault"] as? Bool == true } ?? list.first
            guard let name = (pick?["model"] ?? pick?["id"]) as? String else {
                throw LLMError(message: "Codex 没有返回可用的模型，确认已用 ChatGPT 账号登录")
            }
            model = name
        }
    }

    private func stop() {
        if let proc, proc.isRunning { proc.terminate() }
        proc = nil
        input = nil
        threadID = nil
        turnsInThread = 0
    }

    /// The process went away: fail whatever was waiting on it. Ignored if a newer process has replaced it.
    private func ended(_ which: Int) {
        guard which == generation else { return }
        proc = nil
        input = nil
        threadID = nil
        let error = LLMError(message: "本机 Codex 意外退出了，再试一次")
        for (_, c) in pending { c.resume(throwing: error) }
        pending = [:]
        finishTurn(.failure(error))
    }

    // MARK: Turns

    private func runTurn(text: String, imagePath: String?, emit: ((String) -> Void)?) async throws {
        guard let threadID else { throw LLMError(message: "Codex 会话不可用") }
        var items: [[String: Any]] = [["type": "text", "text": text, "text_elements": [Any]()]]
        if let imagePath { items.append(["type": "localImage", "path": imagePath]) }
        turn = Turn(threadID: threadID, emit: emit)
        defer { turn = nil }

        try await withTaskCancellationHandler {
            // The response carries the turn id; notifications for the turn may already be arriving.
            let started = try await request("turn/start", ["threadId": threadID, "input": items, "effort": "low"])
            turn?.id = (started["turn"] as? [String: Any])?["id"] as? String
            if turn?.cancelled == true { interrupt() }
            if let result = turn?.result { return try result.get() }

            let watchdog = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 150_000_000_000)
                if !Task.isCancelled { await self?.timeOut(threadID) }
            }
            defer { watchdog.cancel() }
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                turn?.done = c
            }
        } onCancel: {
            Task { await self.cancelTurn(threadID) }
        }
        turnsInThread += 1
    }

    private func cancelTurn(_ threadID: String) {
        guard turn?.threadID == threadID else { return }
        turn?.cancelled = true
        interrupt()
    }

    private func timeOut(_ threadID: String) {
        guard turn?.threadID == threadID else { return }
        interrupt()
        finishTurn(.failure(LLMError(message: "本机 Codex 太久没有回应")))
    }

    private func interrupt() {
        guard let t = turn, let id = t.id else { return } // without an id yet, runTurn interrupts once it has one
        nextID += 1
        send(["id": nextID, "method": "turn/interrupt", "params": ["threadId": t.threadID, "turnId": id]])
    }

    private func finishTurn(_ result: Result<Void, Error>) {
        guard turn != nil, turn?.result == nil else { return }
        turn?.result = result
        if let done = turn?.done {
            turn?.done = nil
            done.resume(with: result)
        }
    }

    // MARK: Wire

    private func handle(_ line: String) {
        guard let data = line.data(using: .utf8),
              let message = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return }

        guard let method = message["method"] as? String else {
            // A response to one of our requests.
            guard let id = message["id"] as? Int, let waiting = pending.removeValue(forKey: id) else { return }
            if let error = message["error"] as? [String: Any] {
                waiting.resume(throwing: LLMError(message: "Codex 出错：\(error["message"] as? String ?? "未知错误")"))
            } else {
                waiting.resume(returning: message["result"] as? [String: Any] ?? [:])
            }
            return
        }
        if let id = message["id"] {
            // The server asking us to approve or do something. Nothing here should need that; say no.
            send(["id": id, "error": ["code": -32601, "message": "not supported by this client"]])
            return
        }

        let params = message["params"] as? [String: Any] ?? [:]
        guard let current = turn, params["threadId"] as? String == current.threadID else { return }
        switch method {
        case "item/agentMessage/delta":
            guard let delta = params["delta"] as? String else { return }
            if let item = params["itemId"] as? String { turn?.streamedItems.insert(item) }
            current.emit?(delta)
        case "item/completed":
            // Only needed when a message arrives whole instead of as deltas.
            guard let item = params["item"] as? [String: Any], item["type"] as? String == "agentMessage",
                  let text = item["text"] as? String, let id = item["id"] as? String,
                  !current.streamedItems.contains(id) else { return }
            current.emit?(text)
        case "error":
            if params["willRetry"] as? Bool != true {
                turn?.failure = (params["error"] as? [String: Any])?["message"] as? String
            }
        case "turn/completed":
            let info = params["turn"] as? [String: Any] ?? [:]
            switch info["status"] as? String {
            case "completed":
                finishTurn(.success(()))
            case "interrupted":
                finishTurn(.failure(CancellationError()))
            default:
                let raw = (info["error"] as? [String: Any])?["message"] as? String ?? current.failure ?? "未知错误"
                finishTurn(.failure(LLMError(message: "Codex 出错：\(CodexServer.readable(raw))")))
            }
        default:
            break
        }
    }

    /// Codex wraps the API's error as a JSON string; dig out the sentence meant for people.
    private static func readable(_ raw: String) -> String {
        if raw.contains("429") || raw.localizedCaseInsensitiveContains("too many requests") || raw.localizedCaseInsensitiveContains("usage limit") {
            return "ChatGPT 账号被限流了（请求太密，或本周额度快用完）。等一会儿再试，或在设置里换一个 AI 服务"
        }
        if let data = raw.data(using: .utf8), let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
           let inner = (obj["error"] as? [String: Any])?["message"] as? String {
            return inner
        }
        return String(raw.prefix(300))
    }

    /// How long one request may go unanswered. A hidden default lets the self-test use less.
    private static var requestTimeout: Double {
        let set = UserDefaults.standard.double(forKey: "codex.requestTimeout")
        return set > 0 ? set : 60
    }

    /// Sends a request and waits for its answer. Requests run one at a time, so a request that
    /// is never answered would hold up every later one: it gives up after `requestTimeout`,
    /// and when its task is cancelled.
    private func request(_ method: String, _ params: [String: Any]) async throws -> [String: Any] {
        nextID += 1
        let id = nextID
        let watchdog = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(CodexServer.requestTimeout * 1_000_000_000))
            if !Task.isCancelled { await self?.giveUp(id) }
        }
        defer { watchdog.cancel() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { c in
                pending[id] = c
                if !send(["id": id, "method": method, "params": params]) {
                    pending[id] = nil
                    c.resume(throwing: LLMError(message: "连不上本机 Codex"))
                }
            }
        } onCancel: {
            Task { await self.abandon(id) }
        }
    }

    /// The request's task was cancelled: stop waiting for the answer.
    private func abandon(_ id: Int) {
        pending.removeValue(forKey: id)?.resume(throwing: CancellationError())
    }

    /// No answer in time. A server that stops answering is likely stuck, so it is ended
    /// and the next request starts a fresh one.
    private func giveUp(_ id: Int) {
        guard let waiting = pending.removeValue(forKey: id) else { return }
        stop()
        waiting.resume(throwing: LLMError(message: "本机 Codex 太久没有回应，已结束它，再试一次会重新启动"))
    }

    @discardableResult
    private func send(_ message: [String: Any]) -> Bool {
        guard let input, var data = try? JSONSerialization.data(withJSONObject: message) else { return false }
        data.append(0x0A)
        return (try? input.write(contentsOf: data)) != nil
    }

    // MARK: One request at a time

    private func acquire() async {
        if !busy {
            busy = true
            return
        }
        await withCheckedContinuation { waiters.append($0) }
    }

    private func release() {
        if waiters.isEmpty {
            busy = false
        } else {
            waiters.removeFirst().resume()
        }
    }
}
