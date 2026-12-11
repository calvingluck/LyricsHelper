# Design: learning lyrics timing on this Mac

Status: design (2026-12-06). Prototype of the timing check: `tools/anchor.py` (see TODO.md).

## Goal

Timed lyrics (`.lrc`) for every song with vocals, with no extra listening effort, no
lyrics downloaded or shared, and no copy-protected audio ever stored.

## The "Needs Lyrics" playlist

- A normal playlist in Music holding **every audio song without an `.lrc`** (beside the
  song or in the Lyrics folder). It is the visible to-do list; the user can play it, shuffle
  it, or remove songs they don't care about (removed songs are left alone from then on).
- Starting point (2026-12-06): 2,542 songs
  | | plain lyrics stored | no lyrics |
  |---|---|---|
  | readable files (MP3/AAC) | 355 | 2,045 |
  | copy-protected purchases | 18 | 124 |
  (182 are genre Classical, mostly instrumental.)
- A song **leaves the playlist** when it gets an `.lrc`, or is found to be instrumental
  (recorded in the status file, so it isn't re-added).
- Menu → **Update "Needs Lyrics" Playlist** re-scans (new songs, new `.lrc` files).

## Per-song status (helper's own file, never Music's metadata)

`~/Library/Application Support/LyricsHelper/status.json`, keyed by persistent ID:
`state` (needs-align | needs-transcribe | instrumental | done | failed | user-removed),
`method` (align | transcribe | check), `confidence`, `date`, `note`.

## Two ways songs get processed

### 1. Background worker: readable files (2,400 songs)

Runs unattended at low priority (`taskpolicy -b`), one song at a time, pausing while the
Mac is busy or on battery:

1. **Vocal check**: separate vocals (Demucs); if the vocal stem is near-silent →
   instrumental, leave playlist.
2. **Plain lyrics known** → **forced alignment** of those words (high quality).
3. **No lyrics** → **transcription** (draft quality; marked `[re:…transcribed]` and shown in the
   helper as "Lyrics: transcribed (may contain errors)"). Trial on 10–20 songs first.
4. Write `Song.lrc` beside the song (atomic), remove from the playlist.

### 2. Learn while listening: copy-protected songs (142), and anything not yet done

The helper already follows playback. With **"Learn Lyrics While I Listen"** turned on (menu,
off by default):

- **Only during the user's own listening.** The helper never starts, seeks, loops or
  mutes playback for this. If the song isn't playing, nothing is captured.
- **Only for songs in "Needs Lyrics"** that the background worker can't read (or hasn't
  reached), plus timing checks of existing `.lrc` files for protected songs (Crazy Train).
- **Capture**: Music's own audio output via a Core Audio process tap (macOS 14.4+;
  ScreenCaptureKit fallback), with the one-time macOS audio-recording permission. Each
  chunk is stamped with Music's player position. If macOS or Music deliberately silences
  capture of protected audio, the feature stops: it does not try to get around that.
- **Memory only**: audio is held in RAM (16-bit 44.1 kHz stereo ≈ 53 MB for 5 min) and
  streamed to the processing engine through a pipe, never written to disk; discarded as soon
  as timing is computed.
- **Coverage rules**:
  - full alignment / transcription needs the whole song heard in one go (pauses OK);
  - a timing check of an existing `.lrc` needs only the first-verse and last-verse windows;
  - skips/seeks split the capture into segments by player position; first/last 5 s are
    ignored (crossfade); if coverage is incomplete, the capture is dropped and the song is
    tried again on a later listen.
- **After the song ends**, processing runs in the background; the new `.lrc` appears on
  the next play. A small "learning lyrics" dot shows in the window while capturing.
- **Never touches** files the user synced by hand (Option-click points) or `.lrc` files the
  user supplied, except to *report* a likely mismatch.

## Safeguards (shared with Option-click sync)

Originals kept in `Originals/` before any change; atomic writes; ↺ restores; generated
files carry `[re:LyricsHelper <method>]`; nothing leaves the Mac.

## Phases

1. ✅ Create "Needs Lyrics" playlist (2026-12-06).
2. Capture test (after the Strings download): Crazy Train, user plays it normally, compare
   with the user's Option-click sync (+6.8 s constant). **Built 2026-12-06**: menu → *Check
   Timing While I Listen (test)*. Process tap on Music (`Sources/ListenCapture.swift`), only the
   two anchor windows kept in RAM, placed by song time from (host clock, player position)
   pairs; 16 kHz mono piped to `lyrics-listen-engine` (libwhisper, same settings as
   whisper-cli) → tokens → `anchor.py --tokens`. Results (numbers only) appended to
   `~/Library/Application Support/LyricsHelper/listen-test.log`. Self-test: `--listen-selftest`.
   Engine path vs file path on Zombie: −0.63/−0.66 s vs −0.69/−0.76 s.
   **Result (Crazy Train, protected .m4p, played normally):** audio is audible to the tap
   (not silenced). Heard +6.79 / +6.75 s vs the user's Option-click +6.78 / +6.69 s: agree
   within 0.06 s; 3 + 6 lines matched; position-tracking spread 0.5 ms. Fix along the way:
   listening windows now centre on matchable lines (skips "All aboard! Ha ha ha" intros).
3. Background worker: timing check of existing `.lrc` files, then alignment (355), then a
   transcription trial. **Started 2026-12-06** (`tools/worker.py`, menu → Background Worker),
   order changed to align (353) → transcription trial (15) → timing check (1,686, report only),
   so new lyrics come first and the long report-only pass last. Alignment: whole song in
   overlapping 45 s DTW windows, lines placed in order by dynamic programming; written only if
   ≥ 75% of lines are found (else "low-confidence" in status.json). Validation vs existing .lrc:
   good songs ≈ 90–100% of lines within 1 s; weak on muddy vocals (Even Flow 48% found).
   **Demucs (added 2026-12-06):** separate venv `~/Library/Application Support/LyricsHelper/
   demucs-venv` (Python 3.15, torch 2.15 MPS, demucs 4.1.0 installed --no-deps: sphn/lameenc
   don't build on 3.15 and are only file I/O; ffmpeg decodes instead). `tools/vocals.py`
   streams the vocal stem (16 kHz mono) to stdout, never to disk. Test (placed / within 1 s,
   mix → vocals): Swamp Music 55/55 → 74/81 %, Even Flow 48/12 → 42/50 %, Jailhouse 62/71 →
   67/73 %, Ana's Song 68/52 → 87/77 %, He Went to Paris 100/96 → same, Back Up Train 73 → 64 %.
   Vocal share: cello 0.003 vs songs 0.40–0.58 → instrumental below 0.05. Used as a second
   try when the mix finds < 75 % of lines, and always for transcription.
   Classical (299) skipped for now.
4. Learn-while-listening in the helper; status file; playlist maintenance.
