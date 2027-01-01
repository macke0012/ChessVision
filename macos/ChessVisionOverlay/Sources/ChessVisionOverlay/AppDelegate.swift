import AppKit
import Carbon.HIToolbox

/// Menu-bar app: captures the screen 10x a second, sends it to the local board API and draws
/// pins, attacked pieces, forks and mates over the board it finds.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, NSMenuItemValidation {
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

    private var options = OverlayOptions() { didSet { overlayView?.options = options } }
    private var announcer = Announcer()
    private static let persistedToggles: [WritableKeyPath<OverlayOptions, Bool>: String] = [
        \.showBrilliant: "showBrilliant", \.showMoveReview: "showMoveReview", \.showGambits: "showGambits",
    ]
    private var openingMode: OpeningMode = .automatic
    private let openingItem = NSMenuItem(title: "Opening guide", action: nil, keyEquivalent: "")
    private let engineStrengthItem = NSMenuItem(title: "Engine move strength", action: nil, keyEquivalent: "")
    private let copyLineItem = NSMenuItem(title: "Copy practice line", action: #selector(copyLine), keyEquivalent: "")
    private var lastAnalysis: Analysis?
    private var region: CGRect?            // last board area (display points), nil = search whole screen
    private var candidateFEN: String?
    private var shownFEN: String?
    private var lastReadyEngine: Analysis.Engine?  // shown (dimmed) while Stockfish works on a new position
    private var status = "Starting…" { didSet { updateButtonAccessibility() } }
    private var anchor = BoardAnchor()
    private var lastConfirmed = Date.distantPast
    private var permissionMissing = false
    private var retryAfter = Date.distantPast

    // hover tracker
    private var hoverKey: String?          // "<fen> <square>" currently shown or being fetched
    private var dragSquare: String?        // piece square where the mouse button went down
    private var hoverTask: Task<Void, Never>?
    private var gambitReport: (fen: String, report: GambitReport)?  // /gambits for the shown position
    private var gambitFetchFEN: String?    // position whose /gambits request is in flight
    private var loop: Task<Void, Never>?
    private var hotKeyRefs: [EventHotKeyRef] = []
    private var hotKeyHandler: EventHandlerRef?

    private let statusMenuItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let detailsMenu = NSMenu(title: "Position details")
    private let turnItem = NSMenuItem(title: "Side to move", action: #selector(cycleTurnMode), keyEquivalent: "t")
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
        for (key, name) in Self.persistedToggles {
            options[keyPath: key] = UserDefaults.standard.object(forKey: name) as? Bool ?? true
        }
        // A fresh install starts in Analyse; "custom" keeps the switches saved above.
        switch UserDefaults.standard.string(forKey: "overlayMode") {
        case nil: OverlayMode.analyse.apply(to: &options)
        case let saved?: OverlayMode(rawValue: saved)?.apply(to: &options)
        }
        setUpOverlay()
        setUpMenu()
        registerHotKeys()
        loop = Task { await run() }
    }

    // MARK: - Hover tracker

    /// Follows the mouse (no permission needed for its position). Over a piece, or while dragging
    /// one, shows how safe each square it can move to is. Over the square where a gambit is shown,
    /// the status strip rates that gambit instead.
    private func updateHover(at point: CGPoint?, buttonDown: Bool) {
        guard enabled, options.showMoveSafety || options.showGambits, let view = overlayView else {
            clearHover()
            return
        }
        if !buttonDown { dragSquare = nil }
        // while a piece is being dragged its square looks empty on screen: keep showing its moves
        if buttonDown, options.showMoveSafety, dragSquare != nil { return }

        guard let point, let state = view.state, let fen = state.analysis.fen else { clearHover(); return }
        var square = OverlayDrawing.square(at: point, in: state.boardRect, flip: state.flip)
        let gambitStatus: StatusLine? = {
            guard !buttonDown, options.showGambits, let g = options.openingHint?.gambit, square == g.move.to,
                  let cached = gambitReport, cached.fen == fen,
                  let rated = cached.report.gambit(from: g.move.from, to: g.move.to) else { return nil }
            return StatusLine.gambit(cached.report, rated)
        }()
        if view.gambitStatus != gambitStatus { view.gambitStatus = gambitStatus }
        if gambitStatus != nil || !options.showMoveSafety { clearMoveHover(); return }
        if let s = square, pieceMap(fen)[s] == nil { square = nil }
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
        view.hover = nil
        hoverTask = Task { [weak self] in
            guard let self, let safety = try? await self.api.moves(fen: fen, square: square),
                  !Task.isCancelled, self.hoverKey == key else { return }
            let current = self.overlayView?.state ?? state
            self.overlayView?.hover = HoverState(fen: fen, boardRect: current.boardRect, flip: current.flip, safety: safety)
        }
    }

    private func clearHover() {
        if overlayView?.gambitStatus != nil { overlayView?.gambitStatus = nil }
        clearMoveHover()
    }

    private func clearMoveHover() {
        hoverKey = nil
        hoverTask?.cancel()
        if overlayView?.hover != nil { overlayView?.hover = nil }
    }

    /// Rates the position's gambits once (the API is single-threaded, so a request holds up captures
    /// for its search time) and keeps the result for the hover message and the details list.
    private func fetchGambits(fen: String, turn: String?) {
        guard gambitReport?.fen != fen, gambitFetchFEN != fen else { return }
        gambitFetchFEN = fen
        Task { [weak self] in
            guard let self else { return }
            let report = try? await self.api.gambits(fen: fen, turn: turn)
            guard self.gambitFetchFEN == fen else { return }
            self.gambitFetchFEN = nil
            // a failure is cached too, so a missing engine isn't asked again every frame
            self.gambitReport = (fen, report ?? GambitReport(state: "request failed", gambits: nil, settings: nil))
            self.overlayView?.refreshHover()
        }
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
        view.onHover = { [weak self] point, down in self?.updateHover(at: point, buttonDown: down) }
        view.options = options
        overlayWindow = window
        overlayView = view
    }

    private func setUpMenu() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.title = "♞"
        statusItem.button?.setAccessibilityLabel("ChessVision overlay")
        updateButtonAccessibility()
        let menu = NSMenu()
        menu.delegate = self
        statusMenuItem.isEnabled = false
        menu.addItem(statusMenuItem)
        menu.addItem(withTitle: detailsMenu.title, action: nil, keyEquivalent: "").submenu = detailsMenu
        fenMenuItem.target = self
        menu.addItem(fenMenuItem)
        menu.addItem(.separator())

        for (index, mode) in OverlayMode.allCases.enumerated() {
            let item = toggle(mode.title, #selector(selectMode(_:)), "\(index + 1)", modifiers: [.control, .option])
            item.representedObject = mode.rawValue
            menu.addItem(item)
        }
        menu.addItem(.separator())
        turnItem.target = self
        turnItem.keyEquivalentModifierMask = [.control, .option]
        menu.addItem(turnItem)
        menu.addItem(orientationItem)

        let show = NSMenu(title: "Show")
        menu.addItem(withTitle: show.title, action: nil, keyEquivalent: "").submenu = show
        let sections: [(String, [(String, WritableKeyPath<OverlayOptions, Bool>, String)])] = [
            ("Suggestions", [("Opening book move", \.showOpeningMove, ""), ("Gambits", \.showGambits, "g"),
                             ("Engine move (Stockfish)", \.showBestMove, "s"), ("Brilliant sacrifices (!!)", \.showBrilliant, "b")]),
            ("Warnings", [("Pieces in danger", \.showDanger, ""), ("Attacker lines", \.showAttackerArrows, ""),
                          ("Defended pieces under attack", \.showDefended, ""), ("Mate in one or two", \.showMates, ""),
                          ("Mate threats", \.showThreats, ""), ("Forks", \.showForks, ""), ("Pins", \.showPins, ""),
                          ("Only-move warning", \.showCritical, "")]),
            ("Feedback", [("Move review", \.showMoveReview, "r"), ("Move safety on hover", \.showMoveSafety, ""),
                          ("Evaluation bar", \.showEvalBar, "v")]),
        ]
        for (header, toggles) in sections {
            if !show.items.isEmpty { show.addItem(.separator()) }
            show.addItem(.sectionHeader(title: header))
            for (title, key, hotKey) in toggles {
                let item = toggle(title, #selector(toggleOption(_:)), hotKey, modifiers: hotKey.isEmpty ? nil : [.control, .option])
                item.representedObject = key
                show.addItem(item)
            }
        }
        setUpEngineStrengthMenu()
        menu.addItem(engineStrengthItem)
        setUpOpeningMenu()
        menu.addItem(openingItem)

        let guide = NSMenu(title: "Legend")
        menu.addItem(withTitle: guide.title, action: nil, keyEquivalent: "").submenu = guide
        guide.addItem(legend("➜  Suggested move: solid arrow + BOOK / ENGINE / !! / M1", OverlayDrawing.suggestion))
        guide.addItem(legend("⚡  Gambit: dashed arrow + ⚡", OverlayDrawing.gambitColor))
        guide.addItem(legend("■  Danger to you: ring + CHECK / ! · dashed THREAT", OverlayDrawing.danger))
        guide.addItem(legend("■  Piece you can win: ring + “+N” · dashed FORK", OverlayDrawing.canWin))
        guide.addItem(legend("◌  Pin: dashed line + PIN", OverlayDrawing.pin))
        guide.addItem(.separator())
        guide.addItem(legend("✓  Hover: safe move", OverlayDrawing.safe))
        guide.addItem(legend("=  Hover: equal trade (also defended pieces)", OverlayDrawing.trade))
        guide.addItem(legend("✕  Hover: loses material", OverlayDrawing.blunder))
        guide.addItem(.separator())
        guide.addItem(legend("!! ! ★  Move review: good moves", OverlayDrawing.safe))
        guide.addItem(legend("?!  Move review: inaccuracy", OverlayDrawing.gambitColor))
        guide.addItem(legend("? ??  Move review: mistake, blunder", OverlayDrawing.danger))
        menu.addItem(.separator())
        menu.addItem(toggle("Overlay enabled", #selector(toggleEnabled), "e", modifiers: [.control, .option]))
        menu.addItem(toggle("Request or Retry Screen Recording…", #selector(retryRecording), ""))
        let settings = NSMenuItem(title: "Open Screen Recording Settings…", action: #selector(openSettings), keyEquivalent: "")
        settings.target = self
        menu.addItem(settings)
        menu.addItem(NSMenuItem(title: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        statusItem.menu = menu
    }

    private(set) lazy var orientationItem: NSMenuItem = {
        let flipItem = NSMenuItem(title: "Board orientation: Automatic", action: nil, keyEquivalent: "")
        let flipMenu = NSMenu()
        flipMenu.addItem(toggle("Cycle orientation", #selector(cycleFlipMode), "f", modifiers: [.control, .option]))
        flipMenu.addItem(.separator())
        for (title, mode) in [("Automatic (from where the pieces stand)", "auto"), ("White at bottom", "white"), ("Black at bottom", "black")] {
            let item = toggle(title, #selector(setFlipMode(_:)), "")
            item.state = mode == flipMode ? .on : .off
            item.representedObject = mode
            flipMenu.addItem(item)
        }
        flipItem.submenu = flipMenu
        return flipItem
    }()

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
            (7, kVK_ANSI_T),  // Control+Option+T: cycle side to move
            (8, kVK_ANSI_1),  // Control+Option+1/2/3: Openings, Analyse, Quiet
            (9, kVK_ANSI_2),
            (10, kVK_ANSI_3),
            (11, kVK_ANSI_F),  // Control+Option+F: cycle board orientation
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

    func handleHotKey(_ id: UInt32) {
        switch id {
        case 1: toggleEnabled()
        case 2: toggle(\.showBestMove, name: "Engine move")
        case 3: toggle(\.showEvalBar, name: "Evaluation bar")
        case 4: toggle(\.showBrilliant, name: "Brilliant sacrifices")
        case 5: toggle(\.showMoveReview, name: "Move review")
        case 6: toggle(\.showGambits, name: "Gambits")
        case 7: cycleTurnMode()
        case 11: cycleFlipMode()
        case 8, 9, 10: applyMode(OverlayMode.allCases[Int(id) - 8])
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
        let unavailable = shownFEN == nil ? "no position yet" : "set side to move with ⌃⌥T"
        fenMenuItem.title = lastAnalysis?.clipboardFEN.map { "Copy FEN: \($0)" } ?? "Copy FEN (\(unavailable))"
        let turnSource = turnMode == "auto" ? lastAnalysis?.turn.map { " (\($0.capitalized) \(lastAnalysis?.turnSource ?? ""))" } ?? " (unknown)" : ""
        turnItem.title = "Side to move: \(turnModeTitle(turnMode))\(turnSource)"

        // what the current position holds: side to move, mates, threats. Enabled (so readable);
        // choosing a line copies it.
        detailsMenu.removeAllItems()
        let lines = infoLines()
        for line in lines.isEmpty ? ["No board tracked"] : lines {
            let item = NSMenuItem(title: line, action: lines.isEmpty ? nil : #selector(copyInfoLine(_:)), keyEquivalent: "")
            item.target = self
            detailsMenu.addItem(item)
        }
        let mode = OverlayMode.matching(options)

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
            case #selector(selectMode(_:)): item.state = (item.representedObject as? String) == mode?.rawValue ? .on : .off
            case #selector(toggleOption(_:)):
                if let key = item.representedObject as? WritableKeyPath<OverlayOptions, Bool> {
                    item.state = options[keyPath: key] ? .on : .off
                }
            case #selector(selectEngineElo(_:)):
                item.state = (item.representedObject as? Int) == (options.bestMoveElo ?? 0) ? .on : .off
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
                if let cached = gambitReport, cached.fen == shownFEN {
                    lines += cached.report.gambits == nil
                        ? ["    Gambit rating unavailable (\(cached.report.state))"] : cached.report.detailLines()
                } else if gambitFetchFEN != nil {
                    lines.append("    Rating gambits with Stockfish…")
                }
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
            lines.append("Side to move unknown until a move is played (press ⌃⌥T to set it)")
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
                    lines.append(String(format: "Only move for %@: one move holds, the next best gives away about %.1f",
                                        turn.capitalized, e.loss ?? 0))
                }
            case "not installed": lines.append("Stockfish not installed (brew install stockfish)")
            case "needs side to move": lines.append("Stockfish paused: side to move unknown (press ⌃⌥T)")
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
        updateButtonAccessibility()
        announce(enabled ? "Overlay on" : "Overlay off")
    }

    @objc private func setFlipMode(_ sender: NSMenuItem) {
        if let mode = sender.representedObject as? String { applyFlipMode(mode) }
    }

    @objc private func cycleFlipMode() {
        applyFlipMode(nextTurnMode(flipMode))
    }

    private func applyFlipMode(_ mode: String) {
        flipMode = mode
        for item in orientationItem.submenu?.items ?? [] where item.representedObject != nil {
            item.state = item.representedObject as? String == mode ? .on : .off
        }
        let label = mode == "auto" ? "Automatic" : "\(mode.capitalized) at bottom"
        orientationItem.title = "Board orientation: \(label)"
        clearOverlay()
        announce(orientationItem.title)
    }

    @objc private func cycleTurnMode() {
        turnMode = nextTurnMode(turnMode)
        clearOverlay()
        announce("Side to move: \(turnModeTitle(turnMode))")
    }

    @objc private func selectMode(_ sender: NSMenuItem) {
        if let mode = (sender.representedObject as? String).flatMap(OverlayMode.init) { applyMode(mode) }
    }

    private func applyMode(_ mode: OverlayMode) {
        mode.apply(to: &options)
        if mode == .openings, openingMode == .off {
            openingMode = .automatic
            UserDefaults.standard.set("auto", forKey: "openingGuide")
        }
        saveOptions()
        announce("\(mode.title) mode")
    }

    /// Persists the switches that survive a relaunch, and which preset they are (or "custom").
    private func saveOptions() {
        for (key, name) in Self.persistedToggles { UserDefaults.standard.set(options[keyPath: key], forKey: name) }
        UserDefaults.standard.set(OverlayMode.matching(options)?.rawValue ?? "custom", forKey: "overlayMode")
    }

    @objc private func toggleOption(_ sender: NSMenuItem) {
        if let key = sender.representedObject as? WritableKeyPath<OverlayOptions, Bool> { toggle(key, name: nil) }
    }

    private func toggle(_ key: WritableKeyPath<OverlayOptions, Bool>, name: String?) {
        options[keyPath: key].toggle()
        saveOptions()
        if let name { announce("\(name) \(options[keyPath: key] ? "on" : "off")") }
    }

    @objc private func copyInfoLine(_ sender: NSMenuItem) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(sender.title, forType: .string)
    }

    // MARK: - Accessibility

    private func announce(_ text: String) {
        guard let element = statusItem?.button else { return }
        NSAccessibility.post(element: element, notification: .announcementRequested, userInfo: [
            .announcement: text, .priority: NSAccessibilityPriorityLevel.high.rawValue,
        ])
    }

    private func updateButtonAccessibility() {
        let value = !enabled ? "Off" : permissionMissing ? "Capture paused" : status
        statusItem?.button?.setAccessibilityValue(value)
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
    }

    @objc private func copyLine() {
        guard let line = options.opening?.line(for: shownFEN) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(line.notation, forType: .string)
    }

    @objc private func selectEngineElo(_ sender: NSMenuItem) {
        let value = (sender.representedObject as? Int) ?? 0
        options.bestMoveElo = value > 0 ? value : nil
        UserDefaults.standard.set(value, forKey: "bestMoveElo")
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        menuItem !== fenMenuItem || lastAnalysis?.clipboardFEN != nil
    }

    @objc private func copyFEN() {
        guard let fen = lastAnalysis?.clipboardFEN else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(fen, forType: .string)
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
                    }
                }
                if options.showGambits, let hint = options.openingHint, hint.gambit != nil {
                    fetchGambits(fen: fen, turn: analysis.turn ?? hint.side?.lowercased())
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
                // VoiceOver: threats, only-move warnings and reviews, once each and rate-limited
                if let state = overlayView?.state, let line = StatusLine.make(state, options: options), line.announce,
                   announcer.shouldAnnounce(line.spoken) {
                    announce(line.spoken)
                }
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
        if !enabled || permissionMissing { dragSquare = nil }
        if dragSquare == nil { clearHover() }  // keep a dragged piece's squares until it's dropped
        candidateFEN = nil
        shownFEN = nil
        lastAnalysis = nil
        lastReadyEngine = nil
        if openingMode == .automatic {
            options.opening = nil
            options.openingHint = nil
            options.openingLabel = nil
        }
    }
}
