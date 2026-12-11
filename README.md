# Lyrics Helper

LyricsHelper is a free, vibe-coded, open-source macOS menu-bar app that shows time-synced
lyrics, line by line, for whatever Apple's Music app is playing — including DRM-protected
purchases, because Music does the playing and the helper only reads the song and position.

## How it finds lyrics ("bring your own lyrics")

1. An `.lrc` file next to the song file, with the same name (`05 Rooster.m4p` → `05 Rooster.lrc`).
2. `~/Library/Application Support/LyricsHelper/Lyrics/Artist - Title.lrc` (menu → Open Lyrics Folder…).
3. Otherwise the plain lyrics stored in the song, shown without timing.

It never downloads lyrics. **Export Songs Missing Lyrics…** writes a CSV (artist, title,
album, duration, suggested file name) you can hand to a separate tool such as LRCGET or
an LRCLIB script to produce `.lrc` files.

## Using it

- Menu-bar icon (♫ list): show/hide the window (⌘L), Full Lyrics & Search (⌘F), keep on
  top, hide when not playing, click-through, text size, timing, reload, open lyrics folder,
  export missing list, open at login, quit.
- **Compact view** (5 lines): drag anywhere to move; double-click to open the full view.
- **Full Lyrics & Search**: every line in a scrollable list that follows the song.
  - **Click a line** to play from there (starts playback if paused).
  - Scroll to read ahead or back; it catches up with the song 4 s after you stop scrolling.
  - **Search all lyrics** (top box): matches across all `.lrc` files and plain lyrics of songs
    in the library, ignoring case and accents. Click a result to play that song from that
    line (plain-lyrics songs start from the beginning). Esc or ✕ returns to the lyrics.
  - Drag by the top bar; double-click it for the compact view; resize from the
    bottom-right corner. Each view remembers its own size and place.
  - Only the search box takes the keyboard, so Music and other apps keep focus otherwise.
- The helper changes playback only when you click a line or result.
- First launch: macOS asks "Lyrics Helper wants to control Music" — click **OK**.
  (Change later in System Settings → Privacy & Security → Automation.)

## Timing

**Option-click sync** (full view, best for big or drifting offsets): while the song plays,
⌥-click a line the moment the singer starts it. One click sets this song's shift exactly
(allowing 0.2 s for reaction time). ⌥-click a second line at least 30 s away, ideally near the end,
and the time stamps are also stretched between the two points, fixing drift from a
different recording or master. Clicking near an existing point replaces it. Saved to the
`.lrc` with the safeguards below; ↺ restores the original. "⇔" next to the total means
the song is stretched. Over 10% asks first (live and other versions can really be 10–30% faster or slower); over 30–40% is rejected as a mis-click.
After you scroll, the list stops following the song while the pointer stays over the window (or ⌥
is held), so you can wait for the line; it catches up when the pointer leaves. A second point must
be ≥30 s from the first in the lyrics file, or it replaces the first (the message says so). ▶ in
Timing Check Results opens this full view.

**Synced by Hand** (♫ menu): lists every song you synced with Option-click. Click one to
reset it and let the helper sync it automatically (whisper.cpp listens to ~45 s near the start
and the end, about 20 s in the background; needs python3, ffmpeg and whisper-cli from
Homebrew). Your hand sync is kept: **Restore my hand sync** puts it back exactly.
Copy-protected songs are listed but greyed out until Learn While Listening exists.

**Timing buttons** across the top of the window (menu → Show Timing Buttons, ⌘T):
`[This song | All songs]  Sooner 0.5 0.1  +0.0 s  0.1 0.5 Later  ↺`. Lyrics late (the line
lights up after the singer)? Press Sooner. Hover a button for a reminder. The lyrics keep
following the song while a menu is open.

Menu → Timing has two kinds of adjustment:

- **All Songs** (Forward/Backward 0.1 s or 0.5 s, Reset; Forward = lyrics sooner): for a constant delay from your speakers or
  headphones (AirPlay, Bluetooth). Stored only in the helper; files are not changed.
- **This Song** (same four steps, Reset This Song): fixes the song's `.lrc` file
  itself by moving every time stamp, so VLC, car stereos and other LRC players get the
  corrected timing too. Safeguards:
  - the untouched file is saved once in `~/Library/Application Support/LyricsHelper/Originals`
    and every shift is recomputed from it (no drift); Reset restores the exact original;
  - atomic writes; encoding, byte-order mark, line endings and number format are kept;
    non-UTF-8 files are refused, not rewritten;
  - line and word (`<mm:ss.xx>`) time stamps both move; an `[offset:]` tag is folded into
    the times and removed so no player applies it twice;
  - lines that would start before 0:00 are left out until shifted back;
  - files in the shared Lyrics folder trigger a warning (they serve every version of a
    song) with an option to make a song-specific copy first;
  - shifts beyond ±5 s get a note that the file may be for another version.

Tools that fetch lyrics should skip songs that already have an `.lrc`, so adjusted files
aren't overwritten.

## Resource use

Asks Music for the playing song once a second (and immediately on play/pause/skip via
Music's own notification); the highlight moves smoothly in between from a local clock.
It never launches Music by itself.

## Build

```
./build.sh                       # → build/Lyrics Helper.app (needs Xcode / Swift 5.9+)
cp -R "build/Lyrics Helper.app" ~/Applications/
```

Test modes: `LyricsHelper --selftest`, `--now`, `--export-missing out.csv`, `--shift file.lrc seconds`, `--reset file.lrc`, `--search words`
(binary inside `Lyrics Helper.app/Contents/MacOS/`).

## Check Timing While I Listen (test)

For songs whose audio file can't be read (copy-protected purchases): choose **♫ → Check
Timing While I Listen (test)** while the song is current, then play it normally from the
start to the end. The helper listens to Music's own output (macOS asks once for permission to
record audio from other apps), keeps only ~45 s around the first and last sung lines **in
memory**, transcribes them on this Mac, and compares where the words were heard with the
.lrc's current timing. Nothing is recorded to disk; the audio is dropped after the check.
You can then keep your timing or use the timing it heard (your hand sync stays restorable
from **Synced by Hand**). If the audio arrives silent (permission off, or macOS/Music blocks
protected audio), the check stops and says so. Needs whisper.cpp from Homebrew.

## Suggest Lyric Fixes

**♫ → Suggest Lyric Fixes → Check “Song”** transcribes the current song on this Mac (whisper)
and lists where it differs from the .lrc. Two modes in the same submenu:
- **Swear Words Only (radio edits)**, the default: only spots where a swear word was heard
  that the lyrics lack (e.g. "take yo' broke broke home").
- **All Words That Differ**: every short stretch that differs. Many are mishearings
  (especially rap); "whisper was unsure here" marks the shakiest.

Each suggestion has ▶ (plays from 2 s before the spot), **Accept** and **Ignore**. Nothing
changes until Accept; the file as it was is kept in
`~/Library/Application Support/LyricsHelper/Edits/`. Spelling-only differences (livin'/living,
gon'/gonna, 2/two, they're/they are, droptop/drop top) are not suggested. Copy-protected songs
are heard while you play them through (audio in memory only, never saved); choose
**Stop Listening and Suggest Fixes** to use what has been heard so far.


## Lyrics in Music (copy accepted fixes)

Music can't use the .lrc timing, but it shows a song's plain lyrics (Get Info → Lyrics, the
Lyrics view, and a synced iPhone). **♫ → Lyrics in Music** carries fixes you **Accept** in
Suggest Lyric Fixes into those plain lyrics:

- **Copy Accepted Fixes to Music Automatically** (on by default): right after each Accept;
  the result shows at the bottom of the suggestions window.
- **Copy All Accepted Fixes to Music Now**: catches up songs fixed earlier.
- **Restore Music's Lyrics for “Song”**: puts back the lyrics as they were before the first change.

Only accepted changes are copied, never a whole .lrc (downloaded .lrc files often use another
transcription than the lyrics in Music). Safeguards:
- songs with no lyrics in Music are left alone (own text could hide Apple Music's timed lyrics
  for a subscriber);
- Music's lines must line up one-to-one with the .lrc's, each reading the old or the new words,
  or nothing changes; only the fixed lines are replaced, everything else stays byte for byte;
- the lyrics as they were are saved once, before the first change, in
  `~/Library/Application Support/LyricsHelper/LyricsFieldBackup/<persistent ID>.json`; every change
  is logged in `changes.log` there;
- the song is addressed by persistent ID and its name is checked; the text is read back to verify.

Music also writes the lyrics into the song file itself (MP3, AAC, and protected .m4p alike).
"Before edits" copies of .lrc files are listed in `Edits/index.json`.
Test: `--music-lyrics-plan FIELD.txt BEFORE.lrc AFTER.lrc` (no change), `--music-lyrics-copy LRC PID`,
`--music-lyrics-restore PID`.

## Timing Check Results

♫ → Background Worker → **Timing Check Results…** lists the worker's timing check of existing
`.lrc` files (the check itself never changes them). Only songs found off by 0.4 s or more, or
unclear, are listed, worst first; results come from `status.json` (read only).

- **Start / End**: how much later (+) or earlier (−) the singing is than the lyrics near the start
  and near the end; ▶ plays from that spot.
- **Constant offset** (start and end agree within 0.5 s): **Shift** moves every line.
- **Drifts** (they disagree): **Shift & Stretch** fits both points (stretch limited to ±10%). If
  the lyrics were timed to another version (radio edit, live), no single fix is right: listen first.
- Changes go through the per-song timing store: the original is kept, **Undo** (or ♫ → Synced by
  Hand) restores it exactly. Files edited or re-timed after the check show "Changed since the check".
- **Ignore** hides a row for good. Choices are kept in `timing-review.json`.
- Test: `LyricsHelper --review-selftest status.json` applies each fix, prints line times, undoes it.

**Re-check and Re-time** (for songs far off): `tools/recheck.py --far 3` (report only) places every line
of the .lrc on the whole recording in order (whisper in 45 s windows + the align step's dynamic
programming, so repeated choruses can't match the wrong repeat) and measures start, middle and end.
Its results replace the first check's in the window (songs it finds on time drop out) and it saves
re-timed lyrics (same words, heard times) in `Retime/<pid>.lrc`.
- **Re-time** applies them, only if the .lrc is still byte for byte the one re-checked. The file as it
  was, plus any shift or hand sync, is saved in `Retimed/`; **Undo** restores all of it exactly.
- No plain **Shift** is offered for live recordings (album or title), other versions (lyrics run past
  the end of the recording), timing that varies through the song, or when only one end was measured:
  Re-time if it could place ≥75% of lines, otherwise "Listen first".
- The window groups songs into tabs: One shift fixes it / Re-time / Listen first / Unclear, with a
  search field that looks across all tabs. Under each song it names the line a reading was taken on
  ("“…” is sung at 0:31; the lyrics show it at 0:37"). ▶ plays from just before that line is SUNG, so
  before a fix the lyrics window shows a different line there; after Shift/Re-time it should match.
- Test: `LyricsHelper --retime-selftest SCRATCH.lrc NEW.lrc` (hand-sync, re-time, nudge, undo, reset).

## Better Lyrics (when no timing fix can save them)

For a live performance or another version whose words don't match (e.g. a .lrc timed to the
6:53 studio "Tupelo Honey" on a 4:02 live recording). Mark the song while it plays:
**♫ → Better Lyrics → These Lyrics Aren't Right…** (from the current line on, or the whole song),
or right-click a line in the full view → **Lyrics Are Wrong from Here On…**. The song goes on the
**Needs Better Lyrics** list and `tools/better.py` (report only, background, ~1–5 min; heard words
cached in `Better/<pid>.words.json`) prepares, in `Better/<pid>.json`:
- **LRCLIB's timed lyrics** for the song (the 8 closest in length), each scored on the recording
  (% of its lines heard) and fitted: as is if on time, moved if off by a constant amount,
  re-timed to the heard times if the timing varies (≥75% heard).
- **A draft**: your lines before the marked spot, as they are (option: re-timed), then whisper's
  lines for the rest; a heard line close to one of your lyrics' lines uses its words. Editable.
**Use** replaces the .lrc only if it is unchanged since the look (sha256), through the re-time
store: the file as it was plus any shift or hand sync are kept, and **Undo** restores them exactly.
Copy-protected (.m4p) songs can't be listened to here yet.
