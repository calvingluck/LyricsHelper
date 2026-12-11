import Foundation

/// One searchable line. `position` is where to start the song for it (seconds into the
/// song, with any [offset:] applied); nil for plain lyrics, which have no timing.
struct IndexedLine { let position: Double?; let text: String; let folded: String }
struct IndexedSong { let pid: String; let title: String; let artist: String; let lines: [IndexedLine] }

struct SearchHit: Identifiable {
    let id: Int
    let pid: String, title: String, artist: String, text: String
    let position: Double?
}

/// Search across all the user's lyrics: .lrc files (timed) first, else the plain lyrics
/// stored in the song. Only songs in the Music library are included, since a result has
/// to be playable.
enum LyricsSearch {
    static func fold(_ s: String) -> String {
        s.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
    }

    static func buildIndex(_ songs: [MusicBridge.SearchSong]) -> [IndexedSong] {
        func timed(_ text: String) -> [IndexedLine] {
            let p = LRC.parse(text)
            return p.lines.filter { !$0.text.isEmpty }.map {
                IndexedLine(position: max(0, $0.time - p.offset), text: $0.text, folded: fold($0.text))
            }
        }
        var out: [IndexedSong] = []
        for s in songs where !s.pid.isEmpty {
            var lines: [IndexedLine] = []
            if let found = LyricsStore.findLRC(songPath: s.path, artist: s.artist, title: s.name) {
                lines = timed(found.text)
            }
            if lines.isEmpty, !s.lyrics.isEmpty {
                lines = timed(s.lyrics)          // some songs store LRC text in the lyrics field
                if lines.isEmpty {
                    lines = s.lyrics.components(separatedBy: .newlines)
                        .map { $0.trimmingCharacters(in: .whitespaces) }
                        .filter { !$0.isEmpty }
                        .map { IndexedLine(position: nil, text: $0, folded: fold($0)) }
                }
            }
            if !lines.isEmpty { out.append(IndexedSong(pid: s.pid, title: s.name, artist: s.artist, lines: lines)) }
        }
        out.sort {
            let a = $0.artist.localizedCaseInsensitiveCompare($1.artist)
            return a == .orderedSame ? $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending
                                     : a == .orderedAscending
        }
        return out
    }

    /// Matching lines, one per distinct line per song (a repeated chorus shows once, at its
    /// first time). Case and accents are ignored.
    static func search(_ query: String, in index: [IndexedSong], limit: Int = 300)
        -> (hits: [SearchHit], songs: Int, more: Bool) {
        let q = fold(query.trimmingCharacters(in: .whitespaces))
        guard q.count >= 2 else { return ([], 0, false) }
        var hits: [SearchHit] = []
        var songs = 0
        for song in index {
            var seen = Set<String>()
            var counted = false
            for line in song.lines where line.folded.contains(q) {
                guard seen.insert(line.folded).inserted else { continue }
                if hits.count == limit { return (hits, songs, true) }
                if !counted { songs += 1; counted = true }
                hits.append(SearchHit(id: hits.count, pid: song.pid, title: song.title,
                                      artist: song.artist, text: line.text, position: line.position))
            }
        }
        return (hits, songs, false)
    }
}

/// State of the search box. The index is built on the first search and kept until
/// lyrics change (Reload, or a per-song timing fix).
@MainActor
final class SearchModel: ObservableObject {
    @Published var query = "" { didSet { if query != oldValue { schedule() } } }
    @Published private(set) var hits: [SearchHit] = []
    @Published private(set) var status = ""

    var loadSongs: () -> [MusicBridge.SearchSong]? = { nil }
    var loadError: () -> String? = { nil }

    private var index: [IndexedSong]?
    private var pending: DispatchWorkItem?

    var isActive: Bool { !query.trimmingCharacters(in: .whitespaces).isEmpty }

    func invalidate() {
        index = nil
        if isActive { schedule() }
    }

    private func schedule() {
        pending?.cancel()
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        guard trimmed.count >= 2 else {
            hits = []
            status = trimmed.isEmpty ? "" : "Type at least 2 letters"
            return
        }
        if index == nil { status = "Reading your lyrics (first search takes a few seconds)…" }
        let work = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.run() } }
        pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
    }

    private func run() {
        if index == nil {
            guard MusicBridge.musicIsRunning else { hits = []; status = "Open Music to search your lyrics"; return }
            guard let songs = loadSongs() else {
                hits = []
                status = "Couldn't read your library: \(loadError() ?? "Music didn't answer")"
                return
            }
            index = LyricsSearch.buildIndex(songs)
        }
        let r = LyricsSearch.search(query, in: index ?? [])
        hits = r.hits
        if r.hits.isEmpty {
            status = "No matches in \(index?.count ?? 0) songs with lyrics"
        } else {
            let lines = r.more ? "First \(r.hits.count)" : "\(r.hits.count)"
            status = "\(lines) lines in \(r.songs) song\(r.songs == 1 ? "" : "s") — click one to play from there"
        }
    }
}
