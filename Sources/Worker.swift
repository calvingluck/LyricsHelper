import Cocoa

/// Menu for the background worker (tools/worker.py): progress, start/resume, pause.
/// The worker runs as its own low-priority process (taskpolicy -b), so it keeps going if
/// the helper quits; it resumes where it left off when started again.
extension AppDelegate {
    static let supportDir = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/LyricsHelper")
    var workerPauseFile: URL { Self.supportDir.appendingPathComponent("worker.pause") }

    /// worker.json, and whether its process is still alive.
    func workerProgress() -> (info: [String: Any], running: Bool)? {
        guard let data = try? Data(contentsOf: Self.supportDir.appendingPathComponent("worker.json")),
              let info = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let pid = info["pid"] as? Int32 ?? 0
        let running = pid > 0 && info["finished"] == nil && kill(pid, 0) == 0
        return (info, running)
    }

    func workerItem() -> NSMenuItem {
        let sub = NSMenu()
        func line(_ t: String) { let i = NSMenuItem(title: t, action: nil, keyEquivalent: ""); i.isEnabled = false; sub.addItem(i) }
        let p = workerProgress()
        let running = p?.running ?? false
        let paused = FileManager.default.fileExists(atPath: workerPauseFile.path)
        if let info = p?.info {
            let totals = info["totals"] as? [String: Int] ?? [:], done = info["done"] as? [String: Int] ?? [:]
            let names = ["align": "Align plain lyrics", "transcribe": "Transcription trial", "check": "Timing check (report only)"]
            for key in ["align", "transcribe", "check"] where totals[key] != nil {
                line("\(names[key]!): \(done[key] ?? 0) of \(totals[key]!)")
            }
            if running, let cur = info["current"] as? String { line("Now: \(cur)") }
            if running, let wait = info["waiting"] as? String { line("Waiting: \(wait)") }
            if !running { line(info["finished"] != nil ? "Finished \(info["finished"]!)" : "Stopped") }
        } else {
            line("Not started")
        }
        sub.addItem(.separator())
        if running {
            sub.addItem(menuItem(paused ? "Resume" : "Pause", #selector(toggleWorkerPause)))
        } else {
            sub.addItem(menuItem(p == nil ? "Start" : "Start Again (continues where it left off)", #selector(startWorker)))
        }
        let n = timingReviewCount()
        sub.addItem(menuItem(n > 0 ? "Timing Check Results… (\(n) to review)" : "Timing Check Results…", #selector(showTimingReview)))
        sub.addItem(menuItem("Show Log", #selector(showWorkerLog)))
        let top = NSMenuItem(title: running ? (paused ? "Background Worker (paused)" : "Background Worker (running)")
                                            : "Background Worker", action: nil, keyEquivalent: "")
        top.submenu = sub
        return top
    }

    @objc func toggleWorkerPause() {
        let fm = FileManager.default
        if fm.fileExists(atPath: workerPauseFile.path) { try? fm.removeItem(at: workerPauseFile) }
        else { fm.createFile(atPath: workerPauseFile.path, contents: nil) }
    }

    @objc func startWorker() {
        guard let script = Bundle.main.url(forResource: "worker", withExtension: "py") else { NSSound.beep(); return }
        try? FileManager.default.removeItem(at: workerPauseFile)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/taskpolicy")
        p.arguments = ["-b", "/usr/bin/env", "python3", script.path]
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
        p.environment = env
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { alert("Couldn't start the background worker", error.localizedDescription) }
    }

    @objc func showWorkerLog() {
        NSWorkspace.shared.open(Self.supportDir.appendingPathComponent("worker.log"))
    }
}
