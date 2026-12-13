import AppKit
import Foundation

// MARK: - Rendering memory as a document

/// Turns the memory into a Feishu document: tables organised by the kind of human memory
/// each note belongs to, and a whiteboard that draws the notes as an associative network.
/// Pure rendering: nothing here talks to Feishu.
@MainActor
enum MemoryDocument {
    static let title = "ChatPal 记忆"
    /// The first heading of the part that is rebuilt on every sync. Everything above it
    /// (the introduction and the whiteboard) stays in place so the whiteboard keeps its identity.
    static let anchorHeading = "未完成的事"

    private static let systemColor = ["语义记忆": "light-blue", "情景记忆": "light-yellow", "前瞻记忆": "light-red", "程序性记忆": "light-green"]

    // MARK: Whole document (first creation)

    static func full(_ memory: Memory, now: Date = Date()) -> String {
        """
        <title>\(title)</title>
        <callout emoji="🧠" background-color="light-blue"><p>这是浮窗「英文聊天助手」的记忆，按人的记忆方式组织：读屏是一次经历，经历被编码成一条条记忆，反复出现的记得牢，没再提的会淡忘。</p><p>每次读屏后浮窗会把这里重建一遍。要纠正记忆，请在浮窗的记忆页置顶或删除；直接改这份文档，下次同步会被覆盖。</p></callout>
        <h1>记忆关联图</h1>
        <p>方块是一条记忆，颜色表示它属于哪类记忆；六边形是线索，也就是被两条以上记忆共同提到的人、产品或技术，顺着线索能从一条记忆想到另一条；带「关于」的箭头是模型在记下时标注的关联。</p>
        <whiteboard type="mermaid">
        \(escape(mermaid(memory, now: now), keepNewlines: true))
        </whiteboard>
        \(body(memory, now: now))
        """
    }

    // MARK: The rebuilt part

    static func body(_ memory: Memory, now: Date = Date()) -> String {
        let contacts = memory.contacts.sorted { $0.updated > $1.updated }
        let live = contacts.flatMap(\.activeItems)
        var x = ""

        // Prospective memory first: it is the part the reader may need to act on.
        x += "<h1>\(anchorHeading)</h1>"
        x += "<p>前瞻记忆：答应过对方的、对方答应过你的、还悬着的事。它们不按遗忘曲线淡出：10 天没提会标注可能已变，60 天没提才会放下。</p>"
        let open = contacts.flatMap { c in c.activeItems.filter { Memory.system(for: $0.kind) == "前瞻记忆" }.map { (c.name, $0) } }
            .sorted { $0.1.last < $1.1.last }
        if open.isEmpty {
            x += "<p>目前没有未完成的约定或待办。</p>"
        } else {
            x += table(["对方", "类型", "事项", "记了多久", "留意"], widths: [130, 70, 380, 100, 140], rows: open.map { name, item in
                let age = days(item.last, now)
                return [cell(name), cell(item.kind, color: "light-red"), cell(item.text), cell(age == 0 ? "今天" : "\(age) 天"),
                        cell(age >= 10 ? "较久没提，可能已变" : "")]
            })
        }

        x += "<h1>对每个人记得什么</h1>"
        x += "<p>更新于 \(stamp(now, full: true)) · \(contacts.count) 位联系人 · \(live.count) 条记忆。「记得」是按遗忘曲线算出的当前回忆概率，低于 25% 的不再主动想起，低于 5% 的会被淡忘。</p>"
        if contacts.isEmpty { x += "<p>还没有记忆。在浮窗里读一次屏（⌃⌥R）就会开始记。</p>" }
        for c in contacts {
            x += "<h2>\(escape(c.name))</h2>"
            x += "<p>读过 \(c.reads) 次屏 · 上次 \(stamp(c.updated, full: false))</p>"
            let order = Dictionary(uniqueKeysWithValues: Memory.systems.enumerated().map { ($1, $0) })
            let items = c.items.filter { $0.status != .retired }.sorted { a, b in
                if (a.status == .active) != (b.status == .active) { return a.status == .active }
                let sa = order[Memory.system(for: a.kind)] ?? 9, sb = order[Memory.system(for: b.kind)] ?? 9
                return sa != sb ? sa < sb : memory.strength(a, now: now) > memory.strength(b, now: now)
            }
            if items.isEmpty {
                x += "<p>关于这个人还没有记下什么。</p>"
                continue
            }
            x += table(["记忆类型", "内容", "记得", "确认", "上次见到"], widths: [130, 430, 100, 70, 90], rows: items.map { item in
                let system = Memory.system(for: item.kind)
                let done = item.status == .resolved
                let recall = Int(memory.strength(item, now: now) * 100)
                let state = done ? "已完成" : item.pinned ? "置顶" : recall < Int(Memory.recallFloor * 100) ? "\(recall)%（淡出中）" : "\(recall)%"
                return [cell("\(system) · \(item.kind)", color: done ? "light-gray" : systemColor[system]),
                        cell(done ? "<del>\(escape(item.text))</del>" : escape(item.text), raw: true),
                        cell(state), cell("\(item.hits) 次"), cell(stamp(item.last, full: false))]
            })
        }

        x += "<h1>我的说话风格</h1>"
        x += "<p>程序性记忆：不是「知道什么」，而是「怎么做」。浮窗替你写英文时照这个来，所以对方听到的一直是同一个人。</p>"
        if memory.style.samples.isEmpty {
            x += "<p>还没有样本。读屏时会收集你自己发过的英文。</p>"
        } else {
            if !memory.style.card.isEmpty {
                x += memory.style.card.components(separatedBy: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
                    .map { "<p>\(escape($0))</p>" }.joined()
            } else {
                x += "<p>样本满 4 句后会提炼成一段描述，现在先直接参考原话。</p>"
            }
            x += "<p>最近的原话（共 \(memory.style.samples.count) 句）：</p><ul>"
                + memory.style.samples.suffix(8).map { "<li>\(escape($0))</li>" }.joined() + "</ul>"
        }

        x += "<h1>最近的变化</h1>"
        let changes = contacts.flatMap { c in c.log.map { (c.name, $0) } }.sorted { $0.1.at > $1.1.at }.prefix(20)
        if changes.isEmpty {
            x += "<p>还没有变化记录。</p>"
        } else {
            x += table(["时间", "对方", "发生了什么"], widths: [120, 140, 560], rows: changes.map { name, change in
                [cell(stamp(change.at, full: false)), cell(name), cell(MemoryChangeList.describe(change))]
            })
        }

        x += "<h1>它是怎么记的</h1>"
        x += "<p>设计上对照的是人的记忆机制，每一条都对应浮窗里一个具体做法。</p>"
        x += table(["人的记忆", "在这里的做法"], widths: [250, 570], rows: principles.map { [cell($0.0), cell($0.1)] })
        return x
    }

    private static let principles: [(String, String)] = [
        ("选择性注意与编码", "一次读屏是一段经历。只把以后还用得上的东西编码成记忆，其余不留。"),
        ("语义、情景、前瞻、程序性记忆", "对方是谁和偏好属于语义记忆；聊过的事属于情景记忆；约定和待办属于前瞻记忆；说话方式属于程序性记忆。四类分开记，淡忘速度也不同。"),
        ("遗忘曲线", "每条记忆有一个稳定度 S。回忆概率 R = e^(−t/S)，t 是距上次见到的天数。闲聊的话题约一个月降到三分之一，一个人的身份要大半年。"),
        ("提取强化与间隔效应", "记忆再次被确认时稳定度上升，而且越是快忘的时候被确认，升得越多。隔几周又出现的事比同一天重复三遍的记得久。"),
        ("再巩固", "被重新想起的记忆是可改写的。细节变了就修订并保留原话，而不是另记一条互相矛盾的。"),
        ("前瞻记忆", "「记得要去做」的事不按遗忘曲线淡出，直到被标为完成。超过 10 天没提会提示可能已变，免得把过期的承诺当真；超过 60 天没提才会放下。"),
        ("联想网络", "记忆不是清单而是网络。共同提到的人、产品、技术是线索，顺着线索能从一条想到另一条，包括跨联系人。"),
        ("巩固", "条目多了以后在后台整理：合并重复的，把一串旧话题压成要点，保留未完成的事。整理前留快照，可以撤销。"),
        ("来源监控与元记忆", "每条记忆记着来自第几次读屏、确认过几次、现在记得多少。记错了你可以删除，说对了可以置顶，置顶的不许再被改写。"),
    ]

    // MARK: The associative network

    /// A Mermaid flowchart of the memory: one cluster per contact, notes coloured by memory
    /// system, and the shared concepts that link notes to each other.
    static func mermaid(_ memory: Memory, now: Date = Date()) -> String {
        let contacts = Array(memory.contacts.sorted { $0.updated > $1.updated }.prefix(8))
        var lines = ["flowchart LR", "  ME((\"我\"))"]
        var shown: [String: String] = [:] // "contact/id" → node name

        for (ci, c) in contacts.enumerated() {
            // The strongest notes, and every open loop; a crowded cluster stops being readable.
            let notes = c.items.filter { $0.status != .retired }
                .sorted { rank($0, memory, now) > rank($1, memory, now) }.prefix(12)
            lines.append("  subgraph G\(ci)[\"\(label(c.name, limit: 30))\"]")
            lines.append("    H\(ci)([\"\(label(c.name, limit: 24))\"]):::contact")
            for item in notes {
                let node = "N\(ci)_\(item.id)"
                shown["\(c.name)/\(item.id)"] = node
                let recall = Int(memory.strength(item, now: now) * 100)
                let state = item.status == .resolved ? "已完成" : item.pinned ? "置顶" : "记得 \(recall)%"
                let style = item.status == .resolved ? "done"
                    : (!item.pinned && memory.strength(item, now: now) < Memory.recallFloor) ? "faded" : className(Memory.system(for: item.kind))
                lines.append("    \(node)[\"\(item.kind)｜\(label(item.text, limit: 26))<br/>\(state) · 确认 \(item.hits) 次\"]:::\(style)")
            }
            lines.append("  end")
            lines.append("  ME --- H\(ci)")
            for item in notes { lines.append("  H\(ci) --- N\(ci)_\(item.id)") }
            // Associations the model named when it encoded a note.
            for item in notes {
                for target in item.links ?? [] where shown["\(c.name)/\(target)"] != nil {
                    lines.append("  N\(ci)_\(item.id) -->|关于| N\(ci)_\(target)")
                }
            }
        }

        // Shared concepts are the cues: a hexagon per term, tied to every note that mentions it.
        var k = 0
        for concept in memory.sharedConcepts(now: now) {
            let nodes = concept.notes.compactMap { shown["\($0.contact)/\($0.id)"] }
            guard nodes.count >= 2 else { continue }
            lines.append("  K\(k){{\"\(label(concept.term, limit: 20))\"}}:::concept")
            for node in nodes { lines.append("  \(node) -.- K\(k)") }
            k += 1
        }

        if !memory.style.samples.isEmpty {
            let summary = memory.style.card.isEmpty ? "\(memory.style.samples.count) 句原话" : label(memory.style.card.components(separatedBy: "\n").first ?? "", limit: 26)
            lines.append("  STYLE[\"我的说话风格<br/>\(summary)\"]:::procedural")
            lines.append("  ME --- STYLE")
        }

        lines += [
            "  classDef contact fill:#1f2937,stroke:#111827,color:#ffffff",
            "  classDef semantic fill:#dbeafe,stroke:#3b82f6,color:#1e3a8a",
            "  classDef episodic fill:#fef3c7,stroke:#f59e0b,color:#78350f",
            "  classDef prospective fill:#fee2e2,stroke:#ef4444,color:#7f1d1d",
            "  classDef procedural fill:#dcfce7,stroke:#22c55e,color:#14532d",
            "  classDef concept fill:#f3e8ff,stroke:#a855f7,color:#581c87",
            "  classDef faded fill:#f9fafb,stroke:#9ca3af,color:#9ca3af,stroke-dasharray: 5 4",
            "  classDef done fill:#f3f4f6,stroke:#d1d5db,color:#9ca3af",
        ]
        return lines.joined(separator: "\n")
    }

    private static func rank(_ item: MemoryItem, _ memory: Memory, _ now: Date) -> Double {
        (item.status == .active && Memory.system(for: item.kind) == "前瞻记忆" ? 10 : 0) + (item.pinned ? 5 : 0)
            + (item.status == .active ? 1 : 0) + memory.strength(item, now: now)
    }

    private static func className(_ system: String) -> String {
        ["语义记忆": "semantic", "情景记忆": "episodic", "前瞻记忆": "prospective", "程序性记忆": "procedural"][system] ?? "episodic"
    }

    /// Text safe inside a quoted Mermaid label, cut to a readable length.
    private static func label(_ text: String, limit: Int) -> String {
        var t = text.replacingOccurrences(of: "\n", with: " ")
        for (bad, good) in [("\"", "'"), ("<", "‹"), (">", "›"), ("|", "/"), ("#", "＃"), ("`", "'")] {
            t = t.replacingOccurrences(of: bad, with: good)
        }
        return t.count > limit ? String(t.prefix(limit)) + "…" : t
    }

    // MARK: XML helpers

    /// `keepNewlines` is for diagram source, where a line break is syntax rather than text.
    static func escape(_ text: String, keepNewlines: Bool = false) -> String {
        let t = text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
        return keepNewlines ? t : t.replacingOccurrences(of: "\n", with: "<br/>")
    }

    private static func cell(_ text: String, color: String? = nil, raw: Bool = false) -> (String, String?) {
        (raw ? text : escape(text), color)
    }

    private static func table(_ headers: [String], widths: [Int], rows: [[(String, String?)]]) -> String {
        var x = "<table><colgroup>" + widths.map { "<col width=\"\($0)\"/>" }.joined() + "</colgroup><thead><tr>"
        x += headers.map { "<th background-color=\"light-gray\"><p>\($0)</p></th>" }.joined() + "</tr></thead><tbody>"
        for row in rows {
            x += "<tr>" + row.map { text, color in
                "<td\(color.map { " background-color=\"\($0)\"" } ?? "")><p>\(text)</p></td>"
            }.joined() + "</tr>"
        }
        return x + "</tbody></table>"
    }

    private static func days(_ date: Date, _ now: Date) -> Int { Int(max(0, now.timeIntervalSince(date) / 86_400)) }

    private static func stamp(_ date: Date, full: Bool) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = full ? "yyyy-MM-dd HH:mm" : "MM-dd HH:mm"
        return f.string(from: date)
    }
}

// MARK: - Keeping the Feishu document in step

extension Notification.Name {
    /// Posted by `Memory` whenever what it holds has been saved.
    static let memoryChanged = Notification.Name("ChatPalMemoryChanged")
}

/// Mirrors the memory into one Feishu document through the user's own `lark-cli` login.
/// Each sync rebuilds the text below the whiteboard and redraws the whiteboard itself, so
/// the document's version history becomes the record of how the memory changed.
@MainActor
final class FeishuSync: ObservableObject {
    static let shared = FeishuSync()
    private let d = UserDefaults.standard

    @Published var docID: String { didSet { d.set(docID, forKey: "feishu.doc") } }
    @Published var docURL: String { didSet { d.set(docURL, forKey: "feishu.url") } }
    @Published var boardToken: String { didSet { d.set(boardToken, forKey: "feishu.board") } }
    /// Sync by itself after the memory changes. The document lives in the user's Feishu
    /// workspace, so this is theirs to switch off.
    @Published var auto: Bool { didSet { d.set(auto, forKey: "feishu.auto") } }
    @Published private(set) var busy = false
    @Published private(set) var status = ""
    /// Auto-sync stopped because the memory file could not be read. Kept across launches:
    /// after a restart the new, nearly empty memory reads fine, and syncing it would replace
    /// the document that still holds the old notes. A sync the user starts lifts it.
    private var paused: Bool { didSet { d.set(paused, forKey: "feishu.pausedUnreadable") } }
    private static let pausedNote = "记忆文件之前没读出来，自动同步仍暂停，免得飞书文档被覆盖。确认可以覆盖后点「立即同步」恢复"

    private var scheduled: Task<Void, Never>?
    private var observer: NSObjectProtocol?

    var linked: Bool { !docID.isEmpty && !boardToken.isEmpty }
    var cliFound: Bool { FeishuSync.findCLI() != nil }

    private init() {
        docID = d.string(forKey: "feishu.doc") ?? ""
        docURL = d.string(forKey: "feishu.url") ?? ""
        boardToken = d.string(forKey: "feishu.board") ?? ""
        auto = d.object(forKey: "feishu.auto") == nil ? true : d.bool(forKey: "feishu.auto")
        paused = d.bool(forKey: "feishu.pausedUnreadable")
        if paused && !docID.isEmpty { status = FeishuSync.pausedNote }
        observer = NotificationCenter.default.addObserver(forName: .memoryChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.memoryChanged() }
        }
    }

    /// Memory changes come in bursts (a read, then tidying, then a pin); wait for them to settle.
    private func memoryChanged() {
        guard linked else { return }
        // The memory started empty because its file could not be read: syncing now would
        // replace the document, the last readable copy of the notes, with that empty memory.
        // A sync the user asks for with「立即同步」still goes ahead.
        // The pause outlives this run, since the next launch reads the empty memory fine.
        if Memory.shared.unreadable {
            paused = true
            if auto { status = "记忆文件没读出来，已暂停自动同步，免得飞书文档被空白记忆覆盖" }
            return
        }
        guard auto else { return }
        if paused {
            status = FeishuSync.pausedNote
            return
        }
        scheduled?.cancel()
        scheduled = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 12_000_000_000)
            guard !Task.isCancelled else { return }
            await self?.syncNow()
        }
    }

    // MARK: Operations

    /// Creates the document from scratch and remembers where it is.
    @discardableResult
    func createDocument() async -> Bool {
        guard !busy else { return false }
        busy = true
        defer { busy = false }
        let result = await FeishuSync.cli(["docs", "+create", "--doc-format", "xml", "--content", "-", "--as", "user"],
                                          input: MemoryDocument.full(Memory.shared))
        guard result.ok, let doc = (result.json?["data"] as? [String: Any])?["document"] as? [String: Any],
              let id = doc["document_id"] as? String,
              let board = (doc["new_blocks"] as? [[String: Any]])?.first(where: { $0["block_type"] as? String == "whiteboard" })?["block_token"] as? String
        else {
            status = "创建失败：\(result.message)"
            return false
        }
        docID = id
        docURL = doc["url"] as? String ?? ""
        boardToken = board
        paused = false
        status = "已创建 · \(FeishuSync.clock())"
        return true
    }

    /// Rebuilds the document's text from its first rebuilt heading to the end, and redraws the whiteboard.
    @discardableResult
    func syncNow() async -> Bool {
        guard linked, !busy else { return false }
        busy = true
        defer { busy = false }
        let memory = Memory.shared

        // Block ids change with every write, so find the heading afresh each time.
        let outline = await FeishuSync.cli(["docs", "+fetch", "--doc", docID, "--scope", "outline", "--max-depth", "1",
                                            "--detail", "with-ids", "--as", "user"], input: nil)
        guard outline.ok, let content = ((outline.json?["data"] as? [String: Any])?["document"] as? [String: Any])?["content"] as? String else {
            status = "同步失败：读不到文档（\(outline.message)）"
            return false
        }
        guard let anchor = FeishuSync.headingID(MemoryDocument.anchorHeading, in: content) else {
            status = "同步失败：文档里找不到「\(MemoryDocument.anchorHeading)」这一节，可能被改动过。可以重新创建文档"
            return false
        }
        let text = await FeishuSync.cli(["docs", "+update", "--doc", docID, "--command", "block_replace",
                                         "--start-block-id", anchor, "--end-block-id", "-1", "--content", "-", "--as", "user"],
                                        input: MemoryDocument.body(memory))
        guard text.ok else {
            status = "同步失败：正文没写进去（\(text.message)）"
            return false
        }
        // A whiteboard that was only just created or written can answer "not ready" or time out
        // for a few seconds. The token makes a retry of the same redraw safe to repeat.
        let diagram = MemoryDocument.mermaid(memory)
        let token = "chatpal-\(Int(Date().timeIntervalSince1970))"
        var board = CLIResult(ok: false, json: nil, message: "")
        for attempt in 0..<4 {
            if attempt > 0 { try? await Task.sleep(nanoseconds: 7_000_000_000) }
            board = await FeishuSync.cli(["whiteboard", "+update", "--whiteboard-token", boardToken, "--input_format", "mermaid",
                                          "--source", "-", "--overwrite", "--idempotent-token", token, "--as", "user"],
                                         input: diagram)
            if board.ok { break }
        }
        guard board.ok else {
            status = "正文已同步，画板没更新（\(board.message)）"
            return false
        }
        // The user chose to write this memory over the document: auto-sync can resume, unless
        // this run's memory is the unreadable one, which sets the pause again on its next change.
        if paused && !Memory.shared.unreadable { paused = false }
        status = "已同步 · \(FeishuSync.clock())"
        return true
    }

    func unlink() {
        scheduled?.cancel()
        docID = ""
        docURL = ""
        boardToken = ""
        paused = false
        status = ""
    }

    // MARK: lark-cli

    static func findCLI() -> URL? {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser
        var candidates = ["/opt/homebrew/bin/lark-cli", "/usr/local/bin/lark-cli"]
        candidates += [".local/bin/lark-cli", ".npm-global/bin/lark-cli", ".bun/bin/lark-cli"].map { home.appendingPathComponent($0).path }
        let nvm = home.appendingPathComponent(".nvm/versions/node")
        let nodes = ((try? fm.contentsOfDirectory(atPath: nvm.path)) ?? []).sorted { $0.compare($1, options: .numeric) == .orderedDescending }
        candidates += nodes.map { nvm.appendingPathComponent($0).appendingPathComponent("bin/lark-cli").path }
        return candidates.first { fm.isExecutableFile(atPath: $0) }.map { URL(fileURLWithPath: $0) }
    }

    private struct CLIResult {
        var ok: Bool
        var json: [String: Any]?
        var message: String
    }

    /// Runs one lark-cli command, feeding `input` on stdin. Success is the envelope's `ok`,
    /// which is how the CLI reports it; exit code 10 means it wants a human to confirm.
    private static func cli(_ arguments: [String], input: String?) async -> CLIResult {
        guard let exe = findCLI() else { return CLIResult(ok: false, json: nil, message: "没找到 lark-cli") }
        return await withCheckedContinuation { done in
            DispatchQueue.global().async {
                let proc = Process()
                proc.executableURL = exe
                proc.arguments = arguments
                let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                    .appendingPathComponent("ChatPal/feishu", isDirectory: true)
                try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                proc.currentDirectoryURL = dir
                var env = ProcessInfo.processInfo.environment
                env["PATH"] = exe.deletingLastPathComponent().path + ":" + (env["PATH"] ?? "/usr/bin:/bin") + ":/usr/local/bin:/opt/homebrew/bin"
                proc.environment = env
                // Results come on stdout; when a call fails the error envelope is on stderr.
                let stdin = Pipe(), stdout = Pipe(), stderr = Pipe()
                proc.standardInput = stdin
                proc.standardOutput = stdout
                proc.standardError = stderr
                var errorData = Data()
                let reading = DispatchGroup()
                reading.enter()
                DispatchQueue.global().async {
                    errorData = stderr.fileHandleForReading.readDataToEndOfFile()
                    reading.leave()
                }
                guard (try? proc.run()) != nil else {
                    return done.resume(returning: CLIResult(ok: false, json: nil, message: "lark-cli 启动失败"))
                }
                DispatchQueue.global().async {
                    if let input { try? stdin.fileHandleForWriting.write(contentsOf: Data(input.utf8)) }
                    try? stdin.fileHandleForWriting.close()
                }
                let data = stdout.fileHandleForReading.readDataToEndOfFile()
                proc.waitUntilExit()
                reading.wait()
                let json = ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])
                    ?? ((try? JSONSerialization.jsonObject(with: errorData)) as? [String: Any])
                let ok = json?["ok"] as? Bool == true
                var message = ((json?["error"] as? [String: Any])?["message"] as? String) ?? ""
                if proc.terminationStatus == 10 { message = "飞书要求人工确认这次写入" }
                if !ok, message.isEmpty { message = "lark-cli 退出码 \(proc.terminationStatus)" }
                done.resume(returning: CLIResult(ok: ok, json: json, message: String(message.prefix(160))))
            }
        }
    }

    /// The block id of a top-level heading in an outline fragment such as `<h1 id="…">title</h1>`.
    static func headingID(_ title: String, in outline: String) -> String? {
        let pattern = "<h1 id=\"([^\"]+)\"[^>]*>\\s*" + NSRegularExpression.escapedPattern(for: MemoryDocument.escape(title)) + "\\s*</h1>"
        guard let re = try? NSRegularExpression(pattern: pattern),
              let match = re.firstMatch(in: outline, range: NSRange(outline.startIndex..., in: outline)),
              let range = Range(match.range(at: 1), in: outline) else { return nil }
        return String(outline[range])
    }

    private static func clock() -> String {
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm"
        return f.string(from: Date())
    }
}
