# Lyrics Helper — to-do

## Ideas for later

### ✅ Click a lyric to play from there (added 2026-12-05, built 2026-12-05)
- **Full Lyrics mode:** resizable window showing every line in a scrollable list; follows the
  song and highlights the current line; pauses auto-follow for a few seconds when the user
  scrolls, then catches up.
- **Click a line → jump:** sets Music's player position to that line's time stamp.
- **Search all lyrics:** text search across all `.lrc` files (~1,800) and plain lyrics;
  clicking a result plays that song in Music from the matching line (plain-only songs start
  from the beginning).
- **Needed changes:** a grab bar at the top for dragging (so clicks on lyrics mean "play from
  here"), resizable window for Full Lyrics mode; compact 5-line view stays.
- **Note:** first feature that controls playback (only on an explicit click); the existing
  "control Music" Automation permission covers it.

### Captions for movies in the TV app (added 2026-12-05)
- **Works:** TV.app has the same scripting as Music (`player position` settable, `play`,
  `current track`, `location`), so follow / click-to-jump / search would work the same way.
- **Catch:** the TV library on this Mac has no downloaded movie files (purchases stream), and
  store movies are FairPlay-protected, so their built-in captions can't be read. Music videos
  checked have no caption tracks. Personal videos in ~/Movies are unprotected.
- **Approach:** "bring your own captions": `.srt`/`.vtt` files named after the movie in a
  Captions folder; helper matches the playing title, shows/searches captions, click jumps to
  the scene; per-title timing nudge like `.lrc` (subtitles for a different cut).
- **Value:** quote search across movies + jump to scene; the TV app already shows captions
  during playback.
- **Tested 2026-12-05 (Accessibility):** with a purchased movie streaming with subtitles on, the
  TV player window exposed no caption text (only window buttons, the video area and an empty
  title text element), and TV.app scripting reported "stopped" with no title or position for
  the stream. So captions can't be read via Accessibility, and click-to-jump can't target
  streamed store movies — only local files in the library. Screen-capture OCR of protected
  video is out of bounds (DRM). Remaining route: `.srt` files for display/search; jump only
  for local files.

### Where to find .srt caption files (for the captions idea)
- **Sites:** OpenSubtitles (opensubtitles.com / .org; largest, free account raises limits,
  many apps search it), Podnapisi (podnapisi.net), Addic7ed (addic7ed.com; TV series),
  SubDL (subdl.com; popular since Subscene closed in 2024; beware Subscene copycat sites).
- **Apps that search for you:** Subler (free, Mac; searches OpenSubtitles, saves .srt or adds
  it to your own video files), VLC's VLSub extension.
- **Choosing a file:** match the version (theatrical / director's cut / extended; check title,
  year, running time). PAL releases run ~4% faster → steady drift, not a constant offset.
  "SDH"/"HI" subtitles include sound cues like [door slams], useful for search.
- **Safety:** real subtitles are small text files (.srt, .vtt, .ass), sometimes zipped; never
  open a downloaded .exe, .dmg or .app; avoid look-alike "Download" ad buttons.
- **Legal:** most are fan-made transcriptions/translations with unclear copyright; keep for
  personal use, don't redistribute.

### Auto-check .lrc timing with two samples (prototype tested 2026-12-06)
- `tools/anchor.py SONG LRC`: whisper.cpp (large-v3-turbo q5_0, model in
  ~/Library/Application Support/LyricsHelper/models) transcribes ~45 s around the first and
  last sung lines; DTW word times (`-dtw large.v3.turbo -nfa`; flash attention must be off)
  are matched to known lyric words. Start window anchors on non-repeated lines; end window
  is searched around the start offset (choruses repeat).
- Zombie (user hand-synced): tool says .lrc is late by 0.69 s (start) / 0.76 s (end); user's
  Option-click sync said 0.35 / 0.27 s. Same direction, no drift in both; tool ~0.4 s earlier
  (DTW onset bias or user's reaction > 0.2 s — unresolved).
- Simulated Crazy-Train error (lrc 6.8 s early, ±1% drift) recovered within ~0.2 s.
- ~18 s per song → ~9 h for 1,784 songs; speed up with whisper-server (model loaded once)
  or a smaller model. DRM .m4p files (e.g. Crazy Train) can't be decoded → skip/flag.
- Next: apply results through LRCShifter (skip files with user sync points), flag files where
  the middle line doesn't fit (different edit), then plain-lyrics full alignment, then trial
  transcription.

### Option-click reaction allowance (deferred 2026-12-06)
- Zombie: automatic sync judged "perfect" by user; their Option-click points were ~0.35 s
  late → real reaction ≈ 0.55 s vs the 0.2 s allowance. Options: raise to 0.5 s, or
  self-calibrate from songs with both hand and auto syncs. User plans to use automatic sync
  for most songs; revisit after the capture test (Crazy Train) only if they ask.

### Timing Check Results: "Listen first" tab (saved for later 2026-12-12)
- "One shift fixes it" and "Re-time" are done: the user reviewed every result (all within a few
  tenths of a second) and applied them with Accept All Recommendations (commit b9dc75c).
- Left: the "Listen first" songs, which no automatic fix covers. From the re-check, about 15
  drift (start, middle and end disagree), 6 are timed to another version (the .lrc runs past the
  song's end), 3 constant offsets too few lines were heard for, plus live recordings and songs
  measured at one end only (not re-checked).
- Possible routes: ▶ and hand sync (Option-click); Better Lyrics (mark wrong → better.py tries
  other LRCLIB candidates), most promising for "other version"; re-run recheck.py with Demucs
  vocals for the low-heard ones; Stage 2 hand editor (key-press timing) if those fail.

## Suggest lyric corrections from what's heard (tested 2026-12-06; ✅ built same day: ♫ → Suggest Lyric Fixes, swear-only default + all-words option)

Idea (user): Glamorous (Fergie, protected .m4p) shows radio-edit words ("take yo' broke broke
home" at 0:07/0:12, yet "broke ass home" at 2:25). Listen and suggest differing words.

Test: whole-song whisper transcription vs .lrc on three readable songs (scratch script
lyricdiff.py):
- Zombie: 9 raw differences, 0 confident word swaps.
- Salvation: 5 confident swaps, all "it's not, not what it seems" → heard "not that";
  unclear which is right.
- B.O.B. (fast rap): 96 raw differences, 20 confident swaps, nearly all mishearings; whisper
  matched only 420 of 808 lyric words.
- Whisper writes swear words uncensored, but the only two it added to B.O.B. were mishearings:
  "adds up" → "ass up", "three piece fish" → "three-piece bitch".

Verdict: not reliable enough to correct anything by itself; workable as suggestions the user
checks by ear. Design if built: only swear-word differences (optionally confident swaps on
sung, non-rap songs); each suggestion has ▶ (play from 2 s before, using click-to-play) and
Accept / Ignore; nothing changes without Accept; original kept in Originals/. Protected songs
(Glamorous) via the listen-while-you-play capture (whole song needed, in memory only).

Built notes: engine runs whole songs without DTW (DTW made long transcriptions unstable:
whisper-cli 670 vs 993 words on B.O.B.; the engine looped on the hook); times from token t0.
B.O.B. swear mode → exactly the 2 mishearings above; Zombie swear 0, all 8.
