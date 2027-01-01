# Mashup Finder: design

A window in Lyrics Helper for finding loops and mashup pairs: songs with compatible tempo and key,
vocal-free loops, and lyrics on similar topics; and for previewing one song's vocals over another
song's music. Personal listening only. Decided 2026-12-12. Mockups:
`llm/lyrics/images/2026-12-12_mockup_song_map.png` and `…_mockup_mashup_finder.png` (iCloud notes).

## Screens

1. **Song Map** (one song): BPM, meter, tempo steadiness, key, synced-lyrics and separated-parts
   badges; lanes for sections (from repeated lyric lines = chorus), lyric lines, loudness, bar grid
   (phrase mark every 8 bars) and loop brackets; a loop table (click to hear it repeat; "Music bed"
   for vocal-free loops, "Vocal hook" for chorus loops, "Not recommended" when a line crosses the
   cut); the chorus lines with a "starts on a downbeat" check.
2. **Mashup Finder** (pairs): filters (speed change ≤ 6%, keys within ±2 semitones, has a
   vocal-free loop, half/double time, skip `.m4p`); a table with BPM, speed change, key fit, topic
   match, shared themes, loops and Fit; a mix preview (music lane of song A, vocal lines of song B on
   A's bars, volume per lane, Play / Swap / Loop / Save as playlist).

## Decisions

- **Lives in Lyrics Helper** as a window; the analysis runs in the background worker, which already
  decodes songs and runs Demucs. May become its own app later.
- **Fit score:** key and speed change weigh more than topic.
- **Train-wreck checks are pass/fail, not weights:**
  - Key: after alignment, compare the notes actually sounding (chroma) of B's vocals against A's
    music; fail on a clash even when the key labels say they fit. Try −2…+2 semitones, keep the best.
  - Beats: align the full beat grids bar by bar (not one BPM); fail if beats drift more than ~20 ms
    over the loop.
  - Steadiness: tempo varying more than ~±2% or low beat confidence → not offered as a music bed
    (vocals can still be used, line by line).
  - Downbeat: test all four beat offsets and keep the one where the kick drums line up.
- **Failed pairs are shown in red with the reason.** Per pair: "Clashes, hide it" (hides it and
  records that the check was right) or "Sounds fine" (keeps it, orange "passed by ear", records a
  false alarm). A "Show hidden" switch; hiding never deletes. Answers go to `pair-review.json` and
  are used to tune the limits.
- **Separated parts** (drums, bass, other, vocals) are cached on disk only for songs chosen for a
  pair, compressed (~15 MB a song), cap ~5 GB, least recently used deleted first, a "Clear
  separated parts" button, never for `.m4p`.
- **Rebuild files** (`Mashup/recipes/<pid>.json`, kept when the parts are deleted): source check
  (persistent ID, path, size, checksum), separation model, version and settings, the analysis (beat
  and downbeat grid, key, sections, loops and scores, lyric line times), and the user's decisions
  (chosen loops, pitch shift per pair, red-check answers). A rebuild re-runs separation only for the
  span a mix needs (a 16-bar loop plus margin: ~3–5 s), automatically when playing a mix whose parts
  were deleted.
- **Beat tracker:** Beat This! (`beat-this` on PyPI, 1.1.0) for beats and downbeats, with classic
  signal processing as a cross-check: when they disagree on BPM or downbeat, the song is "unclear"
  (red) for the user to judge by ear. Check its license and its model's before installing.
- **Third-party code stays outside the repo:** pip packages in `demucs-venv`, pinned in a
  requirements file; one wrapper script per tool (`tools/vocals.py`, `tools/beats.py`) calling only
  the public API. Updating: upgrade, run the beat tests, compare with the old results, keep only if
  at least as good. Saved results are kept; re-analysis is a separate choice. Same for Demucs and
  whisper.
- **Lyric topics:** the match score comes from Apple's NaturalLanguage sentence embeddings plus
  keyword overlap (consistent, fast, on device). Theme names from Apple's on-device Foundation Models
  come later and only as labels, never in the score; without Apple Intelligence the names fall back
  to top keywords. Lyrics never leave the Mac.
- **Mixes are saved as time stamps and settings (JSON), never as audio files.** Personal listening.
- **No LLM is required** for any of it; whisper, Demucs and Beat This! are on-device audio models.

## Tests

1. Click tracks with known BPM, including 3/4, swing and a tempo change.
2. ~20 hand-tapped songs across genres; `mir_eval` beat and downbeat F-measure (70 ms), BPM within
   4% (octave errors counted separately).
3. Sonified beats (clicks on beats, louder on downbeats) to check by ear.
4. Full mix vs drums part on songs that already went through Demucs.
5. The 51 drifting and the live songs from the re-check should get a low steadiness score.
6. Rendered loops and pairs at 1/3/6/10% speed change, rated 1–5, to set the stretch limit.
7. Seconds per song on the GPU; same result when run twice.
8. The library's Mashups-genre songs should show matching BPM and keys.
9. Chorus detection from repeated lines vs what the user hears, ~10 songs.
10. Topic suggestions: the user rates the top 5 for 10 songs.
11. Vocal bleed: separated vocals over another song's music, starting with the "BPM" playlist (618).

## Results so far (2026-12-12)

- **Installed:** `beat-this` 1.1.0 in `demucs-venv` (code and weights MIT; some training data is
  copyrighted, per its README); model `final0` (81 MB) in `models/`. Torch unchanged, Demucs still
  loads. Package list before the install: `~/Library/Application Support/LyricsHelper/demucs-venv-before-beat-this.txt`.
  Pins: `tools/requirements.txt`.
- **`tools/beats.py`** (Beat This! wrapper; `--click` for listening checks). BPM and steadiness come
  from straight-line fits over 16-beat windows: the model's beat times sit on a 20 ms grid, and a
  median of single gaps was 1–2% off.
- **`tools/music.py`** (ours, numpy only): key (Krumhansl-Kessler profiles on a tuning-corrected,
  per-semitone, whitened chroma; Camelot code), classic BPM (spectral-flux autocorrelation), and the
  downbeat cross-check (low-end attacks + chord changes vs Beat This!). Two bugs found and fixed:
  summing frequency bins over-counted high notes (6 of 14 songs read A minor); onset frames were
  stamped ~80 ms early (window start, not end), which put every check one beat off.
- **Test 1 (synthetic, 7 tracks):** BPM within 0.05; beat F 0.99, downbeat F 0.96–1.00; 3/4,
  swing, late start fine; the 120→128 ramp reads 2.2% unsteady; downbeat cross-check agrees on all 7.
- **Key, synthetic (10 progressions):** 8 exact, 2 read as the relative key (same Camelot number,
  harmless for mixing). Real: the Imagine / Walk on the Wild Side mashup reads C major (both are);
  Clapton's Change The World reads E major.
- **Real songs (14):** tempo cross-check 11 agree, 2 half/double, 1 disagree (live Van Morrison);
  downbeat cross-check 8 agree, 1 disagree (Jorgensen/BSD "I Don't Care"), 5 unclear (ballads, live).
- **Tests 5 and 7 (89 re-check songs):** 2.1 s per 4-minute song (max 3.4 s); identical results on
  a second run (8/8). Steadiness median: constant-offset songs 0.15%, drifting-lyrics songs 1.15%
  (9 of 48 over 2%), live 2.86% (3 of 5 over 2%). Least steady: Midnight Rambler [Live] 9.4%,
  Killing In The Name (Demo) 6.4% (tempo changes), Shine A Light 4.7%.
- **Test 3 (user listened, 2026-12-12): Beat This! right on all 5.** Deadmau5 "The Longest Road"
  both right; Dave Matthews "Drive In Drive Out" (2 beats per bar) plays along; Clapton "Change The
  World" (107.6) plays along; Van Morrison live follows the band (judged with the voice removed: the
  spoken words distracted); Jorgensen/BSD "I Don't Care": Beat This!'s downbeats right, so **my
  downbeat cross-check's one disagreement was a false alarm**.
- **Lessons:** keep Beat This! as the answer and the cross-check as a "listen to this" flag only.
  Ear checks are much easier with the vocals removed: the app's ear check should offer "voice
  removed" (Demucs) as well as the full mix. Non-dance styles need a short "what to listen for"
  explanation (tap along; loud click on the ONE, never on the snare crack).

## Step 3: Song Map (done 2026-12-12, user tried it: "everything functions as described")

- `tools/songmap.py PID [PATH ARTIST TITLE] [--force]` writes `Mashup/recipes/<pid>.json`: beats,
  key, checks, 4-beat bars (2-beat bars are paired, choosing the pairing where lines start on bar
  lines), lyric line times with repeat groups (fuzzy: SequenceMatcher ≥ 0.75), sections (runs of
  repeated lines = Chorus; neighbouring runs merge; 4+ bars without singing = Break), scored
  loops (seam = 0.45 chords + 0.35 rhythm + 0.2 level of the bar after the loop vs its first bar;
  only loops above the song's median seam; a line may start a beat early or end a beat late),
  loudness curve, lyric-timing status (fixed / ok / off / not checked), source checksum. No lyric
  text in the recipe. The user's `decisions` survive a re-analysis.
- `Sources/SongMap.swift`: menu "Song Map…" for the playing song; analyses automatically when
  there's no recipe; lanes (sections, lyric lines, loudness, bars, loops); click = play in Music
  from there; ▶ loops from the file with AVAudioEngine (sample-exact); the selected loop's lines
  with "on the bar" / "pick-up" notes.
- While this or another work window (timing results, lyric fixes, better lyrics) is open the app is
  in Command-Tab and the Dock; closing the last one makes it menu-bar only (`WorkWindows.swift`).
- Choosing another loop while one plays (its row or ▶) queues it: the current loop plays on to the
  next 4-bar phrase boundary, skipping any that a sung line crosses, or to its end, and the new one
  starts there from its first bar with a 5 ms crossfade (`Sources/LoopPlayer.swift`, an
  AVAudioSourceNode; `--loop-selftest`). Clicking the clock, or the playing loop's row, cancels.
- Tried on Drive In Drive Out, Change The World (live, re-timed lyrics: the long intro is real),
  All The Right Friends, Every Time We Say Goodbye.
- Known limits: line ends are estimated (next line, at most 2 bars) until the vocal part is
  separated; mp3 decoders may differ by a few ms.

## Step 4: Mashup Finder (built 2026-12-31; not yet tried by the user)

- **Library scan** `tools/mashup_scan.py` (window: "Analyse Library"): a recipe per song, 3 at a
  time, ~2 s a song; resumable; progress in `Mashup/scan.json`; waits on battery; leaves out
  `.m4p`, video, spoken word and files over 15 minutes.
- **Recipe version 3:** adds notes per bar (`bar_chroma`) and low-end attack per beat (`beat_low`).
  **Bars are now a steady count over the beats** (`regular_bars`): Beat This! often marks stray
  2-beat bars inside steady 4/4, so "4 bars" had different lengths. 4-bar runs with the right number
  of beats went from 67% to 84% (140 songs); a real short bar is still allowed.
- **Topics** `Sources/Topics.swift` (`LyricsHelper --topics`) -> `Mashup/topics.json`: Apple's English
  sentence embedding averaged over a song's different lines, plus word counts (no lines are saved).
  2,041 songs have one; songs not in English or under 6 lines don't. The number shown is a percentile
  of random pairs in the library. Check: same title by another artist scores 90+ in 78% of 194 cases
  (median 100; some are different songs with the same title).
- **Pairs** `tools/pairs.py PID [--role vocals]`: best loop + sung passage of every two songs.
  - Key check: notes of both passages bar by bar, shifts -2..+2, limit 0.40. Calibration on 40 songs:
    a song's own loop + chorus passes 89%, the same a semitone off 2%, a tritone off 1%.
  - Beat check: one speed change for the whole loop, drift <= 20 ms, no missing beat, both songs
    steady within 2%, same beats per bar.
  - "ONE" hint when the low-end attacks line up better on another beat (a note, never a failure).
  - Fit = 40% key, 35% speed, 25% topic, small bonuses for length, chorus, loop without singing.
- **Window** `Sources/Pairs.swift` ("Mashup Finder…", for the current song, both directions): red pairs
  with reasons; "Clashes, Hide It" / "Sounds Fine" (also on passing pairs, to catch misses) saved in
  `pair-review.json` with the measurements. `--pairs-snapshot` draws the window to a PNG.
- **Rough preview** `Sources/PairMixer.swift`: both full recordings together, in memory (time-pitch).
  `--mix-selftest`: clicks land within 6 ms at 0.90–1.10x, ±200 cents, 22–48 kHz. On 11 real pairs Beat
  This! heard the two parts' beats 0–20 ms apart (median; its grid is 20 ms); the worst pair had 10%
  of its beats over 56 ms apart.
- A loop or preview now pauses Music first.
- Limits: the key check hears the singing song's instruments too until step 5; songs without synced
  lyrics can give music but not singing, and their loops may contain singing.

## Build order (proposed)

1. `tools/beats.py` + install Beat This!; run tests 1–3 on ~20 songs.
2. Key detection and the classic cross-check; tests 4–5.
3. Loops, sections from lyrics, recipes; Song Map window.
4. Topic embeddings; Mashup Finder table with the red checks.
5. Separated-parts cache and the mix preview (AVAudioEngine, time-pitch); tests 6, 11.
6. Theme names from Foundation Models.
