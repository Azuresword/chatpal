import AppKit
import SwiftUI

// MARK: - View model

enum RegisterMode: String, CaseIterable, Identifiable {
    case auto, casual, formal
    var id: String { rawValue }
}

@MainActor
final class ViewModel: ObservableObject {
    let settings = Settings.shared
    let memory = Memory.shared
    /// The person the last screen read was a conversation with; their remembered note travels with later requests.
    @Published var activeContact: String?
    /// What the last screen read changed in memory, shown under its result.
    @Published var memoryChanges: [MemoryChange] = []
    @Published var showMemory = false

    /// The conversation as the assistant understands it: what they said, what I sent.
    @Published var thread: [Turn] = []
    @Published var incoming = ""

    /// Analysis of the newest incoming message, with predicted replies.
    @Published var insightRaw = "" {
        didSet {
            noteDetectedRegister()
            if fromScreen { applyTranscript(final: false) }
        }
    }
    @Published var insightLoading = false
    @Published var insightError: String?
    /// What the last screen read captured ("Google Chrome · Discord"), so it is never a mystery.
    @Published var screenSource: String?
    @Published var needsScreenPermission = false
    /// True once I have sent something since the insight was made: its predictions are spent.
    @Published var sentSinceInsight = false
    /// Whether the local `claude` is signed in; nil until checked.
    @Published var localLoggedIn: Bool?
    /// True while a sign-in check runs, so "still checking" and "could not tell" look different.
    @Published var checkingLogin = false
    private var loginCheck = 0
    /// After 「去登录」: keeps checking in the background until the sign-in goes through.
    private var loginWatch: Task<Void, Never>?
    /// How much of the ChatGPT plan's weekly allowance is used, when the backend is Codex.
    @Published var quotaUsed: Int?
    @Published var quotaResets: Date?
    private var quotaCheck = 0
    /// When the allowance was last asked for, so finishing requests re-read it now and then.
    private var quotaAskedAt: Date?

    /// Prediction of the next turn, made after I send something.
    @Published var nextRaw = ""
    @Published var nextLoading = false
    @Published var nextError: String?

    @Published var draft = ""
    @Published var replyRaw = ""
    @Published var replyLoading = false
    @Published var replyError: String?

    /// 自动 follows whatever the assistant read from the conversation; the other two pin it.
    @Published var registerMode: RegisterMode = .auto {
        didSet { if oldValue != registerMode { refreshPredictions() } }
    }
    @Published var detectedRegister: RegisterMode?

    /// Shrunk to the small orb: out of the way until wanted.
    @Published var collapsed = false {
        didSet { if oldValue && !collapsed { skipClipboardCopiedWhileCollapsed() } }
    }
    /// How tall the main page's content is, so the panel can be exactly as tall as it needs.
    @Published var contentHeight: CGFloat = 0
    @Published var hovering = false
    /// Whether the box for pasting or typing the other person's message is showing.
    @Published var showManualInput = false
    /// Something finished while the panel was collapsed; the orb shows a dot until it is opened.
    @Published var unseen = false
    var working: Bool { insightLoading || nextLoading || replyLoading }

    @Published var copiedID: String?
    /// Whether the last card click also went into the chat app's input box.
    @Published var lastUseFilled = false
    /// Set when filling was wanted but the Accessibility permission is missing.
    @Published var needsAccessibility = false
    @Published var showSettings = false
    @Published var clipboardPending = false
    /// Bumped to pull keyboard focus into the draft box.
    @Published var focusToken = 0

    var onClose: () -> Void = {}
    /// Hands the keyboard back to the chat app when this panel was holding it.
    var releaseKeyboard: () -> Void = {}

    private var insightTask: Task<Void, Never>?
    private var nextTask: Task<Void, Never>?
    private var replyTask: Task<Void, Never>?
    /// The system clipboard; the self-test passes one of its own so it never touches the user's.
    private let pasteboard: NSPasteboard
    private var lastClipboardChange: Int
    private var fromScreen = false
    private var maintenanceTask: Task<Void, Never>?
    private var transcriptApplied = false
    /// The turn added by my latest copy, replaced if I pick a different version before anything else happens.
    private var pendingSentID: UUID?

    init(pasteboard: NSPasteboard = .general) {
        self.pasteboard = pasteboard
        lastClipboardChange = pasteboard.changeCount
    }

    var insightSections: [OutputSection] { parseSections(insightRaw) }
    var nextSections: [OutputSection] { parseSections(nextRaw) }
    var replySections: [OutputSection] { parseSections(replyRaw) }

    /// True once I have answered the newest incoming message, so its reply predictions are spent.
    var answered: Bool { thread.last?.mine == true }
    var isEmpty: Bool { thread.isEmpty && insightRaw.isEmpty && replyRaw.isEmpty && insightError == nil && replyError == nil }

    // MARK: The proactive loop

    /// A message from the other person came in (pasted, typed, or picked up from the clipboard).
    func submitIncoming() {
        let text = incoming.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        incoming = ""
        if !(thread.last.map { !$0.mine && $0.text == text } ?? false) {
            thread.append(Turn(mine: false, text: text))
        }
        clearFollowUps()
        runInsight()
    }

    /// Whatever was predicted or drafted for the previous turn is stale once a new one starts.
    private func clearFollowUps() {
        nextTask?.cancel(); nextRaw = ""; nextError = nil; nextLoading = false
        replyTask?.cancel(); replyRaw = ""; replyError = nil; replyLoading = false
        pendingSentID = nil
        sentSinceInsight = false
    }

    private func runInsight() {
        insightTask?.cancel()
        fromScreen = false
        screenSource = nil
        needsScreenPermission = false
        insightRaw = ""
        insightError = nil
        // A cancelled task never clears its flag; if this request stops at the settings, nothing else will.
        insightLoading = false
        guard let config = config(into: \.insightError) else { return }
        let user = Prompts.context(thread: thread, persona: persona, register: registerMode.rawValue,
                                   style: styleBlock, contactName: activeContact, contactNotes: contactNotes)
        insightLoading = true
        insightTask = stream(system: Prompts.insight, user: user, config: config,
                             raw: \.insightRaw, loading: \.insightLoading, error: \.insightError)
    }

    /// I copied one of the English messages, which in practice means I am sending it.
    /// Record it and start predicting the next turn.
    private func recordSent(_ text: String) {
        if let last = thread.last, last.id == pendingSentID {
            thread[thread.count - 1].text = text // changed my mind about which version to send
        } else {
            let turn = Turn(mine: true, text: text)
            thread.append(turn)
            pendingSentID = turn.id
        }
        sentSinceInsight = true
        runLookahead(delay: 1_500_000_000)
    }

    // MARK: Reading the screen

    /// Looks at the chat window itself: captures it, has the model read the conversation
    /// off the image, and replaces the tracked thread with what is on screen.
    /// `capture` is replaced only by the self-test, which has no chat window to look at.
    func readScreen(capture: @escaping () async throws -> ScreenShot = { try await ScreenReader.captureChatWindow() }) {
        insightTask?.cancel()
        insightRaw = ""
        insightError = nil
        needsScreenPermission = false
        insightLoading = false // see runInsight
        guard let config = config(into: \.insightError) else { return }
        insightLoading = true
        insightTask = Task { [weak self] in
            guard let self else { return }
            do {
                let shot = try await capture()
                try Task.checkCancellation()
                self.clearFollowUps()
                self.screenSource = shot.label
                self.memoryChanges = []
                self.fromScreen = true
                self.transcriptApplied = false
                let user = Prompts.context(thread: [], persona: self.persona, register: self.registerMode.rawValue,
                                           style: self.styleBlock,
                                           knownContacts: self.settings.rememberContacts ? self.memory.knownContactsBlock : nil)
                for try await chunk in LLM.stream(system: Prompts.screen, user: user, image: shot.image, config: config) {
                    // A newer request owns the text now; a piece that was already on its way must not join it.
                    try Task.checkCancellation()
                    self.insightRaw += chunk
                }
                try Task.checkCancellation() // a cancelled stream ends quietly rather than throwing
                self.applyTranscript(final: true)
                self.refreshQuotaAfterRequest()
            } catch {
                if !Task.isCancelled {
                    if case ScreenError.permission = error { self.needsScreenPermission = true }
                    self.insightError = error.localizedDescription
                }
            }
            if !Task.isCancelled { self.finished(\.insightLoading) }
        }
    }

    /// Turns the model's 对话记录 section into the tracked thread. While streaming, wait until
    /// the section is closed by the next header so a half-written line is not taken as a message.
    /// When the read is finished, also keep what it learned: the note about this person and
    /// the user's own lines as samples of their voice.
    private func applyTranscript(final: Bool) {
        let sections = insightSections
        if !transcriptApplied, let i = sections.firstIndex(where: { $0.title == "对话记录" }), final || sections.count > i + 1 {
            let turns = parseTranscript(sections[i])
            if !turns.isEmpty {
                transcriptApplied = true
                thread = turns
                // The person changes together with the conversation. The replies can be used long
                // before the read is over, and must not go out with the last person's notes.
                activeContact = Memory.contactName(in: sections)
            }
        }
        if final {
            let result = memory.absorb(sections, rememberContacts: settings.rememberContacts, learnStyle: settings.learnStyle)
            if let name = result.name { activeContact = name }
            memoryChanges = result.changes
            runMaintenance()
        }
    }

    private var styleBlock: String? { settings.learnStyle ? memory.styleBlock : nil }
    private var contactNotes: String? { settings.rememberContacts ? memory.promptNotes(for: activeContact) : nil }

    /// The slow half of the memory loop, run in the background after a read: tidy a contact's
    /// notes once they have piled up, and refresh the description of the user's style once
    /// enough new samples have come in. Neither is urgent, and a failure just means next time.
    private func runMaintenance() {
        guard case .success(let config) = settings.currentConfig() else { return }
        let name = activeContact
        maintenanceTask?.cancel()
        maintenanceTask = Task { [weak self] in
            guard let self else { return }
            if self.settings.rememberContacts, let name, let notes = self.memory.consolidationInput(for: name),
               let tidy = await ViewModel.collect(system: Prompts.consolidate, user: notes, config: config), !Task.isCancelled {
                self.memory.applyConsolidation(tidy, to: name)
            }
            if self.settings.learnStyle, let samples = self.memory.styleCardInput(),
               let card = await ViewModel.collect(system: Prompts.styleCard, user: samples, config: config), !Task.isCancelled {
                self.memory.setStyleCard(card)
            }
        }
    }

    /// Runs one request to the end and returns the whole reply, or nil if it failed.
    private static func collect(system: String, user: String, config: LLMConfig) async -> String? {
        var text = ""
        do {
            for try await chunk in LLM.stream(system: system, user: user, config: config) { text += chunk }
        } catch {
            return nil
        }
        return text.isEmpty ? nil : text
    }

    // MARK: Local Claude sign-in

    /// Checks whether the local program in use (Codex or Claude) is signed in.
    func checkLocalLogin(openSettingsIfSignedOut: Bool = false) {
        let provider = settings.provider
        guard provider == .local || provider == .codex, case .success(let config) = settings.currentConfig(),
              let exe = config.executable else {
            loginCheck += 1
            localLoggedIn = nil
            checkingLogin = false
            return
        }
        // Only the latest check counts: an older one that finishes late must not overwrite it.
        loginCheck += 1
        let check = loginCheck
        checkingLogin = true
        Task { [weak self] in
            let state = provider == .codex ? await LocalCodex.loggedIn(exe) : await LocalClaude.loggedIn(exe)
            guard let self, self.loginCheck == check, self.settings.provider == provider else { return }
            self.checkingLogin = false
            self.localLoggedIn = state
            if state == false, openSettingsIfSignedOut { self.showSettings = true }
            if state == true { self.loginWatch?.cancel(); self.prepareBackend() }
        }
    }

    /// This app and the user's own Codex work draw on the same allowance, so show where it stands.
    func refreshQuota() {
        // Only the latest reading counts, and only while Codex is still the service in use.
        quotaCheck += 1
        let check = quotaCheck
        guard case .success(let config) = settings.currentConfig(), config.provider == .codex else {
            quotaUsed = nil
            quotaResets = nil
            return
        }
        quotaAskedAt = Date()
        Task { [weak self] in
            guard let usage = await CodexServer.shared.usage(config: config),
                  let self, self.quotaCheck == check, self.settings.provider == .codex else { return }
            self.quotaUsed = usage.percent
            self.quotaResets = usage.resets
        }
    }

    /// Re-reads the allowance after a request has gone through, at most every few minutes,
    /// so the figure keeps up while the user chats. Reading it is not a model request.
    /// A hidden default, `quota.refreshEvery` (seconds), lets the self-test use less.
    private func refreshQuotaAfterRequest() {
        let defaults = UserDefaults.standard
        let every = defaults.object(forKey: "quota.refreshEvery") == nil ? 300 : max(0, defaults.double(forKey: "quota.refreshEvery"))
        guard settings.provider == .codex else { return }
        if let asked = quotaAskedAt, Date().timeIntervalSince(asked) < every { return }
        refreshQuota()
    }

    /// Shown only while the service in use is Codex: someone who switched away because the
    /// allowance ran low should not keep seeing the warning.
    var quotaLine: String? {
        guard settings.provider == .codex, let used = quotaUsed else { return nil }
        var line = "本周 ChatGPT 额度已用 \(used)%"
        if let resets = quotaResets, resets > Date() {
            let hours = Int(resets.timeIntervalSinceNow / 3600)
            line += hours >= 48 ? "，约 \(hours / 24) 天后重置" : "，约 \(max(1, hours)) 小时后重置"
        }
        return line
    }

    /// Opens the sign-in in Terminal, then notices by itself when it has gone through, so the
    /// user does not have to come back and press 「重新检查」. Gives up quietly after five minutes.
    func loginLocal() {
        guard case .success(let config) = settings.currentConfig(), let exe = config.executable,
              LocalClaude.openLogin(exe, arguments: config.provider == .codex ? "login" : "auth login") else { return }
        let provider = config.provider
        loginWatch?.cancel()
        loginWatch = Task { [weak self] in
            // Stop once the provider or program changes, or a manual check already found the sign-in.
            let stillWanted: @MainActor () -> Bool = { [weak self] in
                guard let self, self.localLoggedIn != true, self.settings.provider == provider,
                      case .success(let now) = self.settings.currentConfig() else { return false }
                return now.executable == exe
            }
            guard await waitForLogin(provider: provider, exe: exe, limit: 300, stillWanted: stillWanted),
                  let self, stillWanted() else { return }
            self.loginCheck += 1 // an older check that finishes late must not undo this
            self.checkingLogin = false
            self.localLoggedIn = true
            self.prepareBackend()
        }
    }

    /// Codex is quick only once its server and thread are up, so get them going before the first request.
    func prepareBackend() {
        guard case .success(let config) = settings.currentConfig(), config.provider == .codex else { return }
        Task { await CodexServer.shared.prepare(config: config) }
        refreshQuota()
    }

    private func runLookahead(delay: UInt64) {
        nextTask?.cancel()
        nextRaw = ""
        nextError = nil
        nextLoading = false // see runInsight
        guard let config = config(into: \.nextError) else { return }
        let user = Prompts.context(thread: thread, persona: persona, register: settledRegister,
                                   style: styleBlock, contactName: activeContact, contactNotes: contactNotes)
        nextLoading = true
        nextTask = stream(system: Prompts.lookahead, user: user, config: config,
                          raw: \.nextRaw, loading: \.nextLoading, error: \.nextError, delay: delay)
    }

    func generateReply() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        replyTask?.cancel()
        replyRaw = ""
        replyError = nil
        replyLoading = false // see runInsight
        guard let config = config(into: \.replyError) else { return }
        // If I already answered, this draft is a fresh message rather than a rewrite of that answer.
        let user = Prompts.context(thread: thread, persona: persona, register: settledRegister, draft: text,
                                   style: styleBlock, contactName: activeContact, contactNotes: contactNotes)
        replyLoading = true
        replyTask = stream(system: Prompts.compose, user: user, config: config,
                           raw: \.replyRaw, loading: \.replyLoading, error: \.replyError)
    }

    /// Re-runs whichever prediction is on screen, after the register was changed by hand.
    private func refreshPredictions() {
        guard !thread.isEmpty else { return }
        if answered { runLookahead(delay: 0) } else { runInsight() }
    }

    func newConversation() {
        insightTask?.cancel(); nextTask?.cancel(); replyTask?.cancel()
        thread = []
        incoming = ""; draft = ""
        insightRaw = ""; nextRaw = ""; replyRaw = ""
        insightError = nil; nextError = nil; replyError = nil
        insightLoading = false; nextLoading = false; replyLoading = false
        detectedRegister = nil
        activeContact = nil
        memoryChanges = []
        // A new conversation gets a clean Codex thread, warmed in the background.
        Task { [weak self] in
            await CodexServer.shared.newThread()
            self?.prepareBackend()
        }
        screenSource = nil; needsScreenPermission = false
        fromScreen = false; pendingSentID = nil; sentSinceInsight = false
        registerMode = .auto // a new conversation is likely a different person
    }

    func removeTurn(_ id: UUID) {
        thread.removeAll { $0.id == id }
    }

    // MARK: Plumbing

    private typealias TextPath = ReferenceWritableKeyPath<ViewModel, String>
    private typealias FlagPath = ReferenceWritableKeyPath<ViewModel, Bool>
    private typealias ErrorPath = ReferenceWritableKeyPath<ViewModel, String?>

    private func stream(system: String, user: String, config: LLMConfig,
                        raw: TextPath, loading: FlagPath, error failure: ErrorPath, delay: UInt64 = 0) -> Task<Void, Never> {
        Task { [weak self] in
            if delay > 0 { try? await Task.sleep(nanoseconds: delay) }
            guard !Task.isCancelled else { return }
            do {
                for try await chunk in LLM.stream(system: system, user: user, config: config) {
                    try Task.checkCancellation() // see readScreen
                    self?[keyPath: raw] += chunk
                }
                self?.refreshQuotaAfterRequest()
            } catch {
                if !Task.isCancelled { self?[keyPath: failure] = error.localizedDescription }
            }
            // A cancelled task has been replaced by a newer one that owns these flags now.
            if !Task.isCancelled { self?.finished(loading) }
        }
    }

    /// A request ended, with a result or an error: stop its spinner, and mark the orb if nobody saw it.
    private func finished(_ loading: FlagPath) {
        self[keyPath: loading] = false
        if collapsed { unseen = true }
    }

    private var persona: String { settings.persona.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// The register to write in: pinned by the user, else what the assistant read, else its call.
    private var settledRegister: String {
        registerMode != .auto ? registerMode.rawValue : (detectedRegister ?? .auto).rawValue
    }

    private func noteDetectedRegister() {
        guard let head = insightSections.first(where: { $0.title == "语境" })?.headTail.left, !head.isEmpty else { return }
        if head.contains("正式") { detectedRegister = .formal }
        else if head.contains("口语") { detectedRegister = .casual }
    }

    private func config(into error: ErrorPath) -> LLMConfig? {
        switch settings.currentConfig() {
        case .success(let c): return c
        case .failure(let e):
            self[keyPath: error] = e.message + "，点右上角齿轮设置"
            return nil
        }
    }

    // MARK: Clipboard

    /// `sent` marks text that is one of my own messages, as opposed to a phrase kept for later.
    /// I picked one of the English messages: copy it, put it in the chat app's input box
    /// when that is switched on and allowed, and count it as what I am sending.
    func use(_ text: String, id: String) {
        let pb = pasteboard
        pb.clearContents()
        pb.setString(text, forType: .string)
        lastClipboardChange = pb.changeCount
        clipboardPending = false
        lastUseFilled = settings.autoFill && fillIntoChat()
        memory.noteGenerated(text) // written by the assistant, so not a sample of my own voice
        // Which version I end up sending is feedback: the next suggestions lean the same way.
        let kind = id.hasPrefix("reply-") ? String(id.dropFirst(6)) : (id.contains("topic") ? "备用句" : "预测")
        memory.notePick(contact: activeContact, kind: kind)
        copiedID = id
        recordSent(text)
        Task {
            // Long enough to see "已填入", then get out of the way of the chat.
            try? await Task.sleep(nanoseconds: 700_000_000)
            if settings.autoCollapse, lastUseFilled, !showSettings, !showMemory, !hovering || copiedID == id { collapsed = true }
            try? await Task.sleep(nanoseconds: 700_000_000)
            if copiedID == id { copiedID = nil }
        }
    }

    /// Pastes the clipboard into the app the user is chatting in. Returns false, leaving the
    /// text on the clipboard, when macOS has not been told to let this app type elsewhere.
    private func fillIntoChat() -> Bool {
        guard ChatInput.allowed else {
            if !needsAccessibility { ChatInput.requestAccess() }
            needsAccessibility = true
            return false
        }
        needsAccessibility = false
        // If the draft box here had the keyboard, give it back first, then let that settle.
        releaseKeyboard()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { ChatInput.paste() }
        return true
    }

    /// Reads the clipboard as the other person's message. Runs on a click,
    /// or by itself when auto-capture is on.
    func pasteIncoming() {
        let pb = pasteboard
        lastClipboardChange = pb.changeCount
        clipboardPending = false
        guard let s = pb.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else {
            insightError = "剪贴板里没有文字"
            return
        }
        incoming = String(s.prefix(4000))
        submitIncoming()
        showManualInput = false
    }

    /// Called on a timer while the panel is visible.
    func pollClipboard() {
        let pb = pasteboard
        guard pb.changeCount != lastClipboardChange else { return }
        lastClipboardChange = pb.changeCount
        guard pb.types?.contains(.string) == true else { return }
        if settings.autoClipboard {
            guard let s = pb.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  ViewModel.looksLikeEnglishChat(s) else { return }
            clipboardPending = false
            incoming = String(s.prefix(4000))
            submitIncoming()
        } else {
            clipboardPending = true
        }
    }

    /// Opening the panel must not send what was copied while it was closed: that may be from
    /// anywhere, and it would also cut off a screen read started by the same shortcut.
    /// It is only offered, by highlighting the paste button, and its text is not read here.
    private func skipClipboardCopiedWhileCollapsed() {
        guard pasteboard.changeCount != lastClipboardChange else { return }
        lastClipboardChange = pasteboard.changeCount
        clipboardPending = pasteboard.types?.contains(.string) == true
    }

    /// Mostly Latin letters and shaped like sentences. A copied chunk of chat may carry
    /// Chinese translation lines, so the bar is well under 100%; requiring spaces keeps
    /// passwords, tokens and URLs out.
    static func looksLikeEnglishChat(_ s: String) -> Bool {
        guard s.count >= 2, s.count <= 4000 else { return false }
        let visible = s.unicodeScalars.filter { !CharacterSet.whitespacesAndNewlines.contains($0) }
        guard !visible.isEmpty else { return false }
        let latin = visible.filter { ($0.value >= 65 && $0.value <= 90) || ($0.value >= 97 && $0.value <= 122) }
        guard Double(latin.count) / Double(visible.count) > 0.4 else { return false }
        return s.contains(" ") || s.count <= 20
    }
}

// MARK: - Root

struct RootView: View {
    @ObservedObject var vm: ViewModel

    var body: some View {
        let radius: CGFloat = vm.collapsed ? 23 : 16
        Group {
            if vm.collapsed {
                Orb(vm: vm)
            } else {
                VStack(spacing: 0) {
                    HeaderBar(vm: vm)
                    Divider().opacity(0.4)
                    if vm.showSettings {
                        SettingsView(vm: vm, settings: vm.settings)
                    } else if vm.showMemory {
                        MemoryView(vm: vm, memory: vm.memory)
                    } else {
                        MainView(vm: vm, settings: vm.settings)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(VisualEffect(cornerRadius: radius))
        // A hairline ring gives the edge definition over both light and dark windows.
        .overlay(RoundedRectangle(cornerRadius: radius, style: .continuous).strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.5))
        .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
        .ignoresSafeArea()
    }
}

/// The resting state: a small disc that stays where it was put. A click opens the panel;
/// a drag moves it. A ring turns while a request is running, and a dot marks a result
/// that arrived while it was closed.
struct Orb: View {
    @ObservedObject var vm: ViewModel

    var body: some View {
        ZStack {
            OrbSurface { vm.collapsed = false }
            Image(systemName: "character.bubble.fill")
                .font(.system(size: 18))
                .foregroundStyle(Color.accentColor)
                .allowsHitTesting(false)
            if vm.working {
                ProgressView()
                    .controlSize(.small)
                    .scaleEffect(1.9)
                    .opacity(0.55)
                    .allowsHitTesting(false)
            } else if vm.unseen {
                Circle()
                    .fill(Color.accentColor)
                    .frame(width: 9, height: 9)
                    .overlay(Circle().strokeBorder(Color(nsColor: .windowBackgroundColor), lineWidth: 1.5))
                    .offset(x: 13, y: -13)
                    .allowsHitTesting(false)
            }
        }
        .help("点一下展开（⌃⌥E），按住可以拖动")
    }
}

/// Tells a click from a drag: a click is an action, a drag moves the window.
struct OrbSurface: NSViewRepresentable {
    let onClick: () -> Void

    final class Surface: NSView {
        var onClick: () -> Void = {}
        private var pressedAt: NSPoint?
        private var dragged = false

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func mouseDown(with event: NSEvent) {
            pressedAt = event.locationInWindow
            dragged = false
        }
        override func mouseDragged(with event: NSEvent) {
            guard let start = pressedAt, !dragged else { return }
            let now = event.locationInWindow
            if hypot(now.x - start.x, now.y - start.y) > 3 {
                dragged = true
                window?.performDrag(with: event)
            }
        }
        override func mouseUp(with event: NSEvent) {
            if !dragged { onClick() }
            pressedAt = nil
        }
    }

    func makeNSView(context: Context) -> Surface {
        let view = Surface()
        view.onClick = onClick
        return view
    }
    func updateNSView(_ view: Surface, context: Context) { view.onClick = onClick }
}

struct HeaderBar: View {
    @ObservedObject var vm: ViewModel

    private var onPage: Bool { vm.showSettings || vm.showMemory }

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "character.bubble.fill")
                .font(.system(size: 12.5))
                .foregroundStyle(Color.accentColor)
            Text(vm.showSettings ? "设置" : vm.showMemory ? "记忆" : (vm.activeContact ?? "英文聊天助手"))
                .font(.system(size: 12.5, weight: .semibold))
                .lineLimit(1)
                .padding(.leading, 3)
            Spacer(minLength: 6)
            if onPage {
                IconButton(symbol: "checkmark", help: "完成") {
                    vm.showSettings = false
                    vm.showMemory = false
                }
            } else {
                Button { vm.readScreen() } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "eye").font(.system(size: 10.5, weight: .medium))
                        Text("读屏").font(.system(size: 11.5, weight: .medium))
                    }
                    .foregroundStyle(Color.white)
                    .padding(.horizontal, 9)
                    .frame(height: 23)
                    .background(Capsule().fill(Color.accentColor))
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .help("读你正在用的聊天窗口（⌃⌥R）")
                .padding(.trailing, 2)
                IconButton(symbol: "square.and.pencil", help: "手动贴入对方的消息", active: vm.showManualInput || vm.clipboardPending) {
                    vm.showManualInput.toggle()
                }
                IconButton(symbol: "brain", help: "记忆") { vm.showMemory = true }
                IconButton(symbol: "gearshape", help: "设置") { vm.showSettings = true }
            }
            IconButton(symbol: "minus", help: "收起成圆点（⌃⌥E）") { vm.onClose() }
        }
        .padding(.leading, 12)
        .padding(.trailing, 8)
        .frame(height: 36)
        .background(WindowDragArea())
    }
}

struct IconButton: View {
    let symbol: String
    let help: String
    var active = false
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(active ? Color.accentColor : Color.secondary)
                .frame(width: 24, height: 24)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(hover ? 0.1 : 0)))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .help(help)
    }
}

// MARK: - Main

/// Carries the main page's natural height up to the panel.
private struct ContentHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

struct MainView: View {
    @ObservedObject var vm: ViewModel
    @ObservedObject var settings: Settings

    var body: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        if !vm.thread.isEmpty { conversation }
                        if vm.showManualInput { manualInput }
                        notices
                        if vm.isEmpty && !vm.showManualInput { EmptyGuide() }
                        insight.id("insight")
                        lookahead.id("next")
                        drafted.id("reply")
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .background(GeometryReader { geo in
                        Color.clear.preference(key: ContentHeightKey.self, value: geo.size.height)
                    })
                }
                .onPreferenceChange(ContentHeightKey.self) { vm.contentHeight = $0 }
                // Keep whichever block is being written in view.
                .onChange(of: vm.replyRaw) { if !vm.replyRaw.isEmpty { proxy.scrollTo("reply", anchor: .bottom) } }
                .onChange(of: vm.nextLoading) { if vm.nextLoading { withAnimation { proxy.scrollTo("next", anchor: .top) } } }
                .onChange(of: vm.insightLoading) { if vm.insightLoading { withAnimation { proxy.scrollTo("insight", anchor: .top) } } }
            }
            Divider().opacity(0.4)
            composer
        }
    }

    // MARK: Conversation: what they said, what I sent

    private var conversation: some View {
        VStack(alignment: .leading, spacing: 6) {
            if vm.thread.count > 2 {
                Text("更早的 \(vm.thread.count - 2) 条已记住")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.tertiary)
                    .frame(maxWidth: .infinity, alignment: .center)
            }
            ForEach(vm.thread.suffix(2)) { turn in
                TurnBubble(turn: turn) { vm.removeTurn(turn.id) }
            }
            HStack(spacing: 6) {
                RegisterControl(vm: vm)
                Spacer()
                SmallButton(title: "新对话", symbol: "plus.bubble") { vm.newConversation() }
            }
            .padding(.top, 2)
        }
    }

    /// For when reading the screen is not an option: paste or type what they said.
    private var manualInput: some View {
        VStack(alignment: .leading, spacing: 6) {
            InputBox(text: $vm.incoming,
                     placeholder: "把对方的消息贴在这里，按 ⏎ 分析",
                     onSubmit: {
                         vm.submitIncoming()
                         vm.showManualInput = false
                     },
                     onEscape: { vm.showManualInput = false })
                .frame(height: 52)
                .inputChrome()
            HStack(spacing: 6) {
                SmallButton(title: "粘贴剪贴板", symbol: "doc.on.clipboard", highlighted: vm.clipboardPending) { vm.pasteIncoming() }
                Spacer()
                if !vm.incoming.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    SmallButton(title: "分析 ⏎", symbol: "arrow.up.circle.fill", highlighted: true) {
                        vm.submitIncoming()
                        vm.showManualInput = false
                    }
                }
            }
        }
    }

    /// The small print: what was read, who it is, and anything that needs the user's attention.
    @ViewBuilder private var notices: some View {
        if vm.needsAccessibility {
            VStack(alignment: .leading, spacing: 6) {
                Note(symbol: "keyboard", tint: .orange,
                     text: "这条已经复制好了。要直接填进聊天输入框，需要在系统设置里给 ChatPal 打开「辅助功能」。")
                SmallButton(title: "打开系统设置", symbol: "gearshape", highlighted: true) { ChatInput.openPrivacySettings() }
            }
        }
        if let line = vm.quotaLine, (vm.quotaUsed ?? 0) >= 90 {
            FinePrint(symbol: "exclamationmark.circle", text: line, tint: .orange)
        }
        if let source = vm.screenSource {
            let known = vm.memory.contact(named: vm.activeContact)?.activeItems.count ?? 0
            HStack(spacing: 4) {
                FinePrint(symbol: "eye", text: known == 0 ? "读的是 \(source)" : "读的是 \(source) · 记着这个人 \(known) 条")
                if known > 0 {
                    Button("查看") { vm.showMemory = true }
                        .buttonStyle(.plain)
                        .font(.system(size: 10.5))
                        .foregroundStyle(Color.accentColor)
                }
            }
        }
    }

    // MARK: Insight: the newest message explained, with predicted replies

    @ViewBuilder private var insight: some View {
        if vm.insightLoading || vm.insightError != nil || !vm.insightRaw.isEmpty {
            VStack(alignment: .leading, spacing: 9) {
                if let err = vm.insightError { ErrorLine(text: err) }
                if vm.needsScreenPermission {
                    SmallButton(title: "打开系统设置", symbol: "gearshape", highlighted: true) { ScreenReader.openPrivacySettings() }
                }
                if vm.insightLoading && vm.insightRaw.isEmpty {
                    Working(text: vm.screenSource == nil ? "正在读…" : "正在读屏幕上的对话…")
                }
                ForEach(vm.insightSections) { section in
                    // Once I have sent something, these predictions are spent and the look-ahead takes over.
                    SectionBlock(vm: vm, section: section, prefix: "i", spent: vm.sentSinceInsight)
                }
                if !vm.insightLoading, !vm.memoryChanges.isEmpty { MemoryChangeList(vm: vm, changes: vm.memoryChanges) }
            }
        }
    }

    // MARK: Look-ahead: after I send, what comes next

    @ViewBuilder private var lookahead: some View {
        if vm.sentSinceInsight && (vm.nextLoading || vm.nextError != nil || !vm.nextRaw.isEmpty) {
            VStack(alignment: .leading, spacing: 9) {
                if let err = vm.nextError { ErrorLine(text: err) }
                if vm.nextLoading && vm.nextRaw.isEmpty { Working(text: "已记下你的回复，正在预判下一步…") }
                ForEach(vm.nextSections) { section in
                    SectionBlock(vm: vm, section: section, prefix: "n", spent: false)
                }
            }
        }
    }

    // MARK: My own draft, turned into English

    @ViewBuilder private var drafted: some View {
        if vm.replyError != nil || !vm.replyRaw.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                GroupLabel(text: "按你写的", symbol: "pencil.line")
                if let err = vm.replyError { ErrorLine(text: err) }
                let versions = vm.replySections.filter { $0.title != "修改说明" && !$0.body.isEmpty }
                RowGroup {
                    ForEach(Array(versions.enumerated()), id: \.offset) { i, section in
                        let id = "reply-\(section.title)"
                        if i > 0 { Divider().opacity(0.35) }
                        MessageCard(label: section.title.isEmpty ? "结果" : section.title,
                                    english: section.body, gloss: section.gloss, compact: false,
                                    copied: vm.copiedID == id, filled: vm.lastUseFilled) {
                            vm.use(section.body, id: id)
                        }
                    }
                }
                if let note = vm.replySections.first(where: { $0.title == "修改说明" })?.body, !note.isEmpty {
                    Note(symbol: "pencil.line", tint: .secondary, text: note).padding(.top, 4)
                }
            }
        }
    }

    // MARK: Composer, pinned to the bottom like a chat input

    private var composer: some View {
        let empty = vm.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return HStack(alignment: .bottom, spacing: 4) {
            InputBox(text: $vm.draft,
                     placeholder: "用中文写你想说的，⏎ 生成英文",
                     focusToken: vm.focusToken,
                     onSubmit: { vm.generateReply() },
                     onEscape: { vm.onClose() })
                .frame(height: 40)
            Group {
                if vm.replyLoading {
                    ProgressView().controlSize(.small)
                } else {
                    Button { vm.generateReply() } label: {
                        Image(systemName: "arrow.up.circle.fill")
                            .font(.system(size: 21))
                            .foregroundStyle(empty ? Color.secondary.opacity(0.35) : Color.accentColor)
                    }
                    .buttonStyle(.plain)
                    .disabled(empty)
                    .help("生成英文（⏎），⇧⏎ 换行")
                }
            }
            .frame(width: 26, height: 26)
            .padding(.bottom, 6)
            .padding(.trailing, 5)
        }
        .inputChrome()
        .padding(.horizontal, 10)
        .padding(.vertical, 10)
    }
}

/// One line of small print with a leading symbol.
struct FinePrint: View {
    let symbol: String
    let text: String
    var tint: Color? = nil
    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: symbol).font(.system(size: 9.5))
            Text(text).font(.system(size: 10.5)).lineLimit(1)
        }
        .foregroundStyle(tint.map { AnyShapeStyle($0) } ?? AnyShapeStyle(.tertiary))
    }
}

/// A set of rows sharing one quiet surface, told apart by hairlines rather than separate boxes.
struct RowGroup<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 0) { content }
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.primary.opacity(0.05)))
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}

/// Renders one section of model output by its title. The same titles come back from
/// the text prompts and from reading the screen, so both go through here.
struct SectionBlock: View {
    @ObservedObject var vm: ViewModel
    let section: OutputSection
    let prefix: String
    /// Predictions made for a turn I have already answered are hidden.
    let spent: Bool

    var body: some View {
        switch section.title {
        case "对话记录", "对方", "记忆更新":
            EmptyView() // shown elsewhere: the bubbles, the contact's name, and the list of memory changes
        case "备忘":
            if !section.body.isEmpty {
                VStack(alignment: .leading, spacing: 5) {
                    GroupLabel(text: vm.settings.rememberContacts ? "备忘 · 下次还记得" : "备忘", symbol: "bookmark")
                    Text(section.body)
                        .font(.system(size: 11.5))
                        .lineSpacing(2)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.top, 2)
            }
        case "提示":
            Note(symbol: "eye.slash", tint: .secondary, text: section.body)
        case "语境":
            let parts = section.headTail
            // A register pinned by hand wins over what the assistant read.
            let formal = vm.registerMode == .auto ? parts.left.contains("正式") : vm.registerMode == .formal
            if !parts.left.isEmpty {
                HStack(alignment: .firstTextBaseline, spacing: 7) {
                    Text(vm.registerMode == .auto ? parts.left : (formal ? "正式" : "口语"))
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(formal ? Color.indigo : Color.teal)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Capsule().fill((formal ? Color.indigo : Color.teal).opacity(0.16)))
                    Text(parts.right)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        case "译文":
            Text(section.body)
                .font(.system(size: 13.5))
                .lineSpacing(2)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        case "解读":
            if !section.body.isEmpty { Note(symbol: "lightbulb", tint: .orange, text: section.body) }
        case "你可能想说":
            if !spent { SuggestionList(vm: vm, title: "你可能想说", symbol: "sparkles", prefix: prefix + "guess", items: section.suggestions) }
        case "接下来可能聊到":
            if !spent { TopicList(vm: vm, prefix: prefix, items: section.bullets) }
        case "对方可能会回":
            let items = section.bullets
            if !spent && !items.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    GroupLabel(text: "对方可能会回", symbol: "arrowshape.turn.up.left")
                    ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.left).font(.system(size: 12.5))
                            if !item.right.isEmpty {
                                Text(item.right).font(.system(size: 11.5)).italic().foregroundStyle(.secondary)
                            }
                        }
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
        case "你可以接着说":
            if !spent { SuggestionList(vm: vm, title: "你可以接着说", symbol: "sparkles", prefix: prefix + "next", items: section.suggestions) }
        default:
            if !section.body.isEmpty {
                Text(section.body)
                    .font(.system(size: 12.5))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}

/// What one read changed in memory, in plain words, so the iteration is visible as it happens.
struct MemoryChangeList: View {
    @ObservedObject var vm: ViewModel
    let changes: [MemoryChange]

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                GroupLabel(text: "记忆更新", symbol: "brain")
                Spacer()
                Button("查看全部") { vm.showMemory = true }
                    .buttonStyle(.plain)
                    .font(.system(size: 10.5))
                    .foregroundStyle(Color.accentColor)
            }
            ForEach(changes) { change in
                Text(MemoryChangeList.describe(change))
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.top, 2)
    }

    nonisolated static func describe(_ change: MemoryChange) -> String {
        switch change.op {
        case "+": return "记下 \(change.text)"
        case "~": return "更新 \(change.text)"
        case "✓": return "已完成 \(change.text)"
        case "x": return "不再成立 \(change.text)"
        case "fade": return "淡忘 \(change.text)"
        case "merge": return "整理 \(change.text)"
        case "pin": return "置顶 \(change.text)"
        case "unpin": return "取消置顶 \(change.text)"
        case "delete": return "你删除了 \(change.text)"
        default: return change.text
        }
    }
}

/// The memory page: what is kept about each person and about the user's own style,
/// with the controls that make the user the final editor of it.
struct MemoryView: View {
    @ObservedObject var vm: ViewModel
    @ObservedObject var memory: Memory
    @State private var selected: String?

    private var current: ContactMemory? {
        memory.contact(named: selected ?? vm.activeContact) ?? memory.contacts.max { $0.updated < $1.updated }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if let problem = memory.problem {
                    Text(problem)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.orange)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let contact = current {
                    contactSection(contact)
                } else {
                    Text("还没有记忆。读一次屏（⌃⌥R），我就会开始记这个人：是谁、聊过什么、约定了什么。")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                styleSection
                if memory.contacts.count > 1 { othersSection }
            }
            .padding(12)
        }
    }

    private func contactSection(_ contact: ContactMemory) -> some View {
        let items = contact.items.filter { $0.status != .retired }.sorted { a, b in
            if a.pinned != b.pinned { return a.pinned }
            if (a.status == .active) != (b.status == .active) { return a.status == .active }
            return memory.strength(a) > memory.strength(b)
        }
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                SectionLabel(contact.name)
                Spacer()
                Text("读过 \(contact.reads) 次 · \(MemoryView.ago(contact.updated))")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.tertiary)
                if FeishuSync.shared.linked, let url = URL(string: FeishuSync.shared.docURL) {
                    SmallButton(title: "飞书关联图", symbol: "point.3.connected.trianglepath.dotted") { NSWorkspace.shared.open(url) }
                }
            }
            if items.isEmpty {
                Text("关于这个人还没有记下什么。").font(.system(size: 11.5)).foregroundStyle(.secondary)
            }
            ForEach(items) { item in
                MemoryRow(item: item, strength: memory.strength(item),
                          onPin: { memory.togglePin(contact.name, item.id) },
                          onDelete: { memory.delete(contact.name, item.id) })
            }
            if !contact.log.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    Text("最近的变化").font(.system(size: 10.5, weight: .medium)).foregroundStyle(.tertiary)
                    ForEach(contact.log.suffix(6).reversed()) { change in
                        Text("\(MemoryView.ago(change.at))　\(MemoryChangeList.describe(change))")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                }
                .padding(.top, 2)
            }
            HStack(spacing: 6) {
                if !contact.snapshots.isEmpty {
                    SmallButton(title: "撤销上次整理", symbol: "arrow.uturn.backward") { memory.undoConsolidation(contact.name) }
                }
                Spacer()
                SmallButton(title: "忘掉这个人", symbol: "trash") {
                    memory.forget(contact: contact.name)
                    selected = nil
                }
            }
        }
    }

    private var styleSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                SectionLabel("我的说话风格")
                Spacer()
                Text("\(memory.style.samples.count) 句样本").font(.system(size: 10.5)).foregroundStyle(.tertiary)
            }
            if memory.style.card.isEmpty {
                Text(memory.style.samples.isEmpty
                     ? "读屏时会收集你自己发过的英文。"
                     : "样本够 4 句后会提炼成一段描述，之后每多 6 句更新一次。现在先直接参考样本。")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text(memory.style.card)
                    .font(.system(size: 11.5))
                    .lineSpacing(2)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var othersSection: some View {
        VStack(alignment: .leading, spacing: 5) {
            SectionLabel("所有联系人")
            ForEach(memory.contacts.sorted { $0.updated > $1.updated }) { contact in
                Button { selected = contact.name } label: {
                    HStack {
                        Text(contact.name).font(.system(size: 12)).foregroundStyle(.primary)
                        Spacer()
                        Text("\(contact.activeItems.count) 条 · \(MemoryView.ago(contact.updated))")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.tertiary)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(RoundedRectangle(cornerRadius: 7)
                        .fill(Color.primary.opacity(contact.name == current?.name ? 0.1 : 0.04)))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }

    static func ago(_ date: Date) -> String {
        let seconds = Date().timeIntervalSince(date)
        if seconds < 3600 { return "刚刚" }
        if seconds < 86_400 { return "\(Int(seconds / 3600)) 小时前" }
        return "\(Int(seconds / 86_400)) 天前"
    }
}

/// One note, with how firmly it is held and the two controls the user has over it.
struct MemoryRow: View {
    let item: MemoryItem
    let strength: Double
    let onPin: () -> Void
    let onDelete: () -> Void
    @State private var hover = false

    var body: some View {
        HStack(alignment: .top, spacing: 7) {
            Text(item.kind)
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 5)
                .padding(.vertical, 1.5)
                .background(Capsule().fill(Color.primary.opacity(0.08)))
            VStack(alignment: .leading, spacing: 2) {
                Text(item.text)
                    .font(.system(size: 12))
                    .strikethrough(item.status == .resolved)
                    // A fading note looks faded.
                    .foregroundStyle(.primary.opacity(item.status == .resolved ? 0.5 : (strength >= Memory.recallFloor ? 0.9 : 0.5)))
                    .fixedSize(horizontal: false, vertical: true)
                Text(meta)
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
            }
            Spacer(minLength: 4)
            Group {
                Button(action: onPin) {
                    Image(systemName: item.pinned ? "pin.fill" : "pin")
                        .font(.system(size: 10.5))
                        .foregroundStyle(item.pinned ? Color.accentColor : Color.secondary)
                }
                .buttonStyle(.plain)
                .help(item.pinned ? "取消置顶" : "置顶：不许自动改动或淡忘")
                .opacity(hover || item.pinned ? 1 : 0.35)
                Button(action: onDelete) {
                    Image(systemName: "trash").font(.system(size: 10.5)).foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("删除，并且以后不再记这条")
                .opacity(hover ? 1 : 0.35)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(hover ? 0.08 : 0.04)))
        .onHover { hover = $0 }
    }

    private var meta: String {
        var parts = [Memory.system(for: item.kind), "确认过 \(item.hits) 次", MemoryView.ago(item.last)]
        if item.status == .resolved { parts.append("已完成") }
        else if item.pinned { parts.append("置顶") }
        else { parts.append(strength < Memory.recallFloor ? "记得 \(Int(strength * 100))% · 正在淡出" : "记得 \(Int(strength * 100))%") }
        return parts.joined(separator: " · ")
    }
}

/// What to do first, shown until there is a conversation.
struct EmptyGuide: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("在聊天窗口按 ⌃⌥R")
                .font(.system(size: 13, weight: .semibold))
            Text("我读屏幕上的对话，告诉你对方在说什么，并备好你可能想说的话。点一句就填进聊天输入框，由你检查后发送。")
                .font(.system(size: 12))
                .lineSpacing(2.5)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 6)
    }
}

/// 自动 / 口语 / 正式. In 自动 the pill also shows what was detected.
struct RegisterControl: View {
    @ObservedObject var vm: ViewModel

    var body: some View {
        HStack(spacing: 1) {
            ForEach(RegisterMode.allCases) { mode in
                let on = vm.registerMode == mode
                Button { vm.registerMode = mode } label: {
                    Text(title(mode))
                        .font(.system(size: 10.5, weight: on ? .semibold : .regular))
                        .foregroundStyle(on ? Color.primary : Color.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2.5)
                        .background(RoundedRectangle(cornerRadius: 5).fill(Color.primary.opacity(on ? 0.14 : 0)))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(1.5)
        .background(RoundedRectangle(cornerRadius: 6.5).fill(Color.primary.opacity(0.05)))
        .help("语境：自动判断，或固定为口语 / 正式")
    }

    private func title(_ mode: RegisterMode) -> String {
        switch mode {
        case .casual: return "口语"
        case .formal: return "正式"
        case .auto:
            guard vm.registerMode == .auto, let d = vm.detectedRegister else { return "自动" }
            return d == .formal ? "自动·正式" : "自动·口语"
        }
    }
}

struct TurnBubble: View {
    let turn: Turn
    let onRemove: () -> Void
    @State private var hover = false

    var body: some View {
        HStack(alignment: .top, spacing: 4) {
            if turn.mine { Spacer(minLength: 36) }
            if turn.mine && hover { removeButton }
            Text(turn.text)
                .font(.system(size: 12))
                .lineLimit(3)
                .foregroundStyle(.primary.opacity(0.85))
                .padding(.horizontal, 9)
                .padding(.vertical, 5.5)
                .background(RoundedRectangle(cornerRadius: 10)
                    .fill(turn.mine ? Color.accentColor.opacity(0.22) : Color.primary.opacity(0.075)))
            if !turn.mine && hover { removeButton }
            if !turn.mine { Spacer(minLength: 36) }
        }
        .onHover { hover = $0 }
    }

    private var removeButton: some View {
        Button(action: onRemove) {
            Image(systemName: "xmark.circle.fill")
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)
        }
        .buttonStyle(.plain)
        .help("从对话记录里去掉这条")
        .padding(.top, 5)
    }
}

struct GroupLabel: View {
    let text: String
    let symbol: String
    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: symbol).font(.system(size: 9.5))
            Text(text).font(.system(size: 10.5, weight: .medium))
        }
        .foregroundStyle(.secondary)
        .padding(.leading, 2)
    }
}

struct Working: View {
    let text: String
    var body: some View {
        HStack(spacing: 6) {
            ProgressView().controlSize(.mini)
            Text(text).font(.system(size: 11.5)).foregroundStyle(.secondary)
        }
    }
}

struct Note: View {
    let symbol: String
    let tint: Color
    let text: String
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: symbol).font(.system(size: 10.5)).foregroundStyle(tint)
            Text(text)
                .font(.system(size: 12))
                .lineSpacing(2)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// Predicted messages, each labelled with its intent. Copying one counts as sending it.
struct SuggestionList: View {
    @ObservedObject var vm: ViewModel
    let title: String
    let symbol: String
    let prefix: String
    let items: [Suggestion]

    var body: some View {
        if !items.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                GroupLabel(text: title, symbol: symbol)
                RowGroup {
                    ForEach(Array(items.enumerated()), id: \.offset) { i, item in
                        let id = "\(prefix)\(i)"
                        if i > 0 { Divider().opacity(0.35) }
                        MessageCard(label: item.label.isEmpty ? nil : item.label, english: item.text, gloss: item.gloss,
                                    compact: false, copied: vm.copiedID == id, filled: vm.lastUseFilled) {
                            vm.use(item.text, id: id)
                        }
                    }
                }
            }
            .padding(.top, 2)
        }
    }
}

/// Where the conversation may go next, with a phrase to keep ready for each.
struct TopicList: View {
    @ObservedObject var vm: ViewModel
    let prefix: String
    let items: [(left: String, right: String)]

    var body: some View {
        if !items.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                GroupLabel(text: "接下来可能聊到", symbol: "arrow.triangle.branch")
                RowGroup {
                    ForEach(Array(items.enumerated()), id: \.offset) { i, item in
                        let id = "\(prefix)topic\(i)"
                        if i > 0 { Divider().opacity(0.35) }
                        if item.right.isEmpty {
                            Text(item.left).font(.system(size: 12)).foregroundStyle(.secondary)
                                .padding(.horizontal, 10).padding(.vertical, 7)
                        } else {
                            MessageCard(label: item.left, english: item.right, gloss: "", compact: true,
                                        copied: vm.copiedID == id, filled: vm.lastUseFilled) {
                                vm.use(item.right, id: id)
                            }
                        }
                    }
                }
            }
            .padding(.top, 2)
        }
    }
}

struct SectionLabel: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text)
            .font(.system(size: 11.5, weight: .semibold))
            .foregroundStyle(.secondary)
    }
}

struct SmallButton: View {
    let title: String
    let symbol: String
    var highlighted = false
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 3) {
                Image(systemName: symbol).font(.system(size: 10))
                Text(title).font(.system(size: 11))
            }
            .foregroundStyle(highlighted ? Color.accentColor : Color.secondary)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(highlighted ? Color.accentColor.opacity(hover ? 0.22 : 0.14) : Color.primary.opacity(hover ? 0.1 : 0.05))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
    }
}

struct ErrorLine: View {
    let text: String
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 10))
            Text(text).font(.system(size: 11.5)).textSelection(.enabled)
        }
        .foregroundStyle(.red)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// One English message the user can send. The whole card is the copy button.
struct MessageCard: View {
    let label: String?
    let english: String
    let gloss: String
    let compact: Bool
    let copied: Bool
    var filled = false
    let onCopy: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: onCopy) {
            HStack(alignment: .top, spacing: 8) {
                VStack(alignment: .leading, spacing: 3) {
                    if let label, !label.isEmpty {
                        // What this reply does, in the accent colour: the thing to scan for.
                        Text(label)
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(Color.accentColor)
                    }
                    Text(english)
                        .font(.system(size: compact ? 12.5 : 13.5))
                        .lineSpacing(2)
                        .foregroundStyle(.primary)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                    if !gloss.isEmpty {
                        Text(gloss)
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                // Only says something once the row has been used, or is about to be.
                if copied {
                    Label(filled ? "已填入" : "已复制", systemImage: "checkmark")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.green)
                } else if hover {
                    Image(systemName: "arrow.turn.down.left")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, compact ? 7 : 8.5)
            .background(copied ? Color.green.opacity(0.13) : Color.primary.opacity(hover ? 0.07 : 0))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .help("点一下就用这条")
    }
}

// MARK: - Settings

struct SettingsView: View {
    @ObservedObject var vm: ViewModel
    @ObservedObject var settings: Settings
    @ObservedObject var memory = Memory.shared
    @ObservedObject var feishu = FeishuSync.shared

    private let presets: [(name: String, url: String, model: String)] = [
        ("DeepSeek", "https://api.deepseek.com/v1", "deepseek-chat"),
        ("通义千问", "https://dashscope.aliyuncs.com/compatible-mode/v1", "qwen-plus"),
        ("OpenAI", "https://api.openai.com/v1", ""),
        ("本机 Ollama", "http://localhost:11434/v1", ""),
    ]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 8) {
                    SectionLabel("AI 服务")
                    Picker("", selection: $settings.provider) {
                        ForEach(Provider.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()

                    if settings.provider == .codex {
                        localStatus
                        field("模型", text: $settings.codexModel, prompt: "留空用账号默认模型")
                        field("程序路径", text: $settings.codexPath, prompt: "留空自动查找")
                        if let line = vm.quotaLine {
                            Label(line, systemImage: "gauge.with.dots.needle.67percent")
                                .font(.system(size: 11.5))
                                .foregroundStyle((vm.quotaUsed ?? 0) >= 90 ? Color.orange : Color.secondary)
                        }
                        Text("用你这台 Mac 上已登录 ChatGPT 账号的 Codex，不需要 API Key。浮窗的每次请求和你平时用 Codex 花的是同一份额度。每段新对话的第一次请求要多等几秒，之后每次一两秒。")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.tertiary)
                            .fixedSize(horizontal: false, vertical: true)
                    } else if settings.provider == .local {
                        localStatus
                        field("模型", text: $settings.localModel, prompt: "opus")
                        field("程序路径", text: $settings.localPath, prompt: "留空自动查找")
                        Text("用你这台 Mac 上已有的 Claude 登录，不需要 API Key。模型可填 opus、sonnet 或 haiku，想更快就换后两个。")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.tertiary)
                            .fixedSize(horizontal: false, vertical: true)
                    } else if settings.provider == .anthropic {
                        field("API Key", secure: true, text: $settings.anthropicKey, prompt: "sk-ant-…")
                        field("模型", text: $settings.anthropicModel, prompt: "claude-opus-5-5")
                        field("API 地址", text: $settings.anthropicBaseURL, prompt: "https://api.anthropic.com")
                    } else {
                        HStack(spacing: 6) {
                            ForEach(presets, id: \.name) { p in
                                SmallButton(title: p.name, symbol: "arrow.down.circle") {
                                    settings.openaiBaseURL = p.url
                                    if !p.model.isEmpty { settings.openaiModel = p.model }
                                }
                            }
                        }
                        field("API 地址", text: $settings.openaiBaseURL, prompt: "https://…/v1")
                        field("API Key", secure: true, text: $settings.openaiKey, prompt: "本机模型可留空")
                        field("模型", text: $settings.openaiModel, prompt: "以服务商文档里的模型名为准")
                    }
                    if settings.provider == .anthropic || settings.provider == .openai {
                        Text("Key 只保存在本机（~/Library/Application Support/ChatPal/keys.json，仅你可读），只会发给上面填的 API 地址。")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.tertiary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                VStack(alignment: .leading, spacing: 8) {
                    SectionLabel("我的背景和人设（可选）")
                    TextField("例：我是 Jamie（聊天里叫 jamie_w），在做 XX 产品，对方多是海外用户", text: $settings.persona, axis: .vertical)
                        .textFieldStyle(.plain)
                        .font(.system(size: 12.5))
                        .lineLimit(2...4)
                        .padding(7)
                        .inputChrome()
                    Text("写你是谁、聊天里的名字、想保持的说话方式（比如“直接、不客套、爱用感叹号”）。这里写的优先于自动学到的风格。")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.tertiary)
                }

                VStack(alignment: .leading, spacing: 6) {
                    SectionLabel("飞书记忆文档")
                    if !feishu.cliFound {
                        Text("没找到 lark-cli，装好并登录后才能同步到飞书。")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                    } else if feishu.linked {
                        HStack(spacing: 6) {
                            SmallButton(title: "打开文档", symbol: "arrow.up.right.square", highlighted: true) {
                                if let url = URL(string: feishu.docURL) { NSWorkspace.shared.open(url) }
                            }
                            SmallButton(title: feishu.busy ? "同步中…" : "立即同步", symbol: "arrow.triangle.2.circlepath") {
                                Task { await feishu.syncNow() }
                            }
                            Spacer()
                            SmallButton(title: "取消关联", symbol: "link.badge.plus") { feishu.unlink() }
                        }
                        Toggle(isOn: $feishu.auto) {
                            Text("记忆变化后自动同步").font(.system(size: 12.5))
                        }
                        .toggleStyle(.switch)
                        .controlSize(.small)
                    } else {
                        SmallButton(title: feishu.busy ? "创建中…" : "创建飞书文档", symbol: "doc.badge.plus", highlighted: true) {
                            Task { await feishu.createDocument() }
                        }
                    }
                    if !feishu.status.isEmpty {
                        Text(feishu.status)
                            .font(.system(size: 10.5))
                            .foregroundStyle(feishu.status.contains("失败") || feishu.status.contains("没") ? Color.orange : Color.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Text("把记忆镜像成一份飞书文档：按语义、情景、前瞻、程序性四类记忆列表，并用画板画出记忆之间的关联。文档在你的飞书空间里，联系人的名字和记下的内容都会上传。")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.tertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                VStack(alignment: .leading, spacing: 6) {
                    SectionLabel("记忆")
                    Toggle(isOn: $settings.rememberContacts) {
                        Text("记住每个聊天对象").font(.system(size: 12.5))
                    }
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    HStack(spacing: 6) {
                        Text("每次读屏更新对这个人的记忆：新增、确认、修订、完成、淡忘。已记 \(memory.contacts.count) 人，点右上角的脑形图标查看。")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.tertiary)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer()
                        if !memory.contacts.isEmpty {
                            SmallButton(title: "清空", symbol: "trash") { memory.clearContacts() }
                        }
                    }
                    Toggle(isOn: $settings.learnStyle) {
                        Text("学我的说话风格").font(.system(size: 12.5))
                    }
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    HStack(spacing: 6) {
                        Text("从屏幕上你自己发过的英文里学语气和习惯，回复写得像你本人。已学 \(memory.style.samples.count) 句。")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.tertiary)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer()
                        if !memory.style.samples.isEmpty {
                            SmallButton(title: "清空", symbol: "trash") { memory.clearStyle() }
                        }
                    }
                    Text("都只存在本机（~/Library/Application Support/ChatPal/memory.json），用到时随请求发给你选的 AI 服务。")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.tertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                VStack(alignment: .leading, spacing: 6) {
                    SectionLabel("浮窗")
                    Toggle(isOn: $settings.autoCollapse) {
                        Text("选完回复后收起成圆点").font(.system(size: 12.5))
                    }
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    Toggle(isOn: $settings.fadeWhenIdle) {
                        Text("不用时自动让开").font(.system(size: 12.5))
                    }
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    Text("圆点在鼠标移开后变半透明；展开的浮窗 90 秒没有操作会自己收起。圆点可以拖到任意位置，浮窗从那里展开。")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.tertiary)
                }

                VStack(alignment: .leading, spacing: 6) {
                    Toggle(isOn: $settings.autoFill) {
                        Text("点卡片后填进聊天输入框").font(.system(size: 12.5))
                    }
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    Text("把选中的那条直接粘贴到你正在用的聊天窗口里，只填入、不替你发送。需要「辅助功能」权限；关闭后只复制到剪贴板。")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.tertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                VStack(alignment: .leading, spacing: 6) {
                    Toggle(isOn: $settings.autoClipboard) {
                        Text("自动捕获复制的英文").font(.system(size: 12.5))
                    }
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    Text("开启后，浮窗显示期间你复制的英文句子会直接发给 AI 服务分析（没有空格的长串如密码、链接不会被读取）。收起时复制的不会自动发送，展开后点「粘贴剪贴板」才读。关闭后也只有点它才读。")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.tertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                VStack(alignment: .leading, spacing: 4) {
                    SectionLabel("快捷键")
                    Text("⌃⌥R 读屏　⌃⌥E 展开 / 收起　Esc 收起　⏎ 发送　⇧⏎ 换行")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }
            }
            .padding(12)
        }
        .onAppear { vm.checkLocalLogin() }
        .onChange(of: settings.provider) { vm.checkLocalLogin() }
        .onChange(of: settings.localPath) { vm.checkLocalLogin() }
        .onChange(of: settings.codexPath) { vm.checkLocalLogin() }
    }

    /// Whether the local `claude` was found and is signed in, with the way to fix either.
    @ViewBuilder private var localStatus: some View {
        if case .failure(let error) = settings.currentConfig() {
            ErrorLine(text: error.message + "。装好后再试，或在下面填程序路径。")
        } else {
            HStack(spacing: 6) {
                switch vm.localLoggedIn {
                case true?:
                    Label("已登录，可以直接用", systemImage: "checkmark.circle.fill")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.green)
                case false?:
                    Label("已找到，但还没登录", systemImage: "exclamationmark.circle.fill")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.orange)
                case nil where vm.checkingLogin:
                    Label("正在检查登录状态…", systemImage: "circle.dotted")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                case nil:
                    Label("没查到登录状态，程序没有回应", systemImage: "questionmark.circle")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.orange)
                        .help("可以直接试着用；出错的话在终端里运行登录命令看看，再点「重新检查」")
                }
                Spacer()
                if vm.localLoggedIn == false {
                    SmallButton(title: "去登录", symbol: "person.badge.key", highlighted: true) { vm.loginLocal() }
                        .help("打开终端运行登录命令，在浏览器里用你自己的账号授权")
                }
                SmallButton(title: "重新检查", symbol: "arrow.clockwise") { vm.checkLocalLogin() }
            }
        }
    }

    private func field(_ label: String, secure: Bool = false, text: Binding<String>, prompt: String) -> some View {
        HStack(spacing: 8) {
            Text(label)
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .frame(width: 52, alignment: .leading)
            Group {
                if secure {
                    SecureField("", text: text, prompt: Text(prompt))
                } else {
                    TextField("", text: text, prompt: Text(prompt))
                }
            }
            .textFieldStyle(.plain)
            .font(.system(size: 12.5))
            .padding(.horizontal, 7)
            .padding(.vertical, 5)
            .inputChrome()
        }
    }
}

// MARK: - Building blocks

extension View {
    func inputChrome() -> some View {
        self.background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.06)))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.primary.opacity(0.08)))
    }
}

struct VisualEffect: NSViewRepresentable {
    var cornerRadius: CGFloat

    func makeNSView(context: Context) -> NSVisualEffectView {
        let v = NSVisualEffectView()
        v.material = .popover
        v.blendingMode = .behindWindow
        // The panel never becomes the active app's window, so pin the material to its active look.
        v.state = .active
        v.maskImage = VisualEffect.mask(cornerRadius)
        return v
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {
        view.maskImage = VisualEffect.mask(cornerRadius)
        view.window?.invalidateShadow()
    }

    /// A stretchable rounded rectangle: the supported way to round a behind-window material,
    /// and what the window's shadow follows.
    private static func mask(_ radius: CGFloat) -> NSImage {
        let side = radius * 2 + 1
        let image = NSImage(size: NSSize(width: side, height: side), flipped: false) { rect in
            NSColor.black.setFill()
            NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
            return true
        }
        image.capInsets = NSEdgeInsets(top: radius, left: radius, bottom: radius, right: radius)
        image.resizingMode = .stretch
        return image
    }
}

/// Lets the header move the window; the panel has no visible title bar to grab.
struct WindowDragArea: NSViewRepresentable {
    final class DragView: NSView {
        override func mouseDown(with event: NSEvent) { window?.performDrag(with: event) }
    }
    func makeNSView(context: Context) -> DragView { DragView() }
    func updateNSView(_ nsView: DragView, context: Context) {}
}

final class PlaceholderTextView: NSTextView {
    var placeholder = ""

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard string.isEmpty, !hasMarkedText() else { return }
        let pad = textContainer?.lineFragmentPadding ?? 5
        let inset = textContainerInset
        let rect = NSRect(x: inset.width + pad, y: inset.height,
                          width: bounds.width - 2 * (inset.width + pad), height: bounds.height - 2 * inset.height)
        placeholder.draw(in: rect, withAttributes: [
            .font: font ?? NSFont.systemFont(ofSize: 13),
            .foregroundColor: NSColor.placeholderTextColor,
        ])
    }

    override func didChangeText() {
        super.didChangeText()
        needsDisplay = true
    }
}

/// A multi-line input where Return submits. Built on NSTextView so that Return only
/// reaches us after the input method is done with it — confirming a pinyin candidate
/// with Return must not send the message.
struct InputBox: NSViewRepresentable {
    @Binding var text: String
    var placeholder: String
    var focusToken: Int = 0
    var onSubmit: () -> Void
    var onEscape: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.borderType = .noBorder

        let tv = PlaceholderTextView()
        tv.delegate = context.coordinator
        tv.placeholder = placeholder
        tv.isRichText = false
        tv.allowsUndo = true
        tv.drawsBackground = false
        tv.font = .systemFont(ofSize: 13.5)
        tv.textColor = .labelColor
        tv.textContainerInset = NSSize(width: 3, height: 7)
        tv.isAutomaticQuoteSubstitutionEnabled = false
        tv.isAutomaticDashSubstitutionEnabled = false
        tv.isAutomaticTextReplacementEnabled = false
        tv.isAutomaticSpellingCorrectionEnabled = false
        tv.isVerticallyResizable = true
        tv.isHorizontallyResizable = false
        tv.autoresizingMask = [.width]
        tv.minSize = .zero
        tv.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        tv.textContainer?.widthTracksTextView = true
        tv.string = text
        scroll.documentView = tv
        context.coordinator.lastFocusToken = focusToken
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let tv = scroll.documentView as? PlaceholderTextView else { return }
        if tv.string != text, !tv.hasMarkedText() {
            tv.string = text
            tv.needsDisplay = true
        }
        if context.coordinator.lastFocusToken != focusToken {
            context.coordinator.lastFocusToken = focusToken
            DispatchQueue.main.async { tv.window?.makeFirstResponder(tv) }
        }
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: InputBox
        var lastFocusToken = 0
        init(_ parent: InputBox) { self.parent = parent }

        func textDidChange(_ notification: Notification) {
            // While a pinyin candidate is still being composed the string holds raw letters; wait for the commit.
            guard let tv = notification.object as? NSTextView, !tv.hasMarkedText() else { return }
            parent.text = tv.string
        }

        func textView(_ textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            if selector == #selector(NSResponder.insertNewline(_:)) {
                let flags = NSApp.currentEvent?.modifierFlags ?? []
                if flags.contains(.shift) || flags.contains(.option) {
                    textView.insertText("\n", replacementRange: textView.selectedRange())
                } else {
                    parent.onSubmit()
                }
                return true
            }
            if selector == #selector(NSResponder.cancelOperation(_:)) {
                parent.onEscape()
                return true
            }
            return false
        }
    }
}
