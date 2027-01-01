import Cocoa
import SwiftUI
import ServiceManagement

/// A floating panel that never activates the helper or steals focus from the app you're using.
/// Compact mode: drag anywhere, double-click to expand. Full mode: drag by the top bar,
/// resize from the bottom-right corner, click lyrics to play; it takes the keyboard only
/// while you type in the search box.
final class LyricsPanel: NSPanel {
    static let dragBarHeight: CGFloat = 26
    static let gripSize: CGFloat = 22
    static let timingBarHeight: CGFloat = 34

    var fullMode = false
    /// Height of the button strip at the top in compact mode (clicks there go to buttons).
    var controlsHeight: CGFloat = 0
    var onScroll: (@MainActor () -> Void)?
    var onDoubleClick: (@MainActor () -> Void)?

    override var canBecomeKey: Bool { fullMode }
    override var canBecomeMain: Bool { false }

    override func sendEvent(_ event: NSEvent) {
        switch event.type {
        case .leftMouseDown:
            let p = event.locationInWindow
            if !fullMode && p.y >= frame.height - controlsHeight { break }   // timing buttons
            let inBar = p.y >= frame.height - Self.dragBarHeight
            if !fullMode || inBar {
                if event.clickCount == 2 { onDoubleClick?(); return }
                orderFrontRegardless()
                performDrag(with: event)
                return
            }
            if p.x >= frame.width - Self.gripSize && p.y <= Self.gripSize {
                resize(from: event)
                return
            }
        case .scrollWheel:
            onScroll?()
        default:
            break
        }
        super.sendEvent(event)
    }

    private func resize(from event: NSEvent) {
        let start = NSEvent.mouseLocation
        let f0 = frame
        while let e = nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
            let p = NSEvent.mouseLocation
            let w = max(340, f0.width + p.x - start.x)
            let h = max(260, f0.height + start.y - p.y)
            setFrame(NSRect(x: f0.minX, y: f0.maxY - h, width: w, height: h), display: true)
            if e.type == .leftMouseUp { break }
        }
    }
}

/// SwiftUI host that reacts to the first click even when the panel isn't key.
final class ClickHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let model = LyricsModel()
    let music = MusicBridge()
    let search = SearchModel()
    let actions = LyricsActions()
    var statusItem: NSStatusItem!
    var panel: LyricsPanel!
    var tickTimer: Timer?
    var pollTimer: Timer?

    private let defaults = UserDefaults.standard

    /// The user wants the window (menu: Show/Hide Lyrics Window).
    var wantWindow: Bool {
        get { defaults.object(forKey: "showWindow") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "showWindow") }
    }
    /// Hide automatically while nothing is playing.
    var autoHide: Bool {
        get { defaults.object(forKey: "autoHide") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "autoHide") }
    }
    var isPlaying = false
    /// .lrc files with an automatic sync running.
    var autoSyncing = Set<String>()
    /// The .lrc file shown for the current song, if any.
    var currentLRC: URL?
    var currentSongPath = ""
    var currentDuration = 0.0
    /// "Check Timing While I Listen" test in progress (audio kept in memory only).
    var listenTest: ListenCapture?
    var listenLRC: URL?
    var listenChecking = false
    /// The capture is for "Suggest Lyric Fixes" (whole song) rather than the timing check.
    var listenForSuggest = false
    var suggestBusy = false
    let suggestions = SuggestModel()
    var suggestWindow: NSWindow?
    let timingReview = TimingReviewModel()
    var timingWindow: NSWindow?
    let better = BetterModel()
    var betterWindow: NSWindow?
    let songMap = SongMapModel()
    var songMapWindow: NSWindow?
    let pairs = PairsModel()
    var pairsWindow: NSWindow?

    func updateVisibility() {
        let show = wantWindow && (!autoHide || isPlaying || model.fullMode)
        if show && !panel.isVisible { panel.orderFrontRegardless() }
        if !show && panel.isVisible { panel.orderOut(nil) }
    }

    func applicationDidFinishLaunching(_ note: Notification) {
        buildPanel()
        buildStatusItem()

        // Music announces play/pause/skip instantly; poll then, plus once a second.
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(musicChanged), name: NSNotification.Name("com.apple.Music.playerInfo"), object: nil)

        tickTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.model.tick() }
        }
        pollTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
        tickTimer?.tolerance = 0.03
        pollTimer?.tolerance = 0.2
        // Keep following the song while a menu is open (menus run the loop in another mode).
        for t in [tickTimer, pollTimer].compactMap({ $0 }) { RunLoop.main.add(t, forMode: .common) }
        poll()

        if wantWindow && !autoHide { panel.orderFrontRegardless() }
    }

    // MARK: Window

    func buildPanel() {
        panel = LyricsPanel(contentRect: NSRect(x: 0, y: 0, width: 620, height: 250),
                            styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.level = (defaults.object(forKey: "keepOnTop") as? Bool ?? true) ? .floating : .normal
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isMovableByWindowBackground = false
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true      // only the search box takes the keyboard
        panel.fullMode = model.fullMode
        panel.ignoresMouseEvents = defaults.bool(forKey: "clickThrough") && !model.fullMode
        panel.onScroll = { [weak self] in self?.model.lastUserScroll = Date() }
        model.pointerInside = { [weak self] in
            guard let p = self?.panel, p.isVisible else { return false }
            return p.frame.contains(NSEvent.mouseLocation)
        }
        panel.onDoubleClick = { [weak self] in self?.toggleFull() }

        search.loadSongs = { [weak self] in self?.music.searchSongs() }
        search.loadError = { [weak self] in self?.music.lastError }
        actions.jump = { [weak self] t in self?.jump(toLineAt: t) }
        actions.play = { [weak self] hit in self?.play(hit) }
        actions.toggleFull = { [weak self] in self?.toggleFull() }
        actions.nudge = { [weak self] step in self?.nudge(step) }
        actions.sync = { [weak self] t in self?.sync(lineAt: t) }
        actions.markWrong = { [weak self] t in self?.markWrong(fromLineAt: t) }
        actions.resetTiming = { [weak self] in
            guard let self else { return }
            if self.model.timingScope == "song" { self.songReset() } else { self.resetTiming() }
        }
        panel.controlsHeight = model.showTimingBar ? LyricsPanel.timingBarHeight : 0

        let host = ClickHostingView(rootView: LyricsView(model: model, search: search, actions: actions))
        host.wantsLayer = true
        host.layer?.backgroundColor = .clear
        panel.contentView = host
        restoreFrame()
    }

    /// Compact and full mode each remember their own size and place.
    func restoreFrame() {
        let name = model.fullMode ? "LyricsWindowFull" : "LyricsWindow"
        panel.setFrameAutosaveName("")
        if !panel.setFrameUsingName(name) {
            let screen = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
            let f = model.fullMode
                ? NSRect(x: screen.maxX - 500, y: screen.midY - 320, width: 460, height: 640)
                : NSRect(x: screen.midX - 310, y: screen.minY + 80, width: 620, height: 250)
            panel.setFrame(f, display: true)
        }
        panel.setFrameAutosaveName(name)
        fitCompactHeight()
    }

    /// The compact window grows by the button strip's height when it is shown (top edge stays).
    func fitCompactHeight() {
        guard !model.fullMode else { return }
        let h: CGFloat = 250 + (model.showTimingBar ? LyricsPanel.timingBarHeight : 0)
        var f = panel.frame
        f.origin.y += f.height - h
        f.size.height = h
        panel.setFrame(f, display: true)
    }

    // MARK: Synced by Hand → automatic sync

    /// Audio file beside an .lrc (same name, any audio extension).
    func audioFile(for lrc: URL) -> URL? {
        let base = lrc.deletingPathExtension()
        for ext in ["m4a", "mp3", "aac", "aif", "aiff", "wav", "m4p"] {
            let u = base.appendingPathExtension(ext)
            if FileManager.default.fileExists(atPath: u.path) { return u }
        }
        return nil
    }

    func songLabel(_ lrc: URL) -> String {
        var title = lrc.deletingPathExtension().lastPathComponent
        title = title.replacingOccurrences(of: #"^\d+(-\d+)? "#, with: "", options: .regularExpression)
        let artist = lrc.deletingLastPathComponent().deletingLastPathComponent().lastPathComponent
        return lrc.deletingLastPathComponent() == LyricsStore.folder ? title : "\(title) — \(artist)"
    }

    func syncedByHandItem() -> NSMenuItem {
        let sub = NSMenu()
        let records = LRCShifter.records()
        let hand = records.filter { $0.isHandSynced }
        let auto = records.filter { $0.isAuto && $0.hasHandBackup }
        if hand.isEmpty && auto.isEmpty {
            let none = NSMenuItem(title: "No songs synced by hand yet", action: nil, keyEquivalent: "")
            none.isEnabled = false
            sub.addItem(none)
        }
        if !hand.isEmpty {
            let h = NSMenuItem(title: "Reset and sync automatically:", action: nil, keyEquivalent: "")
            h.isEnabled = false
            sub.addItem(h)
        }
        for r in hand {
            let label = songLabel(r.lrc)
            let audio = audioFile(for: r.lrc)
            let item: NSMenuItem
            if autoSyncing.contains(r.lrc.path) {
                item = NSMenuItem(title: "\(label) (syncing…)", action: nil, keyEquivalent: "")
                item.isEnabled = false
            } else if audio == nil || audio!.pathExtension == "m4p" {
                item = NSMenuItem(title: "\(label) (copy-protected: needs Learn While Listening)", action: nil, keyEquivalent: "")
                item.isEnabled = false
            } else {
                item = NSMenuItem(title: "\(label)", action: #selector(autoSyncFromMenu(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = r.lrc
            }
            item.indentationLevel = 1
            sub.addItem(item)
        }
        if !auto.isEmpty {
            if !hand.isEmpty { sub.addItem(.separator()) }
            let h = NSMenuItem(title: "Restore my hand sync:", action: nil, keyEquivalent: "")
            h.isEnabled = false
            sub.addItem(h)
            for r in auto {
                let item = NSMenuItem(title: songLabel(r.lrc), action: #selector(restoreHandFromMenu(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = r.lrc
                item.indentationLevel = 1
                sub.addItem(item)
            }
        }
        let top = NSMenuItem(title: "Synced by Hand", action: nil, keyEquivalent: "")
        top.submenu = sub
        return top
    }

    @objc func autoSyncFromMenu(_ sender: NSMenuItem) {
        guard let lrc = sender.representedObject as? URL else { return }
        autoSync(lrc)
    }

    @objc func restoreHandFromMenu(_ sender: NSMenuItem) {
        guard let lrc = sender.representedObject as? URL else { return }
        do {
            try LRCShifter.restoreHand(lrc)
            search.invalidate()
            if currentLRC?.standardizedFileURL == lrc.standardizedFileURL { reloadKeepingPosition() }
        } catch { alert("Couldn't restore the hand sync", error.localizedDescription) }
    }

    /// Two-sample timing check (whisper.cpp) against the untouched original, then apply it.
    /// Runs in the background; the hand sync is kept for Restore.
    func autoSync(_ lrc: URL) {
        guard let audio = audioFile(for: lrc),
              let script = Bundle.main.url(forResource: "anchor", withExtension: "py") else { NSSound.beep(); return }
        let original = LRCShifter.originalFile(for: lrc) ?? lrc
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("anchor-\(UUID().uuidString).json")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        p.arguments = ["python3", script.path, audio.path, original.path]
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
        env["ANCHOR_OUT"] = out.path
        p.environment = env
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        p.qualityOfService = .utility
        let label = songLabel(lrc)
        autoSyncing.insert(lrc.path)
        p.terminationHandler = { proc in
            let status = proc.terminationStatus
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self.autoSyncing.remove(lrc.path)
                    defer { try? FileManager.default.removeItem(at: out) }
                    guard status == 0, let (m, detail) = AppDelegate.autoMapping(fromAnchorJSON: out) else {
                        self.alert("Couldn't sync “\(label)” automatically",
                                   "The lyrics couldn't be matched to the recording (too few clear lines heard). Your hand sync is unchanged.")
                        return
                    }
                    do {
                        try LRCShifter.applyAuto(lrc, m)
                        self.search.invalidate()
                        if self.currentLRC?.standardizedFileURL == lrc.standardizedFileURL { self.reloadKeepingPosition() }
                        self.alert("Synced “\(label)” automatically",
                                   detail + ". If it's off, use Sooner/Later, or ♫ → Synced by Hand → Restore my hand sync.")
                    } catch { self.alert("Couldn't save the automatic sync", error.localizedDescription) }
                }
            }
        }
        do { try p.run() } catch {
            autoSyncing.remove(lrc.path)
            alert("Couldn't start the automatic sync", "Needs python3, ffmpeg and whisper-cli (Homebrew). \(error.localizedDescription)")
        }
    }

    /// Mapping from anchor.py's result: offsets at the start (and end) of the song.
    nonisolated static func autoMapping(fromAnchorJSON url: URL) -> (LRCShifter.Mapping, String)? {
        guard let data = try? Data(contentsOf: url),
              let r = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let start = r["start"] as? [String: Any],
              let d0 = start["offset"] as? Double, let a0 = start["lrc_time"] as? Double else { return nil }
        var m = LRCShifter.Mapping()
        var detail = String(format: "Lyrics moved %+.1f s", d0)
        if let end = r["end"] as? [String: Any], let d1 = end["offset"] as? Double,
           let a1 = end["lrc_time"] as? Double, a1 - a0 > 30 {
            let scale = ((a1 + d1) - (a0 + d0)) / (a1 - a0)
            if (0.9...1.1).contains(scale) {
                m.scale = scale
                detail += String(format: ", stretched %.2f%%", (scale - 1) * 100)
            }
        }
        m.shift = m.scale * a0 - (a0 + d0)       // written(a0) = a0 + d0
        return (m, detail)
    }

    @objc func toggleTimingBar() {
        model.showTimingBar.toggle()
        panel.controlsHeight = model.showTimingBar ? LyricsPanel.timingBarHeight : 0
        fitCompactHeight()
    }

    func nudge(_ step: Double) {
        if model.timingScope == "song" { shiftSong(step) }
        else { model.userOffset = ((model.userOffset + step) * 10).rounded() / 10 }
    }

    @objc func toggleFull() {
        panel.saveFrame(usingName: model.fullMode ? "LyricsWindowFull" : "LyricsWindow")
        model.fullMode.toggle()
        defaults.set(model.fullMode, forKey: "fullMode")
        panel.fullMode = model.fullMode
        if model.fullMode {
            // Clicks are the point of this mode.
            panel.ignoresMouseEvents = false
            defaults.set(false, forKey: "clickThrough")
            wantWindow = true
            model.lastUserScroll = .distantPast
            model.followToken += 1
        } else {
            search.query = ""
            panel.makeFirstResponder(nil)
        }
        restoreFrame()
        updateVisibility()
        if model.fullMode { panel.orderFrontRegardless() }
    }

    // MARK: Click to play

    /// Jump the current song to a lyric line. `lineTime` is the time in the .lrc file.
    func jump(toLineAt lineTime: Double) {
        let target = max(0, lineTime - model.lrcOffset)
        guard music.jump(to: target) else {
            NSSound.beep()
            return
        }
        model.sync(position: target, playing: true)
        model.lastUserScroll = .distantPast
        isPlaying = true
    }

    /// Play a search result: the same song just jumps; another song starts at that line.
    func play(_ hit: SearchHit) {
        let start = hit.position ?? 0
        if hit.pid == model.trackID {
            if music.jump(to: start) { model.sync(position: start, playing: true) } else { NSSound.beep() }
            return
        }
        guard music.play(persistentID: hit.pid, at: start) else {
            alert("Couldn't play “\(hit.title)”", music.lastError ?? "Music didn't answer.")
            return
        }
        poll()
    }

    // MARK: Menu bar

    func buildStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = NSImage(systemSymbolName: "music.note.list", accessibilityDescription: "Lyrics Helper")
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let now = model.title.isEmpty ? model.status : "\(model.title) — \(model.artist)"
        let header = NSMenuItem(title: now, action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        if !model.source.isEmpty {
            let src = NSMenuItem(title: "Lyrics: \(model.source)", action: nil, keyEquivalent: "")
            src.isEnabled = false
            menu.addItem(src)
        }
        menu.addItem(.separator())

        add(menu, wantWindow ? "Hide Lyrics Window" : "Show Lyrics Window", #selector(toggleWindow), "l")
        add(menu, model.fullMode ? "Compact Lyrics" : "Full Lyrics & Search", #selector(toggleFull), "f")
        let top = add(menu, "Keep on Top", #selector(toggleOnTop))
        top.state = panel.level == .floating ? .on : .off
        let tb = add(menu, "Show Timing Buttons", #selector(toggleTimingBar), "t")
        tb.state = model.showTimingBar ? .on : .off
        let ah = add(menu, "Hide When Not Playing", #selector(toggleAutoHide))
        ah.state = autoHide ? .on : .off
        let ct = add(menu, "Click-Through (can't drag while on)", #selector(toggleClickThrough))
        ct.state = panel.ignoresMouseEvents ? .on : .off
        ct.isEnabled = !model.fullMode

        let sizeMenu = NSMenu()
        for (name, size) in [("Small", 16.0), ("Medium", 22.0), ("Large", 30.0), ("Huge", 42.0)] {
            let item = NSMenuItem(title: name, action: #selector(setSize(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = size
            item.state = model.fontSize == size ? .on : .off
            sizeMenu.addItem(item)
        }
        let sizeItem = NSMenuItem(title: "Text Size", action: nil, keyEquivalent: "")
        sizeItem.submenu = sizeMenu
        menu.addItem(sizeItem)

        let timing = NSMenu()
        let allHeader = NSMenuItem(title: "All Songs (speaker / headphone delay)", action: nil, keyEquivalent: "")
        allHeader.isEnabled = false
        timing.addItem(allHeader)
        for (label, step) in Self.timingSteps {
            add(timing, label, #selector(nudgeAll(_:))).representedObject = step
        }
        add(timing, String(format: "Reset (now %+.1f s)", model.userOffset), #selector(resetTiming))
        timing.addItem(.separator())
        let songShift = currentLRC.map { LRCShifter.currentShift(for: $0) } ?? 0
        var songTitle = "This Song — fix its lyrics file"
        if abs(songShift) > LRCShifter.suspiciousShift { songTitle += " (over ±5 s: maybe lyrics for another version?)" }
        let songHeader = NSMenuItem(title: songTitle, action: nil, keyEquivalent: "")
        songHeader.isEnabled = false
        timing.addItem(songHeader)
        for (label, step) in Self.timingSteps {
            let item = add(timing, label, #selector(nudgeSong(_:)))
            item.representedObject = step
            item.isEnabled = currentLRC != nil
        }
        let r = add(timing, String(format: "Reset This Song (now %+.1f s)", songShift), #selector(songReset))
        r.isEnabled = currentLRC != nil && songShift != 0
        let timingItem = NSMenuItem(title: "Timing", action: nil, keyEquivalent: "")
        timingItem.submenu = timing
        menu.addItem(timingItem)

        menu.addItem(syncedByHandItem())
        menu.addItem(listenTestItem())
        menu.addItem(suggestItem())
        menu.addItem(musicLyricsItem())
        menu.addItem(betterItem())
        menu.addItem(menuItem("Song Map…", #selector(showSongMap)))
        menu.addItem(menuItem("Mashup Finder…", #selector(showPairs)))
        menu.addItem(workerItem())

        menu.addItem(.separator())
        add(menu, "Reload Lyrics", #selector(reload), "r")
        add(menu, "Open Lyrics Folder…", #selector(openFolder))
        add(menu, "Export Songs Missing Lyrics…", #selector(exportMissing))
        menu.addItem(.separator())
        let login = add(menu, "Open at Login", #selector(toggleLogin))
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        add(menu, "Quit Lyrics Helper", #selector(quit), "q")
    }

    @discardableResult
    func add(_ menu: NSMenu, _ title: String, _ action: Selector, _ key: String = "") -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = self
        menu.addItem(item)
        return item
    }

    @objc func toggleWindow() {
        wantWindow.toggle()
        if wantWindow { panel.orderFrontRegardless() } else { panel.orderOut(nil) }
    }
    @objc func toggleOnTop() {
        panel.level = panel.level == .floating ? .normal : .floating
        defaults.set(panel.level == .floating, forKey: "keepOnTop")
    }
    @objc func toggleAutoHide() {
        autoHide.toggle()
        updateVisibility()
    }
    @objc func toggleClickThrough() {
        panel.ignoresMouseEvents.toggle()
        defaults.set(panel.ignoresMouseEvents, forKey: "clickThrough")
    }
    @objc func setSize(_ sender: NSMenuItem) {
        if let size = sender.representedObject as? Double { model.fontSize = size }
    }
    /// Forward = lyrics appear sooner (+), Backward = later (−).
    static let timingSteps: [(String, Double)] = [
        ("Forward 0.1 s (lyrics sooner)", 0.1),
        ("Forward 0.5 s", 0.5),
        ("Backward 0.5 s", -0.5),
        ("Backward 0.1 s (lyrics later)", -0.1),
    ]
    @objc func nudgeAll(_ sender: NSMenuItem) {
        guard let step = sender.representedObject as? Double else { return }
        model.userOffset = ((model.userOffset + step) * 10).rounded() / 10
    }
    @objc func nudgeSong(_ sender: NSMenuItem) {
        guard let step = sender.representedObject as? Double else { return }
        shiftSong(step)
    }
    @objc func resetTiming() { model.userOffset = 0 }
    @objc func songReset() {
        guard let url = currentLRC else { return }
        do { try LRCShifter.reset(url); search.invalidate(); reloadKeepingPosition() }
        catch { alert("Couldn't reset this song's lyrics", error.localizedDescription) }
    }

    func shiftSong(_ delta: Double) {
        guard let url = currentLRC.flatMap({ songSpecificURL($0) }) else { return }
        do {
            let total = try LRCShifter.adjust(url, by: delta)
            currentLRC = url
            search.invalidate()
            reloadKeepingPosition()
            if abs(total) > LRCShifter.suspiciousShift && abs(total - delta) <= LRCShifter.suspiciousShift {
                alert(String(format: "This song is now shifted %+.1f s", total),
                      "That's a lot. If the lyrics drift rather than being off by a constant amount, the .lrc file is probably for a different version of the song. Option-click sync (in the full view) can fix drift.")
            }
        } catch { alert("Couldn't adjust this song's lyrics", error.localizedDescription) }
    }

    /// Typical delay between hearing a line start and clicking.
    static let reactionTime = 0.2

    /// Option-click sync: the line written at `written` seconds is starting right now.
    /// One point sets the shift; a second point far enough away also fixes drift (stretch).
    func sync(lineAt written: Double) {
        guard currentLRC != nil else { NSSound.beep(); return }
        guard isPlaying else {
            model.syncMessage = "Play the song, then ⌥-click a line the moment the singer starts it"
            return
        }
        // Capture the moment before any dialog can appear.
        let heardAt = model.position + model.userOffset - Self.reactionTime
        guard let url = currentLRC.flatMap({ songSpecificURL($0) }) else { return }
        var m = LRCShifter.mapping(for: url)
        let original = m.original(ofWritten: written - model.lrcOffset)
        let point = LRCShifter.SyncPoint(original: original, target: heardAt)

        var points = m.points
        var replacedNearby = false
        if let i = points.firstIndex(where: { abs($0.original - original) < 30 }) {
            points[i] = point                       // re-sync of the same part of the song
            replacedNearby = points.count == 1 || m.points.count == 1
        } else if points.count < 2 {
            points.append(point)
        } else if let i = points.indices.min(by: { abs(points[$0].original - original) < abs(points[$1].original - original) }) {
            points[i] = point
        }
        points.sort { $0.original < $1.original }

        var message: String
        if points.count == 1 {
            m.scale = 1
            m.shift = original - heardAt
            message = String(format: "Synced from this line (%+.1f s). To fix drift, ⌥-click a line near the end as it starts.", m.shift)
            if replacedNearby {
                message = String(format: "This click replaced your earlier one (%+.1f s): in the lyrics file the two lines are less than 30 s apart, too close to fix drift. For a second point, ⌥-click a line much later in the song.", m.shift)
            }
        } else {
            let a = points[0], b = points[1]
            let scale = (b.target - a.target) / (b.original - a.original)
            // Live and other versions can really be 10–30% faster or slower than the lyrics were
            // timed for; beyond that it is a mis-click. Over 10%: ask rather than refuse.
            guard (0.7...1.4).contains(scale) else {
                model.syncMessage = String(format: "Those two clicks would stretch the lyrics %.0f%%: probably a mis-click (or the two lines aren't the ones being sung). Try that line again.", abs(scale - 1) * 100)
                return
            }
            if !(0.9...1.1).contains(scale) {
                NSApp.activate(ignoringOtherApps: true)
                let a = NSAlert()
                a.messageText = String(format: "Stretch the lyrics %.0f%%?", abs(scale - 1) * 100)
                a.informativeText = String(format: "Between your two clicks this recording is %.0f%% %@ than the lyrics were timed for. That's normal for a live or other version. If it was a mis-click, choose Try Again.\n\nIf parts of the song are missing or added (live versions often are), no stretch fits everywhere: use ♫ → Better Lyrics instead.", abs(scale - 1) * 100, scale < 1 ? "faster" : "slower")
                a.addButton(withTitle: "Stretch")
                a.addButton(withTitle: "Try Again")
                guard a.runModal() == .alertFirstButtonReturn else {
                    model.syncMessage = "Not changed. ⌥-click the line again as it starts."
                    return
                }
            }
            m.scale = scale
            m.shift = scale * a.original - a.target
            message = String(format: "Synced at two points: lyrics stretched %.2f%% to match your recording.", (scale - 1) * 100)
        }
        m.points = points
        do {
            try LRCShifter.apply(url, m)
            currentLRC = url
            search.invalidate()
            reloadKeepingPosition()
            model.syncMessage = message
        } catch { alert("Couldn't sync this song's lyrics", error.localizedDescription) }
    }

    /// A file in the shared Lyrics folder may serve several versions of the song: offer a
    /// song-specific copy first. Returns the file to change, or nil if cancelled.
    func songSpecificURL(_ shared: URL, songPath: String? = nil) -> URL? {
        let currentSongPath = songPath ?? self.currentSongPath
        var url = shared
        if url.deletingLastPathComponent().standardizedFileURL == LyricsStore.folder.standardizedFileURL,
           LRCShifter.mapping(for: url).isIdentity {
            NSApp.activate(ignoringOtherApps: true)
            let a = NSAlert()
            a.messageText = "This lyrics file is shared"
            a.informativeText = "\(url.lastPathComponent) is in the Lyrics folder, so it's used by every version of this song (studio, live, remaster). Changing it fixes this version but may break the others."
            if !currentSongPath.isEmpty { a.addButton(withTitle: "Make a Copy for This Song") }
            a.addButton(withTitle: "Change Shared File")
            a.addButton(withTitle: "Cancel")
            let choice = a.runModal()
            let copyChosen = !currentSongPath.isEmpty && choice == .alertFirstButtonReturn
            let sharedChosen = currentSongPath.isEmpty ? choice == .alertFirstButtonReturn : choice == .alertSecondButtonReturn
            if copyChosen {
                let dest = URL(fileURLWithPath: currentSongPath).deletingPathExtension().appendingPathExtension("lrc")
                do { try FileManager.default.copyItem(at: url, to: dest); url = dest }
                catch { alert("Couldn't make the copy", error.localizedDescription); return nil }
            } else if !sharedChosen { return nil }
        }
        return url
    }

    /// Re-read the lyrics after a file change, without waiting for the next song.
    func reloadKeepingPosition() {
        model.setTrack(id: "", title: model.title, artist: model.artist)
        poll()
    }
    @objc func reload() { model.setTrack(id: "", title: "", artist: ""); search.invalidate(); poll() }
    @objc func openFolder() { NSWorkspace.shared.open(LyricsStore.folder) }
    @objc func quit() { NSApp.terminate(nil) }

    @objc func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() }
            else { try SMAppService.mainApp.register() }
        } catch {
            alert("Couldn't change Open at Login", error.localizedDescription)
        }
    }

    @objc func exportMissing() {
        guard MusicBridge.musicIsRunning else { alert("Open Music first", "The list is read from your Music library."); return }
        guard let songs = music.librarySongs() else {
            alert("Couldn't read your library", music.lastError ?? "Music didn't answer.")
            return
        }
        let result = LyricsStore.missingCSV(songs)
        NSApp.activate(ignoringOtherApps: true)
        let save = NSSavePanel()
        save.nameFieldStringValue = "Songs missing lyrics.csv"
        save.allowedContentTypes = [.commaSeparatedText]
        if save.runModal() == .OK, let url = save.url {
            do {
                try result.csv.write(to: url, atomically: true, encoding: .utf8)
                alert("Exported \(result.count) songs", "Saved to \(url.path). Put matching .lrc files next to the songs or in the Lyrics folder.")
            } catch { alert("Couldn't save the list", error.localizedDescription) }
        }
    }

    func alert(_ title: String, _ text: String) {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = title
        a.informativeText = text
        a.runModal()
    }

    // MARK: Following Music

    @objc func musicChanged() { poll() }

    func poll() {
        if music.busy { return }   // previous request still waiting for Music
        guard MusicBridge.musicIsRunning else {
            if model.status != "Music isn't open" || !model.title.isEmpty { model.clear(status: "Music isn't open") }
            isPlaying = false; updateVisibility()
            return
        }
        let asked = ListenCapture.now
        let now = music.poll()
        if listenTest != nil { listenObserve(now, host: (asked + ListenCapture.now) / 2) }
        guard let now else {
            let msg = music.lastError.map { "Can't read Music: \($0)" } ?? "Waiting for Music…"
            if model.status != msg { model.clear(status: msg) }
            return
        }
        if now.state == "stopped" || now.persistentID.isEmpty {
            if !model.title.isEmpty || model.status != "Nothing playing" { model.clear(status: "Nothing playing") }
            isPlaying = false; updateVisibility()
            return
        }
        if now.persistentID != model.trackID { loadLyrics(for: now) }
        currentDuration = now.duration
        model.sync(position: now.position, playing: now.state == "playing")
        isPlaying = now.state == "playing"
        updateVisibility()
    }

    func loadLyrics(for now: MusicBridge.NowPlaying) {
        model.setTrack(id: now.persistentID, title: now.name, artist: now.artist)
        currentLRC = nil
        currentSongPath = now.path
        if let found = LyricsStore.findLRC(songPath: now.path, artist: now.artist, title: now.name) {
            let parsed = LRC.parse(found.text)
            if !parsed.lines.isEmpty {
                model.lines = parsed.lines
                model.lrcOffset = parsed.offset
                currentLRC = found.url
                model.canShiftSong = true
                let mapping = LRCShifter.mapping(for: found.url)
                model.songShift = mapping.shift
                model.songScale = mapping.scale
                model.source = found.url.deletingLastPathComponent() == LyricsStore.folder
                    ? "Lyrics folder" : ".lrc next to the song"
                if found.text.contains("[re:LyricsHelper transcribed") {
                    model.source = "transcribed on this Mac (may contain errors)"
                } else if found.text.contains("[re:LyricsHelper align") {
                    model.source = "your plain lyrics, timed on this Mac"
                }
                return
            }
        }
        if let plain = music.plainLyricsOfCurrentTrack() {
            model.plain = plain
            model.source = "plain lyrics in Music (no timing)"
        }
    }
}

// MARK: - Command-line checks (used for testing; the app normally runs from the menu bar)

let args = CommandLine.arguments
if args.count > 1 {
    MainActor.assumeIsolated {
        let bridge = MusicBridge()
        switch args[1] {
        case "--music-lyrics-plan":
            // --music-lyrics-plan FIELD.txt BEFORE.lrc AFTER.lrc : prints what Music's lyrics would become (no change)
            guard args.count > 4, let f = try? String(contentsOfFile: args[2], encoding: .utf8),
                  let b = try? String(contentsOfFile: args[3], encoding: .utf8),
                  let a = try? String(contentsOfFile: args[4], encoding: .utf8) else { print("usage"); exit(2) }
            switch MusicLyrics.plan(field: f, before: MusicLyrics.lrcBodies(b), after: MusicLyrics.lrcBodies(a)) {
            case .update(let text, let n): print("update \(n) lines"); print(text.replacingOccurrences(of: "\r", with: "\n"))
            case .unchanged: print("unchanged")
            case .noFixes: print("no fixes")
            case .emptyField: print("empty field: left alone")
            case .mismatch(let why): print("mismatch:", why)
            }
        case "--music-lyrics-copy":
            // --music-lyrics-copy LRC PID : what Accept does in Music (uses Edits/index.json)
            guard args.count > 3 else { print("usage"); exit(2) }
            let r = MusicLyrics.copyFixes(lrc: URL(fileURLWithPath: args[2]), pid: args[3])
            print(r.ok ? "ok:" : "not done:", r.message)
        case "--music-lyrics-restore":
            guard args.count > 2 else { print("usage"); exit(2) }
            let r = MusicLyrics.restore(pid: args[2])
            print(r.ok ? "ok:" : "not done:", r.message)
        case "--retime-selftest":
            // --retime-selftest SCRATCH.lrc NEW.lrc : hand-shifts the scratch file, re-times it, undoes, checks bytes
            guard args.count > 3, let text = try? String(contentsOfFile: args[3], encoding: .utf8) else { print("usage"); exit(2) }
            let url = URL(fileURLWithPath: args[2])
            let pristine = try! Data(contentsOf: url)
            var m = LRCShifter.Mapping(); m.shift = -2.5
            m.points = [.init(original: 10, target: 12.5)]
            try! LRCShifter.apply(url, m)
            let shifted = try! Data(contentsOf: url)
            print("hand sync applied:", LRCShifter.mapping(for: url).shift, "points", LRCShifter.mapping(for: url).points.count)
            try! LRCShifter.applyRetime(url, text: text)
            print("re-timed: file == new text:", (try! String(contentsOf: url, encoding: .utf8)) == text,
                  "| timing store cleared:", LRCShifter.mapping(for: url).isIdentity, "| isRetimed:", LRCShifter.isRetimed(url))
            do { try LRCShifter.applyRetime(url, text: text); print("FAIL: second re-time allowed") } catch { print("second re-time refused: ok") }
            try! LRCShifter.adjust(url, by: 0.3)                       // a nudge after the re-time
            try! LRCShifter.undoRetime(url)
            let back = try! Data(contentsOf: url)
            print("undo: bytes == hand-synced file:", back == shifted, "| hand sync back:", LRCShifter.mapping(for: url).shift,
                  "points", LRCShifter.mapping(for: url).points.count, "| isRetimed:", LRCShifter.isRetimed(url))
            try! LRCShifter.reset(url)
            print("reset: bytes == pristine:", (try! Data(contentsOf: url)) == pristine)
        case "--edit-line":
            // --edit-line FILE LINE OLD NEW LYRICS HEARD   (what Accept does; LINE is 0-based)
            guard args.count > 7, let n = Int(args[3]) else { print("usage"); exit(2) }
            let ok = (try? LyricEdits.replace(in: URL(fileURLWithPath: args[2]), line: n, old: args[4], new: args[5],
                                              lyrics: args[6], heard: args[7])) ?? false
            print(ok ? "edited" : "not found")
            exit(ok ? 0 : 1)
        case "--review-selftest":
            // --review-selftest STATUS.json : lists the review rows, then for each "off" row applies
            // its fix, prints the new first line times, and undoes it (Originals left as found).
            let items = AppDelegate.loadTimingChecks(status: URL(fileURLWithPath: args[2]), choices: [:])
            for c in items {
                print(c.verdict, c.name, c.start ?? .nan, c.end ?? .nan, "drifts:", c.drifts, "state:", c.state, c.mapping?.1 ?? "-")
                guard c.verdict == "off", c.state == .pending, let (m, _) = c.mapping else { continue }
                let before = try! String(contentsOf: c.lrc, encoding: .utf8)
                try! LRCShifter.applyAuto(c.lrc, m)
                let after = try! String(contentsOf: c.lrc, encoding: .utf8)
                func times(_ t: String) -> [Double] { LRC.parse(t).lines.map(\.time) }
                let b = times(before), a = times(after)
                for k in [0, b.count / 2, b.count - 1] { print(String(format: "  line %d: %.2f → %.2f", k, b[k], a[k])) }
                try! LRCShifter.reset(c.lrc)
                print("  restored:", (try! String(contentsOf: c.lrc, encoding: .utf8)) == before)
            }
            exit(0)
        case "--listen-selftest":
            // Simulated listening: play from 0, pause at 30 s for 5 s, skip back to 5 s, play on.
            // A click sits at song time 20.000 s; it must land at 20.000 s in the "start" stretch.
            let cap = ListenCapture(pid: "X", windows: [.init(name: "start", start: 10, end: 55)])
            let rate = 48_000.0, block = 512
            var host = 1000.0, song = 0.0, playing = true, nextPoll = 1000.0, pausedUntil = 0.0, skipped = false
            var clicks: [Double] = []
            while host < 1100 {
                if host >= nextPoll {
                    let jitter = Double.random(in: -0.02...0.02)          // AppleScript request timing
                    cap.observe(host: host + jitter, position: song, playing: playing)
                    nextPoll += 1.0
                }
                var samples = [Float](repeating: 0, count: block)
                if playing {
                    for k in 0..<block {
                        let t = song + Double(k) / rate
                        samples[k] = Float.random(in: -0.01...0.01)
                        if abs(t - 20.0) < 0.5 / rate { samples[k] = 0.9; clicks.append(t) }
                    }
                }
                cap.inject(host: host, samples: samples, rate: rate)
                let dt = Double(block) / rate
                host += dt
                if playing { song += dt }
                if playing && song >= 30 && pausedUntil == 0 { playing = false; pausedUntil = host + 5 }
                if !playing && pausedUntil > 0 && host >= pausedUntil && !skipped {
                    playing = true; song = 5; skipped = true                  // skip back
                }
            }
            let (heard, spread, _) = cap.extract()
            let h = heard[0]
            let j = h.pcm.indices.max(by: { abs(h.pcm[$0]) < abs(h.pcm[$1]) })!
            let at = h.window.start + Double(j) / 16_000
            print(String(format: "click at %.4f s (want 20.0000), coverage %.3f, spread %.3f, clicks played %d",
                         at, h.coverage, spread, clicks.count))
            exit(abs(at - 20) < 0.03 && h.coverage > 0.95 ? 0 : 1)
        case "--topics":            // lyric topics for the Mashup Finder (Mashup/topics.json)
            exit(Topics.run(out: args.count > 2 ? URL(fileURLWithPath: args[2]) : Topics.url))
        case "--pairs-snapshot":    // --pairs-snapshot PID PATH ARTIST TITLE OUT.png [vocals] : the Mashup Finder window as an image
            guard args.count > 6 else { print("usage"); exit(2) }
            _ = NSApplication.shared
            PairsView.snapshot(pid: args[2], path: args[3], artist: args[4], title: args[5], out: URL(fileURLWithPath: args[6]),
                               role: args.count > 7 ? .vocals : .music)
        case "--mix-selftest":      // lining up two songs: speed, pitch and timing of the preview (no sound)
            exit(PairMixer.selftest() ? 0 : 1)
        case "--loop-selftest":     // switching between loops at exact samples (no sound)
            exit(LoopPlayer.selftest() ? 0 : 1)
        case "--selftest":
            let sample = "[ar:A]\n[offset:500]\n[00:01.00]one\n[00:05.50][01:00.00]chorus\n[00:03.25]two\n"
            let p = LRC.parse(sample)
            print("lines:", p.lines.map { "\($0.time)=\($0.text)" }, "offset:", p.offset)
            print("index at 4.0s:", LRC.index(of: 4.0, in: p.lines), "(expect 1 = two)")
        case "--shift":
            guard args.count > 3, let d = Double(args[3]) else { print("usage: --shift file.lrc seconds"); exit(1) }
            do { print("total shift now", try LRCShifter.adjust(URL(fileURLWithPath: args[2]), by: d)) } catch { print("error:", error.localizedDescription); exit(1) }
        case "--map":
            guard args.count > 4, let sc = Double(args[3]), let sh = Double(args[4]) else { print("usage: --map file.lrc scale shift"); exit(1) }
            do { print(try LRCShifter.apply(URL(fileURLWithPath: args[2]), .init(scale: sc, shift: sh))) } catch { print("error:", error.localizedDescription); exit(1) }
        case "--handsync":      // test: simulate an Option-click sync with two points
            guard args.count > 6, let o1 = Double(args[3]), let t1 = Double(args[4]), let o2 = Double(args[5]), let t2 = Double(args[6]) else { exit(1) }
            let sc = (t2 - t1) / (o2 - o1)
            let m = LRCShifter.Mapping(scale: sc, shift: sc * o1 - t1, points: [.init(original: o1, target: t1), .init(original: o2, target: t2)])
            print(try! LRCShifter.apply(URL(fileURLWithPath: args[2]), m))
        case "--autosync-json":  // test: apply an anchor.py result file to an .lrc
            guard args.count > 3, let (m, detail) = AppDelegate.autoMapping(fromAnchorJSON: URL(fileURLWithPath: args[3])) else { print("no result"); exit(1) }
            try! LRCShifter.applyAuto(URL(fileURLWithPath: args[2]), m)
            print(detail, "→ records:", LRCShifter.records().filter { $0.lrc.path == args[2] }.map { "auto=\($0.isAuto) handBackup=\($0.hasHandBackup) scale=\($0.mapping.scale) shift=\($0.mapping.shift)" })
        case "--restore-hand":
            try! LRCShifter.restoreHand(URL(fileURLWithPath: args[2]))
            print(LRCShifter.records().filter { $0.lrc.path == args[2] }.map { "auto=\($0.isAuto) points=\($0.mapping.points.count) shift=\($0.mapping.shift)" })
        case "--reset":
            guard args.count > 2 else { exit(1) }
            do { try LRCShifter.reset(URL(fileURLWithPath: args[2])); print("reset") } catch { print("error:", error.localizedDescription); exit(1) }
        case "--search":
            guard args.count > 2, let songs = bridge.searchSongs() else { print("failed:", bridge.lastError ?? "usage: --search words"); exit(1) }
            let started = Date()
            let index = LyricsSearch.buildIndex(songs)
            let built = Date().timeIntervalSince(started)
            let r = LyricsSearch.search(args[2...].joined(separator: " "), in: index)
            print(String(format: "library songs: %d, with lyrics: %d (timed: %d), index built in %.2f s",
                         songs.count, index.count, index.filter { $0.lines.first?.position != nil }.count, built))
            print("hits:", r.hits.count, "in", r.songs, "songs", r.more ? "(more)" : "")
            for h in r.hits.prefix(12) {
                print(" ", h.position.map { String(format: "%6.2f", $0) } ?? "  plain", "|", h.title, "—", h.artist, "|", h.text)
            }
        case "--now":
            if let n = bridge.poll() {
                print(n)
                if let f = LyricsStore.findLRC(songPath: n.path, artist: n.artist, title: n.name) {
                    let p = LRC.parse(f.text)
                    print("lrc:", f.url.path, "lines:", p.lines.count,
                          "current:", p.lines.indices.contains(LRC.index(of: n.position, in: p.lines)) ? p.lines[LRC.index(of: n.position, in: p.lines)].text : "-")
                } else { print("no .lrc; plain lyrics:", bridge.plainLyricsOfCurrentTrack() != nil) }
            } else { print("no answer:", bridge.lastError ?? (MusicBridge.musicIsRunning ? "?" : "Music not running")) }
        case "--export-missing":
            guard args.count > 2, let songs = bridge.librarySongs() else { print("failed:", bridge.lastError ?? "usage: --export-missing out.csv"); exit(1) }
            let r = LyricsStore.missingCSV(songs)
            try? r.csv.write(toFile: args[2], atomically: true, encoding: .utf8)
            print("library songs:", songs.count, "missing synced lyrics:", r.count, "→", args[2])
        default:
            print("usage: LyricsHelper [--selftest | --now | --export-missing out.csv]")
        }
    }
    exit(0)
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    withExtendedLifetime(delegate) { app.run() }
}
