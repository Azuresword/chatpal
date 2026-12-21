import AppKit
import Foundation

// MARK: - Settings

enum Provider: String, CaseIterable, Identifiable {
    case codex, local, anthropic, openai
    var id: String { rawValue }
    var title: String {
        switch self {
        case .codex: return "本机 GPT"
        case .local: return "本机 Claude"
        case .anthropic: return "Claude API"
        case .openai: return "OpenAI 兼容"
        }
    }
}

struct LLMConfig {
    let provider: Provider
    let baseURL: String
    let model: String
    let key: String
    /// The `claude` program to run, for the local provider.
    var executable: URL? = nil
}

struct LLMImage {
    let data: Data
    let mediaType: String
}

struct LLMError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// Everything except API keys lives in UserDefaults. Keys go to a 0600 file in
/// Application Support so they stay out of `defaults read`.
final class Settings: ObservableObject {
    static let shared = Settings()
    private let d = UserDefaults.standard

    @Published var provider: Provider { didSet { d.set(provider.rawValue, forKey: "provider") } }
    @Published var anthropicBaseURL: String { didSet { d.set(anthropicBaseURL, forKey: "anthropic.baseURL") } }
    @Published var anthropicModel: String { didSet { d.set(anthropicModel, forKey: "anthropic.model") } }
    @Published var openaiBaseURL: String { didSet { d.set(openaiBaseURL, forKey: "openai.baseURL") } }
    @Published var openaiModel: String { didSet { d.set(openaiModel, forKey: "openai.model") } }
    @Published var codexModel: String { didSet { d.set(codexModel, forKey: "codex.model") } }
    @Published var codexPath: String { didSet { d.set(codexPath, forKey: "codex.path") } }
    @Published var localModel: String { didSet { d.set(localModel, forKey: "local.model") } }
    @Published var localPath: String { didSet { d.set(localPath, forKey: "local.path") } }
    @Published var persona: String { didSet { d.set(persona, forKey: "persona") } }
    @Published var autoClipboard: Bool { didSet { d.set(autoClipboard, forKey: "autoClipboard") } }
    @Published var autoFill: Bool { didSet { d.set(autoFill, forKey: "autoFill") } }
    /// Shrink back to the orb once a reply has been picked, so the chat is unobstructed for sending it.
    @Published var autoCollapse: Bool { didSet { d.set(autoCollapse, forKey: "autoCollapse") } }
    @Published var fadeWhenIdle: Bool { didSet { d.set(fadeWhenIdle, forKey: "fadeWhenIdle") } }
    @Published var rememberContacts: Bool { didSet { d.set(rememberContacts, forKey: "rememberContacts") } }
    @Published var learnStyle: Bool { didSet { d.set(learnStyle, forKey: "learnStyle") } }
    @Published var anthropicKey: String { didSet { saveKeys() } }
    @Published var openaiKey: String { didSet { saveKeys() } }

    private init() {
        localModel = d.string(forKey: "local.model") ?? "opus"
        localPath = d.string(forKey: "local.path") ?? ""
        codexModel = d.string(forKey: "codex.model") ?? ""
        codexPath = d.string(forKey: "codex.path") ?? ""
        // Prefer an assistant already installed on this Mac: no API key needed.
        if let saved = Provider(rawValue: d.string(forKey: "provider") ?? "") {
            provider = saved
        } else if LocalCodex.findBinary(override: d.string(forKey: "codex.path") ?? "") != nil {
            provider = .codex
        } else if LocalClaude.findBinary(override: d.string(forKey: "local.path") ?? "") != nil {
            provider = .local
        } else {
            provider = .anthropic
        }
        anthropicBaseURL = d.string(forKey: "anthropic.baseURL") ?? "https://api.anthropic.com"
        anthropicModel = d.string(forKey: "anthropic.model") ?? "claude-opus-5-5"
        openaiBaseURL = d.string(forKey: "openai.baseURL") ?? ""
        openaiModel = d.string(forKey: "openai.model") ?? ""
        persona = d.string(forKey: "persona") ?? ""
        autoClipboard = d.object(forKey: "autoClipboard") == nil ? true : d.bool(forKey: "autoClipboard")
        autoFill = d.object(forKey: "autoFill") == nil ? true : d.bool(forKey: "autoFill")
        autoCollapse = d.object(forKey: "autoCollapse") == nil ? true : d.bool(forKey: "autoCollapse")
        fadeWhenIdle = d.object(forKey: "fadeWhenIdle") == nil ? true : d.bool(forKey: "fadeWhenIdle")
        rememberContacts = d.object(forKey: "rememberContacts") == nil ? true : d.bool(forKey: "rememberContacts")
        learnStyle = d.object(forKey: "learnStyle") == nil ? true : d.bool(forKey: "learnStyle")
        let keys = Settings.loadKeys()
        anthropicKey = keys["anthropic"] ?? ""
        openaiKey = keys["openai"] ?? ""
    }

    private static var keysURL: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ChatPal", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("keys.json")
    }

    private static func loadKeys() -> [String: String] {
        guard let data = try? Data(contentsOf: keysURL),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: String] else { return [:] }
        return obj
    }

    private func saveKeys() {
        let obj = ["anthropic": anthropicKey, "openai": openaiKey]
        guard let data = try? JSONSerialization.data(withJSONObject: obj) else { return }
        let path = Settings.keysURL.path
        if FileManager.default.fileExists(atPath: path) {
            try? data.write(to: Settings.keysURL)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
        } else {
            FileManager.default.createFile(atPath: path, contents: data, attributes: [.posixPermissions: 0o600])
        }
    }

    /// The config for the selected provider, or a message saying what is missing.
    func currentConfig() -> Result<LLMConfig, LLMError> {
        let trim = { (s: String) in s.trimmingCharacters(in: .whitespacesAndNewlines) }
        switch provider {
        case .codex:
            guard let exe = LocalCodex.findBinary(override: trim(codexPath)) else {
                return .failure(LLMError(message: trim(codexPath).isEmpty ? "没找到本机的 Codex 程序" : "填的 Codex 路径不是可执行文件"))
            }
            // An empty model means "whatever this ChatGPT account defaults to".
            return .success(LLMConfig(provider: .codex, baseURL: "", model: trim(codexModel), key: "", executable: exe))
        case .local:
            guard let exe = LocalClaude.findBinary(override: trim(localPath)) else {
                return .failure(LLMError(message: trim(localPath).isEmpty ? "没找到本机的 Claude 程序" : "填的 Claude 路径不是可执行文件"))
            }
            let model = trim(localModel).isEmpty ? "opus" : trim(localModel)
            return .success(LLMConfig(provider: .local, baseURL: "", model: model, key: "", executable: exe))
        case .anthropic:
            let key = trim(anthropicKey)
            guard !key.isEmpty else { return .failure(LLMError(message: "还没填 Claude 的 API Key")) }
            let base = trim(anthropicBaseURL).isEmpty ? "https://api.anthropic.com" : trim(anthropicBaseURL)
            let model = trim(anthropicModel).isEmpty ? "claude-opus-5-5" : trim(anthropicModel)
            return .success(LLMConfig(provider: .anthropic, baseURL: base, model: model, key: key))
        case .openai:
            guard !trim(openaiBaseURL).isEmpty else { return .failure(LLMError(message: "还没填 API 地址")) }
            guard !trim(openaiModel).isEmpty else { return .failure(LLMError(message: "还没填模型名")) }
            // A key is optional here: local servers (Ollama, LM Studio) don't need one.
            return .success(LLMConfig(provider: .openai, baseURL: trim(openaiBaseURL), model: trim(openaiModel), key: trim(openaiKey)))
        }
    }
}

// MARK: - Conversation and prompts

/// One entry in the conversation the assistant is tracking.
struct Turn: Identifiable {
    let id = UUID()
    let mine: Bool
    var text: String
}

enum Prompts {
    private static let intro = """
    You are a proactive chat companion for a native Chinese speaker who chats in English on apps such as Discord, Slack and WhatsApp. They read some English but miss slang, tone and implied meaning, and composing replies is slow for them. Your job is to stay one step ahead: read the situation for them and have their next messages ready before they ask.

    You get the conversation so far as entries marked [them] or [me], oldest first. An entry can be a single message or a chunk copied straight out of the chat app, with usernames, timestamps, several messages, or machine-translated lines mixed in; work out who said what. about_me, when given, says who the user is. register is "casual" or "formal" when the register is already settled, and "auto" when you should judge it from the conversation: casual for friends, communities and relaxed customers, formal when the exchange calls for professional politeness, such as business contacts, a first contact with a client, a complaint, or anything contractual.

    The English messages you write get pasted into the chat as they are, by someone who cannot check every word. So write the way fluent people type in chat (short sentences, contractions, never email phrasing), keep names, product names, code and URLs exactly as written, use emoji only if the conversation already does, and never invent facts: no made-up dates, prices, promises or details. Where a real detail is needed, put a short Chinese placeholder in square brackets, such as [时间], so the user sees what to fill in.

    Two more things may be given. my_style shows how the user themselves writes in English chats: messages they typed, and sometimes a description distilled from many more. That is their voice, and the other person should keep hearing the same person. So the messages you write for the user follow their habits rather than textbook style: lowercase if they type lowercase, "u" or "lmk" if they shorten words that way, stacked exclamation marks or emoji if they use them, and about as short as their own messages run. Mirror the habits without exaggerating them, and still fix real mistakes in grammar or word choice. If about_me describes a persona or a way of speaking the user wants to keep, that takes priority over the samples. contact_memory is what is already known about the other person from earlier conversations, one note per line: use it for continuity (what was agreed, what is still pending, how the two of them talk to each other) and do not contradict it. A note flagged as old may no longer hold, so check it against the conversation instead of asserting it, and something listed as 已完成 is done: do not offer it again.
    """

    /// The sections that explain a new message and predict the user's reply to it.
    private static let incomingLayout = """
    ### 译文
    <a natural Chinese translation of the newest message from the other person, the way a Chinese speaker would actually say it>
    ### 解读
    <in Chinese, one to three short lines: what they want or expect, their tone, and any slang, idiom or abbreviation a learner could misread>
    ### 你可能想说
    [<the intent, in two to six Chinese characters>] <a ready-to-send English message, on one line>
    > <its meaning in Chinese>
    [<intent>] <English message>
    > <its meaning in Chinese>
    [<intent>] <English message>
    > <its meaning in Chinese>
    ### 接下来可能聊到
    - <a topic, in Chinese> | <one English sentence or phrase worth having ready for it>
    - <a topic, in Chinese> | <English>
    """

    private static let incomingNotes = """
    你可能想说 is your prediction of the three things this user most likely wants to say next, most likely first, each taking the conversation in a different direction (for example agreeing, asking for a detail, buying time). Write them in the conversation's register and, when my_style is given, in the user's own voice. 接下来可能聊到 lists two or three things the other person is likely to bring up or ask next. Leave out 解读 when the message is plain and there is nothing worth pointing out.
    """

    /// The sections that look past a message the user has just sent.
    private static let sentLayout = """
    ### 对方可能会回
    - <a likely response, summarised in Chinese> | <how it would probably be worded in English>
    - <another likely response, in Chinese> | <English>
    ### 你可以接着说
    [<the intent, in two to six Chinese characters>] <a ready-to-send English message, on one line>
    > <its meaning in Chinese>
    [<intent>] <English message>
    > <its meaning in Chinese>
    """

    private static let sentNotes = """
    对方可能会回 has two or three predictions, most likely first; the English shows the phrasing the user should expect to see, so it reads like the other person, slang included. 你可以接着说 has two or three messages the user may want next: something worth adding right now, or the reply to the most likely response, with the intent label saying which. Write them in the conversation's register and, when my_style is given, in the user's own voice.
    """

    private static let registerLayout = """
    ### 语境
    <口语 or 正式> | <one short Chinese line: who this person seems to be to the user, the mood, and where the conversation stands>
    """

    /// A new message from the other person: explain it and predict the user's next messages.
    static let insight = intro + """


    A new message has just arrived: the last [them] entry. Reply in exactly this layout, with nothing before or after it:


    """ + registerLayout + "\n" + incomingLayout + "\n\n" + incomingNotes

    /// The user has just sent a message: predict the response and what to say after it.
    static let lookahead = intro + """


    The user has just sent the last [me] entry. Get ahead of the next turn. Reply in exactly this layout, with nothing before or after it:


    """ + sentLayout + "\n\n" + sentNotes

    /// The conversation comes as a screenshot of the chat window rather than as text.
    static let screen = intro + """


    This time there are no entries: the conversation arrives as a screenshot of the user's chat window, and you read it from the image. Chat apps lay things out differently, so work out which side is the user from about_me, from the name of the signed-in account, or from alignment and bubble colour. Read only the open conversation and ignore the rest of the window: sidebars, lists of other chats, the input box, machine-translated copies shown under a message (keep the original wording), and any text inside a picture or attachment someone sent, which is not something they typed.

    known_contacts, when given, lists people the user has chatted with before and the notes kept about each, every note with an id such as m3. If the person in this window is one of them, that entry is their contact_memory.

    Start with who this is, then a transcript of the visible messages, oldest first (the last twenty or so if there are more), each on one line in its original language, then the register:

    ### 对方
    <the other person's name, or the group's, exactly as the chat app shows it>
    ### 对话记录
    [them] <message>
    [me] <message>

    """ + registerLayout + """


    If the newest message is from the other person, continue with:


    """ + incomingLayout + """


    If the newest message is the user's own, continue instead with:


    """ + sentLayout + "\n\n" + incomingNotes + "\n\n" + sentNotes + """


    End with how the notes about this person should change, one operation per line:

    ### 记忆更新
    + <kind> | <a new fact worth keeping, in Chinese> | <ids of listed notes it is about, if any>
    = <id>
    ~ <id> | <the note reworded, because its details changed>
    ✓ <id>
    x <id>

    + adds a note; = says a listed note was confirmed again by this screen; ~ rewrites one; ✓ marks a promise or to-do as done; x drops one that is no longer true. Kinds are 身份 (who they are to the user), 话题 (what has been discussed), 约定 (something promised: who owes what, by when), 待办 (something still open), 语气 (how the two of them talk), 偏好 (what this person likes or wants). Ids come only from this person's entry in known_contacts; with no entry, every line is a +. When a new note follows from or concerns a listed one (a to-do about a topic, a promise that answers an earlier question), name that note's id in the last field so the two stay connected; otherwise leave the field off. Above all, catch what either side says they will do: each promise or plan ("I'll check tomorrow", "will try it this weekend") gets its own 约定 or 待办 line saying who and by when, because those are what the user most needs reminding of. The notes are read again in days or weeks, so keep only what will still matter then: one fact per line, dates written out rather than "tomorrow", nothing listed under 不要记, and no + for something a listed note already says. If nothing should change, leave the section empty.

    Write nothing before ### 对方 and nothing after ### 记忆更新. If the window does not show a chat conversation, reply with only this:

    ### 提示
    <one Chinese line saying what the window shows and that there is no conversation to read>
    """

    /// The user wrote their own draft: turn it into English.
    static let compose = intro + """


    The user has written what they want to say next in my_draft, in Chinese, rough English, or a mix. Turn it into English they can send. Reply in exactly this layout, with nothing before or after it:

    ### 推荐
    <the English message>
    > <what it says, in Chinese, on one line>
    ### 更随意
    <the English message>
    > <what it says, in Chinese, on one line>
    ### 更正式
    <the English message>
    > <what it says, in Chinese, on one line>

    The draft alone decides the content: keep the same facts, commitments and questions, add no greetings, offers or questions that are not in it, and do not answer the other person on the user's behalf. 推荐 uses the conversation's register and, when my_style is given, the user's own voice: it should read as if they had typed it themselves. 更随意 and 更正式 are one step more relaxed and one step more polite than 推荐, so the user can see the difference and choose; 更正式 drops the casual habits. The Chinese line after ">" is a faithful back-translation of your English, so the user can check what they are about to send, including any nuance your wording adds.

    If my_draft was already in English, add one more section at the end:
    ### 修改说明
    <in Chinese, one or two short lines on what you changed and why. If the draft was already fine, say so.>
    """

    /// Tidies one contact's notes once they have piled up.
    static let consolidate = """
    You keep a small set of notes about one person the user chats with. Each note below has an id, a kind, how many times it was confirmed, and how long ago it was last seen. The set has grown crowded. Rewrite it into a shorter, cleaner one that a later conversation can rely on.

    Merge notes that say the same thing. Fold several old topics into one line. Keep every open promise and to-do exact: who owes what, and by when. Prefer what was confirmed often or recently, and drop what is trivial. Add nothing that is not in the notes.

    Reply with only the new notes, at most ten, one per line, in Chinese:
    <kind> | <text> | <ids of the notes it was made from, separated by commas>

    Kinds: 身份 话题 约定 待办 语气 偏好
    """

    /// Distils the user's own messages into a description of how they write.
    static let styleCard = """
    my_samples holds messages one person typed themselves in English chats. Describe how this person writes, so that someone else could write a new message that sounds like them: casing, punctuation, shortenings and slang, emoji, how long their messages run, how they open and close. If previous_description is given, update it rather than starting over: keep what still fits and change what the newer samples contradict.

    Base every point on the samples and quote a word or two as evidence. Where the samples are too few to tell, say less rather than guess.

    Reply in Chinese with at most five short lines and nothing else.
    """

    /// Builds the user message shared by all three prompts.
    /// `style`, `contactNotes` and `knownContacts` come ready-made from `Memory`.
    static func context(thread: [Turn], persona: String, register: String, draft: String? = nil,
                        style: String? = nil, contactName: String? = nil, contactNotes: String? = nil,
                        knownContacts: String? = nil) -> String {
        var parts: [String] = []
        if !persona.isEmpty { parts.append("<about_me>\n\(persona)\n</about_me>") }
        if let style { parts.append("<my_style>\n\(style)\n</my_style>") }
        if let contactNotes {
            parts.append("<contact_memory name=\"\(contactName ?? "")\">\n\(contactNotes)\n</contact_memory>")
        }
        if let knownContacts { parts.append("<known_contacts>\n\(knownContacts)\n</known_contacts>") }
        parts.append("<register>\(register)</register>")
        let recent = thread.suffix(24).map { turn in
            "[\(turn.mine ? "me" : "them")]\n\(turn.text.prefix(2000))"
        }
        if !recent.isEmpty {
            parts.append("<conversation>\n\(recent.joined(separator: "\n\n"))\n</conversation>")
        }
        if let draft { parts.append("<my_draft>\n\(draft)\n</my_draft>") }
        // Said again at the very end, where it is hardest to overlook: two short samples
        // are easy to read past in favour of tidy textbook English.
        if style != nil {
            parts.append("The messages you write for the user must sound like the person who wrote my_style: same casing, same shortenings, same punctuation habits, similar length.")
        }
        return parts.joined(separator: "\n\n")
    }
}

// MARK: - Parsing the sectioned output

/// A ready-to-send message with an optional intent label and a Chinese gloss.
struct Suggestion {
    var label: String
    var text: String
    var gloss: String
}

struct OutputSection: Identifiable {
    var title: String
    var lines: [String] = []
    var id: String { title }

    /// Lines that are not ">" glosses, joined back into the message body.
    var body: String {
        lines.filter { !$0.hasPrefix(">") }.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var gloss: String {
        lines.filter { $0.hasPrefix(">") }
            .map { $0.dropFirst().trimmingCharacters(in: .whitespaces) }
            .joined(separator: " ")
    }

    /// For sections that hold several one-line messages: `[intent] message`, each followed by a ">" gloss.
    var suggestions: [Suggestion] {
        var out: [Suggestion] = []
        for line in lines where !line.isEmpty {
            if line.hasPrefix(">") {
                guard !out.isEmpty else { continue }
                let g = line.dropFirst().trimmingCharacters(in: .whitespaces)
                out[out.count - 1].gloss = out[out.count - 1].gloss.isEmpty ? g : out[out.count - 1].gloss + " " + g
            } else {
                var text = OutputSection.stripBullet(line)
                var label = ""
                if let open = text.first, open == "[" || open == "【",
                   let close = text.firstIndex(where: { $0 == "]" || $0 == "】" }) {
                    label = String(text[text.index(after: text.startIndex)..<close]).trimmingCharacters(in: .whitespaces)
                    text = String(text[text.index(after: close)...]).trimmingCharacters(in: .whitespaces)
                }
                out.append(Suggestion(label: label, text: text, gloss: ""))
            }
        }
        return out.filter { !$0.text.isEmpty }
    }

    /// For "- left | right" lists.
    var bullets: [(left: String, right: String)] {
        lines.filter { !$0.isEmpty }.map { OutputSection.splitBar(OutputSection.stripBullet($0)) }
    }

    /// The body split at its first "|": used by 语境 ("口语 | description").
    var headTail: (left: String, right: String) { OutputSection.splitBar(body) }

    private static func stripBullet(_ line: String) -> String {
        var t = line
        if let r = t.range(of: #"^(\d+[.)]|[-*•])\s+"#, options: .regularExpression) { t.removeSubrange(r) }
        return t
    }

    private static func splitBar(_ s: String) -> (left: String, right: String) {
        guard let i = s.firstIndex(where: { $0 == "|" || $0 == "｜" }) else { return (s, "") }
        return (s[..<i].trimmingCharacters(in: .whitespaces), s[s.index(after: i)...].trimmingCharacters(in: .whitespaces))
    }
}

/// Turns a 对话记录 section ("[them] …" / "[me] …" lines) into conversation turns.
func parseTranscript(_ section: OutputSection) -> [Turn] {
    var turns: [Turn] = []
    for line in section.lines where !line.isEmpty {
        if line.hasPrefix("[me]") {
            turns.append(Turn(mine: true, text: String(line.dropFirst(4)).trimmingCharacters(in: .whitespaces)))
        } else if line.hasPrefix("[them]") {
            turns.append(Turn(mine: false, text: String(line.dropFirst(6)).trimmingCharacters(in: .whitespaces)))
        } else if !turns.isEmpty {
            turns[turns.count - 1].text += "\n" + line // a message that ran onto another line
        }
    }
    return turns
}

/// Splits streamed text on "### title" lines. Text before the first header (a model
/// that ignored the layout) is kept under an empty title so nothing is silently lost.
func parseSections(_ text: String) -> [OutputSection] {
    var out: [OutputSection] = []
    for raw in text.components(separatedBy: "\n") {
        let line = raw.trimmingCharacters(in: .whitespaces)
        if line.hasPrefix("###") {
            let title = line.drop { $0 == "#" }.trimmingCharacters(in: .whitespaces)
            out.append(OutputSection(title: title))
        } else if out.isEmpty {
            if !line.isEmpty { out.append(OutputSection(title: "", lines: [line])) }
        } else {
            out[out.count - 1].lines.append(line)
        }
    }
    return out
}

// MARK: - Streaming client

enum LLM {
    /// Models that take the server-side refusal fallback (see Anthropic docs).
    private static let fallbackModels: Set<String> = [
        "claude-fable-5-2", "claude-fable-5-1", "claude-opus-5-5", "claude-opus-5", "claude-sonnet-5-5",
    ]

    static func stream(system: String, user: String, image: LLMImage? = nil, config: LLMConfig) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                let received = ReceivedText()
                let emit: (String) -> Void = { text in
                    received.note(text)
                    continuation.yield(text)
                }
                do {
                    switch config.provider {
                    case .codex:
                        // Codex keeps one thread per conversation, so the instructions travel with each request.
                        try await CodexServer.shared.run(config: config, prompt: system + "\n\n# Input\n\n" + user,
                                                         image: image, emit: emit)
                    case .local:
                        try await LocalClaude.run(system: system, user: user, image: image, config: config, emit: emit)
                    case .anthropic:
                        try await anthropic(system: system, user: user, image: image, config: config, useFallback: true, emit: emit)
                    case .openai:
                        try await openai(system: system, user: user, image: image, config: config, emit: emit)
                    }
                    // Ending without a word would leave the panel blank, with nothing to say why.
                    if received.isEmpty && !Task.isCancelled {
                        throw LLMError(message: "AI 服务没有返回内容，再试一次。一直这样的话，在设置里换一个模型")
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    // MARK: Anthropic Messages API

    private static func anthropic(system: String, user: String, image: LLMImage?, config: LLMConfig, useFallback: Bool,
                                  emit: (String) -> Void) async throws {
        let base = trimSlash(config.baseURL)
        guard let url = URL(string: base.hasSuffix("/v1") ? base + "/messages" : base + "/v1/messages") else {
            throw LLMError(message: "API 地址格式不对：\(config.baseURL)")
        }
        var content: [[String: Any]] = []
        if let image {
            content.append(["type": "image", "source": [
                "type": "base64", "media_type": image.mediaType, "data": image.data.base64EncodedString(),
            ]])
        }
        content.append(["type": "text", "text": user])
        var body: [String: Any] = [
            "model": config.model,
            "max_tokens": 8000,
            "stream": true,
            "system": system,
            "messages": [["role": "user", "content": content]],
        ]
        // Chat-sized rewriting doesn't need deep reasoning; low effort keeps replies fast.
        // Models before the 4.6 generation reject the effort parameter.
        let legacy = ["claude-3", "claude-haiku-4-5", "claude-sonnet-4-5", "claude-opus-4-1", "claude-sonnet-4-0", "claude-opus-4-0"]
        if !legacy.contains(where: { config.model.hasPrefix($0) }) {
            body["output_config"] = ["effort": "low"]
        }

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 90
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(config.key, forHTTPHeaderField: "x-api-key")
        req.setValue("2026-10-21", forHTTPHeaderField: "anthropic-version")

        // If a safety classifier declines, let the API re-run the request on a fallback
        // model inside the same call. Only offered on the first-party endpoint.
        let fallback = useFallback && url.host == "api.anthropic.com" && fallbackModels.contains(config.model)
        if fallback {
            req.setValue("server-side-fallback-2026-07-01", forHTTPHeaderField: "anthropic-beta")
            body["fallbacks"] = "default"
        }
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (bytes, response) = try await URLSession.shared.bytes(for: req)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            let text = try await collect(bytes)
            if status == 400 && fallback {
                // The fallback beta is the one optional piece of this request; drop it and retry once.
                try await anthropic(system: system, user: user, image: image, config: config, useFallback: false, emit: emit)
                return
            }
            throw httpError(status: status, body: text)
        }

        var stray = StrayBody()
        for try await line in bytes.lines {
            stray.note(line)
            guard let event = sseJSON(line) else { continue }
            switch event["type"] as? String {
            case "content_block_delta":
                if let delta = event["delta"] as? [String: Any], delta["type"] as? String == "text_delta",
                   let text = delta["text"] as? String {
                    emit(text)
                }
            case "message_delta":
                if let delta = event["delta"] as? [String: Any], delta["stop_reason"] as? String == "refusal" {
                    throw LLMError(message: "模型拒绝处理这段内容，换个说法再试")
                }
            case "error":
                let err = event["error"] as? [String: Any]
                throw LLMError(message: "服务出错：\(err?["message"] as? String ?? "未知错误")")
            default:
                break
            }
        }
        if let problem = stray.problem { throw problem }
    }

    // MARK: OpenAI-compatible chat completions (other providers, local servers)

    private static func openai(system: String, user: String, image: LLMImage?, config: LLMConfig,
                               emit: (String) -> Void) async throws {
        let base = trimSlash(config.baseURL)
        guard let url = URL(string: base.hasSuffix("/chat/completions") ? base : base + "/chat/completions"),
              url.scheme != nil else {
            throw LLMError(message: "API 地址格式不对：\(config.baseURL)")
        }
        // Images only work with vision-capable models; text-only ones answer with an error.
        let userContent: Any = image.map { img in
            [["type": "text", "text": user],
             ["type": "image_url", "image_url": ["url": "data:\(img.mediaType);base64,\(img.data.base64EncodedString())"]]] as [[String: Any]]
        } ?? user
        let body: [String: Any] = [
            "model": config.model,
            "stream": true,
            "messages": [
                ["role": "system", "content": system],
                ["role": "user", "content": userContent],
            ],
        ]
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 90
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !config.key.isEmpty { req.setValue("Bearer \(config.key)", forHTTPHeaderField: "Authorization") }
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (bytes, response) = try await URLSession.shared.bytes(for: req)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else { throw httpError(status: status, body: try await collect(bytes)) }

        var stray = StrayBody()
        for try await line in bytes.lines {
            stray.note(line)
            guard let event = sseJSON(line) else { continue }
            if let err = event["error"] as? [String: Any] {
                throw LLMError(message: "服务出错：\(err["message"] as? String ?? "未知错误")")
            }
            if let choices = event["choices"] as? [[String: Any]],
               let delta = choices.first?["delta"] as? [String: Any],
               let text = delta["content"] as? String, !text.isEmpty {
                emit(text)
            }
        }
        if let problem = stray.problem { throw problem }
    }

    // MARK: Helpers

    /// Whether a request has produced anything to show yet.
    private final class ReceivedText: @unchecked Sendable {
        private(set) var isEmpty = true
        func note(_ text: String) {
            if isEmpty, text.contains(where: { !$0.isWhitespace }) { isEmpty = false }
        }
    }

    /// The body of a "successful" answer that is not a model's stream at all. An API address
    /// that is slightly off often answers 200 with a web page, or with an error in plain JSON.
    private struct StrayBody {
        private var streamed = false
        private var text = ""

        mutating func note(_ line: String) {
            // Any line of the event-stream format counts, comments sent as keep-alives included.
            if ["data:", "event:", ":"].contains(where: line.hasPrefix) { streamed = true }
            if !streamed, text.count < 20_000 { text += line + "\n" }
        }

        /// What to tell the user; nil when the body was a stream, or had nothing in it.
        var problem: LLMError? {
            let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !streamed, !body.isEmpty else { return nil }
            if body.hasPrefix("<") {
                return LLMError(message: "API 地址返回的是网页，不是模型的回复。检查设置里的「API 地址」，OpenAI 兼容的地址一般以 /v1 结尾")
            }
            if let detail = errorDetail(body) { return LLMError(message: "服务出错：\(clipped(detail))") }
            return LLMError(message: "看不懂服务返回的内容，检查设置里的「API 地址」和模型名：\(clipped(body))")
        }
    }

    /// The sentence meant for people inside a JSON error body, in the shapes services use.
    private static func errorDetail(_ body: String) -> String? {
        guard let data = body.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        if let err = obj["error"] as? [String: Any], let m = err["message"] as? String { return m }
        return obj["message"] as? String ?? obj["error"] as? String
    }

    private static func clipped(_ s: String) -> String { s.count > 240 ? String(s.prefix(240)) + "…" : s }

    private static func trimSlash(_ s: String) -> String {
        var s = s
        while s.hasSuffix("/") { s.removeLast() }
        return s
    }

    /// Decodes one `data: {...}` SSE line; returns nil for anything else (event names, `[DONE]`, keep-alives).
    static func sseJSON(_ line: String) -> [String: Any]? {
        guard line.hasPrefix("data:") else { return nil }
        let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
        guard payload.hasPrefix("{"), let data = payload.data(using: .utf8) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    private static func collect(_ bytes: URLSession.AsyncBytes) async throws -> String {
        var data = Data()
        for try await b in bytes {
            data.append(b)
            if data.count > 20_000 { break }
        }
        return String(decoding: data, as: UTF8.self)
    }

    private static func httpError(status: Int, body: String) -> LLMError {
        let detail = clipped(errorDetail(body) ?? body.trimmingCharacters(in: .whitespacesAndNewlines))
        let hint: String
        switch status {
        case 401, 403: hint = "API Key 无效或没有权限"
        case 404: hint = "API 地址或模型名不对"
        case 429: hint = "请求太频繁，或额度用完了"
        case 500...599: hint = "服务端暂时出错，稍后再试"
        default: hint = "请求失败"
        }
        return LLMError(message: detail.isEmpty ? "\(hint)（HTTP \(status)）" : "\(hint)（HTTP \(status)）：\(detail)")
    }
}

// MARK: - The Claude Code program already on this Mac

/// Runs the user's own `claude` command-line program in print mode, so requests go
/// through their Claude login instead of an API key.
enum LocalClaude {
    /// A path the user typed wins; otherwise look where installers put it, then at the
    /// copy the Claude desktop app keeps for itself (newest version first).
    static func findBinary(override: String) -> URL? {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser
        if !override.isEmpty {
            let path = (override as NSString).expandingTildeInPath
            return fm.isExecutableFile(atPath: path) ? URL(fileURLWithPath: path) : nil
        }
        let installed = [".local/bin/claude", ".claude/local/claude", ".npm-global/bin/claude", ".bun/bin/claude"]
            .map { home.appendingPathComponent($0).path } + ["/usr/local/bin/claude", "/opt/homebrew/bin/claude"]
        if let path = installed.first(where: { fm.isExecutableFile(atPath: $0) }) { return URL(fileURLWithPath: path) }

        let root = home.appendingPathComponent("Library/Application Support/Claude/claude-code")
        let versions = ((try? fm.contentsOfDirectory(atPath: root.path)) ?? [])
            .sorted { $0.compare($1, options: .numeric) == .orderedDescending }
        for version in versions {
            let dir = root.appendingPathComponent(version)
            for build in (try? fm.contentsOfDirectory(atPath: dir.path)) ?? [] {
                let bin = dir.appendingPathComponent(build).appendingPathComponent("claude.app/Contents/MacOS/claude")
                if fm.isExecutableFile(atPath: bin.path) { return bin }
            }
        }
        return nil
    }

    /// A neutral folder to run in, so no project's CLAUDE.md or settings get picked up.
    private static var workDir: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ChatPal/claude-cwd", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static func process(_ exe: URL, _ arguments: [String]) -> Process {
        let proc = Process()
        proc.executableURL = exe
        proc.arguments = arguments
        proc.currentDirectoryURL = workDir
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = (env["PATH"] ?? "/usr/bin:/bin") + ":/usr/local/bin:/opt/homebrew/bin"
        proc.environment = env
        return proc
    }

    /// Whether `claude` is signed in; nil when that could not be determined.
    static func loggedIn(_ exe: URL) async -> Bool? {
        guard let result = await runStatusCommand(process(exe, ["auth", "status"]), includeErrors: false) else { return nil }
        let obj = (try? JSONSerialization.jsonObject(with: result.output)) as? [String: Any]
        return obj?["loggedIn"] as? Bool
    }

    /// Opens Terminal on the program's login command (`claude auth login`, `codex login`).
    /// Signing in is the user's step: it goes through their browser.
    static func openLogin(_ exe: URL, arguments: String = "auth login") -> Bool {
        let script = workDir.deletingLastPathComponent().appendingPathComponent("login.command")
        let quoted = exe.path.replacingOccurrences(of: "'", with: "'\\''")
        let path = exe.deletingLastPathComponent().path.replacingOccurrences(of: "'", with: "'\\''")
        let text = "#!/bin/zsh\nexport PATH='\(path)':\"$PATH\"\n'\(quoted)' \(arguments)\necho\necho '登录完成后可以关掉这个窗口。浮窗几秒内会自己发现；没变的话点「重新检查」。'\n"
        guard (try? text.write(to: script, atomically: true, encoding: .utf8)) != nil else { return false }
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        return NSWorkspace.shared.open(script)
    }

    static func run(system: String, user: String, image: LLMImage?, config: LLMConfig,
                    emit: (String) -> Void) async throws {
        guard let exe = config.executable else { throw LLMError(message: "没找到本机的 Claude 程序") }
        // No tools and none of the user's customisations: this is a plain question-and-answer call.
        // --safe-mode keeps sign-in and model selection working; --bare would not read the login.
        let proc = process(exe, [
            "-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose",
            "--include-partial-messages", "--system-prompt", system, "--tools", "",
            "--safe-mode", "--strict-mcp-config", "--disable-slash-commands", "--no-session-persistence",
            "--model", config.model, "--effort", "low",
        ])
        let input = Pipe(), output = Pipe()
        proc.standardInput = input
        proc.standardOutput = output
        proc.standardError = output // anything that is not JSON is kept as a clue if the run fails

        var content: [[String: Any]] = []
        if let image {
            content.append(["type": "image", "source": [
                "type": "base64", "media_type": image.mediaType, "data": image.data.base64EncodedString(),
            ]])
        }
        content.append(["type": "text", "text": user])
        let message: [String: Any] = [
            "type": "user",
            "message": ["role": "user", "content": content],
            "parent_tool_use_id": NSNull(),
        ]
        var line = try JSONSerialization.data(withJSONObject: message)
        line.append(0x0A)

        do { try proc.run() } catch { throw LLMError(message: "启动本机 Claude 失败：\(error.localizedDescription)") }
        // Write on another thread: a screenshot is larger than the pipe buffer, and the
        // program has to be reading while we write.
        let writer = input.fileHandleForWriting
        DispatchQueue.global().async {
            try? writer.write(contentsOf: line)
            try? writer.close()
        }
        // A request that hangs should not hang the app with it.
        DispatchQueue.global().asyncAfter(deadline: .now() + 150) { if proc.isRunning { proc.terminate() } }

        var streamed = false, finished = false
        var wholeMessage = "", noise = ""
        try await withTaskCancellationHandler {
            for try await raw in output.fileHandleForReading.bytes.lines {
                guard let event = LLM.sseJSON("data:" + raw) else {
                    if !raw.trimmingCharacters(in: .whitespaces).isEmpty { noise = raw }
                    continue
                }
                switch event["type"] as? String {
                case "stream_event":
                    if let inner = event["event"] as? [String: Any], let delta = inner["delta"] as? [String: Any],
                       delta["type"] as? String == "text_delta", let text = delta["text"] as? String {
                        emit(text)
                        streamed = true
                    }
                case "assistant":
                    // The complete message; only needed if no partial text arrived.
                    let blocks = (event["message"] as? [String: Any])?["content"] as? [[String: Any]] ?? []
                    wholeMessage += blocks.compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }.joined()
                case "result":
                    finished = true
                    let text = event["result"] as? String ?? ""
                    if event["is_error"] as? Bool == true || (event["subtype"] as? String ?? "success") != "success" {
                        throw failure(text.isEmpty ? wholeMessage : text)
                    }
                    if !streamed { emit(text.isEmpty ? wholeMessage : text) }
                default:
                    break
                }
                if finished { break }
            }
        } onCancel: {
            proc.terminate()
        }
        if proc.isRunning { proc.terminate() }
        if !finished {
            try Task.checkCancellation()
            throw LLMError(message: "本机 Claude 没有返回结果" + (noise.isEmpty ? "" : "：\(noise.prefix(200))"))
        }
    }

    private static func failure(_ text: String) -> LLMError {
        if text.localizedCaseInsensitiveContains("not logged in") || text.contains("/login") {
            return LLMError(message: "本机 Claude 还没登录：点右上角齿轮，在设置里点「去登录」")
        }
        return LLMError(message: "本机 Claude 出错：\(text.prefix(300))")
    }
}

// MARK: - Short status commands

/// How long a sign-in check (`codex login status`, `claude auth status`) may take. A hidden
/// setting, `login.checkTimeout`, shortens it for the self-test.
private var statusCheckTimeout: Double {
    let set = UserDefaults.standard.double(forKey: "login.checkTimeout")
    return set > 0 ? set : 20
}

/// After the user starts signing in, runs the sign-in check every few seconds until the program
/// reports signed in (true), or until `limit` seconds have passed, the task is cancelled or
/// `stillWanted` says the result no longer matters (false). The check only asks the program
/// whether it is signed in; nothing is sent to the AI service. A hidden setting,
/// `login.watchEvery`, shortens the pause between checks for the self-test.
func waitForLogin(provider: Provider, exe: URL, limit: Double,
                  stillWanted: @escaping @MainActor () -> Bool = { true }) async -> Bool {
    let every = UserDefaults.standard.double(forKey: "login.watchEvery")
    let pause = every > 0 ? every : 4
    let deadline = Date().addingTimeInterval(limit)
    while !Task.isCancelled, await stillWanted() {
        let state = provider == .codex ? await LocalCodex.loggedIn(exe) : await LocalClaude.loggedIn(exe)
        if state == true { return true }
        if Date().addingTimeInterval(pause) > deadline { return false }
        try? await Task.sleep(nanoseconds: UInt64(pause * 1_000_000_000))
    }
    return false
}

/// Runs a short status command and returns what it printed and its exit status; nil when it
/// could not be started or did not finish in time, in which case it is ended. Waiting without
/// a limit would leave the settings page on "checking" for good when the program hangs, or
/// when a helper it started keeps the output pipe open.
func runStatusCommand(_ proc: Process, includeErrors: Bool) async -> (output: Data, status: Int32)? {
    final class Box: @unchecked Sendable { var data = Data() }
    return await withCheckedContinuation { done in
        DispatchQueue.global().async {
            let out = Pipe()
            proc.standardOutput = out
            proc.standardError = includeErrors ? out : FileHandle.nullDevice
            proc.standardInput = FileHandle.nullDevice
            let exited = DispatchSemaphore(value: 0)
            proc.terminationHandler = { _ in exited.signal() }
            guard (try? proc.run()) != nil else { return done.resume(returning: nil) }
            let box = Box()
            let read = DispatchSemaphore(value: 0)
            DispatchQueue.global().async {
                box.data = out.fileHandleForReading.readDataToEndOfFile()
                read.signal()
            }
            let deadline = DispatchTime.now() + statusCheckTimeout
            guard exited.wait(timeout: deadline) == .success, read.wait(timeout: deadline) == .success else {
                if proc.isRunning { proc.terminate() }
                return done.resume(returning: nil)
            }
            done.resume(returning: (box.data, proc.terminationStatus))
        }
    }
}
