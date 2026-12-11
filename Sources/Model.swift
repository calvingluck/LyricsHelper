import Foundation
import AppKit
import Combine

/// What the lyrics window shows. Position is extrapolated between Music polls,
/// so the highlight moves smoothly without asking Music many times a second.
@MainActor
final class LyricsModel: ObservableObject {
    @Published var title = ""
    @Published var artist = ""
    @Published var lines: [LyricLine] = []
    @Published var plain: String?
    @Published var current = -1
    @Published var status = "Waiting for Music…"
    @Published var source = ""          // where the lyrics came from
    /// Full Lyrics & Search mode (scrollable, clickable) instead of the compact 5 lines.
    @Published var fullMode = UserDefaults.standard.bool(forKey: "fullMode")
    /// Bumped when the full list should scroll back to the current line.
    @Published var followToken = 0
    /// When the user last scrolled the full list; auto-follow pauses for a few seconds after.
    var lastUserScroll = Date.distantPast

    /// Timing buttons across the top of the window.
    @Published var showTimingBar = UserDefaults.standard.object(forKey: "showTimingBar") as? Bool ?? true {
        didSet { UserDefaults.standard.set(showTimingBar, forKey: "showTimingBar") }
    }
    /// What the timing buttons adjust: "song" (this song's .lrc) or "all" (every song).
    @Published var timingScope = UserDefaults.standard.string(forKey: "timingScope") ?? "song" {
        didSet { UserDefaults.standard.set(timingScope, forKey: "timingScope") }
    }
    /// This song's .lrc shift (positive = lyrics sooner), and whether it has an .lrc to shift.
    @Published var songShift = 0.0
    @Published var canShiftSong = false
    /// Stretch from a two-point Option-click sync (1 = none).
    @Published var songScale = 1.0
    /// Result of the last Option-click sync, shown under the lyrics.
    @Published var syncMessage = ""
    /// Whether the pointer is over the lyrics window (set by the app).
    var pointerInside: () -> Bool = { false }
    /// Auto-follow waits while you read ahead: 4 s after a scroll, and for as long as the
    /// pointer stays over the window after a scroll (e.g. waiting to ⌥-click a line), or ⌥ is held.
    var shouldFollow: Bool {
        if NSEvent.modifierFlags.contains(.option) { return false }
        if lastUserScroll != .distantPast && pointerInside() { return false }
        return Date().timeIntervalSince(lastUserScroll) > 4
    }

    @Published var fontSize: Double {
        didSet { UserDefaults.standard.set(fontSize, forKey: "fontSize") }
    }
    /// User nudge in seconds; positive shows lyrics earlier.
    @Published var userOffset: Double {
        didSet { UserDefaults.standard.set(userOffset, forKey: "userOffset"); tick() }
    }

    var lrcOffset = 0.0
    private(set) var trackID = ""
    private var playing = false
    private var basePosition = 0.0
    private var baseTime = Date()

    init() {
        let d = UserDefaults.standard
        fontSize = d.object(forKey: "fontSize") as? Double ?? 22
        userOffset = d.object(forKey: "userOffset") as? Double ?? 0
    }

    var position: Double { playing ? basePosition + Date().timeIntervalSince(baseTime) : basePosition }

    func sync(position: Double, playing: Bool) {
        basePosition = position
        baseTime = Date()
        self.playing = playing
        tick()
    }

    func setTrack(id: String, title: String, artist: String) {
        trackID = id
        self.title = title
        self.artist = artist
        lines = []; plain = nil; current = -1; lrcOffset = 0; source = ""
        songShift = 0; canShiftSong = false; songScale = 1
    }

    func clear(status: String) {
        trackID = ""; title = ""; artist = ""; lines = []; plain = nil; current = -1; source = ""
        songShift = 0; canShiftSong = false; songScale = 1; syncMessage = ""
        self.status = status
        playing = false
    }

    func tick() {
        if lastUserScroll != .distantPast && shouldFollow {
            lastUserScroll = .distantPast
            followToken += 1           // done reading ahead: catch up with the song
        }
        guard !lines.isEmpty else { return }
        let i = LRC.index(of: position + lrcOffset + userOffset, in: lines)
        if i != current { current = i }
    }
}
