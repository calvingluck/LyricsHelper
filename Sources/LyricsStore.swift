import Foundation

/// Finds lyrics the user has supplied ("bring your own lyrics"). Nothing is downloaded.
enum LyricsStore {
    /// ~/Library/Application Support/LyricsHelper/Lyrics — drop "Artist - Title.lrc" files here.
    static var folder: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let url = base.appendingPathComponent("LyricsHelper/Lyrics", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static func safeName(_ s: String) -> String {
        s.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: ":", with: "_")
            .trimmingCharacters(in: .whitespaces)
    }

    /// Places an .lrc file may live for a song, in priority order.
    static func candidates(songPath: String, artist: String, title: String) -> [URL] {
        var urls: [URL] = []
        if !songPath.isEmpty {
            urls.append(URL(fileURLWithPath: songPath).deletingPathExtension().appendingPathExtension("lrc"))
        }
        urls.append(folder.appendingPathComponent("\(safeName(artist)) - \(safeName(title)).lrc"))
        return urls
    }

    static func findLRC(songPath: String, artist: String, title: String) -> (url: URL, text: String)? {
        for url in candidates(songPath: songPath, artist: artist, title: title) {
            if let data = try? Data(contentsOf: url) {
                let text = String(data: data, encoding: .utf8) ?? String(decoding: data, as: UTF8.self)
                return (url, text)
            }
        }
        // Case-insensitive match in the lyrics folder, for hand-named files.
        let wanted = "\(safeName(artist)) - \(safeName(title)).lrc".lowercased()
        if let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path),
           let hit = names.first(where: { $0.lowercased() == wanted }),
           let text = try? String(contentsOf: folder.appendingPathComponent(hit), encoding: .utf8) {
            return (folder.appendingPathComponent(hit), text)
        }
        return nil
    }

    static func hasLRC(songPath: String, artist: String, title: String) -> Bool {
        candidates(songPath: songPath, artist: artist, title: title)
            .contains { FileManager.default.fileExists(atPath: $0.path) }
    }

    /// CSV of songs with no time-synced lyrics: Artist, Title, Album, Duration (seconds), Suggested file name.
    static func missingCSV(_ songs: [MusicBridge.LibrarySong]) -> (csv: String, count: Int) {
        func q(_ s: String) -> String { "\"" + s.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }
        var rows = ["Artist,Title,Album,Duration,Suggested LRC file name"]
        for s in songs where s.kind.localizedCaseInsensitiveContains("audio") {
            if hasLRC(songPath: s.path, artist: s.artist, title: s.name) { continue }
            rows.append([q(s.artist), q(s.name), q(s.album), String(Int(s.duration.rounded())),
                         q("\(safeName(s.artist)) - \(safeName(s.name)).lrc")].joined(separator: ","))
        }
        return (rows.joined(separator: "\n") + "\n", rows.count - 1)
    }
}
