import Cocoa
import SwiftUI

/// "These Lyrics Aren't Right…": songs whose lyrics no timing fix can save (another version,
/// a live performance, wrong words) go on the Needs Better Lyrics list. For each, the helper
/// can look for better lyrics (tools/better.py, in the background, report only):
/// - LRCLIB's timed lyrics for the song, each scored on the recording and fitted to it;
/// - a draft: the song's own lines up to where they go wrong, then what whisper heard after,
///   with heard lines matched to the song's own wording where close. Editable before use.
/// Using one replaces the .lrc through LRCShifter's re-time store: the file as it was (and any
/// shift or hand sync) is kept, and Undo restores it exactly.

struct BetterEntry: Codable, Identifiable {
    var id: String { pid }
    let pid: String
    let artist: String, name: String
    let lrc: String, song: String
    let from: Double                 // seconds in the recording where the lyrics go wrong (0 = whole song)
    let fromText: String
    let added: String
    var applied: String? = nil       // what was used, while it is in place
    var target: String? = nil        // the file it was written to
}

struct BetterCandidate: Identifiable {
    let id: Int
    let album: String, title: String
    let length: Double, lines: Int
    let placed: Double, verdict: String, how: String
    let text: String
}

struct BetterResult {
    var state = "", step = ""
    var duration = 0.0
    var currentPlaced: Double? = nil
    var currentVerdict = ""
    var lrclibFound = 0
    var candidates: [BetterCandidate] = []
    var draftText = "", draftRetimed: String? = nil
    var keptPlaced = 0.0, kept = 0, draftLines = 0, snapped = 0
    var sha = ""

    static func load(_ url: URL) -> BetterResult? {
        guard let d = try? Data(contentsOf: url),
              let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return nil }
        var r = BetterResult()
        r.state = o["state"] as? String ?? ""
        r.step = o["step"] as? String ?? ""
        r.duration = o["duration"] as? Double ?? 0
        r.sha = o["lrc_sha256"] as? String ?? ""
        if let c = o["current"] as? [String: Any] {
            r.currentPlaced = c["placed"] as? Double
            r.currentVerdict = c["verdict"] as? String ?? ""
        }
        r.lrclibFound = o["lrclib_found"] as? Int ?? 0
        r.candidates = (o["candidates"] as? [[String: Any]] ?? []).map {
            BetterCandidate(id: $0["id"] as? Int ?? 0, album: $0["album"] as? String ?? "", title: $0["title"] as? String ?? "",
                            length: $0["length"] as? Double ?? 0, lines: $0["lines"] as? Int ?? 0,
                            placed: $0["placed"] as? Double ?? 0, verdict: $0["verdict"] as? String ?? "",
                            how: $0["how"] as? String ?? "", text: $0["text"] as? String ?? "")
        }
        if let dr = o["draft"] as? [String: Any] {
            r.draftText = dr["text"] as? String ?? ""
            r.draftRetimed = dr["text_retimed"] as? String
            r.keptPlaced = dr["kept_placed"] as? Double ?? 0
            r.kept = dr["kept"] as? Int ?? 0
            let lines = dr["lines"] as? [[Any]] ?? []
            r.draftLines = lines.count
            r.snapped = lines.filter { ($0.count > 2 ? $0[2] as? String : nil).map { !$0.isEmpty } ?? false }.count
        }
        return r
    }
}

@MainActor
final class BetterModel: ObservableObject {
    @Published var entries: [BetterEntry] = []
    @Published var selected: String? { didSet { loadDraft() } }
    @Published var results: [String: BetterResult] = [:]
    @Published var running: Set<String> = []
    @Published var draft = ""
    @Published var retimeKept = false { didSet { loadDraft() } }
    @Published var message = ""
    var look: (String) -> Void = { _ in }
    var use: (String, String, String) -> Void = { _, _, _ in }    // pid, text, label
    var undo: (String) -> Void = { _ in }
    var remove: (String) -> Void = { _ in }
    var play: (String, Double) -> Void = { _, _ in }

    var entry: BetterEntry? { entries.first { $0.pid == selected } }
    var result: BetterResult? { selected.flatMap { results[$0] } }

    func loadDraft() {
        guard let r = result else { draft = ""; return }
        draft = (retimeKept ? r.draftRetimed : nil) ?? r.draftText
    }
}

struct BetterView: View {
    @ObservedObject var model: BetterModel

    static func clock(_ s: Double) -> String { SuggestView.clock(s) }

    var body: some View {
        HStack(spacing: 0) {
            List(selection: $model.selected) {
                ForEach(model.entries) { e in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(e.name).bold().lineLimit(1)
                        Text(e.artist).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        if e.applied != nil { Text("✓ new lyrics in use").font(.caption2).foregroundStyle(.green) }
                        else if model.running.contains(e.pid) { Text("looking…").font(.caption2).foregroundStyle(.secondary) }
                    }
                    .tag(e.pid)
                }
            }
            .frame(width: 220)
            Divider()
            Group {
                if let e = model.entry { detail(e) }
                else {
                    VStack(spacing: 10) {
                        Text(model.entries.isEmpty
                             ? "No songs yet. While a song plays, choose ♫ → These Lyrics Aren't Right…, or right-click a line in the full lyrics view."
                             : "Choose a song on the left.")
                            .foregroundStyle(.secondary).multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity).padding(30)
                }
            }
        }
        .frame(minWidth: 860, minHeight: 560)
    }

    @ViewBuilder func detail(_ e: BetterEntry) -> some View {
        let r = model.results[e.pid]
        let busy = model.running.contains(e.pid)
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(e.name).font(.title3).bold()
                        Text(e.artist).foregroundStyle(.secondary)
                        Text(e.from > 0 ? "Wrong from \(Self.clock(e.from)): “\(e.fromText)”" : "Wrong for the whole song")
                            .font(.callout)
                    }
                    Spacer()
                    Button("▶ Song") { model.play(e.pid, 0) }
                    if e.from > 0 { Button("▶ \(Self.clock(e.from))") { model.play(e.pid, e.from) } }
                }
                if let applied = e.applied {
                    HStack {
                        Text("✓ In use: \(applied)").foregroundStyle(.green)
                        Spacer()
                        Button("Undo") { model.undo(e.pid) }
                            .help("Put back the lyrics file exactly as it was, with any shift or hand sync")
                    }
                    .padding(8).background(RoundedRectangle(cornerRadius: 6).fill(Color.green.opacity(0.08)))
                }
                HStack {
                    Button(r == nil ? "Look for Better Lyrics" : "Look Again") { model.look(e.pid) }.disabled(busy)
                    if busy { ProgressView().controlSize(.small); Text(r?.step ?? "Starting…").foregroundStyle(.secondary) }
                    else if r?.state == "failed" { Text("Failed: \(r?.step ?? "")").foregroundStyle(.red).lineLimit(3) }
                    Spacer()
                    Button("Remove from List") { model.remove(e.pid) }.disabled(busy || e.applied != nil)
                        .help(e.applied != nil ? "Undo first: the list is where the new lyrics can be undone" : "Take the song off the list (the lyrics file is not changed)")
                }
                if !model.message.isEmpty { Text(model.message).foregroundStyle(.orange) }
                if let r, r.state == "done", !busy { results(e, r) }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder func results(_ e: BetterEntry, _ r: BetterResult) -> some View {
        let locked = e.applied != nil
        if let p = r.currentPlaced {
            Text("Your current lyrics: \(Int(p * 100))% of their lines were heard in your recording (\(Self.clock(r.duration)) long)\(r.currentVerdict == "other version" ? "; they run past its end, so they are for a longer version" : "").")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        GroupBox("Other lyrics from LRCLIB") {
            VStack(alignment: .leading, spacing: 6) {
                if r.candidates.isEmpty {
                    Text("LRCLIB has no timed lyrics for this song.").foregroundStyle(.secondary)
                }
                ForEach(r.candidates) { c in
                    HStack(alignment: .top) {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(c.album.isEmpty ? c.title : c.album).lineLimit(1)
                            Text("\(Self.clock(c.length)) long · \(c.lines) lines · \(c.how)")
                                .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                        }
                        Spacer()
                        Text("\(Int(c.placed * 100))% heard").monospacedDigit()
                            .foregroundStyle(c.placed >= 0.75 ? .green : c.placed >= 0.5 ? .orange : .secondary)
                            .help("Share of its lines heard in your recording: the higher, the better it fits this version")
                        Button("Use") { model.use(e.pid, c.text, "LRCLIB lyrics (\(c.album.isEmpty ? c.title : c.album)), \(c.how)") }
                            .disabled(locked)
                    }
                    Divider()
                }
                if r.lrclibFound > r.candidates.count {
                    Text("\(r.lrclibFound - r.candidates.count) more found; only the \(r.candidates.count) closest in length were checked.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading).padding(4)
        }
        GroupBox("Draft: your lines\(e.from > 0 ? " up to \(Self.clock(e.from))" : ""), then what was heard") {
            VStack(alignment: .leading, spacing: 6) {
                Text(e.from > 0
                     ? "Your \(r.kept) lines before \(Self.clock(e.from)) as they are, then \(r.draftLines) lines heard after it. \(r.snapped) of those were close to a line of your lyrics, so they use its words."
                     : "\(r.draftLines) lines heard. \(r.snapped) were close to a line of your lyrics, so they use its words.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if r.draftRetimed != nil && e.from > 0 {
                    Toggle("Also re-time my lines before \(Self.clock(e.from)) to the recording (\(Int(r.keptPlaced * 100))% of them heard)", isOn: $model.retimeKept)
                        .font(.caption)
                        .help("Off: keep your lines' timing as it is, e.g. if you synced them by hand.")
                }
                TextEditor(text: $model.draft)
                    .font(.system(size: 12, design: .monospaced))
                    .frame(minHeight: 240)
                    .overlay(RoundedRectangle(cornerRadius: 4).stroke(Color.secondary.opacity(0.3)))
                Text("Edit freely before using it: each line is [minutes:seconds] then the words. Whisper mishears words, especially when two people sing at once.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                HStack {
                    Spacer()
                    Button("Use This Draft") { model.use(e.pid, model.draft, "draft (your lines + what was heard)") }
                        .disabled(locked || model.draft.isEmpty)
                }
            }
            .padding(4)
        }
        if locked {
            Text("Undo the lyrics in use before trying another.").font(.caption).foregroundStyle(.secondary)
        }
    }
}

extension AppDelegate {
    static var betterFile: URL { supportDir.appendingPathComponent("needs-better.json") }
    static var betterDir: URL { supportDir.appendingPathComponent("Better") }

    func loadBetterEntries() -> [BetterEntry] {
        guard let d = try? Data(contentsOf: Self.betterFile),
              let m = try? JSONDecoder().decode([String: BetterEntry].self, from: d) else { return [] }
        return m.values.sorted { $0.added > $1.added }
    }

    func saveBetterEntries(_ list: [BetterEntry]) {
        let m = Dictionary(list.map { ($0.pid, $0) }, uniquingKeysWith: { a, _ in a })
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let d = try? enc.encode(m) { try? d.write(to: Self.betterFile, options: .atomic) }
    }

    func betterItem() -> NSMenuItem {
        let n = loadBetterEntries().filter { $0.applied == nil }.count
        let item = NSMenuItem(title: "Better Lyrics", action: nil, keyEquivalent: "")
        let sub = NSMenu()
        let mark = menuItem(model.title.isEmpty ? "These Lyrics Aren't Right…" : "These Lyrics Aren't Right (“\(model.title)”)…",
                            #selector(markLyricsWrong))
        mark.isEnabled = currentLRC != nil && !model.trackID.isEmpty
        sub.addItem(mark)
        sub.addItem(menuItem(n > 0 ? "Needs Better Lyrics… (\(n))" : "Needs Better Lyrics…", #selector(showBetter)))
        item.submenu = sub
        return item
    }

    @objc func markLyricsWrong() {
        let i = model.current
        let line = i >= 0 && i < model.lines.count ? model.lines[i] : nil
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = "Where do the lyrics of “\(model.title)” go wrong?"
        a.informativeText = "The song goes on the Needs Better Lyrics list, and the helper looks for better lyrics in the background (a few minutes). Nothing changes until you choose something there."
        if let line, !line.text.isEmpty {
            a.addButton(withTitle: "From “\(line.text.prefix(40))” On")
        }
        a.addButton(withTitle: "The Whole Song")
        a.addButton(withTitle: "Cancel")
        let choice = a.runModal()
        let hasLine = line != nil && !(line?.text.isEmpty ?? true)
        if hasLine && choice == .alertFirstButtonReturn { markWrong(fromLineAt: line!.time) }
        else if (hasLine && choice == .alertSecondButtonReturn) || (!hasLine && choice == .alertFirstButtonReturn) { markWrong(fromLineAt: nil) }
    }

    /// Adds the playing song to the list (from the line written at `lineTime`, or the whole
    /// song), opens the window and starts looking.
    func markWrong(fromLineAt lineTime: Double?) {
        guard let lrc = currentLRC, !model.trackID.isEmpty else { NSSound.beep(); return }
        let lineTime = lineTime.flatMap { $0 < 0 ? nil : $0 }    // −1 from the context menu = whole song
        let text = lineTime.flatMap { t in model.lines.first { $0.time == t }?.text } ?? ""
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        let e = BetterEntry(pid: model.trackID, artist: model.artist, name: model.title, lrc: lrc.path, song: currentSongPath,
                            from: lineTime.map { max(0, $0 - model.lrcOffset) } ?? 0, fromText: text,
                            added: f.string(from: Date()))
        var list = loadBetterEntries().filter { $0.pid != e.pid || $0.applied != nil }
        if let old = list.first(where: { $0.pid == e.pid }) {
            alert("“\(old.name)” already has new lyrics in use",
                  "Undo them in Needs Better Lyrics first, then mark the song again.")
            showBetter(); better.selected = e.pid
            return
        }
        list.append(e)
        saveBetterEntries(list)
        try? FileManager.default.removeItem(at: Self.betterDir.appendingPathComponent(e.pid + ".json"))
        showBetter()
        better.selected = e.pid
        runBetter(e.pid)
    }

    func refreshBetter() {
        let b = better
        b.entries = loadBetterEntries()
        for e in b.entries {
            b.results[e.pid] = BetterResult.load(Self.betterDir.appendingPathComponent(e.pid + ".json"))
        }
        if b.selected == nil || !b.entries.contains(where: { $0.pid == b.selected }) { b.selected = b.entries.first?.pid }
        b.loadDraft()
    }

    func runBetter(_ pid: String) {
        guard let e = loadBetterEntries().first(where: { $0.pid == pid }),
              let script = Bundle.main.url(forResource: "better", withExtension: "py") else { NSSound.beep(); return }
        guard !e.song.isEmpty, FileManager.default.fileExists(atPath: e.song) else {
            better.message = "The song's file wasn't found, so it can't be listened to."
            return
        }
        guard !e.song.lowercased().hasSuffix(".m4p") else {
            better.message = "This song is copy-protected (.m4p), so the helper can't listen to its file. LRCLIB lookup for protected songs comes later."
            return
        }
        better.message = ""
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/taskpolicy")
        p.arguments = ["-b", "/usr/bin/env", "python3", script.path, e.pid, e.song, e.lrc, e.artist, e.name, String(e.from)]
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
        p.environment = env
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        let resultFile = Self.betterDir.appendingPathComponent(pid + ".json")
        // Shows progress while it runs; stops itself once the run is over.
        Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] t in
            MainActor.assumeIsolated {
                guard let self, self.better.running.contains(pid) else { t.invalidate(); return }
                self.better.results[pid] = BetterResult.load(resultFile)
            }
        }
        p.terminationHandler = { [weak self] _ in
            DispatchQueue.main.async {
                guard let self else { return }
                self.better.running.remove(pid)
                self.better.results[pid] = BetterResult.load(resultFile)
                if self.better.selected == pid { self.better.loadDraft() }
            }
        }
        do {
            try p.run()
            better.running.insert(pid)
        } catch {
            alert("Couldn't start looking for lyrics", "Needs python3, ffmpeg and whisper (see the README). \(error.localizedDescription)")
        }
    }

    @objc func showBetter() {
        let b = better
        refreshBetter()
        b.look = { [weak self] pid in self?.runBetter(pid) }
        b.play = { [weak self] pid, t in
            guard let self else { return }
            let at = max(0, t - 2)
            if self.model.trackID == pid { _ = self.music.jump(to: at) }
            else if !self.music.play(persistentID: pid, at: at) { NSSound.beep() }
        }
        b.use = { [weak self, weak b] pid, text, label in
            guard let self, let b, var e = b.entries.first(where: { $0.pid == pid }), let r = b.results[pid] else { return }
            let lrc = URL(fileURLWithPath: e.lrc)
            guard LRCShifter.sha256(lrc) == r.sha else {
                b.message = "The lyrics file changed after the helper looked (synced or edited?). Click Look Again first."
                return
            }
            guard !LRC.parse(text).lines.isEmpty else { b.message = "No timed lines in that text: each line needs [minutes:seconds] first."; return }
            guard let url = self.songSpecificURL(lrc, songPath: e.song) else { return }
            do {
                try LRCShifter.applyRetime(url, text: text)
            } catch {
                b.message = LRCShifter.isRetimed(url)
                    ? "This song's lyrics were already replaced or re-timed (e.g. Re-time in Timing Check Results). Undo that first."
                    : "Couldn't use them: \(error.localizedDescription)"
                return
            }
            e.applied = label
            e.target = url.path
            var list = self.loadBetterEntries()
            if let i = list.firstIndex(where: { $0.pid == pid }) { list[i] = e } else { list.append(e) }
            self.saveBetterEntries(list)
            b.message = ""
            self.refreshBetter()
            b.selected = pid
            self.search.invalidate()
            if self.currentLRC?.standardizedFileURL == lrc.standardizedFileURL
                || self.currentLRC?.standardizedFileURL == url.standardizedFileURL { self.reloadKeepingPosition() }
        }
        b.undo = { [weak self, weak b] pid in
            guard let self, let b, var e = b.entries.first(where: { $0.pid == pid }) else { return }
            let url = URL(fileURLWithPath: e.target ?? e.lrc)
            do { try LRCShifter.undoRetime(url) }
            catch { b.message = "Couldn't undo: \(error.localizedDescription)"; return }
            e.applied = nil
            e.target = nil
            var list = self.loadBetterEntries()
            if let i = list.firstIndex(where: { $0.pid == pid }) { list[i] = e }
            self.saveBetterEntries(list)
            b.message = ""
            self.refreshBetter()
            b.selected = pid
            self.search.invalidate()
            if self.currentLRC?.standardizedFileURL == url.standardizedFileURL
                || self.currentLRC?.path == e.lrc { self.reloadKeepingPosition() }
        }
        b.remove = { [weak self, weak b] pid in
            guard let self, let b else { return }
            self.saveBetterEntries(self.loadBetterEntries().filter { $0.pid != pid })
            try? FileManager.default.removeItem(at: Self.betterDir.appendingPathComponent(pid + ".json"))
            b.selected = nil
            self.refreshBetter()
        }
        if betterWindow == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 920, height: 680),
                             styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
            w.title = "Needs Better Lyrics"
            w.isReleasedWhenClosed = false
            w.contentView = NSHostingView(rootView: BetterView(model: b))
            w.center()
            betterWindow = w
        }
        NSApp.activate(ignoringOtherApps: true)
        betterWindow?.makeKeyAndOrderFront(nil)
    }
}
