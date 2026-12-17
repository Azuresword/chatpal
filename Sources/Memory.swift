import Foundation

// MARK: - What is stored

/// One thing remembered about a person. Notes are updated one at a time, never by
/// rewriting the whole set, so one bad read cannot quietly corrupt everything else.
struct MemoryItem: Codable, Identifiable {
    enum Status: String, Codable { case active, resolved, retired }

    var id: String          // "m3": short, so the model can point at it
    var kind: String        // one of Memory.kinds
    var text: String
    var first: Date
    var last: Date          // when it was last seen to hold
    var hits: Int           // how many reads confirmed it
    var status: Status
    var pinned: Bool        // fixed by the user: the model may not revise or drop it
    var previous: String?   // the wording before the latest revision
    /// How many days this note lasts before recall drops to about a third. Grows each time it is confirmed.
    var stability: Double?
    /// Which read of this contact it was first encoded in: its source.
    var episode: Int?
    /// Ids of other notes it is about.
    var links: [String]?
}

/// An entry in a contact's change log: what the memory did and when.
struct MemoryChange: Codable, Identifiable {
    var id = UUID()
    var at: Date
    var op: String          // + added, ~ revised, ✓ done, x dropped, merge, fade, pin, unpin, delete
    var text: String
}

struct ContactMemory: Codable, Identifiable {
    struct Snapshot: Codable {
        var at: Date
        var items: [MemoryItem]
    }

    var name: String
    var items: [MemoryItem] = []
    /// Notes the user deleted. They are never recorded again.
    var tombstones: [String] = []
    var log: [MemoryChange] = []
    /// Which kind of suggestion the user ends up sending to this person.
    var picks: [String: Int] = [:]
    var reads = 0
    var readsAtConsolidation = 0
    var nextID = 1
    var updated = Date()
    /// The notes as they were before each consolidation, so one can be undone.
    var snapshots: [Snapshot] = []

    var id: String { name }
    var activeItems: [MemoryItem] { items.filter { $0.status == .active } }
}

struct StyleMemory: Codable {
    /// Messages the user typed themselves.
    var samples: [String] = []
    /// A description of how they write, distilled from the samples and refreshed as more arrive.
    var card = ""
    var samplesAtCard = 0
}

// MARK: - Reading files that lack a field

// A file written by another version, or edited by hand, may lack fields this version has.
// A missing field takes its default; without this, one missing field anywhere made the whole
// file unreadable. Writing is unchanged.

extension MemoryItem {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        kind = try c.decode(String.self, forKey: .kind)
        text = try c.decode(String.self, forKey: .text)
        let seen = try c.decodeIfPresent(Date.self, forKey: .last)
        first = try c.decodeIfPresent(Date.self, forKey: .first) ?? seen ?? Date()
        last = seen ?? first
        hits = try c.decodeIfPresent(Int.self, forKey: .hits) ?? 1
        status = try c.decodeIfPresent(Status.self, forKey: .status) ?? .active
        pinned = try c.decodeIfPresent(Bool.self, forKey: .pinned) ?? false
        previous = try c.decodeIfPresent(String.self, forKey: .previous)
        stability = try c.decodeIfPresent(Double.self, forKey: .stability)
        episode = try c.decodeIfPresent(Int.self, forKey: .episode)
        links = try c.decodeIfPresent([String].self, forKey: .links)
    }
}

extension ContactMemory {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decode(String.self, forKey: .name)
        items = try c.decodeIfPresent([MemoryItem].self, forKey: .items) ?? []
        tombstones = try c.decodeIfPresent([String].self, forKey: .tombstones) ?? []
        log = try c.decodeIfPresent([MemoryChange].self, forKey: .log) ?? []
        picks = try c.decodeIfPresent([String: Int].self, forKey: .picks) ?? [:]
        reads = try c.decodeIfPresent(Int.self, forKey: .reads) ?? 0
        readsAtConsolidation = try c.decodeIfPresent(Int.self, forKey: .readsAtConsolidation) ?? 0
        // Never hand out an id that is already in use.
        let used = items.compactMap { Int($0.id.dropFirst()) }.max() ?? 0
        nextID = max(try c.decodeIfPresent(Int.self, forKey: .nextID) ?? 1, used + 1)
        updated = try c.decodeIfPresent(Date.self, forKey: .updated) ?? items.map(\.last).max() ?? Date()
        snapshots = try c.decodeIfPresent([Snapshot].self, forKey: .snapshots) ?? []
    }
}

extension StyleMemory {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        samples = try c.decodeIfPresent([String].self, forKey: .samples) ?? []
        card = try c.decodeIfPresent(String.self, forKey: .card) ?? ""
        samplesAtCard = try c.decodeIfPresent(Int.self, forKey: .samplesAtCard) ?? 0
    }
}

// MARK: - The store

/// Memory that iterates. Each screen read is an observation that adds, confirms, revises,
/// completes or drops individual notes; notes that keep being confirmed grow stronger and
/// ones that are never seen again fade; a crowded set is consolidated in the background;
/// and the user's own choices feed back in. Everything lives in one local file.
@MainActor
final class Memory: ObservableObject {
    static let shared = Memory()

    static let kinds = ["身份", "话题", "约定", "待办", "语气", "偏好"]
    /// Commitments and to-dos are open loops: they stay in view until closed, however old.
    private static let openLoops: Set<String> = ["约定", "待办"]

    /// The human memory system each kind of note belongs to. Facts about a person are semantic
    /// memory, things that happened are episodic, things still to be done are prospective
    /// (remembering to remember), and ways of talking are procedural.
    static func system(for kind: String) -> String {
        switch kind {
        case "身份", "偏好": return "语义记忆"
        case "约定", "待办": return "前瞻记忆"
        case "语气": return "程序性记忆"
        default: return "情景记忆"
        }
    }
    static let systems = ["语义记忆", "情景记忆", "前瞻记忆", "程序性记忆"]
    /// Below this chance of recall a note is no longer brought to mind (put in a prompt) unprompted.
    static let recallFloor = 0.25

    /// Days a note of each kind lasts on a single exposure. Who someone is fades slowly;
    /// what was chatted about one afternoon fades fast.
    private static let firstStability: [String: Double] = ["身份": 240, "偏好": 120, "语气": 120, "话题": 30, "约定": 45, "待办": 45]

    @Published private(set) var contacts: [ContactMemory] = []
    @Published private(set) var style = StyleMemory()
    /// Messages this app wrote for the user. They must not be learned back as the user's own voice.
    private var generated: [String] = []

    // MARK: Persistence

    private struct File: Codable {
        var version = 2
        var contacts: [ContactMemory]
        var style: StyleMemory
        var generated: [String]

        init(contacts: [ContactMemory], style: StyleMemory, generated: [String]) {
            self.contacts = contacts
            self.style = style
            self.generated = generated
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 2
            contacts = try c.decode([ContactMemory].self, forKey: .contacts)
            // Required, and an object: in the first format this is a plain list, which must not pass as this one.
            style = try c.decode(StyleMemory.self, forKey: .style)
            generated = try c.decodeIfPresent([String].self, forKey: .generated) ?? []
        }
    }

    /// The first format: one free-text note per contact.
    private struct FileV1: Codable {
        struct Contact: Codable {
            var name: String
            var summary: String
            var updated: Date
        }
        var contacts: [Contact]
        var style: [String]
        var generated: [String]
    }

    private static var url: URL {
        // Lets a test run keep its own memory apart from the real one.
        if let custom = UserDefaults.standard.string(forKey: "memory.file"), !custom.isEmpty {
            return URL(fileURLWithPath: (custom as NSString).expandingTildeInPath)
        }
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ChatPal", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("memory.json")
    }

    private init() {
        let data: Data
        do {
            data = try Data(contentsOf: Memory.url)
        } catch {
            // No file yet is the normal first launch. A file that is there but cannot be opened
            // (wrong owner or permissions) must not be replaced by the next save.
            if FileManager.default.fileExists(atPath: Memory.url.path) {
                unreadable = true
                NSLog("ChatPal: the memory file could not be opened (%@); it will be left as it is", error.localizedDescription)
            }
            return
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let file = try? decoder.decode(File.self, from: data) {
            contacts = file.contacts
            style = file.style
            generated = file.generated
        } else if let old = try? decoder.decode(FileV1.self, from: data) {
            // Each line of an old free-text note becomes a note of its own.
            contacts = old.contacts.map { c in
                var contact = ContactMemory(name: c.name, updated: c.updated)
                for line in c.summary.components(separatedBy: "\n") {
                    let text = line.trimmingCharacters(in: CharacterSet(charactersIn: " \t-•*"))
                    guard !text.isEmpty else { continue }
                    contact.items.append(MemoryItem(id: "m\(contact.nextID)", kind: "话题", text: text, first: c.updated,
                                                    last: c.updated, hits: 1, status: .active, pinned: false, previous: nil,
                                                    stability: nil, episode: 1, links: nil))
                    contact.nextID += 1
                }
                return contact
            }
            style.samples = old.style
            generated = old.generated
        } else if !data.allSatisfy({ $0 == 0x20 || $0 == 0x0A || $0 == 0x0D || $0 == 0x09 }) {
            // Starting empty is all that can be done, but the next save would then replace the
            // file: keep what was there, so the notes can still be recovered by hand.
            unreadable = true
            unreadableBackup = Memory.keepUnreadable(data)
            NSLog("ChatPal: the memory file could not be read; a copy was kept at %@", unreadableBackup?.path ?? "(copy failed)")
        }
        prune()
    }

    /// The memory file was there at launch but could not be read.
    private(set) var unreadable = false
    /// Where the memory file was copied to when it could not be read at launch.
    private(set) var unreadableBackup: URL?
    /// The file could not be read and no copy of it exists: saving would destroy the only one,
    /// so this run keeps what it learns in memory and leaves the file alone.
    var leavesFileAlone: Bool { unreadable && unreadableBackup == nil }
    /// Why the last save did not reach the disk; nil once a save succeeds.
    @Published private(set) var saveError: String?

    /// One line for the user when memory is not being kept as usual, or nil when all is well.
    var problem: String? {
        if let backup = unreadableBackup {
            return "原来的记忆文件读不出来，这次从空白开始。原文件另存在：\(backup.path)"
        }
        if unreadable {
            return "原来的记忆文件读不出来，也没能另存。为了不覆盖它，这次新记的内容只留到退出为止。"
        }
        if let error = saveError { return "记忆没能保存：\(error)" }
        return nil
    }

    /// Copies an unreadable memory file next to the original, readable by the user only.
    /// The same content is kept once, however many launches see it.
    private static func keepUnreadable(_ data: Data, now: Date = Date()) -> URL? {
        let fm = FileManager.default
        let dir = url.deletingLastPathComponent()
        let stem = url.deletingPathExtension().lastPathComponent + ".unreadable-"
        for name in (try? fm.contentsOfDirectory(atPath: dir.path)) ?? [] where name.hasPrefix(stem) {
            let earlier = dir.appendingPathComponent(name)
            if (try? Data(contentsOf: earlier)) == data { return earlier }
        }
        let stamp = DateFormatter()
        stamp.locale = Locale(identifier: "en_US_POSIX")
        stamp.dateFormat = "yyyyMMdd-HHmmss"
        let copy = dir.appendingPathComponent(stem + stamp.string(from: now) + ".json")
        guard !fm.fileExists(atPath: copy.path), (try? data.write(to: copy, options: .atomic)) != nil else { return nil }
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: copy.path)
        return copy
    }

    private func save() {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        defer { NotificationCenter.default.post(name: .memoryChanged, object: nil) }
        if leavesFileAlone { return }
        do {
            let data = try encoder.encode(File(contacts: contacts, style: style, generated: generated))
            try data.write(to: Memory.url, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: Memory.url.path)
            if saveError != nil { saveError = nil }
        } catch {
            if saveError == nil { NSLog("ChatPal: the memory could not be saved: %@", error.localizedDescription) }
            saveError = error.localizedDescription
        }
    }

    // MARK: Strength and forgetting

    private func stability(of item: MemoryItem) -> Double {
        // Notes saved before stability was tracked: assume each confirmation was an ordinary one.
        item.stability ?? (Memory.firstStability[item.kind] ?? 60) * pow(1.5, Double(max(0, item.hits - 1)))
    }

    /// The chance this note would still be recalled now, from 0 to 1: Ebbinghaus's forgetting
    /// curve, R = e^(−t/S), where t is days since it was last seen and S is its stability.
    func strength(_ item: MemoryItem, now: Date = Date()) -> Double {
        if item.pinned { return 1 }
        let days = max(0, now.timeIntervalSince(item.last) / 86_400)
        return exp(-days / stability(of: item))
    }

    /// Seeing a note hold again makes it last longer, and more so the closer it was to being
    /// forgotten: the spacing effect. Confirmed the same day it barely moves (×1.5); confirmed
    /// when nearly gone it roughly triples.
    private func strengthened(_ item: MemoryItem, now: Date) -> Double {
        let recall = strength(item, now: now)
        return min(1095, stability(of: item) * (1.5 + 1.5 * (1 - recall)))
    }

    private static func days(since date: Date, now: Date) -> Int {
        Int(max(0, now.timeIntervalSince(date) / 86_400))
    }

    /// Lets go of what has gone stale. Nothing pinned is ever touched.
    private func prune(now: Date = Date()) {
        for i in contacts.indices {
            var c = contacts[i]
            // Finished and dropped notes are kept a month in case they are wanted back, then removed.
            c.items.removeAll { $0.status != .active && Memory.days(since: $0.last, now: now) > 30 }
            for j in c.items.indices where c.items[j].status == .active && !c.items[j].pinned {
                let item = c.items[j]
                let open = Memory.openLoops.contains(item.kind)
                // An open loop nobody mentioned for two months is no longer live; other notes fade by weight.
                let faded = open ? Memory.days(since: item.last, now: now) > 60 : strength(item, now: now) < 0.05
                if faded {
                    c.items[j].status = .retired
                    c.items[j].last = now
                    c.log.append(MemoryChange(at: now, op: "fade", text: "\(item.kind)：\(item.text)"))
                }
            }
            if c.log.count > 40 { c.log.removeFirst(c.log.count - 40) }
            if c.snapshots.count > 3 { c.snapshots.removeFirst(c.snapshots.count - 3) }
            contacts[i] = c
        }
    }

    // MARK: Reading memory into a prompt

    func contact(named name: String?) -> ContactMemory? {
        guard let i = index(named: name) else { return nil }
        return contacts[i]
    }

    private func index(named name: String?) -> Int? {
        guard let key = name.map(Memory.key), !key.isEmpty else { return nil }
        return contacts.firstIndex { Memory.key($0.name) == key }
    }

    /// The notes worth telling the model about this person, strongest and most pressing first.
    func promptNotes(for name: String?, now: Date = Date()) -> String? {
        guard let c = contact(named: name) else { return nil }
        func open(_ item: MemoryItem) -> Bool { Memory.openLoops.contains(item.kind) }
        func rank(_ item: MemoryItem) -> Double {
            (item.pinned ? 1000 : 0) + (open(item) ? 100 : 0) + strength(item, now: now) + 0.15 * log2(1 + Double(item.hits))
        }
        var lines = c.activeItems
            .filter { $0.pinned || open($0) || strength($0, now: now) >= Memory.recallFloor }
            .sorted { rank($0) > rank($1) }
            .prefix(12)
            .map { item -> String in
                let age = Memory.days(since: item.last, now: now)
                // An old promise may have been kept or dropped off-screen; say so rather than assert it.
                let stale = open(item) && age >= 10 ? "（\(age) 天前记的，是否仍有效需留意）" : ""
                return "\(item.id) \(item.kind): \(item.text)\(stale)"
            }
        // Recently finished things, so they are not suggested again.
        lines += c.items.filter { $0.status == .resolved && Memory.days(since: $0.last, now: now) <= 10 }
            .suffix(4).map { "已完成 \($0.id): \($0.text)" }
        if let hint = pickHint(c) { lines.append("偏好: \(hint)") }
        if !c.tombstones.isEmpty { lines.append("不要记: " + c.tombstones.suffix(5).joined(separator: "；")) }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }

    /// The most recently seen contacts, for a read that has to work out who is on screen.
    var knownContactsBlock: String? {
        guard !contacts.isEmpty else { return nil }
        return contacts.sorted { $0.updated > $1.updated }.prefix(8).map { c in
            "[\(c.name)]\n\(promptNotes(for: c.name) ?? "（暂无记录）")"
        }.joined(separator: "\n\n")
    }

    /// What the user's choices say about the register they want with this person.
    private func pickHint(_ c: ContactMemory) -> String? {
        let casual = c.picks["更随意"] ?? 0, formal = c.picks["更正式"] ?? 0
        let total = casual + formal + (c.picks["推荐"] ?? 0)
        guard total >= 5 else { return nil }
        if Double(casual) / Double(total) >= 0.6 { return "写给这个人时，用户多数时候最后选的是更随意的版本" }
        if Double(formal) / Double(total) >= 0.6 { return "写给这个人时，用户多数时候最后选的是更正式的版本" }
        return nil
    }

    /// The user's voice: the distilled description when there is one, plus their latest lines.
    var styleBlock: String? {
        guard !style.samples.isEmpty else { return nil }
        var parts: [String] = []
        if !style.card.isEmpty { parts.append("How they write:\n\(style.card)") }
        parts.append("Their recent messages:\n" + style.samples.suffix(10).map { "- \($0)" }.joined(separator: "\n"))
        return parts.joined(separator: "\n\n")
    }

    // MARK: Taking in a screen read

    /// Who a screen read says the conversation is with; nil when it does not say.
    static func contactName(in sections: [OutputSection]) -> String? {
        let name = sections.first { $0.title == "对方" }?.body
            .components(separatedBy: "\n").first?
            .trimmingCharacters(in: CharacterSet(charactersIn: " \t\"“”「」"))
        return name?.isEmpty == false ? name : nil
    }

    /// Applies what a finished screen read learned: updates to the notes about the person
    /// on screen, and the user's own lines as samples of their voice.
    @discardableResult
    func absorb(_ sections: [OutputSection], rememberContacts: Bool, learnStyle: Bool) -> (name: String?, changes: [MemoryChange]) {
        let name = Memory.contactName(in: sections)
        if learnStyle, let transcript = sections.first(where: { $0.title == "对话记录" }) {
            self.learnStyle(from: parseTranscript(transcript).filter(\.mine).flatMap { $0.text.components(separatedBy: "\n") })
        }
        guard let name, rememberContacts else { return (name, []) }

        var operations = sections.first { $0.title == "记忆更新" }?.lines ?? []
        // An older-style free-text note is taken as a set of new facts.
        if let note = sections.first(where: { $0.title == "备忘" }) {
            operations += note.lines.filter { !$0.isEmpty }.map { "+ 话题 | " + $0.trimmingCharacters(in: CharacterSet(charactersIn: " -•*")) }
        }
        let changes = apply(operations, to: name)
        if let i = index(named: name) {
            contacts[i].reads += 1
            contacts[i].updated = Date()
        }
        prune()
        save()
        return (name, changes)
    }

    /// Applies one read's operations to a contact's notes:
    /// `+ kind | text` add, `= id` confirm, `~ id | text` revise, `✓ id` done, `x id` no longer true.
    @discardableResult
    func apply(_ operations: [String], to name: String, now: Date = Date()) -> [MemoryChange] {
        let i = index(named: name) ?? {
            contacts.insert(ContactMemory(name: name.trimmingCharacters(in: .whitespacesAndNewlines)), at: 0)
            return 0
        }()
        var c = contacts[i]
        var changes: [MemoryChange] = []
        func find(_ id: String) -> Int? { c.items.firstIndex { $0.id == id } }
        // One read confirms a note once, however many of its lines mention it.
        var confirmed = Set<String>()
        func confirm(_ j: Int) {
            if confirmed.insert(c.items[j].id).inserted {
                c.items[j].stability = strengthened(c.items[j], now: now)
                c.items[j].hits += 1
            }
            c.items[j].last = now
        }

        for raw in operations {
            var line = raw.trimmingCharacters(in: .whitespaces)
            for bullet in ["- ", "* ", "• "] where line.hasPrefix(bullet) { line = String(line.dropFirst(2)).trimmingCharacters(in: .whitespaces) }
            guard let op = line.first else { continue }
            let rest = String(line.dropFirst()).trimmingCharacters(in: .whitespaces)

            switch op {
            case "+", "＋":
                var (kind, text) = Memory.kindAndText(rest)
                // An optional last field names the listed notes this one is about: "+ 待办 | text | m2, m5".
                var links: [String] = []
                if let bar = text.lastIndex(where: { $0 == "|" || $0 == "｜" }) {
                    let tail = String(text[text.index(after: bar)...])
                    let named = Memory.ids(in: tail)
                    if !named.isEmpty, Memory.normalized(tail) == Memory.normalized(named.joined()) {
                        links = named.filter { id in c.items.contains { $0.id == id } }
                        text = text[..<bar].trimmingCharacters(in: .whitespaces)
                    }
                }
                let key = Memory.normalized(text)
                guard key.count >= 2, !c.tombstones.contains(where: { Memory.similar(Memory.normalized($0), key) }) else { continue }
                if let j = c.items.firstIndex(where: { $0.status != .retired && Memory.similar(Memory.normalized($0.text), key) }) {
                    // Already known: the read confirms it instead of duplicating it.
                    confirm(j)
                } else {
                    c.items.append(MemoryItem(id: "m\(c.nextID)", kind: kind, text: text, first: now, last: now,
                                              hits: 1, status: .active, pinned: false, previous: nil,
                                              stability: Memory.firstStability[kind] ?? 60, episode: c.reads + 1,
                                              links: links.isEmpty ? nil : links))
                    c.nextID += 1
                    changes.append(MemoryChange(at: now, op: "+", text: "\(kind)：\(text)"))
                }
            case "=", "＝":
                for id in Memory.ids(in: rest) {
                    guard let j = find(id), c.items[j].status == .active else { continue }
                    confirm(j)
                }
            case "~", "～":
                let (head, text) = Memory.splitBar(rest)
                guard let id = Memory.ids(in: head).first, let j = find(id), c.items[j].status == .active, !text.isEmpty else { continue }
                confirm(j)
                // A pinned note is the user's wording; and the same wording again is only a confirmation.
                guard !c.items[j].pinned, Memory.normalized(text) != Memory.normalized(c.items[j].text) else { continue }
                c.items[j].previous = c.items[j].text
                c.items[j].text = text
                changes.append(MemoryChange(at: now, op: "~", text: "\(c.items[j].kind)：\(text)"))
            case "✓", "√", "✔", "☑":
                for id in Memory.ids(in: rest) {
                    guard let j = find(id), c.items[j].status == .active else { continue }
                    c.items[j].status = .resolved
                    c.items[j].last = now
                    changes.append(MemoryChange(at: now, op: "✓", text: c.items[j].text))
                }
            case "x", "X", "×", "✗":
                for id in Memory.ids(in: rest) {
                    guard let j = find(id), c.items[j].status == .active, !c.items[j].pinned else { continue }
                    c.items[j].status = .retired
                    c.items[j].last = now
                    changes.append(MemoryChange(at: now, op: "x", text: c.items[j].text))
                }
            default:
                continue
            }
        }
        c.log += changes
        contacts[i] = c
        return changes
    }

    // MARK: Consolidation

    /// The notes to hand over for tidying, when a contact's set has grown crowded or it
    /// has been many reads since the last tidy. Pinned notes are left out: they stay as they are.
    func consolidationInput(for name: String?, force: Bool = false, now: Date = Date()) -> String? {
        guard let c = contact(named: name) else { return nil }
        let movable = c.activeItems.filter { !$0.pinned }
        let due = movable.count > 14 || (c.reads - c.readsAtConsolidation >= 10 && movable.count > 8)
        guard movable.count >= 4, due || force else { return nil }
        return movable.map { item in
            "\(item.id) \(item.kind)（确认过 \(item.hits) 次，\(Memory.days(since: item.last, now: now)) 天前）: \(item.text)"
        }.joined(separator: "\n")
    }

    /// Replaces a contact's unpinned notes with the tidied set (`kind | text | m1,m4` per line),
    /// keeping the old set as a snapshot. A reply that cannot be read changes nothing.
    @discardableResult
    func applyConsolidation(_ output: String, to name: String, now: Date = Date()) -> Bool {
        guard let i = index(named: name) else { return false }
        var c = contacts[i]
        let movable = c.activeItems.filter { !$0.pinned }
        var merged: [MemoryItem] = []
        var replaced: [String: String] = [:] // old id → the tidied note it went into
        for raw in output.components(separatedBy: "\n") {
            let parts = raw.trimmingCharacters(in: CharacterSet(charactersIn: " \t-•*"))
                .split(whereSeparator: { $0 == "|" || $0 == "｜" }).map { $0.trimmingCharacters(in: .whitespaces) }
            guard parts.count >= 2, Memory.kinds.contains(parts[0]), !parts[1].isEmpty else { continue }
            // A tidied note inherits the history of the notes it was made from.
            let sources = movable.filter { parts.count > 2 && Memory.ids(in: parts[2]).contains($0.id) }
            let id = "m\(c.nextID)"
            for source in sources { replaced[source.id] = id }
            let links = Array(Set(sources.flatMap { $0.links ?? [] }))
            merged.append(MemoryItem(id: id, kind: parts[0], text: parts[1],
                                     first: sources.map(\.first).min() ?? now, last: sources.map(\.last).max() ?? now,
                                     hits: max(1, sources.map(\.hits).max() ?? 1), status: .active, pinned: false, previous: nil,
                                     stability: sources.map { stability(of: $0) }.max() ?? Memory.firstStability[parts[0]] ?? 60,
                                     episode: sources.compactMap(\.episode).min(), links: links.isEmpty ? nil : links))
            c.nextID += 1
        }
        guard !merged.isEmpty else { return false }
        c.snapshots.append(ContactMemory.Snapshot(at: now, items: c.items))
        let movableIDs = Set(movable.map(\.id))
        c.items = c.items.filter { !movableIDs.contains($0.id) } + merged
        // Associations that pointed at a merged note now point at what it became.
        for j in c.items.indices {
            guard let links = c.items[j].links else { continue }
            let moved = Array(Set(links.map { replaced[$0] ?? $0 })).filter { $0 != c.items[j].id }
            c.items[j].links = moved.isEmpty ? nil : moved
        }
        c.readsAtConsolidation = c.reads
        c.log.append(MemoryChange(at: now, op: "merge", text: "\(movable.count) 条整理成 \(merged.count) 条"))
        contacts[i] = c
        prune(now: now)
        save()
        return true
    }

    func undoConsolidation(_ name: String) {
        guard let i = index(named: name), let snapshot = contacts[i].snapshots.popLast() else { return }
        contacts[i].items = snapshot.items
        contacts[i].log.append(MemoryChange(at: Date(), op: "undo", text: "撤销了上次整理"))
        save()
    }

    // MARK: Feedback from what the user does

    /// Records which kind of suggestion the user sent, so later ones lean the way they choose.
    func notePick(contact name: String?, kind: String) {
        guard let i = index(named: name) else { return }
        contacts[i].picks[kind, default: 0] += 1
        save()
    }

    func togglePin(_ name: String, _ id: String) {
        guard let i = index(named: name), let j = contacts[i].items.firstIndex(where: { $0.id == id }) else { return }
        contacts[i].items[j].pinned.toggle()
        // Pinning is the user vouching for it; bring a finished or dropped note back to life.
        if contacts[i].items[j].pinned { contacts[i].items[j].status = .active }
        let item = contacts[i].items[j]
        contacts[i].log.append(MemoryChange(at: Date(), op: item.pinned ? "pin" : "unpin", text: item.text))
        save()
    }

    /// Removes a note for good: it is remembered only as something not to record again.
    func delete(_ name: String, _ id: String) {
        guard let i = index(named: name), let j = contacts[i].items.firstIndex(where: { $0.id == id }) else { return }
        let item = contacts[i].items.remove(at: j)
        contacts[i].tombstones.append(item.text)
        if contacts[i].tombstones.count > 30 { contacts[i].tombstones.removeFirst() }
        contacts[i].log.append(MemoryChange(at: Date(), op: "delete", text: item.text))
        save()
    }

    func forget(contact name: String) {
        contacts.removeAll { Memory.key($0.name) == Memory.key(name) }
        save()
    }

    func clearContacts() {
        contacts = []
        save()
    }

    // MARK: The user's own voice

    /// Keeps messages the user typed themselves as examples of how they write.
    func learnStyle(from messages: [String]) {
        var changed = false
        for raw in messages {
            let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            // Short enough to be a chat message, and English: that is the voice being imitated.
            guard text.count >= 2, text.count <= 300, Memory.mostlyLatin(text) else { continue }
            let key = text.lowercased()
            guard !generated.contains(where: { $0.lowercased() == key }),
                  !style.samples.contains(where: { $0.lowercased() == key }) else { continue }
            style.samples.append(text)
            changed = true
        }
        if style.samples.count > 60 {
            let extra = style.samples.count - 60
            style.samples.removeFirst(extra)
            style.samplesAtCard = max(0, style.samplesAtCard - extra)
        }
        if changed { save() }
    }

    /// The samples to distil into a description, when enough new ones have arrived since the last time.
    func styleCardInput(force: Bool = false) -> String? {
        let fresh = style.samples.count - style.samplesAtCard
        guard style.samples.count >= 4, force || style.card.isEmpty || fresh >= 6 else { return nil }
        var parts = ["<my_samples>\n" + style.samples.suffix(40).map { "- \($0)" }.joined(separator: "\n") + "\n</my_samples>"]
        if !style.card.isEmpty { parts.append("<previous_description>\n\(style.card)\n</previous_description>") }
        return parts.joined(separator: "\n\n")
    }

    func setStyleCard(_ text: String) {
        let card = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !card.isEmpty else { return }
        style.card = String(card.prefix(600))
        style.samplesAtCard = style.samples.count
        save()
    }

    func noteGenerated(_ text: String) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        generated.append(text)
        if generated.count > 300 { generated.removeFirst(generated.count - 300) }
        // If it was learned before being used through the app, it is not evidence of the user's voice.
        style.samples.removeAll { $0.lowercased() == text.lowercased() }
        save()
    }

    func clearStyle() {
        style = StyleMemory()
        save()
    }

    // MARK: Associations

    /// Names and terms in a note that can act as retrieval cues: the Latin-script words,
    /// which in these notes are people, products and technologies.
    static func concepts(in text: String) -> [String] {
        guard let re = try? NSRegularExpression(pattern: "[A-Za-z][A-Za-z0-9+#.-]*[A-Za-z0-9+#]|[A-Za-z]") else { return [] }
        let ns = text as NSString
        var seen = Set<String>(), out: [String] = []
        for match in re.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            let word = ns.substring(with: match.range)
            let upper = word == word.uppercased()
            guard word.count >= (upper ? 2 : 3), !commonWords.contains(word.lowercased()) else { continue }
            if seen.insert(word.lowercased()).inserted { out.append(word) }
        }
        return out
    }

    private static let commonWords: Set<String> = [
        "the", "and", "for", "with", "from", "that", "this", "will", "was", "are", "can", "not", "but", "you", "your",
        "doc", "docs", "setup", "data", "app", "via", "tmr", "btw", "lmk", "the", "use", "using", "into", "about",
    ]

    /// The cues that tie memories together, across every contact: each term mentioned by at
    /// least two notes, with the notes that mention it. A term that runs through most of one
    /// contact's notes (their own name, say) is background rather than a cue, and is left out.
    func sharedConcepts(now: Date = Date()) -> [(term: String, notes: [(contact: String, id: String)])] {
        var mentions: [String: (display: String, notes: [(contact: String, id: String)])] = [:]
        // People are who a memory is about, not what links one memory to another: leave out
        // the user's own names and each contact's.
        let me = Set((Memory.concepts(in: NSFullUserName()) + [NSUserName()]
            + Memory.concepts(in: UserDefaults.standard.string(forKey: "persona") ?? "")).map { $0.lowercased() })
        for c in contacts {
            let items = c.items.filter { $0.status != .retired }
            var nameWords = me.union(Memory.concepts(in: c.name).map { $0.lowercased() })
            // An identity note opens with the person's real name ("Sam Lee，…").
            for item in items where item.kind == "身份" {
                let lead = item.text.prefix { $0.isASCII && ($0.isLetter || $0 == " " || $0 == "." || $0 == "-") }
                nameWords.formUnion(lead.split(separator: " ").prefix(3).map { $0.lowercased() })
            }
            var perTerm: [String: (String, [String])] = [:]
            for item in items {
                for word in Memory.concepts(in: item.text) where !nameWords.contains(word.lowercased()) {
                    perTerm[word.lowercased(), default: (word, [])].1.append(item.id)
                }
            }
            for (key, value) in perTerm {
                // In more than 60% of a contact's notes: it describes the contact, not a link between notes.
                if items.count >= 3, Double(value.1.count) / Double(items.count) > 0.6 { continue }
                var entry = mentions[key] ?? (value.0, [])
                entry.notes += value.1.map { (c.name, $0) }
                mentions[key] = entry
            }
        }
        return mentions.values.filter { $0.notes.count >= 2 }
            .sorted { $0.notes.count != $1.notes.count ? $0.notes.count > $1.notes.count : $0.display < $1.display }
            .prefix(24).map { ($0.display, $0.notes) }
    }

    // MARK: Text helpers

    private static func key(_ name: String) -> String {
        name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    /// Letters and digits only, so the same fact worded with different punctuation still matches.
    private static func normalized(_ text: String) -> String {
        String(text.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) })
    }

    private static func similar(_ a: String, _ b: String) -> Bool {
        a == b || (min(a.count, b.count) >= 8 && (a.contains(b) || b.contains(a)))
    }

    private static func ids(in text: String) -> [String] {
        text.split(whereSeparator: { " ,，、;；|｜:：".contains($0) }).map(String.init)
            .filter { $0.range(of: #"^m\d+$"#, options: .regularExpression) != nil }
    }

    private static func splitBar(_ text: String) -> (String, String) {
        if let i = text.firstIndex(where: { $0 == "|" || $0 == "｜" }) {
            return (text[..<i].trimmingCharacters(in: .whitespaces), text[text.index(after: i)...].trimmingCharacters(in: .whitespaces))
        }
        // "~ m2 new wording" without the bar.
        let parts = text.split(separator: " ", maxSplits: 1).map(String.init)
        return (parts.first ?? "", parts.count > 1 ? parts[1] : "")
    }

    /// "身份 | text", "身份：text" or bare text. An unknown kind is filed as a topic.
    private static func kindAndText(_ text: String) -> (String, String) {
        let (rawHead, tail) = splitBar(text)
        // Near-synonyms the model may reach for instead of the listed kinds.
        let head = ["承诺": "约定", "计划": "待办", "背景": "身份", "关系": "身份", "风格": "语气", "喜好": "偏好"][rawHead] ?? rawHead
        if kinds.contains(head), !tail.isEmpty { return (head, tail) }
        for kind in kinds {
            for sep in ["：", ":"] where text.hasPrefix(kind + sep) {
                return (kind, String(text.dropFirst(kind.count + 1)).trimmingCharacters(in: .whitespaces))
            }
        }
        return ("话题", text.contains("|") || text.contains("｜") ? tail : text)
    }

    private static func mostlyLatin(_ s: String) -> Bool {
        let letters = s.unicodeScalars.filter { CharacterSet.letters.contains($0) }
        guard !letters.isEmpty else { return false }
        let latin = letters.filter { $0.value < 0x250 }
        return Double(latin.count) / Double(letters.count) > 0.7
    }
}
