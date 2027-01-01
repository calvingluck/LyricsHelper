import Cocoa

/// Talks to Apple's Music app through its scripting interface.
/// It reads what is playing. It changes playback only when the user clicks a lyric
/// (jump to that line, or play a search result); it never changes the library.
@MainActor
final class MusicBridge {
    struct NowPlaying: Equatable {
        var state: String          // "playing", "paused", "stopped", ...
        var position: Double       // seconds
        var persistentID: String
        var name: String
        var artist: String
        var album: String
        var duration: Double
        var path: String           // POSIX path of the song file, "" for streamed tracks
    }

    /// A library song for lyrics search: its stored (plain) lyrics come along in the same request.
    struct SearchSong {
        var pid: String, name: String, artist: String, path: String, lyrics: String
    }

    struct LibrarySong {
        var name: String, artist: String, album: String, duration: Double, path: String, kind: String
    }

    private(set) var lastError: String?
    private var compiled: [String: NSAppleScript] = [:]

    static var musicIsRunning: Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.Music").isEmpty
    }

    private static let pollSource = """
    tell application "Music"
        set playerState to (player state as text)
        if playerState is "stopped" then return "stopped"
        set t to current track
        set loc to ""
        try
            set loc to POSIX path of ((location of t) as alias)
        end try
        set dur to 0
        try
            set dur to duration of t
        end try
        set pos to 0
        try
            set pos to player position
        end try
        return {playerState, pos, persistent ID of t, name of t, artist of t, album of t, dur, loc}
    end tell
    """

    private static let lyricsSource = """
    tell application "Music" to get lyrics of current track
    """

    private static let librarySource = """
    tell application "Music"
        tell library playlist 1
            set ns to name of every file track
            set ars to artist of every file track
            set als to album of every file track
            set ds to duration of every file track
            set ks to kind of every file track
            set ls to location of every file track
        end tell
        return {ns, ars, als, ds, ks, ls}
    end tell
    """

    private static let searchSource = """
    tell application "Music"
        tell library playlist 1
            set ids to persistent ID of every file track
            set ns to name of every file track
            set ars to artist of every file track
            set ls to location of every file track
            set lys to lyrics of every file track
        end tell
        return {ids, ns, ars, ls, lys}
    end tell
    """

    /// True while a request to Music is in flight. AppleScript spins the run loop while it
    /// waits (e.g. during the first-launch permission prompt), so timers can fire meanwhile;
    /// overlapping requests are skipped instead of nested.
    private(set) var busy = false

    private func run(_ source: String, cache: Bool = true) -> NSAppleEventDescriptor? {
        // Never start Music ourselves: scripting a closed app would launch it.
        guard Self.musicIsRunning, !busy else { return nil }
        if cache, compiled[source] == nil { compiled[source] = NSAppleScript(source: source) }
        guard let script = cache ? compiled[source] : NSAppleScript(source: source) else { return nil }
        busy = true
        defer { busy = false }
        var error: NSDictionary?
        let result = script.executeAndReturnError(&error)
        if let error {
            lastError = (error[NSAppleScript.errorMessage] as? String) ?? "Couldn't talk to Music"
            return nil
        }
        lastError = nil
        return result
    }

    func poll() -> NowPlaying? {
        guard let d = run(Self.pollSource) else { return nil }
        if d.numberOfItems < 8 {
            return NowPlaying(state: d.stringValue ?? "stopped", position: 0, persistentID: "",
                              name: "", artist: "", album: "", duration: 0, path: "")
        }
        func s(_ i: Int) -> String { d.atIndex(i)?.stringValue ?? "" }
        func n(_ i: Int) -> Double {
            guard let item = d.atIndex(i) else { return 0 }
            let v = item.doubleValue
            return v != 0 ? v : (Double(item.stringValue ?? "") ?? 0)
        }
        return NowPlaying(state: s(1), position: n(2), persistentID: s(3), name: s(4),
                          artist: s(5), album: s(6), duration: n(7), path: s(8))
    }

    private static func seconds(_ t: Double) -> String { String(format: "%.3f", max(0, t)) }

    /// Moves the current song to `position` seconds and makes sure it is playing.
    @discardableResult
    func jump(to position: Double) -> Bool {
        run("""
        tell application "Music"
            set player position to \(Self.seconds(position))
            if player state is not playing then play
        end tell
        """, cache: false) != nil
    }

    /// Pauses Music if it is playing (before a loop or a mix is played from the files).
    func pause() {
        _ = run("tell application \"Music\" to if player state is playing then pause")
    }

    /// Plays a library song (by persistent ID) from `position` seconds.
    @discardableResult
    func play(persistentID pid: String, at position: Double) -> Bool {
        guard !pid.isEmpty, pid.allSatisfy({ $0.isHexDigit }) else { return false }
        // A seek sent while the song is still loading is ignored, so wait until it is playing
        // and set the position again until it holds (up to ~3 s).
        let target = Self.seconds(position)
        let seek = position > 0 ? """
            repeat 30 times
                try
                    if player state is playing and persistent ID of current track is "\(pid)" then
                        set player position to \(target)
                        delay 0.1
                        if (player position) ≥ \(target) - 1 then exit repeat
                    end if
                end try
                delay 0.1
            end repeat
        """ : ""
        return run("""
        tell application "Music"
            play (first track of library playlist 1 whose persistent ID is "\(pid)")
            \(seek)
        end tell
        """, cache: false) != nil
    }

    /// Every file song with its persistent ID, file path and stored lyrics, in one request.
    func searchSongs() -> [SearchSong]? {
        guard let d = run(Self.searchSource), d.numberOfItems >= 5,
              let ids = d.atIndex(1), let ns = d.atIndex(2), let ars = d.atIndex(3),
              let ls = d.atIndex(4), let lys = d.atIndex(5) else { return nil }
        let count = ids.numberOfItems
        guard count > 0 else { return [] }
        return (1...count).map { i in
            SearchSong(pid: ids.atIndex(i)?.stringValue ?? "",
                       name: ns.atIndex(i)?.stringValue ?? "",
                       artist: ars.atIndex(i)?.stringValue ?? "",
                       path: ls.atIndex(i)?.fileURLValue?.path ?? "",
                       lyrics: lys.atIndex(i)?.stringValue ?? "")
        }
    }

    /// Plain (untimed) lyrics stored in the current song, if any.
    func plainLyricsOfCurrentTrack() -> String? {
        guard let text = run(Self.lyricsSource)?.stringValue?
            .trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        return text
    }

    /// Every file-based song in the library (used for the "missing lyrics" export).
    func librarySongs() -> [LibrarySong]? {
        guard let d = run(Self.librarySource), d.numberOfItems >= 6,
              let ns = d.atIndex(1), let ars = d.atIndex(2), let als = d.atIndex(3),
              let ds = d.atIndex(4), let ks = d.atIndex(5), let ls = d.atIndex(6) else { return nil }
        var songs: [LibrarySong] = []
        let count = ns.numberOfItems
        guard count > 0 else { return [] }
        for i in 1...count {
            let path = ls.atIndex(i)?.fileURLValue?.path ?? ""
            songs.append(LibrarySong(name: ns.atIndex(i)?.stringValue ?? "",
                                     artist: ars.atIndex(i)?.stringValue ?? "",
                                     album: als.atIndex(i)?.stringValue ?? "",
                                     duration: ds.atIndex(i)?.doubleValue ?? 0,
                                     path: path,
                                     kind: ks.atIndex(i)?.stringValue ?? ""))
        }
        return songs
    }
}
