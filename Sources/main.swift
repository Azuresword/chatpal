import AppKit
import Carbon.HIToolbox
import Combine
import SwiftUI

// MARK: - Floating panel

/// A panel that floats above every app and Space and takes typing without
/// activating this app, so the chat window underneath keeps its place.
final class FloatPanel: NSPanel {
    var onCollapse: () -> Void = {}

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    /// This app has no menu bar, so the standard editing shortcuts are routed here.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard event.type == .keyDown, let key = event.charactersIgnoringModifiers?.lowercased() else {
            return super.performKeyEquivalent(with: event)
        }
        let mods = event.modifierFlags.intersection([.command, .shift, .option, .control])
        if mods == .command {
            switch key {
            case "x": return NSApp.sendAction(#selector(NSText.cut(_:)), to: nil, from: self)
            case "c": return NSApp.sendAction(#selector(NSText.copy(_:)), to: nil, from: self)
            case "v": return NSApp.sendAction(#selector(NSText.paste(_:)), to: nil, from: self)
            case "a": return NSApp.sendAction(#selector(NSText.selectAll(_:)), to: nil, from: self)
            case "z": return NSApp.sendAction(Selector(("undo:")), to: nil, from: self)
            case "w": onCollapse(); return true
            default: break
            }
        } else if mods == [.command, .shift], key == "z" {
            return NSApp.sendAction(Selector(("redo:")), to: nil, from: self)
        }
        return super.performKeyEquivalent(with: event)
    }

    override func cancelOperation(_ sender: Any?) { onCollapse() }

    /// Growing out of the orb and shrinking back should read as one quick move.
    override func animationResizeTime(_ newFrame: NSRect) -> TimeInterval { 0.16 }
}

/// Hosts the SwiftUI content. Buttons respond to the first click even though the panel is
/// rarely the key window, and the pointer entering or leaving is reported whichever app is active.
final class PanelHostingView<Content: View>: NSHostingView<Content> {
    var onHover: (Bool) -> Void = { _ in }
    private var tracking: NSTrackingArea?

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) { onHover(true) }
    override func mouseExited(with event: NSEvent) { onHover(false) }
}

// MARK: - Global hotkey

/// Carbon hotkeys work system-wide without the Accessibility permission.
enum HotKeys {
    private static var actions: [UInt32: () -> Void] = [:]
    private static var installed = false

    @discardableResult
    static func register(id: UInt32, keyCode: Int, modifiers: Int, action: @escaping () -> Void) -> Bool {
        if !installed {
            installed = true
            var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
            InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
                var pressed = EventHotKeyID()
                GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                  nil, MemoryLayout<EventHotKeyID>.size, nil, &pressed)
                HotKeys.actions[pressed.id]?()
                return noErr
            }, 1, &spec, nil, nil)
        }
        actions[id] = action
        var ref: EventHotKeyRef?
        let hotKeyID = EventHotKeyID(signature: OSType(0x4350_414C), id: id) // "CPAL"
        return RegisterEventHotKey(UInt32(keyCode), UInt32(modifiers), hotKeyID, GetApplicationEventTarget(), 0, &ref) == noErr
    }
}

// MARK: - App

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var panel: FloatPanel!
    private var statusItem: NSStatusItem!
    private var clipboardTimer: Timer?
    private let vm = ViewModel()
    private var watching = Set<AnyCancellable>()
    private let defaults = UserDefaults.standard

    private static let orbSize: CGFloat = 46
    private static let panelWidth: CGFloat = 344
    /// Header and composer: the parts of the expanded panel that are always there.
    private static let chromeHeight: CGFloat = 37 + 69

    /// The panel's top-right corner. The orb sits there, and the panel grows down and left from
    /// it, so the two stay in the same place on screen whichever one is showing.
    private var anchor = NSPoint.zero
    private var layingOut = false
    private var fade: DispatchWorkItem?

    func applicationDidFinishLaunching(_ notification: Notification) {
        buildPanel()
        buildStatusItem()
        HotKeys.register(id: 1, keyCode: kVK_ANSI_E, modifiers: controlKey | optionKey) { [weak self] in
            MainActor.assumeIsolated { self?.toggle() }
        }
        HotKeys.register(id: 2, keyCode: kVK_ANSI_R, modifiers: controlKey | optionKey) { [weak self] in
            MainActor.assumeIsolated { self?.readScreen() }
        }

        clipboardTimer = Timer.scheduledTimer(withTimeInterval: 0.7, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                // Only while the panel is open: a resting orb must not send what is copied elsewhere.
                guard let self, self.panel.isVisible, !self.vm.collapsed else { return }
                self.vm.pollClipboard()
            }
        }

        _ = FeishuSync.shared // starts listening for memory changes
        // Nothing usable configured yet (no key, or the local assistant is signed out): open on the settings page.
        if case .failure = Settings.shared.currentConfig() { vm.showSettings = true }
        vm.checkLocalLogin(openSettingsIfSignedOut: true)

        // The first launch opens the panel so it can introduce itself; after that it rests as the orb.
        vm.collapsed = defaults.bool(forKey: "seenIntro") && !vm.showSettings
        defaults.set(true, forKey: "seenIntro")
        layout(animated: false)
        panel.orderFrontRegardless()
        observe()
    }

    private func buildPanel() {
        panel = FloatPanel(contentRect: NSRect(x: 0, y: 0, width: AppDelegate.panelWidth, height: 300),
                           styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.hidesOnDeactivate = false
        // Clicking a reply must not pull keyboard focus away from the chat app.
        panel.becomesKeyOnlyIfNeeded = true
        panel.isReleasedWhenClosed = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.onCollapse = { [weak self] in self?.vm.collapsed = true }

        vm.onClose = { [weak self] in self?.vm.collapsed = true }
        // A key panel swallows the paste. Taking it off screen and straight back returns
        // the keyboard to the chat app's window without this panel becoming key again.
        vm.releaseKeyboard = { [weak self] in
            guard let panel = self?.panel, panel.isKeyWindow else { return }
            panel.orderOut(nil)
            panel.orderFrontRegardless()
        }
        let host = PanelHostingView(rootView: RootView(vm: vm))
        host.onHover = { [weak self] inside in self?.vm.hovering = inside }
        panel.contentView = host

        // Default spot: upper right of the main screen. A remembered position wins.
        if defaults.object(forKey: "anchor.x") != nil {
            anchor = NSPoint(x: defaults.double(forKey: "anchor.x"), y: defaults.double(forKey: "anchor.y"))
        } else if let v = NSScreen.main?.visibleFrame {
            anchor = NSPoint(x: v.maxX - 20, y: v.maxY - 90)
        }
    }

    private func buildStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = NSImage(systemSymbolName: "character.bubble", accessibilityDescription: "英文聊天助手")
        let menu = NSMenu()
        menu.addItem(withTitle: "读屏并分析　⌃⌥R", action: #selector(readScreen), keyEquivalent: "").target = self
        menu.addItem(withTitle: "展开 / 收起　⌃⌥E", action: #selector(toggle), keyEquivalent: "").target = self
        menu.addItem(withTitle: "隐藏圆点", action: #selector(hideCompletely), keyEquivalent: "").target = self
        menu.addItem(withTitle: "设置…", action: #selector(openSettings), keyEquivalent: "").target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: "退出", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        statusItem.menu = menu
    }

    // MARK: Size, place and presence

    private func observe() {
        // Whatever changes what the panel should look like leads to one re-layout.
        vm.$collapsed.removeDuplicates().dropFirst().sink { [weak self] collapsed in
            DispatchQueue.main.async {
                guard let self else { return }
                if !collapsed { self.vm.unseen = false }
                self.layout(animated: true)
                self.refreshPresence()
            }
        }.store(in: &watching)
        vm.$contentHeight.removeDuplicates().sink { [weak self] _ in
            DispatchQueue.main.async { self?.layout(animated: false) }
        }.store(in: &watching)
        vm.$showSettings.merge(with: vm.$showMemory).removeDuplicates().dropFirst().sink { [weak self] _ in
            DispatchQueue.main.async {
                self?.layout(animated: true)
                self?.refreshPresence()
            }
        }.store(in: &watching)
        vm.$hovering.removeDuplicates().sink { [weak self] _ in
            DispatchQueue.main.async { self?.refreshPresence() }
        }.store(in: &watching)

        let center = NotificationCenter.default
        center.addObserver(forName: NSWindow.didMoveNotification, object: panel, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.moved() }
        }
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
            center.addObserver(forName: name, object: panel, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refreshPresence() }
            }
        }
    }

    /// Sizes the panel for what it is showing and keeps its top-right corner on the anchor.
    private func layout(animated: Bool) {
        let screen = NSScreen.screens.first { $0.frame.contains(anchor) } ?? NSScreen.main
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        var size = NSSize(width: AppDelegate.orbSize, height: AppDelegate.orbSize)
        if !vm.collapsed {
            let tallest = min(600, visible.height * 0.7)
            // Settings and memory are long pages; the main page is as tall as what it has to show.
            let wanted = vm.showSettings || vm.showMemory ? 560 : AppDelegate.chromeHeight + vm.contentHeight
            size = NSSize(width: AppDelegate.panelWidth, height: min(tallest, max(150, wanted)))
        }
        var origin = NSPoint(x: anchor.x - size.width, y: anchor.y - size.height)
        origin.x = min(max(origin.x, visible.minX + 6), visible.maxX - size.width - 6)
        origin.y = min(max(origin.y, visible.minY + 6), visible.maxY - size.height - 6)
        let frame = NSRect(origin: origin, size: size)
        guard frame != panel.frame else { return }
        layingOut = true
        panel.setFrame(frame, display: true, animate: animated && panel.isVisible)
        panel.invalidateShadow()
        layingOut = false
    }

    /// The user dragged the panel or the orb: that is where it lives now.
    private func moved() {
        guard !layingOut else { return }
        anchor = NSPoint(x: panel.frame.maxX, y: panel.frame.maxY)
        defaults.set(Double(anchor.x), forKey: "anchor.x")
        defaults.set(Double(anchor.y), forKey: "anchor.y")
    }

    /// Stays out of the way when it is not being used. The orb goes see-through once the
    /// pointer has left it. An open panel stays fully readable, because that is when its
    /// replies are being read from the chat window, but closes itself after a while unused.
    private func refreshPresence() {
        fade?.cancel()
        setAlpha(1)
        let engaged = vm.hovering || panel.isKeyWindow || vm.showSettings || vm.showMemory
        guard !engaged, Settings.shared.fadeWhenIdle else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            if self.vm.collapsed {
                self.setAlpha(0.7)
            } else if self.vm.working {
                self.refreshPresence() // still producing something: check again later
            } else {
                self.vm.collapsed = true
            }
        }
        fade = work
        DispatchQueue.main.asyncAfter(deadline: .now() + (vm.collapsed ? 0.6 : 90), execute: work)
    }

    private func setAlpha(_ alpha: CGFloat) {
        guard abs(panel.alphaValue - alpha) > 0.01 else { return }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.18
            panel.animator().alphaValue = alpha
        }
    }

    // MARK: Actions

    /// ⌃⌥E: open the panel ready to type in, or put it away.
    @objc func toggle() {
        if !panel.isVisible || vm.collapsed {
            vm.collapsed = false
            panel.makeKeyAndOrderFront(nil)
            if !vm.showSettings && !vm.showMemory { vm.focusToken += 1 }
        } else {
            vm.collapsed = true
        }
    }

    /// Reads the chat window the user is in. The panel opens without taking the keyboard,
    /// so they can keep typing in the chat.
    @objc func readScreen() {
        vm.showSettings = false
        vm.showMemory = false
        vm.collapsed = false
        panel.orderFrontRegardless()
        vm.readScreen()
    }

    @objc func openSettings() {
        vm.showMemory = false
        vm.showSettings = true
        vm.collapsed = false
        panel.makeKeyAndOrderFront(nil)
    }

    /// Takes even the orb off screen. Either shortcut brings it back.
    @objc func hideCompletely() {
        vm.collapsed = true
        panel.orderOut(nil)
    }
}

// MARK: - Entry point

/// `ChatPal --cli read "their message"`, `--cli next "their message" "my reply"` or
/// `--cli reply "my draft" ["their message"]` runs one request in the terminal with the
/// saved settings and prints the parsed result — a way to check the AI service setup.
func runCLI(_ args: [String]) {
    let live = args.first == "screen"
    guard live || (args.count >= 2 && ["read", "next", "reply", "image"].contains(args[0])) else {
        print("usage: ChatPal --cli read|next|reply \"text\" [second text]  |  --cli image <file>  |  --cli screen [app name]  |  --cli login")
        exit(2)
    }
    let settings = Settings.shared
    let config: LLMConfig
    switch settings.currentConfig() {
    case .success(let c): config = c
    case .failure(let e): print("配置不完整：\(e.message)"); exit(1)
    }
    let second = args.count > 2 ? args[2] : nil
    let system: String
    let user: String
    var image: LLMImage?
    // Screen reads see and update the same memory the app uses.
    let (style, known) = MainActor.assumeIsolated {
        (settings.learnStyle ? Memory.shared.styleBlock : nil, settings.rememberContacts ? Memory.shared.knownContactsBlock : nil)
    }
    let screenContext = Prompts.context(thread: [], persona: settings.persona, register: "auto", style: style, knownContacts: known)
    switch args[0] {
    case "screen":
        // A live capture, taken inside the task below; same prompt as the image mode.
        system = Prompts.screen
        user = screenContext
    case "image":
        // Runs the screen-reading prompt on a saved screenshot instead of a live capture.
        guard let data = FileManager.default.contents(atPath: args[1]) else { print("读不到图片：\(args[1])"); exit(1) }
        let ext = (args[1] as NSString).pathExtension.lowercased()
        let type = ["png": "image/png", "webp": "image/webp", "gif": "image/gif"][ext] ?? "image/jpeg"
        image = LLMImage(data: data, mediaType: type)
        system = Prompts.screen
        user = screenContext
    case "read":
        system = Prompts.insight
        user = Prompts.context(thread: [Turn(mine: false, text: args[1])], persona: settings.persona, register: "auto", style: style)
    case "next":
        system = Prompts.lookahead
        let thread = [Turn(mine: false, text: args[1]), Turn(mine: true, text: second ?? "")]
        user = Prompts.context(thread: thread, persona: settings.persona, register: "auto", style: style)
    default:
        system = Prompts.compose
        let thread = second.map { [Turn(mine: false, text: $0)] } ?? []
        user = Prompts.context(thread: thread, persona: settings.persona, register: "auto", draft: args[1], style: style)
    }
    Task {
        var raw = ""
        do {
            if live {
                let shot = try await ScreenReader.captureChatWindow(appName: args.count > 1 ? args[1] : nil)
                print("截到的窗口：\(shot.label)（\(Int(shot.pixelSize.width))×\(Int(shot.pixelSize.height)) 像素，\(shot.image.data.count / 1024) KB）")
                image = shot.image
            }
            let started = Date()
            var first: TimeInterval?
            for try await chunk in LLM.stream(system: system, user: user, image: image, config: config) {
                if first == nil { first = Date().timeIntervalSince(started) }
                raw += chunk
            }
            print(String(format: "（首字 %.1f 秒，全部 %.1f 秒）", first ?? 0, Date().timeIntervalSince(started)))
        } catch {
            print("出错：\(error.localizedDescription)")
            exit(1)
        }
        if system == Prompts.screen {
            let sections = parseSections(raw)
            let changes = await MainActor.run {
                Memory.shared.absorb(sections, rememberContacts: settings.rememberContacts, learnStyle: settings.learnStyle).changes
            }
            print("【这次读屏对记忆的改动】")
            for change in changes { print("  \(MemoryChangeList.describe(change))") }
            if changes.isEmpty { print("  （没有新增或修改；已有条目被再次确认的不单独列出）") }
            if let problem = await MainActor.run(body: { Memory.shared.problem }) { print("  ⚠️ \(problem)") }
        }
        for section in parseSections(raw) {
            print("【\(section.title)】")
            switch section.title {
            case "你可能想说", "你可以接着说":
                for s in section.suggestions { print("  [\(s.label)] \(s.text)\n    ↳ \(s.gloss)") }
            case "接下来可能聊到", "对方可能会回":
                for b in section.bullets { print("  \(b.left)  ‖  \(b.right)") }
            case "语境":
                print("  \(section.headTail.left)  ‖  \(section.headTail.right)")
            case "对话记录":
                for line in section.lines where !line.isEmpty { print("  \(line)") }
            default:
                print("  \(section.body)")
                if !section.gloss.isEmpty { print("    ↳ \(section.gloss)") }
            }
        }
        exit(0)
    }
    dispatchMain()
}

/// `ChatPal --cli login` prints whether the local program in use (Codex or Claude) is signed
/// in, the same check the settings page runs; it never sends a request.
func runLoginCLI() {
    guard case .success(let config) = Settings.shared.currentConfig(), let exe = config.executable,
          config.provider == .codex || config.provider == .local else {
        print("当前的 AI 服务不是本机 GPT 或本机 Claude，或者没找到程序")
        exit(2)
    }
    // `-login.wait <seconds>` keeps checking, as the settings page does after 「去登录」.
    let wait = UserDefaults.standard.double(forKey: "login.wait")
    Task {
        if wait > 0 {
            if await waitForLogin(provider: config.provider, exe: exe, limit: wait) { print("已登录"); exit(0) }
            print("等了 \(Int(wait)) 秒还没登录"); exit(1)
        }
        let state = config.provider == .codex ? await LocalCodex.loggedIn(exe) : await LocalClaude.loggedIn(exe)
        switch state {
        case true?: print("已登录"); exit(0)
        case false?: print("还没登录"); exit(1)
        case nil: print("没查到登录状态，程序没有回应"); exit(1)
        }
    }
    dispatchMain()
}

/// `ChatPal --cli memory` prints what is remembered; `--cli consolidate <name>` and
/// `--cli stylecard` run the two background maintenance steps now instead of when they fall due.
func runMemoryCLI(_ args: [String]) {
    Task { @MainActor in
        let memory = Memory.shared
        let settings = Settings.shared
        func ask(_ system: String, _ user: String) async -> String? {
            guard case .success(let config) = settings.currentConfig() else { print("配置不完整"); return nil }
            var text = ""
            do {
                for try await chunk in LLM.stream(system: system, user: user, config: config) { text += chunk }
            } catch {
                print("出错：\(error.localizedDescription)")
                return nil
            }
            return text
        }
        if args.first == "consolidate", args.count > 1 {
            guard let notes = memory.consolidationInput(for: args[1], force: true) else { print("没有可整理的条目"); exit(1) }
            guard let tidy = await ask(Prompts.consolidate, notes) else { exit(1) }
            print("模型给出的整理结果：\n\(tidy)\n")
            print(memory.applyConsolidation(tidy, to: args[1]) ? "已应用。" : "结果读不出来，记忆未改动。")
        }
        // The Feishu document as it would be written, for checking before anything is sent.
        if args.first == "feishu-xml" { print(MemoryDocument.full(memory)); exit(0) }
        if args.first == "feishu-body" { print(MemoryDocument.body(memory)); exit(0) }
        if args.first == "feishu-mermaid" { print(MemoryDocument.mermaid(memory)); exit(0) }
        if args.first == "feishu-sync" {
            let ok = await FeishuSync.shared.syncNow()
            print(FeishuSync.shared.linked ? (ok ? "同步成功：" : "同步没成功：") + FeishuSync.shared.status : "还没有关联飞书文档")
            exit(ok ? 0 : 1)
        }
        if args.first == "stylecard" {
            guard let samples = memory.styleCardInput(force: true) else { print("样本不足 4 句"); exit(1) }
            guard let card = await ask(Prompts.styleCard, samples) else { exit(1) }
            memory.setStyleCard(card)
        }
        if let problem = memory.problem { print(problem) }
        for contact in memory.contacts {
            print("【\(contact.name)】读过 \(contact.reads) 次，选择记录 \(contact.picks)")
            for item in contact.items {
                let state = item.status == .active ? (item.pinned ? "置顶" : "有效") : (item.status == .resolved ? "已完成" : "已淡出")
                print(String(format: "  %@ %@·%@ [%@ · 确认 %d 次 · 记得 %d%%] %@%@", item.id, Memory.system(for: item.kind), item.kind, state, item.hits,
                             Int(memory.strength(item) * 100), item.text, item.links.map { "  →\($0.joined(separator: ","))" } ?? ""))
            }
            print("  —— 发给模型的内容 ——")
            print((memory.promptNotes(for: contact.name) ?? "（无）").split(separator: "\n").map { "  " + $0 }.joined(separator: "\n"))
            if !contact.log.isEmpty {
                print("  —— 变化记录 ——")
                for change in contact.log.suffix(8) { print("  \(MemoryChangeList.describe(change))") }
            }
        }
        print("【我的风格】\(memory.style.samples.count) 句样本：\(memory.style.samples.suffix(6))")
        print(memory.style.card.isEmpty ? "  （还没有风格卡）" : memory.style.card.split(separator: "\n").map { "  " + $0 }.joined(separator: "\n"))
        exit(0)
    }
    dispatchMain()
}

// A helper program that exits early must not take the app down when we write to its input.
signal(SIGPIPE, SIG_IGN)

if let i = CommandLine.arguments.firstIndex(of: "--cli"), CommandLine.arguments.count > i + 1,
   ["memory", "consolidate", "stylecard", "feishu-xml", "feishu-body", "feishu-mermaid", "feishu-sync"].contains(CommandLine.arguments[i + 1]) {
    runMemoryCLI(Array(CommandLine.arguments[(i + 1)...].prefix { !$0.hasPrefix("-") }))
}
if let i = CommandLine.arguments.firstIndex(of: "--cli"), CommandLine.arguments.count > i + 1,
   CommandLine.arguments[i + 1] == "login" {
    runLoginCLI()
}
if let i = CommandLine.arguments.firstIndex(of: "--cli") {
    runCLI(Array(CommandLine.arguments[(i + 1)...].prefix { !$0.hasPrefix("-") }))
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate() // stays alive for as long as run() does
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    app.run()
}
