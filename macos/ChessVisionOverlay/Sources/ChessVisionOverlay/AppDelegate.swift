import AppKit
import Carbon.HIToolbox

/// Menu-bar app: captures the screen 10x a second, sends it to the local board API and draws
/// pins, attacked pieces, forks and mates over the board it finds.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    static let interval: TimeInterval = 0.06   // ~16 updates a second for snappier move detection
    static let regionMargin: CGFloat = 0.05

    private var statusItem: NSStatusItem!
    private var overlayWindow: NSWindow?
    private var overlayView: OverlayView?
    private let capturer = ScreenCapturer()
    private let server = ServerProcess()
    private var config: AppConfig?
    private var api: BoardAPI!

    private var enabled = true
    private var flipMode = "auto"          // board orientation: "auto", "white" or "black" (colour at the bottom)
    private var turnMode = "auto"          // "auto", "white" or "black"
    private enum OpeningMode: Equatable { case off, automatic, manual(String) }

    private var options = OverlayOptions()
    private var openingMode: OpeningMode = .automatic
    private let openingItem = NSMenuItem(title: "Opening guide", action: nil, keyEquivalent: "")
    private let engineStrengthItem = NSMenuItem(title: "Engine move strength", action: nil, keyEquivalent: "")
    private let copyLineItem = NSMenuItem(title: "Copy practice line", action: #selector(copyLine), keyEquivalent: "")
    private var lastAnalysis: Analysis?
    private var infoItems: [NSMenuItem] = []
    private var region: CGRect?            // last board area (display points), nil = search whole screen
    private var candidateFEN: String?
    private var shownFEN: String?
    private var lastReadyEngine: Analysis.Engine?  // shown (dimmed) while Stockfish works on a new position
    private var status = "Starting…"
    private var anchor = BoardAnchor()
    private var lastConfirmed = Date.distantPast
    private var permissionMissing = false
    private var retryAfter = Date.distantPast

    // hover tracker
    private var hoverTimer: Timer?
    private var hoverKey: String?          // "<fen> <square>" currently shown or being fetched
    private var dragSquare: String?        // piece square where the mouse button went down
    private var hoverTask: Task<Void, Never>?
    private var loop: Task<Void, Never>?
    private var hotKeyRefs: [EventHotKeyRef] = []
    private var hotKeyHandler: EventHandlerRef?

    private let statusMenuItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let fenMenuItem = NSMenuItem(title: "", action: #selector(copyFEN), keyEquivalent: "c")

    func applicationDidFinishLaunching(_ notification: Notification) {
        config = AppConfig.load()
        api = BoardAPI(port: config?.port ?? 8765)
        let savedOpening = UserDefaults.standard.string(forKey: "openingGuide")
        if savedOpening == "off" {
            openingMode = .off
        } else if let savedOpening, let opening = Opening.book.first(where: { $0.name == savedOpening }) {
            openingMode = .manual(opening.name)
            options.opening = opening
            options.openingLabel = opening.name
        } else {
            openingMode = .automatic
        }
        if let savedElo = UserDefaults.standard.object(forKey: "bestMoveElo") as? Int {
            options.bestMoveElo = savedElo > 0 ? savedElo : nil
        }
        options.showBrilliant = UserDefaults.standard.object(forKey: "showBrilliant") as? Bool ?? true
        options.showMoveReview = UserDefaults.standard.object(forKey: "showMoveReview") as? Bool ?? true
        options.showGambits = UserDefaults.standard.object(forKey: "showGambits") as? Bool ?? true
        setUpOverlay()
        setUpMenu()
        registerHotKeys()
        loop = Task { await run() }
        hoverTimer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateHover() }
        }
    }

    // MARK: - Hover tracker

    /// Follows the mouse (no permission needed for its position). Over a piece, or while dragging
    /// one, shows how safe each square it can move to is.
    private func updateHover() {
        guard enabled, options.showMoveSafety, let view = overlayView, let window = overlayWindow else {
            clearHover()
            return
        }
        let buttonDown = NSEvent.pressedMouseButtons & 1 != 0
        if !buttonDown { dragSquare = nil }
        // while a piece is being dragged its square looks empty on screen: keep showing its moves
        if buttonDown, dragSquare != nil, view.hover != nil { return }

        guard let state = view.state, let fen = state.analysis.fen else { clearHover(); return }
        let point = view.convert(window.convertPoint(fromScreen: NSEvent.mouseLocation), from: nil)
        let pieces = pieceMap(fen)
        var square = OverlayDrawing.square(at: point, in: state.boardRect, flip: state.flip)
        if let s = square, pieces[s] == nil { square = nil }
        if buttonDown, dragSquare == nil { dragSquare = square }
        guard let square else { clearHover(); return }

        let key = "\(fen) \(square)"
        if key == hoverKey {
            if var hover = view.hover, hover.boardRect != state.boardRect || hover.flip != state.flip {
                hover.boardRect = state.boardRect
                hover.flip = state.flip
                view.hover = hover
            }
            return
        }
        hoverKey = key
        hoverTask?.cancel()
        let board = state.boardRect, flip = state.flip
        hoverTask = Task { [weak self] in
            guard let self, let safety = try? await self.api.moves(fen: fen, square: square),
                  !Task.isCancelled, self.hoverKey == key else { return }
            self.overlayView?.hover = HoverState(fen: fen, boardRect: board, flip: flip, safety: safety)
        }
    }

    private func clearHover() {
        hoverKey = nil
        hoverTask?.cancel()
        if overlayView?.hover != nil { overlayView?.hover = nil }
    }

    func applicationWillTerminate(_ notification: Notification) {
        unregisterHotKeys()
        loop?.cancel()
        server.stop()
    }

    // MARK: - Setup

    private func setUpOverlay() {
        let mainID = CGMainDisplayID()
        let screen = NSScreen.screens.first {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == mainID
        } ?? NSScreen.main
        guard let screen else { return }
        let (window, view) = makeOverlayWindow(for: screen)
        view.options = options
        overlayWindow = window
        overlayView = view
    }

    private func setUpMenu() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.title = "♞"
        let menu = NSMenu()
        menu.delegate = self
        statusMenuItem.isEnabled = false
        menu.addItem(statusMenuItem)
        fenMenuItem.target = self
        menu.addItem(fenMenuItem)
        menu.addItem(.separator())
        menu.addItem(toggle("Overlay enabled", #selector(toggleEnabled), "e", modifiers: [.control, .option]))
        let flipItem = NSMenuItem(title: "Board orientation", action: nil, keyEquivalent: "")
        let flipMenu = NSMenu()
        for (title, mode) in [("Automatic (from where the pieces stand)", "auto"), ("White at bottom", "white"), ("Black at bottom", "black")] {
            let item = toggle(title, #selector(setFlipMode(_:)), "")
            item.representedObject = mode
            flipMenu.addItem(item)
        }
        flipItem.submenu = flipMenu
        menu.addItem(flipItem)
        let turnItem = NSMenuItem(title: "Side to move", action: nil, keyEquivalent: "")
        let turnMenu = NSMenu()
        for (title, mode) in [("Auto (from check, moves seen or last-move highlight)", "auto"), ("White", "white"), ("Black", "black")] {
            let item = toggle(title, #selector(setTurnMode(_:)), "")
            item.representedObject = mode
            turnMenu.addItem(item)
        }
        turnItem.submenu = turnMenu
        menu.addItem(turnItem)
        menu.addItem(.separator())
        setUpOpeningMenu()
        menu.addItem(openingItem)
        menu.addItem(toggle("Gambit alerts", #selector(toggleGambits), "g", modifiers: [.control, .option]))
        menu.addItem(toggle("Brilliant mode (!! sacrifices)", #selector(toggleBrilliant), "b", modifiers: [.control, .option]))
        menu.addItem(toggle("Move review (after move)", #selector(toggleMoveReview), "r", modifiers: [.control, .option]))
        menu.addItem(toggle("Show top engine move (Stockfish)", #selector(toggleBestMove), "s", modifiers: [.control, .option]))
        setUpEngineStrengthMenu()
        menu.addItem(engineStrengthItem)
        menu.addItem(toggle("Evaluation bar", #selector(toggleEvalBar), "v", modifiers: [.control, .option]))
        menu.addItem(toggle("Critical move warning", #selector(toggleCritical), ""))
        menu.addItem(toggle("Move safety on hover", #selector(toggleMoveSafety), ""))

        let tactics = NSMenu(title: "Tactics")
        menu.addItem(withTitle: tactics.title, action: nil, keyEquivalent: "").submenu = tactics
        tactics.addItem(toggle("Mate in one or two", #selector(toggleMates), ""))
        tactics.addItem(toggle("Mate threats", #selector(toggleThreats), ""))
        tactics.addItem(toggle("Forks", #selector(toggleForks), ""))
        tactics.addItem(toggle("Pins", #selector(togglePins), ""))
        tactics.addItem(.separator())
        tactics.addItem(toggle("Pieces in danger", #selector(toggleDanger), ""))
        tactics.addItem(toggle("Defended pieces under attack", #selector(toggleDefended), ""))
        tactics.addItem(toggle("Attacker arrows", #selector(toggleArrows), ""))

        let guide = NSMenu(title: "Color guide")
        menu.addItem(withTitle: guide.title, action: nil, keyEquivalent: "").submenu = guide
        guide.addItem(legend("➜  Opening guide", OverlayDrawing.openingColor))
        guide.addItem(legend("⚡  Gambit available", OverlayDrawing.gambitColor))
        guide.addItem(legend("‼  Brilliant sacrifice", OverlayDrawing.brilliant))
        guide.addItem(legend("➜  Top engine move", OverlayDrawing.best))
        guide.addItem(legend("➜  Forced mate", OverlayDrawing.mate))
        guide.addItem(legend("⇢  Opponent’s mate threat", OverlayDrawing.threat))
        guide.addItem(legend("➜  Fork · dashed for opponent", OverlayDrawing.fork))
        guide.addItem(legend("▢  Only one good move", OverlayDrawing.critical))
        guide.addItem(legend("■  Piece in danger", OverlayDrawing.threatened))
        guide.addItem(legend("■  Piece you can win", OverlayDrawing.canWin))
        guide.addItem(legend("■  Attacked but defended", OverlayDrawing.defended))
        guide.addItem(legend("◌  Pinned piece", OverlayDrawing.pin))
        guide.addItem(.separator())
        guide.addItem(legend("●  Safe move", OverlayDrawing.safe))
        guide.addItem(legend("●  Equal trade", OverlayDrawing.trade))
        guide.addItem(legend("●  Material loss", OverlayDrawing.blunder))
        menu.addItem(.separator())
        menu.addItem(toggle("Request or Retry Screen Recording…", #selector(retryRecording), ""))
        let settings = NSMenuItem(title: "Open Screen Recording Settings…", action: #selector(openSettings), keyEquivalent: "")
        settings.target = self
        menu.addItem(settings)
        menu.addItem(NSMenuItem(title: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        statusItem.menu = menu
    }

    private func setUpEngineStrengthMenu() {
        let menu = NSMenu(title: "Engine move strength")
        engineStrengthItem.submenu = menu
        for (title, elo) in [
            ("800 Elo (Beginner)", 800),
            ("1200 Elo (Casual)", 1200),
            ("1500 Elo (Club)", 1500),
            ("1800 Elo (Strong)", 1800),
            ("Full strength (Stockfish)", 0),
        ] {
            let item = toggle(title, #selector(selectEngineElo(_:)), "")
            item.representedObject = elo
            menu.addItem(item)
        }
    }

    private func setUpOpeningMenu() {
        let menu = NSMenu(title: "Opening guide")
        openingItem.submenu = menu
        let auto = toggle("Automatic (detect from position)", #selector(selectOpening(_:)), "")
        auto.representedObject = "auto"
        menu.addItem(auto)
        let off = toggle("Off", #selector(selectOpening(_:)), "")
        off.representedObject = "off"
        menu.addItem(off)
        copyLineItem.target = self
        menu.addItem(copyLineItem)
        if Opening.book.isEmpty {
            menu.addItem(NSMenuItem(title: "Opening book unavailable", action: nil, keyEquivalent: ""))
        }
        var group = ""
        for opening in Opening.book {
            if group != opening.group {
                group = opening.group
                menu.addItem(.separator())
                menu.addItem(.sectionHeader(title: group))
            }
            let item = toggle(opening.name, #selector(selectOpening(_:)), "")
            item.representedObject = opening.name
            item.toolTip = opening.lines.first?.notation
            menu.addItem(item)
        }
    }

    private func toggle(_ title: String, _ action: Selector, _ key: String,
                        modifiers: NSEvent.ModifierFlags? = nil) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        if let modifiers { item.keyEquivalentModifierMask = modifiers }
        item.target = self
        return item
    }

    // MARK: - Global hotkeys (Control + Option + key; works without Accessibility permission)

    private func registerHotKeys() {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        let callback: EventHandlerUPP = { _, event, userData in
            guard let event, let userData else { return OSStatus(eventNotHandledErr) }
            var hotKeyID = EventHotKeyID()
            let err = GetEventParameter(
                event,
                EventParamName(kEventParamDirectObject),
                EventParamType(typeEventHotKeyID),
                nil,
                MemoryLayout<EventHotKeyID>.size,
                nil,
                &hotKeyID
            )
            guard err == noErr else { return err }
            let app = Unmanaged<AppDelegate>.fromOpaque(userData).takeUnretainedValue()
            let id = hotKeyID.id
            MainActor.assumeIsolated { app.handleHotKey(id) }
            return noErr
        }
        InstallEventHandler(GetApplicationEventTarget(), callback, 1, &spec, selfPtr, &hotKeyHandler)

        let signature: OSType = 0x43564F4C // 'CVOL'
        let modifiers = UInt32(controlKey | optionKey)
        let bindings: [(UInt32, Int)] = [
            (1, kVK_ANSI_E),  // Control+Option+E: Overlay enabled
            (2, kVK_ANSI_S),  // Control+Option+S: Top engine move (Stockfish)
            (3, kVK_ANSI_V),  // Control+Option+V: Evaluation bar
            (4, kVK_ANSI_B),  // Control+Option+B: Brilliant mode
            (5, kVK_ANSI_R),  // Control+Option+R: Move review
            (6, kVK_ANSI_G),  // Control+Option+G: Gambit alerts
        ]
        for (id, keyCode) in bindings {
            var ref: EventHotKeyRef?
            let hotKeyID = EventHotKeyID(signature: signature, id: id)
            if RegisterEventHotKey(UInt32(keyCode), modifiers, hotKeyID, GetApplicationEventTarget(), 0, &ref) == noErr,
               let ref {
                hotKeyRefs.append(ref)
            }
        }
    }

    private func unregisterHotKeys() {
        for ref in hotKeyRefs { UnregisterEventHotKey(ref) }
        hotKeyRefs.removeAll()
        if let handler = hotKeyHandler {
            RemoveEventHandler(handler)
            hotKeyHandler = nil
        }
    }

    private func handleHotKey(_ id: UInt32) {
        switch id {
        case 1: toggleEnabled()
        case 2: toggleBestMove()
        case 3: toggleEvalBar()
        case 4: toggleBrilliant()
        case 5: toggleMoveReview()
        case 6: toggleGambits()
        default: break
        }
    }

    private func legend(_ title: String, _ color: NSColor) -> NSMenuItem {
        let item = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        let text = NSMutableAttributedString(string: title, attributes: [.font: NSFont.menuFont(ofSize: 12)])
        text.addAttribute(.foregroundColor, value: color, range: NSRange(location: 0, length: 1))
        item.attributedTitle = text
        item.isEnabled = false
        return item
    }

    func menuWillOpen(_ menu: NSMenu) {
        guard menu === statusItem.menu else { return }
        statusMenuItem.title = status
        switch openingMode {
        case .off: openingItem.title = "Opening guide"
        case .automatic:
            let label = options.openingLabel ?? options.opening?.name
            openingItem.title = label.map { "Opening guide · Auto (\($0))" } ?? "Opening guide · Auto"
        case let .manual(name): openingItem.title = "Opening guide · \(name)"
        }
        engineStrengthItem.title = options.bestMoveElo.map { "Engine move strength · \($0) Elo" } ?? "Engine move strength · Full"
        copyLineItem.isHidden = options.opening == nil
        copyLineItem.toolTip = options.opening?.line(for: shownFEN)?.notation
        fenMenuItem.title = shownFEN.map { "Copy FEN: \($0)" } ?? "Copy FEN (no position yet)"
        fenMenuItem.isEnabled = shownFEN != nil

        // what the current position holds: side to move, mates, threats
        infoItems.forEach { menu.removeItem($0) }
        infoItems = infoLines().map { line in
            let item = NSMenuItem(title: line, action: nil, keyEquivalent: "")
            item.isEnabled = false
            return item
        }
        let at = menu.index(of: fenMenuItem) + 1
        for (offset, item) in infoItems.enumerated() { menu.insertItem(item, at: at + offset) }

        for item in menu.items + (menu.items.compactMap(\.submenu).flatMap(\.items)) {
            switch item.action {
            case #selector(retryRecording): item.isHidden = !permissionMissing
            case #selector(selectOpening(_:)):
                let key = item.representedObject as? String
                switch openingMode {
                case .automatic: item.state = key == "auto" ? .on : .off
                case .off: item.state = key == "off" ? .on : .off
                case let .manual(name): item.state = key == name ? .on : .off
                }
            case #selector(toggleEnabled): item.state = enabled ? .on : .off
            case #selector(setFlipMode(_:)): item.state = (item.representedObject as? String) == flipMode ? .on : .off
            case #selector(setTurnMode(_:)): item.state = (item.representedObject as? String) == turnMode ? .on : .off
            case #selector(toggleMoveSafety): item.state = options.showMoveSafety ? .on : .off
            case #selector(toggleMates): item.state = options.showMates ? .on : .off
            case #selector(toggleThreats): item.state = options.showThreats ? .on : .off
            case #selector(toggleForks): item.state = options.showForks ? .on : .off
            case #selector(toggleEvalBar): item.state = options.showEvalBar ? .on : .off
            case #selector(toggleBrilliant): item.state = options.showBrilliant ? .on : .off
            case #selector(toggleGambits): item.state = options.showGambits ? .on : .off
            case #selector(toggleMoveReview): item.state = options.showMoveReview ? .on : .off
            case #selector(toggleBestMove):
                let inBookLine = options.opening != nil || options.openingHint?.move != nil
                item.title = inBookLine ? "Show top engine move outside the line" : "Show top engine move (Stockfish)"
                item.state = options.showBestMove ? .on : .off
            case #selector(selectEngineElo(_:)):
                item.state = (item.representedObject as? Int) == (options.bestMoveElo ?? 0) ? .on : .off
            case #selector(toggleCritical): item.state = options.showCritical ? .on : .off
            case #selector(togglePins): item.state = options.showPins ? .on : .off
            case #selector(toggleDanger): item.state = options.showDanger ? .on : .off
            case #selector(toggleDefended): item.state = options.showDefended ? .on : .off
            case #selector(toggleArrows): item.state = options.showAttackerArrows ? .on : .off
            default: break
            }
        }
    }

    private func infoLines() -> [String] {
        guard let a = lastAnalysis, a.found, shownFEN != nil else { return [] }
        var lines: [String] = []
        let blackAtBottom = a.flip ?? (flipMode == "black")
        lines.append("\(blackAtBottom ? "Black" : "White") at the bottom (\(a.flipSource ?? "set in menu"))")
        var guideTurn: String?
        if let hint = options.openingHint {
            lines.append([hint.name, hint.caption].compactMap { $0 }.joined(separator: " · "))
            if let g = hint.gambit {
                lines.append("Gambit available: \(g.name) (\(g.move.san))")
            }
            if hint.move != nil, let side = hint.side { guideTurn = side }
        } else if let opening = options.opening, let fen = shownFEN {
            let guide = opening.guide(fen: fen, turn: a.turn)
            lines.append("\(options.openingLabel ?? opening.name) · \(guide.caption)")
            if case let .next(_, ply) = guide { guideTurn = ply.isMultiple(of: 2) ? "White" : "Black" }
        } else if let label = options.openingLabel {
            lines.append("Opening: \(label)")
        }
        if let turn = a.turn {
            lines.append("\(turn.capitalized) to move (\(a.turnSource ?? ""))")
        } else if let guideTurn {
            lines.append("\(guideTurn) to move in the practice line")
        } else {
            lines.append("Side to move unknown until a move is played (or set it under Side to move)")
        }
        for m in a.mates ?? [] {
            lines.append("Mate in \(m.n) for \(m.side.capitalized): \(m.line.joined(separator: " "))")
        }
        if (a.mates ?? []).isEmpty {
            lines.append(a.matesComplete == false ? "No mate in 1 or 2 found (search cut short)" : "No mate in 1 or 2")
        }
        for t in a.threats ?? [] {
            lines.append("Threat: \(t.side.capitalized) mates in \(t.n) with \(t.line.joined(separator: " "))")
        }
        if let r = a.moveReview, r.state == "ready", let san = r.san, let label = r.label {
            let bestHint = r.best.map { " (best: \($0.san))" } ?? ""
            let reasonText = r.reason.map { " — \($0)" } ?? ""
            lines.append("Last move: \(san) \(r.symbol ?? "") \(label)\(reasonText)\(bestHint)")
        }
        if let e = a.engine {
            switch e.state {
            case "ready":
                let eloSuffix = e.elo.map { ", move ~\($0) Elo" } ?? ""
                lines.append("Stockfish: \(e.text) (depth \(e.depth ?? 0)\(eloSuffix))")
                if let b = e.brilliantMove {
                    lines.append("Brilliant (!!): \(b.san) (\(b.from)→\(b.to))")
                }
                if e.critical == true, let turn = a.turn {
                    lines.append(String(format: "Critical move for %@: only one move holds, the next best gives away about %.1f",
                                        turn.capitalized, e.loss ?? 0))
                }
            case "not installed": lines.append("Stockfish not installed (brew install stockfish)")
            case "needs side to move": lines.append("Stockfish: waiting for the side to move")
            default: lines.append("Stockfish: \(e.state)")
            }
        }
        for f in a.forks ?? [] {
            lines.append("Fork for \(f.side.capitalized): \(f.san) hits \(f.targets.joined(separator: ", ")), wins about \(f.gain)")
        }
        for f in a.forkThreats ?? [] {
            lines.append("Fork threat: \(f.side.capitalized) could play \(f.san) (hits \(f.targets.joined(separator: ", ")))")
        }
        return lines
    }

    // MARK: - Menu actions

    @objc private func toggleEnabled() {
        enabled.toggle()
        if !enabled { clearOverlay() }
    }

    @objc private func setFlipMode(_ sender: NSMenuItem) {
        flipMode = (sender.representedObject as? String) ?? "auto"
        clearOverlay()
    }

    @objc private func setTurnMode(_ sender: NSMenuItem) {
        turnMode = (sender.representedObject as? String) ?? "auto"
        clearOverlay()
    }

    @objc private func selectOpening(_ sender: NSMenuItem) {
        let choice = (sender.representedObject as? String) ?? "off"
        switch choice {
        case "auto":
            openingMode = .automatic
            UserDefaults.standard.set("auto", forKey: "openingGuide")
            options.opening = nil
            if let fen = shownFEN {
                let resolved = Opening.autoHint(fen: fen, turn: lastAnalysis?.turn, currentLabel: options.openingLabel)
                options.openingHint = resolved.hint
                options.openingLabel = resolved.label
            }
        case "off":
            openingMode = .off
            UserDefaults.standard.set("off", forKey: "openingGuide")
            options.opening = nil
            options.openingHint = nil
            options.openingLabel = nil
        default:
            openingMode = .manual(choice)
            UserDefaults.standard.set(choice, forKey: "openingGuide")
            options.opening = Opening.book.first { $0.name == choice }
            options.openingHint = nil
            options.openingLabel = options.opening?.name
        }
        overlayView?.options = options
    }

    @objc private func copyLine() {
        guard let line = options.opening?.line(for: shownFEN) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(line.notation, forType: .string)
    }

    @objc private func toggleMoveSafety() { options.showMoveSafety.toggle(); overlayView?.options = options }
    @objc private func toggleMates() { options.showMates.toggle(); overlayView?.options = options }
    @objc private func toggleThreats() { options.showThreats.toggle(); overlayView?.options = options }
    @objc private func toggleForks() { options.showForks.toggle(); overlayView?.options = options }
    @objc private func toggleEvalBar() { options.showEvalBar.toggle(); overlayView?.options = options }
    @objc private func toggleBrilliant() {
        options.showBrilliant.toggle()
        UserDefaults.standard.set(options.showBrilliant, forKey: "showBrilliant")
        overlayView?.options = options
    }
    @objc private func toggleGambits() {
        options.showGambits.toggle()
        UserDefaults.standard.set(options.showGambits, forKey: "showGambits")
        overlayView?.options = options
    }
    @objc private func toggleMoveReview() {
        options.showMoveReview.toggle()
        UserDefaults.standard.set(options.showMoveReview, forKey: "showMoveReview")
        overlayView?.options = options
    }
    @objc private func toggleBestMove() { options.showBestMove.toggle(); overlayView?.options = options }
    @objc private func selectEngineElo(_ sender: NSMenuItem) {
        let value = (sender.representedObject as? Int) ?? 0
        options.bestMoveElo = value > 0 ? value : nil
        UserDefaults.standard.set(value, forKey: "bestMoveElo")
        overlayView?.options = options
    }
    @objc private func toggleCritical() { options.showCritical.toggle(); overlayView?.options = options }
    @objc private func togglePins() { options.showPins.toggle(); overlayView?.options = options }
    @objc private func toggleDanger() { options.showDanger.toggle(); overlayView?.options = options }
    @objc private func toggleDefended() { options.showDefended.toggle(); overlayView?.options = options }
    @objc private func toggleArrows() { options.showAttackerArrows.toggle(); overlayView?.options = options }

    @objc private func copyFEN() {
        guard let fen = shownFEN else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString("\(fen) w - - 0 1", forType: .string)
    }

    // A user action is the only place that may request access or resume a failed capture.
    @objc private func retryRecording() {
        guard permissionMissing else { return }
        guard CGPreflightScreenCaptureAccess() || CGRequestScreenCaptureAccess() else {
            status = "Screen recording paused. Allow access in Settings, then retry."
            return
        }
        setPermissionMissing(false)
        retryAfter = .distantPast
    }

    @objc private func openSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: - Loop

    private func run() async {
        await ensureServer()
        while !Task.isCancelled {
            let start = Date()
            await tick()
            let wait = max(0, Self.interval - Date().timeIntervalSince(start))
            try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
        }
    }

    private func ensureServer() async {
        if await api.isHealthy() { return }
        guard let config else {
            status = "Board API not running on port \(api.baseURL.port ?? 0) (no config in app bundle)"
            return
        }
        if !server.isRunning {
            do {
                try server.start(config)
            } catch {
                status = "Could not start board API: \(error.localizedDescription)"
                return
            }
        }
        status = "Starting board API…"
        for _ in 0..<120 {  // model loading takes a few seconds
            if await api.isHealthy() { status = "Board API ready"; return }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        status = "Board API did not start, see \(server.logURL.path)"
    }

    private func tick() async {
        guard enabled, !permissionMissing, Date() >= retryAfter else { return }
        // Never call ScreenCaptureKit without permission: every attempt makes macOS show its
        // "would like to record this computer's screen" dialog again. The preflight check is silent.
        guard CGPreflightScreenCaptureAccess() else {
            setPermissionMissing(true)
            return
        }
        var capturing = true
        do {
            var (image, rect) = try await capturer.capture(region: region)
            capturing = false
            var analysis = try await analyze(image, region: region != nil)
            if !analysis.found && region != nil {
                // the board left its old spot: search the whole screen again
                region = nil
                capturing = true
                (image, rect) = try await capturer.capture(region: nil)
                capturing = false
                analysis = try await analyze(image, region: false)
            }
            guard enabled else { return }
            guard analysis.found, let bbox = analysis.bbox, bbox.count == 4, let fen = analysis.fen else {
                region = nil
                candidateFEN = nil
                if Date().timeIntervalSince(lastConfirmed) < 0.25 { return }
                status = "Looking for a board"
                clearOverlay()
                return
            }
            let sx = rect.width / CGFloat(image.width), sy = rect.height / CGFloat(image.height)
            let measured = CGRect(x: rect.minX + bbox[0] * sx, y: rect.minY + bbox[1] * sy,
                                  width: (bbox[2] - bbox[0]) * sx, height: (bbox[3] - bbox[1]) * sy)
            let board = anchor.update(measured)
            let margin = max(8, board.width * Self.regionMargin)
            region = board.insetBy(dx: -margin, dy: -margin).intersection(capturer.displayBounds)
            status = "Tracking board · \(Int(board.width)) × \(Int(board.height)) pt"

            // Keep the last confirmed board through a single recognition glitch.
            if fen == shownFEN || fen == candidateFEN {
                candidateFEN = nil
                lastConfirmed = Date()
                shownFEN = fen
                lastAnalysis = analysis
                if openingMode == .automatic {
                    let resolved = Opening.autoHint(fen: fen, turn: analysis.turn, currentLabel: options.openingLabel)
                    if resolved.hint != options.openingHint || resolved.label != options.openingLabel {
                        options.opening = nil
                        options.openingHint = resolved.hint
                        options.openingLabel = resolved.label
                        overlayView?.options = options
                    }
                }
                var engine = analysis.engine, stale = false
                if engine?.state == "ready" {
                    lastReadyEngine = engine
                } else if engine?.state == "thinking", let last = lastReadyEngine {
                    engine = last  // keep the previous evaluation (dimmed) until the new one is in
                    stale = true
                }
                overlayView?.state = OverlayState(boardRect: board, flip: analysis.flip ?? (flipMode == "black"), analysis: analysis,
                                                  engine: engine, engineStale: stale, canvasWidth: overlayView?.bounds.width ?? 0,
                                                  canvasHeight: overlayView?.bounds.height ?? 0)
            } else {
                candidateFEN = fen
                if Date().timeIntervalSince(lastConfirmed) >= 0.25 || overlayView?.state?.boardRect != board {
                    overlayView?.state = nil
                }
            }
        } catch {
            region = nil
            capturer.reset()
            clearOverlay()
            // ScreenCaptureKit can reject capture even when preflight succeeded.
            // Stop before any retry, including for errors bridged from another domain.
            if capturing {
                setPermissionMissing(true)
                status = "Capture paused. Check Screen Recording settings, then retry. \(error.localizedDescription)"
                return
            }
            retryAfter = Date().addingTimeInterval(2)
            if error is URLError {
                status = "Board API not reachable, restarting it…"
                await ensureServer()
            } else {
                status = "Board analysis failed: \(error.localizedDescription)"
            }
        }
    }

    private func setPermissionMissing(_ missing: Bool) {
        guard missing != permissionMissing else { return }
        permissionMissing = missing
        statusItem.button?.title = missing ? "♞⚠︎" : "♞"
        if missing {
            clearOverlay()
            status = "Capture paused. Choose Request or Retry Screen Recording…"
        } else {
            status = "Screen Recording allowed"
        }
    }

    private func analyze(_ image: CGImage, region: Bool) async throws -> Analysis {
        let jpeg = await Task.detached(priority: .userInitiated) { jpegData(from: image, quality: 0.80) }.value
        guard let jpeg else { throw CaptureError.noDisplay }
        let flipParam = flipMode == "auto" ? "auto" : flipMode == "black" ? "1" : "0"
        return try await api.analyze(jpeg: jpeg, flip: flipParam, region: region, turn: turnMode, elo: options.bestMoveElo)
    }

    private func clearOverlay() {
        anchor = BoardAnchor()
        lastConfirmed = .distantPast
        overlayView?.state = nil
        if dragSquare == nil { clearHover() }  // keep a dragged piece's squares until it's dropped
        candidateFEN = nil
        shownFEN = nil
        lastAnalysis = nil
        lastReadyEngine = nil
        if openingMode == .automatic {
            options.opening = nil
            options.openingHint = nil
            options.openingLabel = nil
            overlayView?.options = options
        }
    }
}
