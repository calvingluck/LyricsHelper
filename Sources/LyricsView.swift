import SwiftUI

/// What clicks in the window do; filled in by the app delegate.
@MainActor
final class LyricsActions {
    var jump: (Double) -> Void = { _ in }          // line time (seconds in the .lrc)
    var play: (SearchHit) -> Void = { _ in }
    var toggleFull: () -> Void = {}
    var nudge: (Double) -> Void = { _ in }         // + = lyrics sooner
    var resetTiming: () -> Void = {}
    var sync: (Double) -> Void = { _ in }          // Option-click: this line starts now
    var markWrong: (Double) -> Void = { _ in }     // right-click: lyrics are wrong from this line on
}

/// Timing buttons: Sooner 0.5 / 0.1, current total, Later 0.1 / 0.5, Reset,
/// for this song's .lrc or for all songs.
struct TimingBar: View {
    @ObservedObject var model: LyricsModel
    let actions: LyricsActions

    var body: some View {
        let song = model.timingScope == "song"
        let value = song ? model.songShift : model.userOffset
        let enabled = !song || model.canShiftSong
        HStack(spacing: 4) {
            Picker("", selection: $model.timingScope) {
                Text("This song").tag("song")
                Text("All songs").tag("all")
            }
            .pickerStyle(.segmented).labelsHidden().fixedSize()
            .help("This song: fixes its .lrc file (other players benefit too). All songs: speaker / headphone delay, kept in the helper.")
            Spacer(minLength: 6)
            Text("Sooner").foregroundStyle(.secondary)
            step("0.5", 0.5, "Lyrics are late (line lights up after the singer): show them 0.5 s sooner")
            step("0.1", 0.1, "Lyrics are a little late: show them 0.1 s sooner")
            Text(song && !model.canShiftSong ? "no .lrc"
                 : String(format: "%+.1f s", value) + (song && model.songScale != 1 ? " ⇔" : ""))
                .monospacedDigit().frame(minWidth: 46)
                .help(song && model.songScale != 1
                      ? String(format: "Synced at two points: shift %+.1f s, stretched %.2f%%", value, (model.songScale - 1) * 100)
                      : "Total adjustment: + = sooner, − = later")
            step("0.1", -0.1, "Lyrics are a little early: show them 0.1 s later")
            step("0.5", -0.5, "Lyrics are early (line lights up before the singer): show them 0.5 s later")
            Text("Later").foregroundStyle(.secondary)
            Button { actions.resetTiming() } label: { Image(systemName: "arrow.counterclockwise") }
                .disabled(!enabled || value == 0)
                .help(song ? "Reset this song to its original timing" : "Reset the all-songs adjustment to 0")
        }
        .font(.system(size: 11))
        .controlSize(.small)
        .buttonStyle(.bordered)
    }

    private func step(_ label: String, _ amount: Double, _ help: String) -> some View {
        let enabled = model.timingScope == "all" || model.canShiftSong
        return Button(label) { actions.nudge(amount) }.disabled(!enabled).help(help)
    }
}

struct LyricsView: View {
    @ObservedObject var model: LyricsModel
    @ObservedObject var search: SearchModel
    let actions: LyricsActions

    var body: some View {
        Group {
            if model.fullMode {
                FullLyricsView(model: model, search: search, actions: actions)
            } else {
                VStack(spacing: 0) {
                    if model.showTimingBar {
                        TimingBar(model: model, actions: actions)
                            .padding(.horizontal, 12)
                            .frame(height: LyricsPanel.timingBarHeight)
                    }
                    CompactLyricsView(model: model)
                        .padding(.horizontal, 18).padding(.bottom, 16)
                        .padding(.top, model.showTimingBar ? 2 : 18)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(.ultraThinMaterial))
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
    }
}

// MARK: - Compact: five lines around the current one (drag anywhere, double-click to expand)

struct CompactLyricsView: View {
    @ObservedObject var model: LyricsModel

    private var visible: [LyricLine] {
        guard !model.lines.isEmpty else { return [] }
        let c = max(model.current, 0)
        let lo = max(0, c - 2)
        let hi = min(model.lines.count - 1, c + 2)
        return Array(model.lines[lo...hi])
    }

    var body: some View {
        VStack(spacing: 8) {
            Text(model.title.isEmpty ? model.status : "\(model.title) — \(model.artist)")
                .font(.system(size: max(11, model.fontSize * 0.5), weight: .medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)

            if !model.lines.isEmpty {
                VStack(spacing: 6) {
                    ForEach(visible) { line in
                        let isCurrent = line.id == model.current
                        Text(line.text.isEmpty ? "♪" : line.text)
                            .font(.system(size: isCurrent ? model.fontSize : model.fontSize * 0.7,
                                          weight: isCurrent ? .bold : .regular))
                            .foregroundStyle(isCurrent ? Color.primary : Color.secondary)
                            .opacity(isCurrent ? 1 : (line.id < model.current ? 0.45 : 0.75))
                            .multilineTextAlignment(.center)
                            .lineLimit(2)
                            .frame(maxWidth: .infinity)
                    }
                }
                .animation(.easeInOut(duration: 0.25), value: model.current)
            } else if let plain = model.plain {
                ScrollView {
                    Text(plain)
                        .font(.system(size: model.fontSize * 0.6))
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: .infinity)
                }
                Text("Plain lyrics (not time-synced)")
                    .font(.system(size: 10)).foregroundStyle(.tertiary)
            } else if !model.title.isEmpty {
                Spacer()
                Text("No lyrics for this song")
                    .font(.system(size: model.fontSize * 0.7)).foregroundStyle(.secondary)
                Spacer()
            } else {
                Spacer()
            }
        }
    }
}

// MARK: - Full Lyrics & Search

struct FullLyricsView: View {
    @ObservedObject var model: LyricsModel
    @ObservedObject var search: SearchModel
    let actions: LyricsActions
    @FocusState private var searchFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            // Drag bar: the panel moves the window when this strip is pressed.
            HStack(spacing: 6) {
                Image(systemName: "line.3.horizontal")
                    .font(.system(size: 10, weight: .bold)).foregroundStyle(.tertiary)
                Text(model.title.isEmpty ? model.status : "\(model.title) — \(model.artist)")
                    .font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.tail)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 14)
            .frame(height: LyricsPanel.dragBarHeight)

            if model.showTimingBar {
                TimingBar(model: model, actions: actions)
                    .padding(.horizontal, 12)
                    .frame(height: LyricsPanel.timingBarHeight)
            }

            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search all lyrics", text: $search.query)
                    .textFieldStyle(.plain)
                    .focused($searchFocused)
                    .onExitCommand { search.query = ""; searchFocused = false }
                if !search.query.isEmpty {
                    Button { search.query = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).foregroundStyle(.secondary).help("Clear search")
                }
                Button { actions.toggleFull() } label: { Image(systemName: "arrow.down.right.and.arrow.up.left") }
                    .buttonStyle(.plain).foregroundStyle(.secondary).help("Compact view")
            }
            .padding(.horizontal, 8).padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.07)))
            .padding(.horizontal, 12).padding(.bottom, 8)

            Divider()
            if search.isActive { resultsList } else { lyricsList }
            Divider()

            HStack(spacing: 4) {
                Text(footer).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                Spacer(minLength: 0)
                Image(systemName: "arrow.up.left.and.arrow.down.right")
                    .font(.system(size: 10)).foregroundStyle(.tertiary)
                    .help("Drag to resize")
            }
            .padding(.leading, 14).padding(.trailing, 6)
            .frame(height: LyricsPanel.gripSize)
        }
    }

    private var footer: String {
        if search.isActive { return search.status }
        if !model.syncMessage.isEmpty { return model.syncMessage }
        if !model.lines.isEmpty { return "Click a line to play from there · ⌥-click as the singer starts it to sync" }
        if model.plain != nil { return "Plain lyrics (not time-synced)" }
        return model.source
    }

    @ViewBuilder private var lyricsList: some View {
        if !model.lines.isEmpty {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(spacing: 2) {
                        ForEach(model.lines) { line in
                            LineRow(text: line.text.isEmpty ? "♪" : line.text,
                                    isCurrent: line.id == model.current,
                                    isPast: line.id < model.current,
                                    size: model.fontSize * 0.75) {
                                        if NSEvent.modifierFlags.contains(.option) { actions.sync(line.time) }
                                        else { actions.jump(line.time) }
                                    }
                                .contextMenu {
                                    Button("Lyrics Are Wrong from Here On…") { actions.markWrong(line.time) }
                                    Button("Lyrics Are Wrong for the Whole Song…") { actions.markWrong(-1) }
                                }
                                .id(line.id)
                        }
                    }
                    .padding(.vertical, 24).padding(.horizontal, 10)
                }
                .onAppear { follow(proxy, animated: false) }
                .onChange(of: model.current) { _ in if model.shouldFollow { follow(proxy) } }
                .onChange(of: model.followToken) { _ in follow(proxy) }
            }
        } else if let plain = model.plain {
            ScrollView {
                Text(plain)
                    .font(.system(size: model.fontSize * 0.6))
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity)
                    .padding(16)
            }
        } else {
            VStack {
                Spacer()
                Text(model.title.isEmpty ? "Nothing playing — search above to find a song"
                                         : "No lyrics for this song")
                    .font(.system(size: 14)).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center).padding()
                Spacer()
            }
            .frame(maxWidth: .infinity)
        }
    }

    private func follow(_ proxy: ScrollViewProxy, animated: Bool = true) {
        guard let first = model.lines.first else { return }
        let target = model.current >= 0 ? model.current : first.id
        if animated {
            withAnimation(.easeInOut(duration: 0.35)) { proxy.scrollTo(target, anchor: .center) }
        } else {
            proxy.scrollTo(target, anchor: .center)
        }
    }

    @ViewBuilder private var resultsList: some View {
        if search.hits.isEmpty {
            VStack {
                Spacer()
                Text(search.status).font(.system(size: 13)).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center).padding()
                Spacer()
            }
            .frame(maxWidth: .infinity)
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(search.hits) { hit in
                        ResultRow(hit: hit, query: search.query) { actions.play(hit) }
                    }
                }
                .padding(8)
            }
        }
    }
}

struct LineRow: View {
    let text: String
    let isCurrent: Bool
    let isPast: Bool
    let size: Double
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            Text(text)
                .font(.system(size: size, weight: isCurrent ? .bold : .regular))
                .foregroundStyle(isCurrent ? Color.primary : Color.secondary)
                .opacity(isCurrent ? 1 : (isPast ? 0.55 : 0.85))
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 4).padding(.horizontal, 8)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(hover ? 0.08 : 0)))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
    }
}

struct ResultRow: View {
    let hit: SearchHit
    let query: String
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 2) {
                Text(highlighted).font(.system(size: 14)).lineLimit(2)
                Text(detail).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 5).padding(.horizontal, 8)
            .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(hover ? 0.08 : 0)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
    }

    private var highlighted: AttributedString {
        var a = AttributedString(hit.text)
        let q = query.trimmingCharacters(in: .whitespaces)
        if let r = hit.text.range(of: q, options: [.caseInsensitive, .diacriticInsensitive]),
           let ar = Range(r, in: a) {
            a[ar].inlinePresentationIntent = .stronglyEmphasized
        }
        return a
    }

    private var detail: String {
        let at: String
        if let p = hit.position {
            let s = Int(p)
            at = String(format: " · %d:%02d", s / 60, s % 60)
        } else {
            at = " · plain lyrics, plays from the start"
        }
        return "\(hit.title) — \(hit.artist)\(at)"
    }
}
