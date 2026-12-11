import Cocoa

/// "Copy accepted fixes to Music": carries the lyric fixes accepted in Suggest Lyric Fixes into
/// the song's plain lyrics field in Music (Get Info → Lyrics), so Music and a synced iPhone show
/// the corrected words. Plain text only: Music can't use timing.
///
/// Only changes the user accepted are copied, never an .lrc wholesale (downloaded .lrc files
/// often use another transcription than the lyrics in Music). Safeguards:
/// - songs whose lyrics field is empty are left alone (own text could hide Apple Music's
///   timed lyrics for a subscriber);
/// - Music's lines must line up one-to-one with the .lrc's lines, each reading either the
///   old or the new words, or nothing is changed (all or nothing);
/// - only the changed lines are replaced: line breaks, blank lines and the other lines stay
///   exactly as they were;
/// - the field as it was is saved once, before the first change, in
///   Application Support/LyricsHelper/LyricsFieldBackup/<persistent ID>.json; Restore puts it back;
/// - the write names the song by persistent ID AND checks its name, then reads the field back
///   to verify; every change is logged in LyricsFieldBackup/changes.log.
enum MusicLyrics {
    static let support = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/LyricsHelper")
    static let backupFolder = support.appendingPathComponent("LyricsFieldBackup")

    struct Field { var pid, name, artist, kind, lyrics: String }

    enum Plan: Equatable {
        case update(String, changed: Int)
        case unchanged           // Music already has the fixed words
        case noFixes             // the .lrc has no accepted changes
        case emptyField
        case mismatch(String)
    }

    // MARK: Pure parts (tested by --music-lyrics-plan)

    /// Words of each time-stamped line of an .lrc, in order (blank lines included).
    static func lrcBodies(_ text: String) -> [String] {
        text.components(separatedBy: "\n").compactMap { raw in
            let line = raw.hasSuffix("\r") ? String(raw.dropLast()) : raw
            let ns = line as NSString
            guard let m = LyricEdits.prefix.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)) else { return nil }
            return ns.substring(from: m.range.length).trimmingCharacters(in: .whitespaces)
        }
    }

    static func norm(_ s: String) -> String {
        s.replacingOccurrences(of: "\u{2019}", with: "'")
            .components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
    }

    /// Splits text into lines, each with the line break that followed it ("\r", "\n", "\r\n" or "").
    static func splitKeepingBreaks(_ text: String) -> [(line: String, brk: String)] {
        var out: [(String, String)] = []
        var cur = ""
        for ch in text {
            if ch == "\r\n" || ch == "\r" || ch == "\n" { out.append((cur, String(ch))); cur = "" } else { cur.append(ch) }
        }
        out.append((cur, ""))
        return out
    }

    /// Works out Music's new lyrics from the .lrc before (`before`) and after (`after`) the
    /// accepted fixes. Nothing partial: any line that doesn't line up → .mismatch.
    static func plan(field: String, before: [String], after: [String]) -> Plan {
        guard before.count == after.count else { return .mismatch("The .lrc has a different number of lines than before the fixes.") }
        let pairs = zip(before, after).filter { !norm($0.0).isEmpty || !norm($0.1).isEmpty }
        guard pairs.contains(where: { norm($0.0) != norm($0.1) }) else { return .noFixes }
        if field.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return .emptyField }
        var lines = splitKeepingBreaks(field)
        let filled = lines.indices.filter { !norm(lines[$0].line).isEmpty }
        guard filled.count == pairs.count else {
            return .mismatch("Music's lyrics have \(filled.count) lines and the .lrc has \(pairs.count), so they can't be matched line by line.")
        }
        var changed = 0
        for (k, (b, a)) in zip(filled, pairs) {
            let f = norm(lines[k].line)
            if f == norm(a) { continue }
            if f == norm(b) {
                let lead = String(lines[k].line.prefix { $0 == " " || $0 == "\t" })
                let trail = String(lines[k].line.reversed().prefix { $0 == " " || $0 == "\t" }.reversed())
                lines[k].line = lead + a + trail
                changed += 1
            } else {
                let expected = norm(a) == norm(b) ? "“\(b)”" : "“\(b)” or “\(a)”"
                return .mismatch("Music's line “\(lines[k].line)” doesn't read \(expected).")
            }
        }
        return changed == 0 ? .unchanged : .update(lines.map { $0.line + $0.brk }.joined(), changed: changed)
    }

    // MARK: Talking to Music (through tools/lyrics_field.js; call off the main thread)

    static func script() -> String? { Bundle.main.path(forResource: "lyrics_field", ofType: "js") }

    private static func osascript(_ args: [String]) -> String? {
        guard let js = script() else { return "lyrics_field.js is missing from the app" }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        p.arguments = ["-l", "JavaScript", js] + args
        let err = Pipe()
        p.standardError = err
        p.standardOutput = FileHandle.nullDevice
        do { try p.run() } catch { return "couldn't run osascript" }
        let e = err.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        if p.terminationStatus == 0 { return nil }
        return String(data: e, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "osascript failed"
    }

    private static func temp(_ name: String) -> URL {
        let dir = support.appendingPathComponent("tmp")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent(UUID().uuidString + "-" + name)
    }

    private static func parseField(_ url: URL) -> Field? {
        guard let d = try? Data(contentsOf: url),
              let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return nil }
        func s(_ k: String) -> String { j[k] as? String ?? "" }
        return Field(pid: s("pid"), name: s("name"), artist: s("artist"), kind: s("kind"), lyrics: s("lyrics"))
    }

    static func read(pid: String) -> Result<Field, MusicLyricsError> {
        let out = temp("get.json")
        defer { try? FileManager.default.removeItem(at: out) }
        if let e = osascript(["get", pid, out.path]) { return .failure(.init("Couldn't read the song from Music: \(e)")) }
        guard let f = parseField(out), f.pid.uppercased() == pid.uppercased() else { return .failure(.init("Music gave an unexpected answer.")) }
        return .success(f)
    }

    /// Writes the field and verifies it by reading it back.
    static func write(pid: String, name: String, text: String) -> Result<Field, MusicLyricsError> {
        let inURL = temp("set.txt"), out = temp("set.json")
        defer { for u in [inURL, out] { try? FileManager.default.removeItem(at: u) } }
        do { try text.write(to: inURL, atomically: true, encoding: .utf8) } catch { return .failure(.init("Couldn't prepare the text.")) }
        if let e = osascript(["set", pid, inURL.path, name, out.path]) { return .failure(.init("Music refused the change: \(e)")) }
        guard let f = parseField(out) else { return .failure(.init("Couldn't read the lyrics back from Music.")) }
        guard sameText(f.lyrics, text) else { return .failure(.init("Music's lyrics don't read back as written.")) }
        return .success(f)
    }

    /// Equal apart from the kind of line breaks (Music stores "\r").
    static func sameText(_ a: String, _ b: String) -> Bool {
        func n(_ s: String) -> String { s.replacingOccurrences(of: "\r\n", with: "\r").replacingOccurrences(of: "\n", with: "\r") }
        return n(a) == n(b)
    }

    // MARK: Backup and log

    static func backupURL(pid: String) -> URL { backupFolder.appendingPathComponent(pid.uppercased() + ".json") }

    /// Saves the field as it is now, unless a backup already exists (the first one is kept).
    static func backupOnce(_ f: Field) -> Bool {
        let url = backupURL(pid: f.pid)
        if FileManager.default.fileExists(atPath: url.path) { return true }
        try? FileManager.default.createDirectory(at: backupFolder, withIntermediateDirectories: true)
        let iso = ISO8601DateFormatter().string(from: Date())
        let obj: [String: Any] = ["pid": f.pid, "name": f.name, "artist": f.artist, "kind": f.kind, "saved": iso, "lyrics": f.lyrics]
        guard let d = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]),
              (try? d.write(to: url, options: .atomic)) != nil,
              let back = try? Data(contentsOf: url),
              let j = try? JSONSerialization.jsonObject(with: back) as? [String: Any],
              j["lyrics"] as? String == f.lyrics else { return false }
        return true
    }

    static func savedLyrics(pid: String) -> String? {
        guard let d = try? Data(contentsOf: backupURL(pid: pid)),
              let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return nil }
        return j["lyrics"] as? String
    }

    static func log(_ line: String) {
        try? FileManager.default.createDirectory(at: backupFolder, withIntermediateDirectories: true)
        let url = backupFolder.appendingPathComponent("changes.log")
        let stamp = ISO8601DateFormatter().string(from: Date())
        let data = Data("\(stamp) \(line)\n".utf8)
        if let h = try? FileHandle(forWritingTo: url) { h.seekToEndOfFile(); h.write(data); try? h.close() }
        else { try? data.write(to: url) }
    }

    // MARK: Operations (call off the main thread; one at a time)

    static let queue = DispatchQueue(label: "music-lyrics")

    /// Copies the fixes accepted for `lrc` into the lyrics field of song `pid`. Returns a message.
    static func copyFixes(lrc: URL, pid: String) -> (ok: Bool, message: String) {
        guard let beforeURL = LyricEdits.before(for: lrc),
              let beforeText = try? String(contentsOf: beforeURL, encoding: .utf8),
              let afterText = try? String(contentsOf: lrc, encoding: .utf8) else {
            return (false, "No accepted fixes for this song.")
        }
        let f: Field
        switch read(pid: pid) {
        case .failure(let e): return (false, e.message)
        case .success(let v): f = v
        }
        switch plan(field: f.lyrics, before: lrcBodies(beforeText), after: lrcBodies(afterText)) {
        case .noFixes: return (true, "No accepted fixes to copy.")
        case .unchanged: return (true, "Music already has the fixed words.")
        case .emptyField:
            return (false, "Music has no lyrics for this song, so none were added (they could hide Apple Music's own timed lyrics).")
        case .mismatch(let why): return (false, "Music's lyrics weren't changed: \(why)")
        case .update(let text, let n):
            guard backupOnce(f) else { return (false, "Couldn't save a backup of Music's lyrics, so nothing was changed.") }
            switch write(pid: pid, name: f.name, text: text) {
            case .failure(let e):
                log("FAILED \(pid) “\(f.artist) — \(f.name)”: \(e.message)")
                return (false, e.message)
            case .success:
                log("copied \(n) fixed line\(n == 1 ? "" : "s") \(pid) “\(f.artist) — \(f.name)”")
                return (true, "Music's lyrics updated (\(n) line\(n == 1 ? "" : "s")).")
            }
        }
    }

    /// Puts back the lyrics field as it was before the first change.
    static func restore(pid: String) -> (ok: Bool, message: String) {
        guard let saved = savedLyrics(pid: pid) else { return (false, "No saved copy of this song's lyrics.") }
        let f: Field
        switch read(pid: pid) {
        case .failure(let e): return (false, e.message)
        case .success(let v): f = v
        }
        if sameText(f.lyrics, saved) { return (true, "Music already has the lyrics as they were.") }
        switch write(pid: pid, name: f.name, text: saved) {
        case .failure(let e): return (false, e.message)
        case .success:
            log("restored \(pid) “\(f.artist) — \(f.name)”")
            return (true, "Music's lyrics are back as they were.")
        }
    }
}

struct MusicLyricsError: Error {
    let message: String
    init(_ m: String) { message = m }
}

extension AppDelegate {
    /// Copy accepted fixes to Music right after Accept (on by default).
    var copyFixesToMusic: Bool {
        get { UserDefaults.standard.object(forKey: "copyFixesToMusic") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "copyFixesToMusic") }
    }

    func musicLyricsItem() -> NSMenuItem {
        let sub = NSMenu()
        let auto = menuItem("Copy Accepted Fixes to Music Automatically", #selector(toggleCopyFixes))
        auto.state = copyFixesToMusic ? .on : .off
        sub.addItem(auto)
        let n = LyricEdits.index().count
        let all = menuItem("Copy All Accepted Fixes to Music Now (\(n) song\(n == 1 ? "" : "s"))", #selector(copyAllFixes))
        all.isEnabled = n > 0
        sub.addItem(all)
        sub.addItem(.separator())
        let pid = model.trackID
        let restore = menuItem(model.title.isEmpty ? "Restore Music's Lyrics for This Song"
                               : "Restore Music's Lyrics for “\(model.title)”", #selector(restoreMusicLyrics))
        restore.isEnabled = !pid.isEmpty && MusicLyrics.savedLyrics(pid: pid) != nil
        sub.addItem(restore)
        let top = NSMenuItem(title: "Lyrics in Music", action: nil, keyEquivalent: "")
        top.submenu = sub
        return top
    }

    @objc func toggleCopyFixes() { copyFixesToMusic.toggle() }

    @objc func copyAllFixes() {
        let entries = LyricEdits.index()
        MusicLyrics.queue.async {
            var lines: [String] = []
            for (path, e) in entries.sorted(by: { $0.key < $1.key }) {
                let name = URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
                guard let pid = e.pid else { lines.append("\(name): song not known (accept a fix again)"); continue }
                let r = MusicLyrics.copyFixes(lrc: URL(fileURLWithPath: path), pid: pid)
                lines.append("\(name): \(r.message)")
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self.search.invalidate()
                    self.alert("Copy Accepted Fixes to Music", lines.joined(separator: "\n"))
                }
            }
        }
    }

    @objc func restoreMusicLyrics() {
        let pid = model.trackID, title = model.title
        guard !pid.isEmpty else { return }
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = "Restore Music's lyrics for “\(title)”?"
        a.informativeText = "Music's plain lyrics for this song go back to how they were before the helper first changed them. The .lrc file is not changed."
        a.addButton(withTitle: "Restore")
        a.addButton(withTitle: "Cancel")
        guard a.runModal() == .alertFirstButtonReturn else { return }
        MusicLyrics.queue.async {
            let r = MusicLyrics.restore(pid: pid)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self.search.invalidate()
                    self.alert(r.ok ? "Done" : "Not restored", r.message)
                }
            }
        }
    }
}
