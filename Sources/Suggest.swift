import Cocoa
import SwiftUI

/// "Suggest Lyric Fixes": whisper transcribes the whole song on this Mac and the differences
/// from the .lrc are listed for the user to check by ear (▶) and Accept or Ignore. Default:
/// only swear words the lyrics lack (radio edits); optionally every word that differs.
/// Readable files are read directly; copy-protected songs are heard while the user plays them
/// (audio kept in memory only, as with the timing check). Nothing changes without Accept.

struct LyricSuggestion: Identifiable {
    enum State { case pending, accepted, ignored, failed }
    let id = UUID()
    var line: Int, occurrence: Int
    var oldText: String, newText: String, lyrics: String, heard: String
    var heardTime: Double, p: Double
    var state = State.pending
}

@MainActor
final class SuggestModel: ObservableObject {
    @Published var title = ""
    @Published var note = ""
    @Published var items: [LyricSuggestion] = []
    /// Result of copying accepted fixes into Music's lyrics field.
    @Published var musicStatus = ""
    var play: (Double) -> Void = { _ in }
    var accept: (UUID) -> Void = { _ in }
    var ignore: (UUID) -> Void = { _ in }
}

struct SuggestView: View {
    @ObservedObject var model: SuggestModel

    static func clock(_ t: Double) -> String { String(format: "%d:%02d", Int(t) / 60, Int(t) % 60) }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(model.title).font(.headline)
            Text(model.note).font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if model.items.isEmpty {
                Text("No differences to suggest.").padding(.vertical, 20)
                Spacer()
            } else {
                List(model.items) { s in row(s) }
            }
            if !model.musicStatus.isEmpty {
                Text(model.musicStatus).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(14)
        .frame(minWidth: 620, minHeight: 380)
    }

    @ViewBuilder func row(_ s: LyricSuggestion) -> some View {
        HStack(alignment: .center, spacing: 10) {
            Text(Self.clock(s.heardTime)).monospacedDigit().foregroundStyle(.secondary)
                .frame(width: 42, alignment: .leading)
            VStack(alignment: .leading, spacing: 2) {
                (Text("lyrics ") + Text("“\(s.lyrics)”").bold()
                    + Text("   heard ") + Text("“\(s.heard)”").bold().foregroundColor(.orange))
                Text(s.state == .accepted ? s.newText : s.oldText).font(.caption).foregroundStyle(.secondary)
                if s.p < 0.5 { Text("whisper was unsure here").font(.caption2).foregroundStyle(.tertiary) }
            }
            Spacer()
            Button("▶") { model.play(s.heardTime) }.help("Play from 2 seconds before this spot")
            switch s.state {
            case .pending:
                Button("Accept") { model.accept(s.id) }
                Button("Ignore") { model.ignore(s.id) }
            case .accepted: Text("✓ Changed").foregroundStyle(.green)
            case .ignored: Text("Ignored").foregroundStyle(.secondary)
            case .failed:
                Text("Line has changed").foregroundStyle(.red)
                    .help("The line no longer reads as expected (edited elsewhere?). Retry reads the file again.")
                Button("Retry") { model.accept(s.id) }
                Button("Ignore") { model.ignore(s.id) }
            }
        }
        .opacity(s.state == .ignored ? 0.5 : 1)
        .padding(.vertical, 3)
    }
}

/// Replaces one line's words in an .lrc, keeping its time stamps, encoding and line endings.
enum LyricEdits {
    static let prefix = try! NSRegularExpression(pattern: #"^\s*(?:\[\d+:\d+(?:[.:]\d+)?\])+"#)
    static let folder = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/LyricsHelper/Edits")

    /// Edits line number `line` (0-based) of an .lrc. Lines are found by number, not by text:
    /// a song can repeat a line word for word, and edits never add or remove lines, so the
    /// number stays right however many suggestions are accepted. The line must still read
    /// `old` (→ `new`), or contain `lyrics` exactly once (an earlier edit changed another word
    /// on it: → swap in `heard`). Already changed → true. Otherwise false, file untouched.
    static func replace(in url: URL, line n: Int, old: String, new: String, lyrics: String, heard: String) throws -> Bool {
        var data = try Data(contentsOf: url)
        let bom = data.starts(with: [0xEF, 0xBB, 0xBF])
        if bom { data = data.dropFirst(3) }
        var encoding = String.Encoding.utf8
        guard let text = String(data: data, encoding: .utf8)
                ?? { encoding = .isoLatin1; return String(data: data, encoding: .isoLatin1) }() else { return false }
        var lines = text.components(separatedBy: "\n")
        guard lines.indices.contains(n) else { return false }
        let cr = lines[n].hasSuffix("\r")
        let line = cr ? String(lines[n].dropLast()) : lines[n]
        let ns = line as NSString
        guard let m = prefix.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)) else { return false }
        let rest = ns.substring(from: m.range.length)
        let body = rest.trimmingCharacters(in: .whitespaces)
        let edited: String
        if body == old {
            edited = new
        } else if body == new {
            return true                                     // already done
        } else if !lyrics.isEmpty, body.components(separatedBy: lyrics).count == 2 {
            edited = body.replacingOccurrences(of: lyrics, with: heard)
        } else {
            return false
        }
        let lead = String(rest.prefix { $0 == " " || $0 == "\t" })
        lines[n] = ns.substring(to: m.range.length) + lead + edited + (cr ? "\r" : "")
        guard var out = lines.joined(separator: "\n").data(using: encoding) else { return false }
        if bom { out = Data([0xEF, 0xBB, 0xBF]) + out }
        try out.write(to: url, options: .atomic)
        return true
    }

    struct Entry { var backup: String; var pid: String? }
    static var indexURL: URL { folder.appendingPathComponent("index.json") }

    /// Edits/index.json: .lrc path → its "before edits" file (and the song's persistent ID).
    static func index() -> [String: Entry] {
        guard let d = try? Data(contentsOf: indexURL),
              let j = try? JSONSerialization.jsonObject(with: d) as? [String: [String: String]] else { return [:] }
        return j.compactMapValues { v in v["backup"].map { Entry(backup: $0, pid: v["pid"]) } }
    }

    static func saveIndex(_ idx: [String: Entry]) {
        let j = idx.mapValues { e -> [String: String] in
            var v = ["backup": e.backup]
            if let p = e.pid { v["pid"] = p }
            return v
        }
        if let d = try? JSONSerialization.data(withJSONObject: j, options: [.prettyPrinted, .sortedKeys]) {
            try? d.write(to: indexURL, options: .atomic)
        }
    }

    /// The file as it was before its first accepted suggestion, if any.
    static func before(for url: URL) -> URL? {
        guard let e = index()[url.standardizedFileURL.path] else { return nil }
        let b = folder.appendingPathComponent(e.backup)
        return FileManager.default.fileExists(atPath: b.path) ? b : nil
    }

    /// Stable across launches (String.hashValue is not).
    static func tag(_ s: String) -> String {
        var h: UInt32 = 2166136261
        for b in s.utf8 { h = (h ^ UInt32(b)) &* 16777619 }
        return String(format: "%08x", h)
    }

    /// Keeps the file as it was before its first accepted suggestion (once; later accepts,
    /// in this or any later session, keep that first copy).
    static func backup(_ url: URL, pid: String? = nil) {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let path = url.standardizedFileURL.path
        var idx = index()
        if var e = idx[path], FileManager.default.fileExists(atPath: folder.appendingPathComponent(e.backup).path) {
            if e.pid == nil, let pid { e.pid = pid; idx[path] = e; saveIndex(idx) }
            return
        }
        let name = url.deletingPathExtension().lastPathComponent + " (before edits \(tag(path))).lrc"
        let dest = folder.appendingPathComponent(name)
        if !FileManager.default.fileExists(atPath: dest.path) {
            guard (try? FileManager.default.copyItem(at: url, to: dest)) != nil else { return }
        }
        idx[path] = Entry(backup: name, pid: pid)
        saveIndex(idx)
    }
}

extension AppDelegate {
    var suggestAll: Bool {
        get { UserDefaults.standard.string(forKey: "suggestMode") == "all" }
        set { UserDefaults.standard.set(newValue ? "all" : "swear", forKey: "suggestMode") }
    }

    /// The song's own audio file, if it can be read directly (not a copy-protected purchase).
    var readableSongFile: URL? {
        guard !currentSongPath.isEmpty, !currentSongPath.lowercased().hasSuffix(".m4p"),
              FileManager.default.isReadableFile(atPath: currentSongPath) else { return nil }
        return URL(fileURLWithPath: currentSongPath)
    }

    func suggestItem() -> NSMenuItem {
        let sub = NSMenu()
        let start: NSMenuItem
        if suggestBusy {
            start = NSMenuItem(title: "Finding differences…", action: nil, keyEquivalent: "")
            start.isEnabled = false
        } else {
            let name = model.title.isEmpty ? "This Song" : "“\(model.title)”"
            start = menuItem(readableSongFile != nil || currentLRC == nil ? "Check \(name)"
                             : "Listen to \(name) and Suggest", #selector(startSuggest))
            start.isEnabled = currentLRC != nil && listenTest == nil
        }
        sub.addItem(start)
        sub.addItem(.separator())
        let swear = menuItem("Swear Words Only (radio edits)", #selector(setSuggestSwear))
        swear.state = suggestAll ? .off : .on
        sub.addItem(swear)
        let all = menuItem("All Words That Differ (many will be mishearings)", #selector(setSuggestAll))
        all.state = suggestAll ? .on : .off
        sub.addItem(all)
        let top = NSMenuItem(title: "Suggest Lyric Fixes", action: nil, keyEquivalent: "")
        top.submenu = sub
        return top
    }

    @objc func setSuggestSwear() { suggestAll = false }
    @objc func setSuggestAll() { suggestAll = true }

    @objc func startSuggest() {
        guard let lrc = currentLRC, !model.trackID.isEmpty, currentDuration > 0 else { return }
        guard FileManager.default.fileExists(atPath: Self.whisperModel.path),
              Bundle.main.url(forAuxiliaryExecutable: "lyrics-listen-engine") != nil else {
            alert("The listening engine is missing", "Needs whisper.cpp (Homebrew) and its model in Application Support/LyricsHelper/models.")
            return
        }
        let pid = model.trackID, title = model.title
        if let audio = readableSongFile {
            suggestBusy = true
            model.syncMessage = "Finding lyric differences… (about a minute)"
            DispatchQueue.global(qos: .utility).async {
                // The file is decoded into memory and handed to the engine through a pipe.
                let pcm = self.runTool(["ffmpeg", "-nostdin", "-v", "error", "-i", audio.path, "-ac", "1",
                                        "-ar", "16000", "-f", "f32le", "-"], input: nil)
                self.runSuggest(pcm: pcm ?? Data(), lrc: lrc, pid: pid, title: title, gaps: [])
            }
            return
        }
        // Copy-protected: hear the whole song while the user plays it.
        let capture = ListenCapture(pid: pid, windows: [.init(name: "all", start: 0, end: currentDuration)])
        if let problem = capture.start() {
            alert("Couldn't start listening", problem)
            return
        }
        listenTest = capture
        listenLRC = lrc
        listenForSuggest = true
        poll()
        model.syncMessage = "● Listening for lyric differences (nothing is saved). Play the whole song."
        let a = NSAlert()
        a.messageText = "Listening to “\(title)”"
        a.informativeText = """
            This song is copy-protected, so the helper listens while you play it. Play it through \
            from the start; the suggestions appear when the song ends (or choose ♫ → Stop Listening \
            to use what has been heard so far). The audio stays in memory and is never saved.
            """
        NSApp.activate(ignoringOtherApps: true)
        a.runModal()
    }

    /// End of a listen-for-suggestions capture (song ended, changed, or Stop Listening).
    func finishSuggestCapture(_ capture: ListenCapture, lrc: URL) {
        suggestBusy = true
        model.syncMessage = "Finding lyric differences… (about a minute)"
        let pid = capture.pid, title = model.title
        DispatchQueue.global(qos: .utility).async {
            let (heard, _, _) = capture.extract()
            guard let h = heard.first, h.coverage >= 0.3 else {
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        self.suggestBusy = false
                        self.model.syncMessage = ""
                        self.alert("Not enough of “\(title)” was heard", "Play the song through, then try again. Nothing was changed.")
                    }
                }
                return
            }
            var pcm = Data()
            h.pcm.withUnsafeBytes { pcm.append(contentsOf: $0) }
            self.runSuggest(pcm: pcm, lrc: lrc, pid: pid, title: title, gaps: h.missing)
        }
    }

    /// Engine → suggest.py → window. Runs off the main thread.
    nonisolated func runSuggest(pcm: Data, lrc: URL, pid: String, title: String, gaps: [(from: Double, to: Double)]) {
        let mode = UserDefaults.standard.string(forKey: "suggestMode") == "all" ? "all" : "swear"
        var result: [String: Any]?
        if pcm.count > 16_000 * 4, let engine = Bundle.main.url(forAuxiliaryExecutable: "lyrics-listen-engine"),
           let script = Bundle.main.url(forResource: "suggest", withExtension: "py") {
            var payload = try! JSONSerialization.data(withJSONObject: [
                "model": AppDelegate.whisperModel.path, "dtw": false,
                "windows": [["name": "all", "start": 0.0, "samples": pcm.count / 4]],
            ] as [String: Any])
            payload.append(0x0A)
            payload.append(pcm)
            if let tokens = runTool([engine.path], input: payload),
               let out = runTool(["python3", script.path, lrc.path, mode], input: tokens) {
                result = try? JSONSerialization.jsonObject(with: out) as? [String: Any]
            }
        }
        DispatchQueue.main.async {
            MainActor.assumeIsolated { self.showSuggestions(result, lrc: lrc, pid: pid, title: title, mode: mode, gaps: gaps) }
        }
    }

    func showSuggestions(_ result: [String: Any]?, lrc: URL, pid: String, title: String, mode: String,
                         gaps: [(from: Double, to: Double)]) {
        suggestBusy = false
        model.syncMessage = ""
        guard let result, let list = result["suggestions"] as? [[String: Any]] else {
            alert("Couldn't compare the lyrics", "The song couldn't be transcribed. Nothing was changed.")
            return
        }
        let s = suggestions
        s.musicStatus = ""
        s.items = list.compactMap { d in
            guard let line = d["line"] as? Int, let occ = d["occurrence"] as? Int,
                  let old = d["old_text"] as? String, let new = d["new_text"] as? String,
                  let lyr = d["lyrics"] as? String, let heard = d["heard"] as? String,
                  let t = d["heard_time"] as? Double else { return nil }
            return LyricSuggestion(line: line, occurrence: occ, oldText: old, newText: new, lyrics: lyr,
                                   heard: heard, heardTime: t, p: d["p"] as? Double ?? 1)
        }
        s.title = "“\(title)”: \(s.items.count) suggestion\(s.items.count == 1 ? "" : "s") (\(mode == "all" ? "all words that differ" : "swear words only"))"
        var note = "Whisper often mishears, especially rap. Press ▶ to hear each spot before accepting. "
            + "Accept changes the lyrics file; the file as it was is kept in Application Support/LyricsHelper/Edits."
        if !gaps.isEmpty {
            note += " Not heard: " + gaps.map { "\(clock($0.from))–\(clock($0.to))" }.joined(separator: ", ") + "."
        }
        s.note = note
        s.play = { [weak self] t in
            guard let self else { return }
            let at = max(0, t - 2)
            if self.model.trackID == pid { _ = self.music.jump(to: at) } else { _ = self.music.play(persistentID: pid, at: at) }
        }
        s.ignore = { [weak s] id in
            guard let s, let i = s.items.firstIndex(where: { $0.id == id }) else { return }
            s.items[i].state = .ignored
        }
        s.accept = { [weak self, weak s] id in
            guard let self, let s, let i = s.items.firstIndex(where: { $0.id == id }) else { return }
            let item = s.items[i]
            LyricEdits.backup(lrc, pid: pid)
            let ok = (try? LyricEdits.replace(in: lrc, line: item.line, old: item.oldText, new: item.newText,
                                              lyrics: item.lyrics, heard: item.heard)) ?? false
            if ok, let original = LRCShifter.originalFile(for: lrc) {
                // Timing changes are rebuilt from the saved original: keep its words in step.
                _ = try? LyricEdits.replace(in: original, line: item.line, old: item.oldText, new: item.newText,
                                            lyrics: item.lyrics, heard: item.heard)
            }
            s.items[i].state = ok ? .accepted : .failed
            if ok {
                self.search.invalidate()
                if self.currentLRC?.standardizedFileURL == lrc.standardizedFileURL { self.reloadKeepingPosition() }
                if self.copyFixesToMusic {
                    s.musicStatus = "Copying to Music…"
                    MusicLyrics.queue.async {
                        let r = MusicLyrics.copyFixes(lrc: lrc, pid: pid)
                        DispatchQueue.main.async {
                            MainActor.assumeIsolated {
                                s.musicStatus = "Music: " + r.message
                                self.search.invalidate()
                            }
                        }
                    }
                }
            }
        }
        if suggestWindow == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 680, height: 460),
                             styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
            w.title = "Suggested Lyric Fixes"
            w.isReleasedWhenClosed = false
            w.contentView = NSHostingView(rootView: SuggestView(model: s))
            w.center()
            suggestWindow = w
        }
        NSApp.activate(ignoringOtherApps: true)
        suggestWindow?.makeKeyAndOrderFront(nil)
    }
}
