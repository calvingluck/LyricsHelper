import Cocoa

/// "Check Timing While I Listen (test)": the user plays a song with an .lrc normally; the
/// helper hears the first and last sung lines (in memory only), transcribes them on this Mac
/// and compares where the words were heard with the lyrics file's current timing.
extension AppDelegate {
    nonisolated static let minCoverage = 0.5
    nonisolated static let whisperModel = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/LyricsHelper/models/ggml-large-v3-turbo-q5_0.bin")
    nonisolated static let listenLog = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/LyricsHelper/listen-test.log")

    func listenTestItem() -> NSMenuItem {
        if listenTest != nil {
            return listenForSuggest ? menuItem("Stop Listening and Suggest Fixes", #selector(finishListenTestFromMenu))
                : menuItem("Stop Listening (timing check)", #selector(stopListenTest))
        }
        if listenChecking {
            let item = NSMenuItem(title: "Checking the timing…", action: nil, keyEquivalent: "")
            item.isEnabled = false
            return item
        }
        let item = menuItem("Check Timing While I Listen (test)", #selector(startListenTest))
        item.isEnabled = currentLRC != nil && !model.trackID.isEmpty
        return item
    }

    func menuItem(_ title: String, _ action: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        return item
    }

    @objc func startListenTest() {
        guard let lrc = currentLRC, !model.trackID.isEmpty, currentDuration > 0 else {
            alert("Play a song with timed lyrics first", "The check compares a song's .lrc file with what Music plays.")
            return
        }
        guard FileManager.default.fileExists(atPath: Self.whisperModel.path),
              let engine = Bundle.main.url(forAuxiliaryExecutable: "lyrics-listen-engine"),
              FileManager.default.isExecutableFile(atPath: engine.path) else {
            alert("The listening engine is missing", "Needs whisper.cpp (Homebrew) and its model in Application Support/LyricsHelper/models.")
            return
        }
        let original = LRCShifter.originalFile(for: lrc) ?? lrc
        guard let windows = listenWindows(original) else {
            alert("Couldn't read the lyrics file", "No timed lines were found in \(lrc.lastPathComponent).")
            return
        }
        let capture = ListenCapture(pid: model.trackID, windows: windows)
        if let problem = capture.start() {
            alert("Couldn't start listening", problem)
            return
        }
        listenTest = capture
        listenLRC = lrc
        poll()                                    // first precise reading of Music's position
        let first = windows[0]
        model.syncMessage = model.position > first.start
            ? "● Listening (nothing is saved). Go back to the start of the song and play it to the end."
            : "● Listening (nothing is saved). Play the song through to the end."
        let a = NSAlert()
        a.messageText = "Listening to “\(model.title)”"
        a.informativeText = String(format: """
            Play the song normally from the start. The helper needs to hear %@–%@ and %@–%@; \
            pausing or skipping back is fine. The audio stays in memory and is dropped after the check; \
            nothing is recorded to disk.

            If macOS asks whether Lyrics Helper may record audio from other apps, allow it — \
            otherwise it only hears silence.
            """, clock(first.start), clock(first.end), clock(windows.last!.start), clock(windows.last!.end))
        NSApp.activate(ignoringOtherApps: true)
        a.runModal()
    }

    @objc func stopListenTest() {
        guard let capture = listenTest else { return }
        capture.stop()
        listenTest = nil
        listenForSuggest = false
        model.syncMessage = ""
    }

    @objc func finishListenTestFromMenu() { finishListenTest() }

    func clock(_ t: Double) -> String { String(format: "%d:%02d", Int(t) / 60, Int(t) % 60) }

    /// The two stretches anchor.py wants to hear for this .lrc.
    func listenWindows(_ lrc: URL) -> [ListenCapture.Window]? {
        guard let script = Bundle.main.url(forResource: "anchor", withExtension: "py"),
              let out = runTool(["python3", script.path, "--windows", lrc.path, String(currentDuration)], input: nil),
              let list = try? JSONSerialization.jsonObject(with: out) as? [[String: Any]] else { return nil }
        let windows = list.compactMap { w -> ListenCapture.Window? in
            guard let n = w["name"] as? String, let s = w["start"] as? Double, let e = w["end"] as? Double else { return nil }
            return ListenCapture.Window(name: n, start: s, end: e)
        }
        return windows.isEmpty ? nil : windows
    }

    /// Runs a command (found on Homebrew's PATH), feeding `input`; returns stdout if it succeeded.
    nonisolated func runTool(_ args: [String], input: Data?, env extra: [String: String] = [:]) -> Data? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: args[0].hasPrefix("/") ? args[0] : "/usr/bin/env")
        p.arguments = args[0].hasPrefix("/") ? Array(args.dropFirst()) : args
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
        for (k, v) in extra { env[k] = v }
        p.environment = env
        let stdin = Pipe(), stdout = Pipe()
        p.standardInput = stdin
        p.standardOutput = stdout
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        let reader = DispatchQueue(label: "tool-out")
        var output = Data()
        let done = DispatchSemaphore(value: 0)
        reader.async { output = stdout.fileHandleForReading.readDataToEndOfFile(); done.signal() }
        if let input { try? stdin.fileHandleForWriting.write(contentsOf: input) }
        try? stdin.fileHandleForWriting.close()
        done.wait()
        p.waitUntilExit()
        return p.terminationStatus == 0 ? output : nil
    }

    /// Called on every poll while listening.
    func listenObserve(_ now: MusicBridge.NowPlaying?, host: Double) {
        guard let capture = listenTest else { return }
        let same = now != nil && now!.persistentID == capture.pid && now!.state != "stopped"
        capture.observe(host: host, position: same ? now!.position : 0, playing: same && now!.state == "playing")
        let levels = capture.levels
        if levels.seconds > 20 && levels.peak < 0.0001 {
            stopListenTest()
            listenLogLine(["result": "silent", "seconds": levels.seconds, "processes": capture.audioProcesses])
            alert("The helper heard only silence",
                  """
                  Music was playing, but its audio reached the helper as silence, so the check stopped.

                  Either recording permission is off (System Settings → Privacy & Security → \
                  Screen & System Audio Recording → Lyrics Helper), or macOS/Music blocks listening to \
                  this copy-protected song. As designed, the helper doesn't try to get around that. \
                  Trying a song you own as a plain file tells the two apart.
                  """)
            return
        }
        let end = capture.windows.map(\.end).max() ?? 0
        if !same || (now!.state == "playing" && now!.position > end + 1.5) { finishListenTest() }
    }

    func finishListenTest() {
        guard let capture = listenTest, let lrc = listenLRC else { return }
        capture.stop()
        listenTest = nil
        if listenForSuggest {
            listenForSuggest = false
            finishSuggestCapture(capture, lrc: lrc)
            return
        }
        listenChecking = true
        model.syncMessage = "Checking the timing… (about half a minute)"
        let label = songLabel(lrc)
        let original = LRCShifter.originalFile(for: lrc) ?? lrc
        let duration = currentDuration
        let engine = Bundle.main.url(forAuxiliaryExecutable: "lyrics-listen-engine")!
        let script = Bundle.main.url(forResource: "anchor", withExtension: "py")!
        DispatchQueue.global(qos: .utility).async {
            let (heard, spread, runs) = capture.extract()
            // Gaps are fine as long as enough is heard: the matcher needs ≥ 2 clear lines that agree.
            let usable = heard.filter { $0.coverage >= Self.minCoverage }
            let peak = usable.flatMap { $0.pcm }.reduce(Float(0)) { max($0, abs($1)) }
            var info: [String: Any] = [
                "song": label, "spread": spread, "peak": peak,
                "coverage": Dictionary(uniqueKeysWithValues: heard.map { ($0.window.name, ($0.coverage * 1000).rounded() / 1000) }),
                "missing": Dictionary(uniqueKeysWithValues: heard.map { h in
                    (h.window.name, h.missing.map { [($0.from * 10).rounded() / 10, ($0.to * 10).rounded() / 10] }) }),
                "runs": runs,
            ]
            var anchorJSON: URL?
            if usable.first?.window.name == "start", peak >= 0.0001 {
                // Audio goes to the engine through a pipe: never to disk.
                var payload = Data()
                let header: [String: Any] = [
                    "model": Self.whisperModel.path,
                    "windows": usable.map { ["name": $0.window.name, "start": $0.window.start, "samples": $0.pcm.count] },
                ]
                payload.append(try! JSONSerialization.data(withJSONObject: header))
                payload.append(0x0A)
                for h in usable { h.pcm.withUnsafeBytes { payload.append(contentsOf: $0) } }
                let tokens = self.runTool([engine.path], input: payload)
                payload = Data()                                     // drop the audio
                if var t = tokens.flatMap({ try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }) {
                    info["tokens"] = t.mapValues { ($0 as? [Any])?.count ?? 0 }
                    t["duration"] = duration
                    let out = FileManager.default.temporaryDirectory.appendingPathComponent("listen-\(UUID().uuidString).json")
                    let tokenData = try! JSONSerialization.data(withJSONObject: t)
                    if self.runTool(["python3", script.path, "--tokens", original.path], input: tokenData,
                                    env: ["ANCHOR_OUT": out.path]) != nil { anchorJSON = out }
                } else { info["engine"] = "failed" }
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self.showListenResult(lrc: lrc, label: label, heard: heard, info: info, anchorJSON: anchorJSON) }
            }
        }
    }

    func showListenResult(lrc: URL, label: String, heard: [ListenCapture.Heard], info: [String: Any], anchorJSON: URL?) {
        listenChecking = false
        model.syncMessage = ""
        var info = info
        defer {
            if let anchorJSON { try? FileManager.default.removeItem(at: anchorJSON) }
            listenLogLine(info)
        }
        guard heard.first.map({ $0.coverage >= Self.minCoverage }) == true else {
            info["result"] = "incomplete"
            let missing = heard.flatMap { $0.missing }.map { "\(clock($0.from))–\(clock($0.to))" }
            alert("Not enough of “\(label)” was heard",
                  "Missed: \(missing.joined(separator: ", ")). Play the song from the start to past \(clock(heard.last?.window.end ?? 0)). Nothing was changed.")
            return
        }
        if (info["peak"] as? Float ?? 0) < 0.0001 {
            info["result"] = "silent"
            alert("The helper heard only silence", "Nothing was changed. See System Settings → Privacy & Security → Screen & System Audio Recording.")
            return
        }
        if let anchorJSON, let data = try? Data(contentsOf: anchorJSON),
           let r = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            for name in ["start", "end"] {
                if let w = r[name] as? [String: Any], let lines = w["lines"] as? [[String: Any]] {
                    info["matched_" + name] = lines.map { [$0["lrc"] ?? 0, $0["offset"] ?? 0] }
                }
            }
        }
        guard let anchorJSON, let data = try? Data(contentsOf: anchorJSON),
              let r = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let (heardMapping, detail) = AppDelegate.autoMapping(fromAnchorJSON: anchorJSON) else {
            info["result"] = "no-match"
            alert("Couldn't match the lyrics to what was heard", "Too few lines were recognized clearly. Nothing was changed.")
            return
        }
        // Compare with the file's current timing at the same lines.
        let current = LRCShifter.mapping(for: lrc)
        let isAuto = LRCShifter.records().first { $0.lrc.standardizedFileURL == lrc.standardizedFileURL }?.isAuto ?? false
        let yours = !current.points.isEmpty && !isAuto ? "Your Option-click sync"
            : current.isIdentity ? "The lyrics file (as downloaded)"
            : isAuto ? "The earlier automatic sync" : "Your Sooner/Later adjustment"
        func later(_ x: Double) -> String {
            abs(x) < 0.05 ? "on time" : String(format: "%.2f s %@", abs(x), x > 0 ? "later" : "earlier")
        }
        var heardRows: [String] = [], yourRows: [String] = [], diffs: [Double] = []
        for name in ["start", "end"] {
            guard let w = r[name] as? [String: Any], let d = w["offset"] as? Double,
                  let a = w["lrc_time"] as? Double else { continue }
            let mine = current.scale * a - current.shift - a        // written − original
            let where_ = "\(name == "start" ? "first verse" : "last verse") (\(clock(a)))"
            heardRows.append("   • \(where_): \(later(d))")
            yourRows.append("   • \(where_): \(later(mine))")
            diffs.append(d - mine)
            info[name] = ["lrc": a, "heard": d, "current": mine]
        }
        info["result"] = "ok"
        info["detail"] = detail
        let worst = diffs.map(abs).max() ?? 0
        let close = worst <= 0.25
        var text = "Compared with the times written in the downloaded lyrics file, the singing was heard:\n"
            + heardRows.joined(separator: "\n")
            + "\n\n\(yours) shows the lyrics:\n" + yourRows.joined(separator: "\n") + "\n\n"
        if close {
            text += String(format: "They agree within %.2f s, so your current timing is already right.", worst)
        } else {
            let moves = diffs.map { later($0) }.joined(separator: " / ")
            text += "Switching would show the lyrics \(moves) than now (first / last verse)."
        }
        var notes: [String] = []
        if heard.count > 1 && heard[1].coverage < Self.minCoverage { notes.append("Too little of the end was heard, so only the start was checked.") }
        let gaps = heard.flatMap { $0.missing }.map { "\(clock($0.from))–\(clock($0.to))" }
        if !gaps.isEmpty { notes.append("Not heard: \(gaps.joined(separator: ", ")).") }
        if model.userOffset != 0 {
            notes.append(String(format: "Your All Songs adjustment (%+.1f s) still applies on top, either way.", model.userOffset))
        }
        notes.append(current.points.isEmpty
            ? "You can undo a switch with ♫ → Timing → Reset This Song."
            : "If you switch, your Option-click sync is kept: ♫ → Synced by Hand → Restore my hand sync brings it back.")
        let a = NSAlert()
        a.messageText = close ? "“\(label)”: your timing is already right"
            : String(format: "“%@”: lyrics are off by up to %.1f s", label, worst)
        a.informativeText = text + "\n\n" + notes.joined(separator: "\n") + "\n\nThe audio has been discarded."
        let keepTitle = "Keep " + (yours.hasPrefix("Your Option") ? "My Option-click Sync" : "Current Timing")
        let switchTitle = "Switch to the Heard Timing"
        // The recommended choice is the default (Return) button.
        for t in close ? [keepTitle, switchTitle] : [switchTitle, keepTitle] { a.addButton(withTitle: t) }
        NSApp.activate(ignoringOtherApps: true)
        let choice = a.runModal()
        let chosenSwitch = (choice == .alertFirstButtonReturn) == !close
        if chosenSwitch {
            do {
                try LRCShifter.applyAuto(lrc, heardMapping)
                search.invalidate()
                if currentLRC?.standardizedFileURL == lrc.standardizedFileURL { reloadKeepingPosition() }
                info["applied"] = true
            } catch { alert("Couldn't save the new timing", error.localizedDescription) }
        }
    }

    /// One line per check (numbers only, never audio), for comparing results later.
    func listenLogLine(_ info: [String: Any]) {
        var line = info
        line["date"] = ISO8601DateFormatter().string(from: Date())
        guard let d = try? JSONSerialization.data(withJSONObject: line, options: [.sortedKeys]) else { return }
        let url = Self.listenLog
        if !FileManager.default.fileExists(atPath: url.path) { FileManager.default.createFile(atPath: url.path, contents: nil) }
        if let h = try? FileHandle(forWritingTo: url) {
            h.seekToEndOfFile()
            h.write(d + Data("\n".utf8))
            try? h.close()
        }
    }
}
